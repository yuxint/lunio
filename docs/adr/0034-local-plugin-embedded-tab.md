# ADR 0034：本地插件嵌入 Lunio 底部 tab（2026-12-21）

日期：2026-12-21
状态：已接受
相关：ADR 0033（使用模式与底部导航）

## 背景

1. ADR 0033 把本地插件（如 HCC）放进用车模式底部导航「提醒」与「诊断」之间，但旧插件契约只有 `local_plugin_present` 全屏 modal 入口。
2. HCC 用 `UIHostingController` 全屏盖住 Lunio 根界面，底部导航随之消失；用户无法像普通 tab 一样在提醒/诊断/我的之间切换，HCC 设置页也只能靠全屏页关闭返回。
3. 需求是保留插件 tab，同时让底部导航始终可见、切换即隐藏/恢复插件页面。不能把插件入口移出底栏；也不能破坏旧插件与旧 Lunio 宿主的双向兼容。

## 关键取舍

- **保留 tab，改为嵌入**：插件页面作为原生平台视图挂在 AppShell 上方内容区，底部导航保留；不再由插件 `present` 全屏替代宿主界面。
- **共享契约可探测**：`list` 返回 `embedded`；只有插件框架同时导出两个新 C 符号才标为嵌入插件。旧插件继续走原 `open` 全屏 modal；新 HCC 装入旧 Lunio 时宿主没有新逻辑，插件不会被切到嵌入模式，仍走旧全屏。
- **控制器预创建**：宿主收到 `configure` 后主线程预创建嵌入控制器（不加载视图）。原因：冷启动 URL/App Intent 到达时，HCC 页面可能从未打开；插件必须已经知道自己处于嵌入模式，才能在隐藏时保存待执行命令并请求宿主切 tab，也才能在保养模式拒绝命令。
- **可见性由宿主通知**：平台视图根视图进入/离开 window → `local_plugin_set_embedding_visible(Int32)`；跨 C ABI 用 `Int32` 避免 Swift `Bool` ABI 歧义。
- **插件请求激活而非自行导航**：隐藏时收到启动/诊断命令，插件保存 pending 并调用宿主提供的 `requestActivate(hostContext)`；返回 1 表示宿主已接受切到插件 tab，返回 0 表示拒绝（如保养模式）。宿主经原生→Dart `activate` 事件让 AppShell 切到 `/local-plugin?id=...`，插件页面可见后消费 pending 一次。插件不直接改 tab、不弹 modal。
- **保养模式硬拒绝**：原生宿主仅在 `configure` 下发 `driving=true` 时接受激活；Dart 路由层再次按使用模式、清单与 `embedded` 校验兜底；保养模式消耗启动类命令但不渲染页面。
- **旧式全屏保留**：`open` 继续服务无嵌入能力的插件；现有 `local_plugin_present` / `local_plugin_handle_url` 保留。

## 决定

### 1. 通道与平台视图

- `lunio/local_plugins`：
  - `list` → `[{id, title, embedded}]`（缺 `embedded` 按 `false`）。
  - `configure {driving: bool}` → `bool`：同步使用模式；宿主预创建嵌入运行时/控制器。
  - `open {id}` → `bool`：旧式全屏插件路径；嵌入插件不使用。
  - 原生→Dart `activate {id}`：请求切到插件 tab；Dart `LocalPlugins.activations` 广播。
- 平台视图：`lunio/local_plugin_view`，creationParams `{"id": pluginId}`；AppDelegate 经 `applicationRegistrar.register(LocalPluginViewFactory(), withId:)` 注册。Dart 生产 builder 在 `local_plugin_tab.dart`（`UiKitView`，外层 `KeyedSubtree` 按 plugin id 隔离状态）；测试可覆盖 `localPluginViewBuilderProvider`。

### 2. 原生宿主（LocalPluginHost / SceneDelegate）

- 插件宿主按 `dlsym` 探测 `local_plugin_create_embedding_controller` 与 `local_plugin_set_embedding_visible`；`list` 返回 `embedded`。
- `configure` 记录 `configuredDriving`，在用车模式（true）为所有嵌入插件创建运行时，替换可用状态并通知 `onConfigurationChanged`；切回保养模式（false）时不销毁控制器，但立即拒绝后续激活。
- 嵌入运行时 dlopen 后取新符号；`create_embedding_controller(hostContext, C callback)` 返回 +1 持有的 `UIViewController` 裸指针；回调通过激活上下文找到插件 id、校验主线程与模式后，经通道发送 `activate`，成功返回 1，否则 0。
- 平台视图用 `LocalPluginRootView` 包裹插件 controller 的 view；进入/离开 window 时记录活跃平台视图并对当前活跃视图执行去重的 visible 通知（防止同帧旧视图卸载把新视图置为不可见）。
- 插件 URL：`SceneDelegate` 在 `configure` 前暂存插件 scheme URL；`configure` 后按当前模式逐个 `handleURL`（保养模式下 HCC 自身会拒绝）；`stop` 仍可清理。已挂载通道后，`activate` 发送器指向 `FlutterMethodChannel` 的 `invokeMethod`。

### 3. Dart 宿主

- `LocalPlugins.configure(driving:)` 经共用的 `guardedChannelCall` 降级；新增 `activations` 广播流，安装 `activate` 方法处理器（只接受非空字符串 id）。
- `AppShell` 增 `pluginId` 查询可与 `localPluginTabIndex = 5`；`/local-plugin` 路由使用 `NoTransitionPage`（无切页动画）。`AppShell` initState 订阅激活流，并 `listenManual` 使用模式变化同步 `configure`；`LocalPluginTabPage` 只在清单命中、`embedded=true`、用车模式时渲染。
- 激活事件在用车模式且当前不在该插件路由时经 `GoRouter` 切过去；app 启动/使用模式未就绪或清单加载中时保持兜底 `/reminders`。保养模式或非法 id 一律 `/reminders`。
- 非嵌入插件点击仍调用 `LocalPlugins.open`；嵌入插件点已选 tab 不重复跳转，点其他 tab 走 `/local-plugin`。

### 4. 插件侧契约（HCC 仓库执行，文档在各仓 `docs/plans/`）

- 新 C 导出：`local_plugin_create_embedding_controller(hostContext, requestActivate)` 与 `local_plugin_set_embedding_visible(visible)`；旧两个导出保留。
- 插件 controller 增嵌入状态、主线程可见性、pending 消费与请求宿主激活；不可见时收到启动/诊断命令先存 pending 再请求激活，拒绝即清；`stop` 不请求激活；嵌入页面不显示返回按钮；独立 App/旧宿主路径不变。

## 影响与限制

- 仅 iOS 实现嵌入平台视图；其他平台不显示插件。
- 旧插件、旧宿主与新组合的双向兼容由 `list.embedded` 与框架符号探测决定。
- 插件页面上若后续覆盖 Flutter pushed 路由，需要宿主额外提供显式可见性通道；当前 HCC 不发起此类 push。
- 两仓方案文档：Lunio `docs/plans/2026-12-21-local-plugin-embedding-lunio.md`；HCC `docs/plans/2026-12-21-lunio-embedded-tab-hcc.md`（在 HCC 仓库内）。最终由 Lunio 仓库统一验收两仓改动。
