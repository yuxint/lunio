# 本地插件嵌入底部 tab：Lunio 改动方案与统一验收

- 日期：2026-12-21
- 范围：Lunio 宿主（本仓）＋与 HCC 仓库共享的嵌入契约
- 决策：保留 HCC 在用车模式底部导航中的 tab，不把插件入口移出底栏；插件页面改为显示在 Lunio 底部导航上方的原生平台视图里，同时保留旧式全屏插件兼容。
- 分工：**本仓改动在本仓执行验收**；HCC 仓库改动见 HCC 仓库的 `docs/plans/2026-12-21-lunio-embedded-tab-hcc.md`，由用户在该仓执行，最后统一在本仓（Lunio）验收两仓合入后的效果。

## 1. 背景与问题

- 本地插件（如 HCC，HoCarLife-to-CarPlay 车载桥接）由构建阶段嵌入 Lunio 的 iOS 包，用车模式底部导航按 `local_plugins.json` 清单在「提醒」与「诊断」之间显示插件 tab（ADR 0033）。
- 旧版插件链路只有 `local_plugin_present(void *fromVC)`：插件在 Lunio 上弹出全屏 modal，盖住整个界面，包括底部导航。HCC 页面因此夺走整个屏幕，底栏消失，也无法像普通 tab 一样在提醒/诊断/加油/我的之间切换。
- 目标不是把 HCC 移出底部导航，而是让 HCC 作为真正的底部 tab 内容呈现：底栏始终可见，切到其他 tab 时插件页隐藏但不丢投屏会话，再次进入仍复用同一个插件控制器；插件被 URL（`hcc://...`）或 App Intent 唤起时能先切回 Lunio 的 HCC tab。

## 2. 用户可见行为

1. 用车模式下底部导航顺序不变：`提醒 → [本地插件，按清单顺序，如 HCC] → 诊断 → [加油（开关打开时）] → 我的`。
2. 点按 HCC tab：底栏保持可见，上方内容区显示 HCC 页面；页面不再有「返回」按钮（右上设置按钮与 HCC 自己的子页照旧）。
3. 点「提醒 / 诊断 / 加油 / 我的」：离开 HCC tab，HCC 界面隐藏，底栏正常切换；HCC 的原生控制器与投屏会话不销毁。
4. 回到 HCC tab：复用同一个 HCC 控制器与页面状态。
5. 在其他 tab 时收到 `hcc://start` / `hcc://stop` / `hcc://diagnostics` 或 HCC 的 App Intent：
   - `stop`：停止投屏/清待执行命令，不强制切 tab；
   - `start` / `diagnostics`：Lunio 宿主先切到 HCC tab，再把命令交给 HCC 页面执行（只执行一次，不重放）。
6. 保养模式：底栏无 HCC/诊断/插件；插件 URL 与 App Intent 的启动类命令被宿主拒绝，不弹出 HCC 全屏，也不切 tab；`stop` 仍可清理。
7. 旧式插件（未实现嵌入 ABI）：仍在用车模式底栏占位，点按走原 `open` 全屏 modal 路径，行为不变。

## 3. 两仓共享嵌入契约

### 3.1 通道 `lunio/local_plugins`（Dart → 原生）

| 方法 | 参数 | 返回 | 说明 |
| --- | --- | --- | --- |
| `list` | 无 | `[{id: String, title: String, embedded: Bool}]` | `embedded=true` 仅当插件框架同时导出下面两个嵌入符号；旧宿主不返回该字段时按 `false` 处理 |
| `configure` | `{driving: bool}` | `bool` | Dart 主壳层在启动、使用模式装载与切换时同步；原生宿主据此决定是否接受插件激活请求，并预先创建内嵌插件控制器 |
| `open` | `{id: String}` | `bool` | 旧式全屏入口，只给 `embedded=false` 的兼容插件使用；嵌入插件不调用 |

### 3.2 原生 → Dart 激活事件

- 方法：`activate`，参数 `{id: String}`，经同一 `lunio/local_plugins` 通道发送。
- 发送时机：插件请求宿主把对应 tab 切到前台（隐藏时收到启动/诊断命令），且宿主当前为用车模式、通道已挂载。
- Dart 主壳层订阅 `LocalPlugins.activations`，校验后 `context.go('/local-plugin?id=<id>')`。AppShell 会再次校验使用模式、清单与 `embedded`，不满足时兜底 `/reminders`。

### 3.3 平台视图

- viewType：`lunio/local_plugin_view`（AppDelegate 用 `engineBridge.applicationRegistrar.register(LocalPluginViewFactory(), withId:)` 注册；Flutter 侧 `UiKitView`）。
- creationParams：`{"id": "<pluginId>"}`，codec 为 `FlutterStandardMessageCodec`。
- ViewFactory 返回 `FlutterPlatformView`；其根视图进入/离开 window 时宿主通知插件嵌入页面可见/不可见。

