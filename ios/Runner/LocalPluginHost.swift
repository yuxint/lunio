// 本地插件宿主（通用能力，不包含任何具体插件信息）。
//
// 读取 App 包内的 local_plugins.json 清单，在运行时按清单 dlopen 预编译的
// 插件框架并调用约定的 C 入口，向 SceneDelegate 与 Flutter 提供：
//  - 可用插件列表（底部导航 tab 数据源，通道 `lunio/local_plugins`.`list`）；
//  - 同步当前使用模式（通道 `lunio/local_plugins`.`configure`）；
//  - 打开旧式插件页面（通道 `lunio/local_plugins`.`open`，全屏 modal）；
//  - 用车模式下把插件作为 App 内底部 tab 嵌入（FlutterPlatformView 工厂
//    `lunio/local_plugin_view`，ADR 0033 + 本地插件嵌入契约）；
//  - 把插件页请求切前台转成 Dart 通道事件 `lunio/local_plugins.activate`；
//  - URL 按清单 schemes 转发给对应插件的 C 入口。
//
// 插件清单与框架由本地构建阶段（ios/Runner/embed_local_plugins.sh）从
// ios/LocalPlugins/<id>/（每插件一个 payload 目录：manifest.json、Frameworks/、
// Resources/ 与可选 Info.plist 片段）合并嵌入；Info.plist 片段由本地插件脚本在
// enable/disable 时合并/还原到源码 ios/Runner/Info.plist，构建阶段不处理它。
// 没有本地插件时清单不存在，全部方法静默回退为「无插件 / 打开失败」，不影响
// App 现有功能与部署目标。
//
// 清单格式（JSON 数组，复制到 App 包根为 local_plugins.json）：
//   [{"id": "demo", "title": "Demo", "framework": "Demo.framework",
//     "minSystemVersion": "17.0", "schemes": ["demo"]}]
// 插件框架旧版 C ABI（dlsym 固定符号名，继续支持）：
//   - local_plugin_present(void *fromVC)
//   - local_plugin_handle_url(const char *url)（可选，schemes 匹配时调用）
//
// 插件框架嵌入 C ABI（两个符号都存在时才在 list 标 embedded=true）：
//   - void *local_plugin_create_embedding_controller(
//       void *hostContext,
//       int32_t (*requestActivate)(void *hostContext));
//     首次调用创建/返回同一插件控制器，返回 +1 持有的 UIViewController
//     裸指针；必须主线程调用。hostContext 原样回传给 requestActivate，
//     用于宿主识别插件；requestActivate 返回 1 = 宿主已接受切到插件 tab，
//     0 = 当前为保养模式/宿主未就绪（插件应清除本次待处理命令）。
//   - void local_plugin_set_embedding_visible(int32_t visible);
//     插件视图挂入/离开窗口时由宿主调用（1 可见，0 不可见）；必须主线程。
//     插件在该回调里 prepare/后台保活，不再依赖 SwiftUI 托管页生命周期。
// 嵌入模式下插件不得再全屏 modal 呈现自己：宿主的 Flutter 平台视图容器
// 会展示同一个 UIViewController；旧 `local_plugin_present` 保留给旧宿主
// 与独立 App 目标使用，互不干扰。
import Darwin
import Foundation
import Flutter
import UIKit

private struct LocalPluginDescriptor: Decodable {
  let id: String
  let title: String
  let framework: String
  let minSystemVersion: String?
  let schemes: [String]?
}

private typealias LocalPluginPresentFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
private typealias LocalPluginHandleURLFn = @convention(c) (UnsafePointer<CChar>?) -> Void
private typealias LocalPluginCreateEmbeddingFn =
  @convention(c) (
    UnsafeMutableRawPointer?,
    @convention(c) (UnsafeMutableRawPointer?) -> Int32
  ) -> UnsafeMutableRawPointer?
private typealias LocalPluginSetEmbeddingVisibleFn = @convention(c) (Int32) -> Void

/// 传给插件 requestActivate 回调的宿主上下文：只包含插件稳定 id，
/// 生命周期与对应嵌入 runtime 一致（宿主缓存永不释放到进程退出）。
private final class LocalPluginActivationContext: NSObject {
  let pluginId: String

  init(pluginId: String) {
    self.pluginId = pluginId
  }
}

