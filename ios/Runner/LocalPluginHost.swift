// 本地插件宿主（通用能力，不包含任何具体插件信息）。
//
// 读取 App 包内的 local_plugins.json 清单，在运行时按清单 dlopen 预编译的
// 插件框架并调用约定的 C 入口，向 SceneDelegate 与 Flutter 提供：
//  - 可用插件列表（底部导航 tab 数据源，通道 `lunio/local_plugins`.`list`）；
//  - 打开指定插件页面（通道 `lunio/local_plugins`.`open`）；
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
// 插件框架 C ABI（dlsym 固定符号名）：
//   - local_plugin_present(void *fromVC)
//   - local_plugin_handle_url(const char *url)（可选，schemes 匹配时调用）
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

enum LocalPluginHost {
  private typealias PresentFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
  private typealias HandleURLFn = @convention(c) (UnsafePointer<CChar>?) -> Void

  /// 已 dlopen 的框架句柄（插件随进程存活，不 dlclose；通道与场景回调均主线程）。
  private static var loadedHandles: [String: UnsafeMutableRawPointer] = [:]

  /// 当前系统可用的插件（清单合法、框架存在、达到最低系统版本）。
  private static var availablePlugins: [LocalPluginDescriptor] {
    descriptors().filter(isAvailable)
  }

  /// Flutter 通道 `list` 返回值：[{id, title}]。
  static func listForChannel() -> [[String: Any]] {
    availablePlugins.map { ["id": $0.id, "title": $0.title] }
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
    let present = unsafeBitCast(symbol, to: PresentFn.self)
    present(Unmanaged.passUnretained(host).toOpaque())
    return true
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
      let forward = unsafeBitCast(symbol, to: HandleURLFn.self)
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