### 3.4 插件框架 C ABI（HCC 导出；旧宿主可只识别旧符号）

旧符号保留（兼容旧宿主与独立 App）：

- `void local_plugin_present(void *fromVC)`（全屏 modal）
- `void local_plugin_handle_url(const char *url)`

新增两个嵌入符号（同时存在时宿主把插件标为 `embedded=true`）：

```swift
// 首次调用创建并返回同一插件控制器；返回 +1 持有的 UIViewController 裸指针。
// 宿主保证主线程调用；可在 Tab 尚未打开（configure 时）调用，必须轻量，不得弹 UI。
// hostContext 是不透明宿主上下文，原样传给 requestActivate。
// requestActivate(hostContext) 返回 1 = 宿主已接受切到插件 Tab，0 = 拒绝（如保养模式）。
@_cdecl("local_plugin_create_embedding_controller")
public func local_plugin_create_embedding_controller(
    _ hostContext: UnsafeMutableRawPointer?,
    _ requestActivate: @convention(c) (UnsafeMutableRawPointer?) -> Int32
) -> UnsafeMutableRawPointer?

// 插件平台视图进入/离开窗口时由宿主调用；visible 非 0 可见、0 不可见。
// 宿主保证主线程调用；进入/离开 Tab、离开/回到前台的生命周期由插件据此驱动。
@_cdecl("local_plugin_set_embedding_visible")
public func local_plugin_set_embedding_visible(_ visible: Int32)
```

约定：

- 插件一旦被 `create_embedding_controller` 调用即处于嵌入模式：不得再自行全屏 modal；`local_plugin_present` 保留为旧宿主兼容路径。
- 宿主在 `configure` 时为主线程所有 `embedded=true` 插件预创建控制器（不加载视图），因此冷启动 URL/Intents 到来时插件已知道自己是嵌入模式。
- 嵌入页面可见性只由 `local_plugin_set_embedding_visible` 控制；App 前后台由插件自己监听 `UIApplication` 通知处理。
- 跨 C ABI 的布尔用 `Int32`（1/0），避开 Swift `Bool` ABI 歧义。

### 3.5 时序

1. App 启动，Lunio Dart 主壳层同步 `usageMode` → 调 `configure(driving)`。
2. 原生宿主记录模式，为所有 `embedded=true` 插件创建嵌入控制器（HCC 进入嵌入模式并保存 `requestActivate` 回调），然后处理此前暂存的冷启动插件 URL。
3. 点 HCC tab → Dart `context.go('/local-plugin?id=hcc')` → `UiKitView` 创建平台视图 → 宿主动作：
   - 首次：取/建立该插件嵌入运行时（配置时已创建控制器），把控制器放进 child 容器；
   - 根视图挂入窗口 → `local_plugin_set_embedding_visible(1)`；
   - 根视图离开窗口 → `local_plugin_set_embedding_visible(0)`（旧平台视图延迟离开不会覆盖新活跃视图）。
4. 隐藏时 URL/AppIntent 请求启动：HCC 存待执行命令并调用 `requestActivate(hostContext)`；宿主校验用车模式后向 Dart 发 `activate` → AppShell 切到插件 tab → 平台视图挂载 → `set_visible(1)` → HCC 在可见后消费并执行命令。
5. 宿主拒绝（保养模式）：HCC 清除对应待执行命令，不展示页面。

## 4. Lunio 本仓改动清单