/// 插件控制器宿主容器（Child ViewController 容器）。
///
/// 插件返回的 UIViewController 作为 child 放进这个容器；容器再把插件
/// 视图交给 FlutterPlatformView 的根视图显示。容器本身挂到
/// FlutterViewController 下，保证 SwiftUI 生命周期通知与安全区能沿
/// UIKit 容器链传播。
private final class LocalPluginContainerViewController: UIViewController {
  private let embeddedController: UIViewController

  init(embeddedController: UIViewController) {
    self.embeddedController = embeddedController
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .clear
    addChild(embeddedController)
    embeddedController.view.frame = view.bounds
    embeddedController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(embeddedController.view)
    embeddedController.didMove(toParent: self)
  }
}

/// 单个内嵌插件在原生宿主的共享运行时（延迟创建，App 生命周期缓存）。
private final class EmbeddedPluginRuntime {
  let descriptor: LocalPluginDescriptor
  let activationContext: LocalPluginActivationContext
  let controller: UIViewController
  let containerController: LocalPluginContainerViewController
  let setVisible: LocalPluginSetEmbeddingVisibleFn
  var activePlatformViewId: Int64?
  var lastVisible = false

  init(
    descriptor: LocalPluginDescriptor,
    activationContext: LocalPluginActivationContext,
    controller: UIViewController,
    containerController: LocalPluginContainerViewController,
    setVisible: @escaping LocalPluginSetEmbeddingVisibleFn
  ) {
    self.descriptor = descriptor
    self.activationContext = activationContext
    self.controller = controller
    self.containerController = containerController
    self.setVisible = setVisible
  }

  /// 平台视图根视图进入/离开窗口。只认当前活跃 viewId 的离开事件，
  /// 避免旧平台视图延迟清理时误把新 view 标记为不可见。
  func platformView(_ viewId: Int64, inWindow: Bool) {
    if inWindow {
      activePlatformViewId = viewId
      setEmbeddingVisible(true)
    } else if activePlatformViewId == viewId {
      activePlatformViewId = nil
      setEmbeddingVisible(false)
    }
  }

  /// 同一可见状态只在变化时通知插件，避免重复回调。
  func setEmbeddingVisible(_ visible: Bool) {
    guard lastVisible != visible else { return }
    lastVisible = visible
    setVisible(visible ? 1 : 0)
  }
}

/// 平台视图根视图：承载插件容器的 content 视图，并在挂入/离开窗口时
/// 通知宿主更新可见性。
private final class LocalPluginRootView: UIView {
  private let pluginId: String
  private let viewIdentifier: Int64

  init(pluginId: String, viewIdentifier: Int64, content: UIView) {
    self.pluginId = pluginId
    self.viewIdentifier = viewIdentifier
    super.init(frame: .zero)
    backgroundColor = .clear
    content.frame = bounds
    content.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    addSubview(content)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    LocalPluginHost.platformViewWindowChanged(
      pluginId: pluginId,
      viewId: viewIdentifier,
      inWindow: window != nil
    )
  }
}

/// FlutterPlatformView 的简单包装（实际视图由 LocalPluginRootView 承载）。
private final class LocalPluginPlatformView: NSObject, FlutterPlatformView {
  private let rootView: UIView

  init(rootView: UIView) {
    self.rootView = rootView
  }

  func view() -> UIView {
    return rootView
  }
}

/// FlutterPlatformViewFactory：arguments 为 `{"id": "<pluginId>"}`，
/// 由 Dart 的 UiKitView creationParams 传入。
final class LocalPluginViewFactory: NSObject, FlutterPlatformViewFactory {
  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    let pluginId = (args as? [String: Any])?["id"] as? String ?? ""
    return LocalPluginHost.makePlatformView(pluginId: pluginId, viewId: viewId)
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    return FlutterStandardMessageCodec.sharedInstance()
  }
}

enum LocalPluginHost {
  /// 与 `lib/features/shell/shared/local_plugin_tab.dart` 的 UiKitView
  /// viewType 保持一致。
  static let platformViewType = "lunio/local_plugin_view"

  /// 已 dlopen 的框架句柄（插件随进程存活，不 dlclose；通道与场景回调均主线程）。
  private static var loadedHandles: [String: UnsafeMutableRawPointer] = [:]

  /// 当前是否已配置使用模式；nil = Dart 尚未调用 configure。
  private static var configuredDriving: Bool?

  /// 使用模式变化（或首次配置）后的回调：SceneDelegate 用来消费此前暂存
  /// 的冷启动插件 URL。
  static var onConfigurationChanged: (() -> Void)?

  /// 原生 → Dart 的激活回调（SceneDelegate 在挂载通道后注入）。
  private static var activationSender: ((String) -> Void)?

  /// 每个插件只创建一个嵌入运行时；插件控制器内部单例保证多次调用
  /// create 返回同一对象。
  private static var embeddedRuntimes: [String: EmbeddedPluginRuntime] = [:]

  static var isConfigured: Bool {
    configuredDriving != nil
  }

  /// 当前系统可用的插件（清单合法、框架存在、达到最低系统版本）。
  private static var availablePlugins: [LocalPluginDescriptor] {
    descriptors().filter(isAvailable)
  }

  /// Flutter 通道 `list` 返回值：[{id, title, embedded}]。
  static func listForChannel() -> [[String: Any]] {
    availablePlugins.map {
      [
        "id": $0.id,
        "title": $0.title,
        "embedded": supportsEmbedding($0),
      ]
    }
  }

  /// 同步当前使用模式（ADR 0033）。driving=true 才接受插件激活请求；
  /// false/未知时插件在后台收到 URL/AppIntent 不应弹到 Flutter 画面上。
  ///
  /// 同时为主线程预先创建所有内嵌插件的控制器（不加载视图）：插件可能
  /// 在页面尚未打开时先收到冷启动 URL/AppIntent，必须先进入嵌入模式才
  /// 知道通过宿主切 tab 而不是自己全屏 modal 呈现。控制器创建开销应
  /// 保持轻量，见嵌入 ABI 契约。
  static func configure(driving: Bool) {
    configuredDriving = driving
    ensureEmbeddedRuntimes()
    onConfigurationChanged?()
  }

  private static func ensureEmbeddedRuntimes() {
    guard Thread.isMainThread else { return }
    for descriptor in availablePlugins where supportsEmbedding(descriptor) {
      _ = embeddedRuntime(for: descriptor)
    }
  }

  /// 注入原生 → Dart 的 `activate` 发送器。SceneDelegate 挂载
  /// `lunio/local_plugins` 通道后调用；插件回调只能经它通知 Flutter。
  static func setActivationSender(_ sender: @escaping (String) -> Void) {
    activationSender = sender
  }

  /// 插件请求把对应 tab 切到前台（嵌入 ABI 的 requestActivate 回调）。
  /// 仅在主线程、用车模式且 Flutter 通道已挂载时接受并返回 true。
  private static func requestActivate(pluginId: String) -> Bool {
    guard Thread.isMainThread else {
      NSLog("[lunio/local_plugins] requestActivate 不在主线程: %@", pluginId)
      return false
    }
    guard configuredDriving == true, let sender = activationSender else {
      return false
    }
    sender(pluginId)
    return true
  }

  /// C 回调（无上下文捕获）：把插件上下文里的 id 交给 requestActivate。
  private static let embeddedRequestActivate:
    @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { contextPointer in
      guard let contextPointer else { return 0 }
      let context = Unmanaged<LocalPluginActivationContext>
        .fromOpaque(contextPointer)
        .takeUnretainedValue()
      return requestActivate(pluginId: context.pluginId) ? 1 : 0
    }

  /// 从宿主控制器打开指定 id 的插件页面；找不到/已占用/入口缺失返回 false。
  static func open(id: String, from host: UIViewController) -> Bool {
    guard let descriptor = availablePlugins.first(where: { $0.id == id }) else {
      return false
    }
    guard host.presentedViewController == nil else { return false }
    guard let handle = frameworkHandle(for: descriptor) else { return false }
    guard let symbol = dlsym(handle, "local_plugin_present") else {
      NSLog("[lunio/local_plugins] 缺少 local_plugin_present")
      return false
    }
    let present = unsafeBitCast(symbol, to: LocalPluginPresentFn.self)
    present(Unmanaged.passUnretained(host).toOpaque())
    return true
  }

  /// 创建（或复用已创建容器承载的）插件平台视图。
  ///
  /// 必须主线程调用；找不到插件/旧插件无嵌入 ABI 时返回空白视图并记日志。
  static func makePlatformView(
    pluginId: String,
    viewId: Int64
  ) -> FlutterPlatformView {
    if Thread.isMainThread {
      let rootView = makeRootViewIfAvailable(pluginId: pluginId, viewId: viewId)
      if let rootView {
        return LocalPluginPlatformView(rootView: rootView)
      }
    } else {
      NSLog("[lunio/local_plugins] 平台视图创建不在主线程: %@", pluginId)
    }
    let empty = UIView()
    empty.backgroundColor = .clear
    return LocalPluginPlatformView(rootView: empty)
  }