| 位置 | 改动 |
| --- | --- |
| `lib/core/platform/local_plugins.dart` | `LocalPlugin` 增 `embedded`（相等/hash 纳入）；`list` 解析 `embedded==true`；新增 `configure(driving)`（guarded 异常回 false）与 `activations` broadcast 流，安装原生→Dart `activate` 处理器；保留 `open` 给旧插件 |
| `lib/features/shell/shared/local_plugin_tab.dart` | 新增 `LocalPluginTabPage` 与可替换 `localPluginViewBuilderProvider`（生产为 `UiKitView('lunio/local_plugin_view')`）；不额外包 `SafeArea`，由插件原生页面消费安全区 |
| `lib/features/shell/app_shell.dart` | `AppShell` 增 `pluginId` 与 `localPluginTabIndex=5`；initState 订阅激活流和 `usageModeProvider`，同步 `LocalPlugins.configure(driving)`；`/local-plugin` 路由校验清单/`embedded`/模式，加载中按住、不满足兜底 `/reminders`；底部插件 tab 选中态与点击分流（嵌入走路由，旧式走 `open`）；激活事件在用车模式切到插件 tab |
| `lib/app/app_router.dart` | 新增 `/local-plugin`（`NoTransitionPage`，`id` 放 query）；保留 `/diagnostics-tab`、`/records`、`/fuel` 等既有兜底 |
| `ios/Runner/LocalPluginHost.swift` | `list` 增加 `embedded`；实现 `configure` 状态、激活回调通道、预创建嵌入控制器、平台视图工厂 `LocalPluginViewFactory`、嵌入运行时/容器/可见性跟踪；保留旧 `present`/`handle_url` |
| `ios/Runner/SceneDelegate.swift` | 通道 `lunio/local_plugins` 增 `configure` 方法并安装原生→Dart `activate` 发送器；插件 URL 在 `configure` 前暂存队列，配置后消费；已配置时按当前模式直接转发 |
| `ios/Runner/AppDelegate.swift` | 在 `didInitializeImplicitFlutterEngine` 注册平台视图工厂 |
| `test/core/local_plugins_test.dart` | 覆盖 `embedded` 解析、`configure` 参数/异常降级、`activate` 事件与非法参数忽略 |
| `test/widget/local_plugins_shell_test.dart` | 覆盖嵌入插件 tab 显示/切换、原生 activate 切回、旧式插件 open 兼容、保养模式/未知 id 兜底、设置页切换使用模式同步 configure |
| 本文件、`docs/adr/0034-local-plugin-embedded-tab.md`、`GLOSSARY.md`、`docs/operations-manual.md`、`AGENTS.md` | 契约、词汇与手册同步 |

## 5. 验证与统一验收

### 5.1 本仓已执行/应执行

```bash
dart format lib test
flutter analyze
flutter test test/core/local_plugins_test.dart test/widget/local_plugins_shell_test.dart test/widget/app_shell_test.dart
flutter test
```

原生 Swift 改动可用 Flutter 引擎头做类型检查（不启动模拟器）：

```bash
xcrun --sdk iphonesimulator swiftc -typecheck -target arm64-apple-ios13.0-simulator \
  -F /opt/homebrew/share/flutter/bin/cache/artifacts/engine/ios/Flutter.xcframework/ios-arm64_x86_64-simulator \
  ios/Runner/AppDelegate.swift ios/Runner/LocalPluginHost.swift <GeneratedPluginRegistrant 桩>
```

### 5.2 HCC 仓库执行完成后（统一在本仓验收）

1. 确认 HCC 文档中的改动已合入 HCC 工作区，按其脚本构建并嵌入本仓（`./tool/hcc_plugin.sh enable` 等由用户执行，勿在未确认时改写受跟踪的 Info.plist）。
2. 确认嵌入框架导出四个符号：`local_plugin_present`、`local_plugin_handle_url`、`local_plugin_create_embedding_controller`、`local_plugin_set_embedding_visible`。
3. 真机/模拟器手测矩阵：
   - 保养模式：底栏无 HCC/诊断；`hcc://start` 与 HCC App Intent 不弹页面、不切 tab；`hcc://stop` 不弹页面。
   - 用车模式：底栏为「提醒 HCC 诊断 [加油] 我的」；点 HCC 后底栏仍在、页面无「返回」；切到提醒/我的再切回 HCC，页面复用。
   - 在提醒页发 `hcc://start`：自动切到 HCC tab；隐藏时发 `hcc://diagnostics`：切到 HCC 并进入诊断子页；`hcc://stop` 停投屏且不切 tab。
   - HCC 内设置子页、页面滚动与底部安全区正常；HCC 投屏在前台/后台切换后保持既有行为。
   - 旧插件（无新符号的示例插件）：仍可通过底栏点击全屏打开；旧宿主加载新 HCC 仍走全屏兼容路径（回归项）。
4. 回归：`flutter analyze`、全量 `flutter test` 通过；Lunio 既有 OBD、使用模式、诊断 tab 用例无回归。

## 6. 已知边界

- 仅 iOS 实现嵌入平台视图；其他平台 `list` 为空表时不显示插件 tab。
- HCC tab 被 Flutter 重叠的 pushed 路由盖住时，平台视图通常仍在原 AppShell 树中；HCC 自身不发起 Flutter push，且切入其他底部 tab 会销毁/重建 AppShell 页面并触发 `set_visible(0)`。若后续有从 HCC tab 上覆盖 Flutter pushed 页的需求，应再增加宿主显式可见性通知。
- 宿主未收到 `configure` 前不消费暂存的插件 URL；Dart `usageModeProvider` 首次读取失败时插件 URL 会等待（与使用模式门控语义一致）。