  /// 平台视图根视图进入/离开窗口（由 LocalPluginRootView.didMoveToWindow 调用）。
  static func platformViewWindowChanged(
    pluginId: String,
    viewId: Int64,
    inWindow: Bool
  ) {
    embeddedRuntimes[pluginId]?.platformView(viewId, inWindow: inWindow)
  }

  private static func makeRootViewIfAvailable(
    pluginId: String,
    viewId: Int64
  ) -> UIView? {
    guard
      let descriptor = availablePlugins.first(where: { $0.id == pluginId })
    else {
      NSLog("[lunio/local_plugins] 平台视图找不到插件: %@", pluginId)
      return nil
    }
    guard let runtime = embeddedRuntime(for: descriptor) else {
      NSLog("[lunio/local_plugins] 插件未实现嵌入 ABI: %@", pluginId)
      return nil
    }
    // configure 时 Flutter 根控制器可能尚未就绪；首次创建平台视图时补挂。
    attachContainerToFlutterRoot(runtime.containerController)
    return LocalPluginRootView(
      pluginId: pluginId,
      viewIdentifier: viewId,
      content: runtime.containerController.view
    )
  }

  /// 延迟创建插件嵌入控制器并缓存；hostContext 使用稳定的上下文对象，
  /// 插件保存它供后续 requestActivate 回调传回。
  private static func embeddedRuntime(
    for descriptor: LocalPluginDescriptor
  ) -> EmbeddedPluginRuntime? {
    if let existing = embeddedRuntimes[descriptor.id] {
      return existing
    }
    guard Thread.isMainThread else { return nil }
    guard let handle = frameworkHandle(for: descriptor) else { return nil }
    guard
      let createSymbol = dlsym(handle, "local_plugin_create_embedding_controller"),
      let setVisibleSymbol = dlsym(handle, "local_plugin_set_embedding_visible")
    else {
      return nil
    }
    let create = unsafeBitCast(
      createSymbol,
      to: LocalPluginCreateEmbeddingFn.self
    )
    let setVisible = unsafeBitCast(
      setVisibleSymbol,
      to: LocalPluginSetEmbeddingVisibleFn.self
    )
    let activationContext = LocalPluginActivationContext(pluginId: descriptor.id)
    let contextPointer = Unmanaged.passUnretained(activationContext).toOpaque()
    guard
      let controllerPointer = create(contextPointer, embeddedRequestActivate)
    else {
      NSLog("[lunio/local_plugins] 创建嵌入控制器失败: %@", descriptor.id)
      return nil
    }
    let controller = Unmanaged<UIViewController>
      .fromOpaque(controllerPointer)
      .takeRetainedValue()
    let container = LocalPluginContainerViewController(
      embeddedController: controller
    )
    attachContainerToFlutterRoot(container)
    let runtime = EmbeddedPluginRuntime(
      descriptor: descriptor,
      activationContext: activationContext,
      controller: controller,
      containerController: container,
      setVisible: setVisible
    )
    embeddedRuntimes[descriptor.id] = runtime
    return runtime
  }

  /// 把容器挂到 FlutterViewController 下（只挂一次；其视图实际由
  /// Flutter 平台视图树内的 LocalPluginRootView 承载）。
  private static func attachContainerToFlutterRoot(
    _ container: UIViewController
  ) {
    guard container.parent == nil else { return }
    let windows = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
    let root = windows.first(where: { $0.isKeyWindow })?.rootViewController
    guard let flutterRoot = root as? FlutterViewController else { return }
    flutterRoot.addChild(container)
    container.didMove(toParent: flutterRoot)
  }

  /// 该 URL 的 scheme 是否由某个可用插件声明（冷启动暂存判断用）。
  static func handlesURL(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased() else { return false }
    return availablePlugins.contains { descriptor in
      (descriptor.schemes ?? []).contains { $0.lowercased() == scheme }
    }
  }

  /// 把 URL 转发给声明该 scheme 的插件；没有插件处理时返回 false。
  static func handleURL(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased() else { return false }
    for descriptor in availablePlugins
    where (descriptor.schemes ?? []).contains(where: { $0.lowercased() == scheme }) {
      guard let handle = frameworkHandle(for: descriptor) else { continue }
      guard let symbol = dlsym(handle, "local_plugin_handle_url") else { continue }
      let forward = unsafeBitCast(symbol, to: LocalPluginHandleURLFn.self)
      url.absoluteString.withCString { forward($0) }
      return true
    }
    return false
  }

  private static func descriptors() -> [LocalPluginDescriptor] {
    guard
      let url = Bundle.main.url(forResource: "local_plugins", withExtension: "json"),
      let data = try? Data(contentsOf: url),
      let list = try? JSONDecoder().decode([LocalPluginDescriptor].self, from: data)
    else {
      return []
    }
    return list
  }

  private static func isAvailable(_ descriptor: LocalPluginDescriptor) -> Bool {
    guard !descriptor.id.isEmpty, !descriptor.title.isEmpty else { return false }
    guard isSafeFrameworkName(descriptor.framework) else { return false }
    if let minVersion = descriptor.minSystemVersion, !isOSAtLeast(minVersion) {
      return false
    }
    return FileManager.default.fileExists(atPath: frameworkPath(descriptor))
  }

  private static func isSafeFrameworkName(_ name: String) -> Bool {
    name.hasSuffix(".framework")
      && name != ".framework"
      && name != ".."
      && !name.contains("/")
      && !name.contains("\0")
  }

  private static func frameworkPath(_ descriptor: LocalPluginDescriptor) -> String {
    let frameworksPath =
      Bundle.main.privateFrameworksPath ?? (Bundle.main.bundlePath + "/Frameworks")
    return frameworksPath + "/" + descriptor.framework
  }

  private static func frameworkHandle(
    for descriptor: LocalPluginDescriptor
  ) -> UnsafeMutableRawPointer? {
    if let existing = loadedHandles[descriptor.framework] {
      return existing
    }
    let binary =
      frameworkPath(descriptor) + "/"
      + (descriptor.framework as NSString).deletingPathExtension
    guard let handle = dlopen(binary, RTLD_NOW | RTLD_LOCAL) else {
      NSLog("[lunio/local_plugins] dlopen 失败: %s", String(cString: dlerror()))
      return nil
    }
    loadedHandles[descriptor.framework] = handle
    return handle
  }

  /// 插件框架是否导出嵌入 ABI 的两个符号。
  private static func supportsEmbedding(
    _ descriptor: LocalPluginDescriptor
  ) -> Bool {
    guard let handle = frameworkHandle(for: descriptor) else { return false }
    return dlsym(handle, "local_plugin_create_embedding_controller") != nil
      && dlsym(handle, "local_plugin_set_embedding_visible") != nil
  }

  private static func isOSAtLeast(_ version: String) -> Bool {
    let parts = version.split(separator: ".").map { Int(String($0)) ?? 0 }
    guard let major = parts.first else { return true }
    let minor = parts.count > 1 ? parts[1] : 0
    let patch = parts.count > 2 ? parts[2] : 0
    return ProcessInfo.processInfo.isOperatingSystemAtLeast(
      OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: patch)
    )
  }
}

/// Flutter 场景生命周期桥：冷启动时先认领本地插件的 URL。
///
/// Flutter 默认会把 `scene(_:willConnectTo:options:)` 的 `connectionOptions`
/// 当成深链交给 Dart 路由。插件 scheme URL（例如 `demo://start`）冷启动时
/// 会被 go_router 当成页面路径并显示 `page not found`，插件页面关闭后就会
/// 露出这个错误页。
/// Flutter 的场景回调约定：任一插件在 `willConnect` 返回 true 后，Flutter
/// 跳过本次启动的自动深链处理。这里只在启动 URL 全部属于本地插件 scheme
/// 时返回 true，`lunio:///reminders` 小组件深链仍由 Flutter 正常处理。
/// 真正的插件 URL 分发仍由 `SceneDelegate` 完成，本桥只负责认领。
final class LocalPluginSceneBridge: NSObject, FlutterSceneLifeCycleDelegate {
  func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions?
  ) -> Bool {
    guard let urls = connectionOptions?.urlContexts.map(\.url), !urls.isEmpty else {
      return false
    }
    return urls.allSatisfy { LocalPluginHost.handlesURL($0) }
  }
}
