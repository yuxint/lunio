# Lunio UI 操作手册（操作 ↔ 代码对照）

**2026-12-17 起油量百分比按 ADR 0031 临时零点标定**（原始 238→100%、6.26→0%；2026-12-08 版为 33→0%，卡片/落库/同步/日志 v 同源）。

> 版本：2026-12-17 · 基于数据库 schemaVersion 7 / 备份 schemaVersion 5 代码快照（检测点每车一套与双油量见 ADR 0021 修订节/0022，调试终端见 0023，油量标定见 0031）（项目费用见 docs/adr/0010，数据层按域拆分见 docs/adr/0008，油价域 provider 接缝见 5.11，加油记录应付/实付模型与 v3 就地重定义见 docs/adr/0015，取代 0014 的模型部分；备份/清空走动作层见 docs/adr/0007 修订节）
>
> **用途**：某个操作步骤出了问题，从本手册查到"这个操作经过哪些代码、改了哪些数据"，快速定位到文件和函数。
>
> **锚点约定**：引用格式为 `文件路径 : 行号 → 函数/类名`。代码改动后行号会漂移，**以"文件 + 函数名"为主锚点**，行号仅辅助；只改函数内部实现时通常无需更新本手册，改了流程/入口/数据写点才必须同步维护。
>
> **读法提示**（Java 背景）：`Repository` ≈ Service+DAO；`Provider` ≈ Spring Bean；`ref.invalidate` ≈ 缓存逐出。多数写操作的固定模式是：**UI 事件 → 动作层（shell_actions）写库 + invalidate → FutureProvider 重新查库 → UI 自动刷新**。少数旁路不走动作层：停车倒计时保存是 `parking_countdown.dart` 本地函数（1.4）。

数据层按域拆成仓库家族（ADR 0008）：**主仓库** `LunioRepository`（车辆/项目/记录核心域）、`BuiltInCatalogRepository`（车型目录+bootstrap）、`FuelRepository`（加油域）、`BackupRepository`（备份/恢复/清空）、`LunioPreferences`（偏好门面，全部偏好 key 与编解码的唯一出口）。各域在 providers.dart 装配（例外：油价域 provider——省份/油品/手填价/数据源/油价控制器/生效链——在 `lib/features/shell/fuel/fuel_prices.dart`，依赖单向：providers.dart 不再 import 它）；写库后的缓存逐出走两个数据纪元——车辆/项目/记录/加油四张业务表走车辆数据纪元、偏好表走偏好纪元（ADR 0017 及其修订节，见下文"缓存失效入口"）；表插入路径共享 `entity_row_codec.dart` 的 Companion 构造。

---

## 目录

- [0. 通用模式速览](#0-通用模式速览)
- [1. 冷启动与首次进入](#1-冷启动与首次进入)
- [2. 提醒页（/reminders）](#2-提醒页reminders)
- [3. 应用内提醒弹窗（snooze / ack）](#3-应用内提醒弹窗snooze--ack)
- [4. 记录页（/records）](#4-记录页records)
- [5. 我的页（/me）](#5-我的页me)
- [6. 主壳层与通知同步引擎](#6-主壳层与通知同步引擎)
- [7. 数据与偏好速查表](#7-数据与偏好速查表)
- [8. 手册维护规则](#8-手册维护规则)

---

## 0. 通用模式速览

**一次写操作的完整链路**（以保存保养记录为例）：

```
用户点"保存记录"
  → records_page.dart → MaintenanceRecordFormState._submit()     # 载荷校验+构造在 RecordFormController.submitPayload（record_form_controller.dart）
  → onSubmit 闭包（showMaintenanceRecordFormSheet 内）
  → shell_actions.dart → saveMaintenanceRecord(ref, ...)         # 动作层（ADR 0007）
      ├→ repository.saveMaintenanceRecordWithItemUpdates()       # 事务：校验+写库
      └→ bump 车辆数据纪元（vehicleDataEpochProvider）          # 缓存作废重查
  → appliedCarRecordsProvider 等重算 → AppShell build → UI 刷新
```

**保存动作层**（`lib/features/shell/shared/shell_actions.dart`，ADR 0007）：每个业务变更一个具名函数，内部固定编排"写库 → 失效对应 provider 家族 →（需要时）组合通知协调器"；只收 `WidgetRef`，不弹确认框、不 pop、不 toast，异常穿透给表单的行内错误机制。**新增保存路径时进动作层加函数，不要在 UI 里手排失效序列。**

**表单 sheet 运行时**（`lib/features/shell/shared/form_sheet.dart`，ADR 0016）：编辑表单类 sheet 一律经 `showLunioFormSheet` 打开，不再手写 `showLunioModalSheet`+`PrototypeSheetFrame`+pop/toast——① `load` 预装载（失败 friendlyError toast、sheet 不出现；装载结果类型化 2026-10-15：`load` 返回值直达 `guard` 与 `builder`，入口不再写闭包共享变量；无装载入口走薄皮 `showLunioFormSheetNoLoad`）；② `guard` 领域守卫（收装载结果，非空文案 → info toast 拦截，如"请先新增车辆"）；③ 键盘 inset 由运行时经 sheet 自己的 context 读取；④ 提交 = `FormSheetHandle.submit`（re-entrant；失败行内错误留场，成功 pop + successMessage toast，`resultOnSubmit` 透传；加车向导第一步用 `run` 不关场）；⑤ 所有 pop 归运行时（`close({toast, tone})` 承接取消/删除/查重"去编辑"/去系统设置）。表单 State 混入 `FormSheetHandleHost`（widget 实现 `FormSheetHandleWidget` 接口，已有的 `handle` 字段即满足）以短名读 `saving`/`errorText`/`setFormError`——零状态纯转发到把手；错误行 `LunioInlineMessage` 的渲染留在表单侧。模块级专测 `test/widget/form_sheet_test.dart`。

**保存成功反馈**：所有落库保存（保养记录/车辆新增编辑/保养项目/通知设置/手动日期/手填油价）成功关 sheet 后，统一在外层页面 context 弹轻量 toast"已保存"（`showStatusOverlay`，1.6s 自动消失，modal_feedback.dart）。这个"关 sheet + toast"薄壳由表单运行时统一执行（ADR 0016），个别无 toast 的入口（停车倒计时、草稿项目表单）以 `successMessage: null` 表达。

**数字输入键盘**：所有只填数字的输入框统一数字键盘——整数字段用 `TextInputType.numberWithOptions()`（免费时长/保养里程/费用外的里程/项目周期数字行），金额类带小数用 `numberWithOptions(decimal: true)`（费用/加满可加油量/总容积）。

**底部弹窗关闭与键盘**：所有底部 sheet（`showLunioModalSheet`，modal_feedback.dart）的关闭/键盘行为统一由共享原语处理，页面不单独实现——① 下拉整块跟手：内容滚到顶部后继续下拉，sheet 跟手移动，松手超过 1/4 弹窗高度（矮弹窗按 80px 下限）或下滑够快即关闭，否则弹回；内容可滚时走内部出界滚动通知（`_SheetDragDismiss` 通知通道），内容收缩不满一屏时走外层手势（`canDrag=false` 时内部无识别器，出界通知不存在，Flutter 行为）。② 点弹窗内非输入框区域：只收键盘不关弹窗（`_LunioModalContent` 的 onTap unfocus，数字/全键盘一致）。③ 点弹窗外暗色遮罩区按弹层类型分两档：**编辑表单类**（有取消/确认按钮的表单 sheet：记录表单、添加/编辑车辆、项目表单两版、停车倒计时、快捷更新里程、手动日期、手填油价、通知设置，一律走 `showLunioFormSheet`（ADR 0016），`barrierDismissible=false` 是运行时固定行为）点遮罩、下滑、系统返回键（`PopScope` canPop=false）都关不掉，只能走取消/确认按钮，防止误关丢已输入内容；**选择器/只读 sheet**（车型选择、日期选择、项目多选、省份/油品选择、停车时长滚轮、记录详情、项目管理、切换车辆、**会话日志列表（2026-11-19 迁入，此前误走编辑出口且无关闭按钮——全仓唯一违规已修）**）保持点遮罩与下滑直接关闭，无未保存确认。规则（2026-11-19 立规）：有文本输入/写库提交 → 编辑出口；纯只读+按钮动作 → 只读出口。

**sheet 高度上限**：`PrototypeSheetFrame` 限制 sheet 最大高度 = 屏幕高度 − 顶部安全区 − 底部预留（max(安全区, 键盘高度)）：长表单顶到状态栏下沿为止，标题永不与状态栏时钟重叠，超出内容走内部滚动；矮弹窗贴内容不变；键盘弹出时上限随键盘高度同步收缩。

**sheet 键盘抬升**：键盘高度（`bottomInset`）垫在 sheet 容器**外侧**（`PrototypeSheetFrame` 返回 `Padding(bottom: bottomInset)`）：键盘弹出时 sheet 底边整体抬到键盘顶边、表面悬在键盘上方，滚动视口完整可见，点击底部输入框由 Flutter 焦点滚动滚入可见区；无键盘时外侧垫 0，sheet 照旧贴住屏幕底边不悬空。底部安全区（Home 横条）补在内容内侧、只补键盘没盖住的差额，总预留恒为 max(安全区, 键盘高度) 不叠加。配套约束：`bottomInset` 必须取 sheet 自己的 builder context（`MediaQuery.of(sheetContext)`，随键盘实时更新）；误用外层页面 context 会在 sheet 构建时定格为 0。**编辑表单 sheet 的 bottomInset 由表单运行时 `showLunioFormSheet` 统一读取（ADR 0016），调用方不再裸写 MediaQuery。**

**缓存失效入口**（`lib/app/providers.dart`）。ADR 0007 后主要调用方是保存动作层（shell_actions.dart）与通知协调器，UI 不手排。缓存失效全部走**数据纪元**模型（ADR 0017 及其 2026-10-06 修订节）——纪元是与通知同步代数同构的表数据版本号，写完库 bump 一次，所有 watch 纪元的 provider 自动重查，无名单可漏：

| 入口 | 失效内容 | 谁在调 |
|---|---|---|
| 偏好纪元 bump（ADR 0017） | 全部偏好表派生 provider（开发者模式/手动日期/生效日期/主题/通知设置/加油开关/当前车加油预测设置/省份/油品/手填价/油价控制器/使用模式，共 12 个，分布在 providers.dart 与 fuel_prices.dart，各自 build 里 watch 纪元） | 动作层偏好类函数与加油省份/油品/手填价函数、通知协调器（权限回写与通知设置） |
| 车辆数据纪元 bump（ADR 0017 修订节） | 全部读车辆/项目/记录/加油四张业务表的 provider（cars/appliedCar/按车项目与记录与加油三个 family 及其 applied 派生/vehicleModels，共 9 个，各自 build 里 watch 纪元；数据束与费用统计接缝纯派生不 watch、刷新经上游传导） | 动作层车辆/项目/记录/加油类函数（createCar/saveMaintenanceRecord/saveFuelRecord 等 12 个） |
| `parkingCountdownProvider` 直失效 | 停车倒计时缓存（不走任何纪元——写点直失效自己模型，偏好写入与车辆写库都不牵动停车卡） | 动作层 saveParkingCountdown / clearParkingCountdown |
| `invalidateAllAppDataProviders` | bootstrap 显式失效（目录对账与检测点种子重灌的唯一触发点）+ 停车倒计时与检测点列表直失效 + 车辆数据纪元 bump + 偏好纪元 bump | 恢复备份 / 清空数据 |

**Provider 依赖图**（`lib/app/providers.dart`，文件头有注释版；仓库按域拆分后：目录/加油/备份/主仓库各自独立挂数据库，偏好类 provider 统一挂偏好门面；**油价域 provider 定义在 `lib/features/shell/fuel/fuel_prices.dart`**，这里只画在本文件的锚点）：

```text
appDatabaseProvider(:285)
  ├─→ lunioPreferencesProvider(:293) ─ 偏好门面（下述偏好类 provider 的数据源）
  │     ├─ developerModeProvider(:150) ─→ manualDatePreferenceProvider(:158) ─┐
  │     ├─ themeModePreferenceProvider(:173)                                 │
  │     ├─ notificationSettingsProvider(:181)                               ├─→ effectiveTodayProvider(:275)
  │     ├─ parkingCountdownProvider(:190)                                   │   （另一输入 appDateContextProvider(:144)）
  │     └─ 加油开关(:226)/当前车加油设置(:236)                              │
  │        （省份/油品/手填价在 fuel_prices.dart，watch 偏好门面 + 偏好纪元）│
  │     上述偏好类 provider（停车除外）均 watch preferencesEpochProvider(:96)
  │     ——偏好写完库 bump 一次全体自动重查（ADR 0017）；车辆数据派生
  │     provider（vehicleModels/cars/appliedCar/三个按车 family 及其
  │     applied 派生，共 9 个）同理 watch vehicleDataEpochProvider，
  │     车辆/项目/记录/加油写库后 bump 一次全体自动重查（ADR 0017 修订节）
  ├─→ builtInCatalogRepositoryProvider(:298)
  │     └─→ defaultMaintenanceBootstrapProvider(:344)
  │           ├─→ vehicleModelsProvider(:353)（另挂目录仓库）
  │           └─→ carsProvider(:382)（另挂主仓库）
  │                 └─→ appliedCarProvider(:393)（另挂主仓库）
  │                       ├─→ appliedCarMaintenanceItemsProvider(:414)（派生自项目 family）
  │                       ├─→ appliedCarRecordsProvider(:444)（派生自记录 family）
  │                       └─→ appliedCarFuelRecordsProvider(:262)
  │                             （另挂加油仓库 family :252，ADR 0014）
  ├─→ appliedCarBoardProvider（应用车辆数据束：车辆/项目/记录/生效今天
  │     四上游一次拿齐，提醒行/记录页/统计页/两同步控制器/恢复屏障共用）
  │     └─→ costStatsDataProvider（费用统计页数据接缝：数据束 +
  │           appliedCarFuelRecordsProvider 一次拿齐，页面单门卫）
  ├─→ fuelRepositoryProvider(:317)（另挂偏好门面）
  │     └─ fuel_prices.dart：手填价、油价控制器 FuelPriceController、
  │        生效链（effectiveFuelPrice/effectiveFuelForecast/predictedFuelPrice）
  ├─→ backupRepositoryProvider(:325)（另挂偏好门面）
  └─→ lunioRepositoryProvider(:334)（另挂偏好门面 + 加油仓库）
        └─→ recordsForCarProvider(:429)（按车记录 family——应用车辆
            记录派生等按车消费者共用，费用统计页经数据束间接消费）
```

诊断域（ADR 0021 修订节）：`diagnosticsRepositoryProvider` → `diagnosticsProbesProvider`（按车 family，写点直失效不 watch 纪元，同停车先例）；`usageModeProvider`（使用模式，偏好门面派生 watch 偏好纪元，ADR 0033；取代原诊断开关）。诊断域的运行时装配（会话工厂/扫描器/无线电面）在 `obd_runtime.dart`（域内 provider，不进本图）：`obdRadioProvider`（ADR 0024，`FlutterBluePlusObdRadio`）由 `BleObdScanner` 与会话工厂共享同一实例。

---

## 1. 冷启动与首次进入

### 1.1 启动链路（App 进程启动 → 首帧）

| 步骤 | 代码位置 | 做了什么 |
|---|---|---|
| 1 | `lib/main.dart:24-44 → main()` | 初始化引擎绑定 → **await 通知服务初始化**（时区+插件，`:35`）→ `runApp(ProviderScope(LunioApp))` |
| 2 | `lib/core/notifications/lunio_notification_service.dart:194 → initialize()` | 时区数据库 + 本地时区（失败回退 Asia/Shanghai 并打日志，R34/R14）+ 插件初始化（iOS 不在此弹权限） |
| 3 | `lib/app/lunio_app.dart:27 → LunioApp.build` | watch 主题偏好 → `MaterialApp.router`，路由挂全局单例 `appRouter` |
| 4 | `lib/app/app_router.dart:27 → appRouter` | 平级入口路由 `/reminders` `/records` `/me` 各渲染 `AppShell(selectedIndex: n)`（`/fuel` 路由常驻，开关关闭时由 AppShell 重定向回 `/me`）；另有第一个不挂壳的 pushed 子页 `/cost-stats`（§4.5，不渲染 AppShell）；初始 `/reminders` |
| 5 | `lib/features/shell/app_shell.dart:36 → AppShell` | 主壳首帧 build：watch 全部 provider（此时数据库才真正打开） |

**注意**：数据库是**惰性**打开的——`appDatabaseProvider`（providers.dart:285）首次被 watch 时 `new AppDatabase()`，而 SQLite 文件连接由 Drift LazyDatabase 推迟到第一条 SQL（`lib/data/database/app_database.dart → _openConnection`，后台 isolate 打开 `lunio.sqlite`）。

### 1.2 首次进入（无任何数据）发生了什么

| 步骤 | 代码位置 | 做了什么 | 数据变化 |
|---|---|---|---|
| 1 | `lib/app/providers.dart:344 → defaultMaintenanceBootstrapProvider` | AppShell 首帧 watch 触发 `ensureBootstrapData()` | 见第 2 步 |
| 2 | `lib/data/repositories/built_in_catalog_repository.dart → BuiltInCatalogRepository.ensureBootstrapData()` → `_ensureVehicleModels` + `_ensureDefaultMaintenanceItems` | 从 asset `assets/data/catalog/`（templates.json + vehicles_a–z.json 字母分片）加载目录（**现 1223 条：懂车帝在售+停售，车系名用懂车帝原名，每条带推荐动力类型；默认保养模板按动力类型分五组；每品牌最多 10 款热门车型**，见 ADR 0003），**按 catalogId 幂等对账**写入两张内置表 | `vehicle_models`、`vehicle_default_maintenance_items` 两表灌入/更新 |
| 3 | `lib/features/shell/reminders/reminder_page.dart:96 → EmptyVehicleCard` | appliedCarProvider 返回 null → 显示"还没有车辆"卡片 | 无 |
| 4 | `lib/features/shell/app_shell.dart:75-79 → NotificationSyncController` + `start()`（`reminders/notification_sync_controller.dart`，对同步数据源清单 `notificationSyncSources`——通知设置/应用车辆数据束/停车倒计时，模块内单一声明——逐个 `listenManual` 且首拍即触发） | 系统通知开关为默认开 → 同步链对账系统真值并触发首启权限请求 | 见 1.3 |

**首启不会创建默认车辆**——必须用户手动走添加向导；车辆级保养项目也是添加车辆时才从模板复制。

### 1.3 首次通知权限请求

执行体在通知协调器（`reminders/notification_coordinator.dart → LunioNotificationCoordinator`），控制器只做防重入与系统 lane 失效：

| 步骤 | 代码位置 | 做了什么 | 数据变化 |
|---|---|---|---|
| 1 | `notification_sync_controller.dart → _ensureInitialSystemNotificationPermission`（防重入）→ `notification_coordinator.dart → ensureInitialSystemNotificationPermission` | 读偏好 `systemNotificationPermissionRequested` 分流 | — |
| 2a | 未请求过 → 协调器 `requestPermission` | 弹系统权限对话框（iOS/Android 13+） | 写 `systemNotificationPermissionRequested=true`；被拒时写 `systemNotificationsEnabled=false` 并失效偏好缓存 |
| 2b | 请求过 → 协调器 `reconcileSystemEnabled` 查系统真实开关 | 用户可能在系统设置改过，回写偏好保持一致（查询失败回退偏好值，R14） | 可能更新 `systemNotificationsEnabled` |
| 3 | 真的弹了请求（2a）→ 控制器失效系统通知 lane（`notification_sync_engine.dart → invalidateSystemLane`） | 下帧触发系统通知首次全量重排 | — |

---

## 2. 提醒页（/reminders）

页面装配：`lib/features/shell/reminders/reminder_page.dart → ReminderPreviewPage`（页面本身无周期重建；停车倒计时卡片内部 1s Timer 自刷新秒级进度）。

### 2.1 当前车辆卡片（hero 卡）

| 用户看到 | 代码位置 | 数据来源 |
|---|---|---|
| 品牌/车型/当前里程（2026-11-17 起 subtitle 行删：上路日期与"当前应用车辆"文案移除，ADR 0029） | `reminder_page.dart:98-110 → LunioHeroCard` | `appliedCarProvider`（providers.dart:393）→ `repository.getAppliedCar()`（lunio_repository.dart:148，含偏好失效回退逻辑） |
| "到期概览"文案（超期 x / 到期 x / 全部正常） | `reminder_page.dart → reminderRows.when` + `reminder_rows.dart → dueOverviewText` / `dueOverviewSegments` | watch `reminderRowsProvider`（reminder_rows.dart：watch 应用车辆数据束 `appliedCarBoardProvider`（providers.dart，车/项目/记录/今天四件套一次拿齐），英雄卡与列表共消费，数据变化只组装一遍）；loading"计算中"/error"加载失败"由页面 when 收口，文案函数只收就绪数据，空态经 `classifyReminderRows` 单一出口；**分段版 `dueOverviewSegments`**（方向稿 A）：超期/到期计数各带语义档，页面映射成渐变底浅调（#FECACA/#FDE68A 常量，见 DESIGN.md Colors），纯文本版是它的投影（小组件快照仍走纯文本）。英雄卡视觉=方向稿 A：两段主色渐变（无装饰环）、指标收成单条白 12% 横向指标条（竖分隔线）、「更新里程」为右上角胶囊 ghost 按钮 |
| 右上角"更新里程"按钮 | `reminder_page.dart:102 → showQuickMileageUpdateSheet` | 快捷改里程 sheet，见 2.1.1 |
| 右上角"切换车辆"按钮（多车才显示） | `reminder_page.dart:91 → showVehicleSwitcher` | `vehicles.dart:344`，见 5.1.4 |
| 右上角"连接OBD"胶囊按钮（用车模式 + 有设备记忆才显示；保养模式隐藏按钮与信息卡，ADR 0027 + 2026-12-20 ADR 0032 + 2026-12-21 ADR 0033） | `reminder_page.dart → LunioHeroCard.secondaryAction → ObdQuickConnectButton`（`obd_quick_connect.dart`） | App 级连接控制器（obd_runtime.dart）：白=未连接/黄=连接中、扫描中或半连接（点击=断开）/绿=已连接（点击=断开）/红=断开（Soft 底+语义色字）；白/红点击=直连设备记忆（connectRemembered，不落扫描）；失败 toast 错误文案。用车模式底部「诊断」tab 常驻，与连接相位无关（`/diagnostics-tab`）；保养模式不显示连接按钮与信息卡（ADR 0033） |
| 英雄卡下方"油量水温信息卡"（仅全连接显示，半连接不显示） | `ObdReadingsCard`（`obd_quick_connect.dart`） | 只显实时读数（不回退最后读数，ADR 0027），无数据显"—"；油量百分比经 ADR 0031 满箱标定（满箱 100%）；刷新按钮=requestImmediatePoll；水温按五段色染色；点击整卡 push `/diagnostics`（连接复用） |

#### 2.1.1 快捷更新里程（hero 卡"更新里程"按钮）

| 步骤 | 代码位置 | 做了什么 | 数据变化 |
|---|---|---|---|
| 1 | `reminder_page.dart:199 → showQuickMileageUpdateSheet` | 弹表单 sheet（标题"更新里程"，副标题展示当前里程）；输入框（`LunioNumberField` 纯整数）**默认留空 + autofocus 自动弹数字键盘** | — |
| 2 | 留空提交 → 行内校验错误"请输入当前里程" | 不落库 | — |
| 3 | 新里程 ≤ 当前里程（**含相等**）提交 → 先弹确认框"里程未调高"（`showConfirmDialog`，非破坏性：确认键主色） | "仍要保存"强保继续；"取消"留在 sheet，库里不变 | — |
| 4 | 确认/直接保存 → `shell_actions.dart → updateCar`（动作层，ADR 0007） | copyWith 里程（sync 置 pendingUpdate，与编辑车辆表单同通道）→ 写库 → 失效车辆家族 → 关 sheet + toast"里程已更新" | `cars` 表该行 `current_mileage_km` |

> 快捷入口的"未调高确认框"只加在这一个入口；"我的 → 编辑车辆"表单仍允许任意改小（宽松规则待确认，见审查台账 R36）。

### 2.2 停车倒计时

**开始**：

| 步骤 | 代码位置 | 做了什么 | 数据变化 |
|---|---|---|---|
| 1 | `reminder_page.dart:115`（倒计时为 null 时按钮可用，进行中禁用）→ `parking_countdown.dart:618 → showParkingCountdownSheet` | 弹表单 sheet | — |
| 2 | `parking_countdown.dart → ParkingCountdownForm`（约 230 行起） | 入场时间（**点按钮此刻实时取系统时间，秒/毫秒截 0 默认整分**；时间轮可改时分秒，双向循环滚动）+ 免费时长（数字键盘输入框或 0.5/1/2 小时快捷 chip） | — |
| 3 | 提交 → `shell_actions.dart → saveParkingCountdown(ref, countdown)`（动作层，ADR 0007） | ① 写偏好（经偏好门面 `LunioPreferences.saveParkingCountdown`） ② 失效 ③ 通知尾巴委托协调器 `onParkingCountdownSaved`（`notification_coordinator.dart`）：**先取保存时刻**（预警门槛用它评估，弹窗停留不挤占剩余时长）→ **启动/重建 iOS 实时活动**（与系统通知开关无关；到点时刻已过则跳过，与通知调度同一静默口径）→ 若系统通知开 → 请求权限（被拒回写开关关）→ 调度前比对**通知同步代数**（保存期间发生恢复/清空则放弃）→ Android 精确闹钟 → 调度前再问一次同步票（精确闹钟弹窗停留期间发生恢复/清空同样放弃）→ 调度通知。编排只收 `WidgetRef`，不依赖任何页面存活（表单 sheet 的关闭由表单自理） | ① `parkingCountdown` = JSON ② iOS 实时活动（见下方专节）③ 系统通知 id **9002**（Android 常驻 chronometer）+ **9001**（到点闹钟）+ **9003/9004**（剩 15/5 分钟预警，保存时剩余 ≥ 30 分钟才启用）；`systemNotificationPermissionRequested=true`；被拒时 `systemNotificationsEnabled=false` |
| 4 | `lunio_notification_service.dart → scheduleParkingCountdownNotification` | 先成组取消旧 9001~9004，再排新通知；**到点时刻已过则静默 return**；剩余 ≥ 30 分钟（按整分钟向上取整）才加排两条预警 | — |

**展示**：`parking_countdown.dart → ParkingCountdownCard`（ConsumerStatefulWidget）——进度规则在 `lib/domain/rules/parking_countdown_rules.dart`（剩余≤20% 黄、到期红转正计时）；颜色映射 `_parkingStatusColor`。**卡片内部 1s Timer 自刷新**（时钟走 `appDateContextProvider.readSystemNow()`，测试可注入），重建范围只有这张卡。

**结束**：卡片"结束"按钮 → `shell_actions.dart → clearParkingCountdown(ref)`（动作层，ADR 0007）→ 删偏好 key + 失效 + 通知收尾委托协调器 `onParkingCountdownCleared`（撤 iOS 实时活动 + 系统通知开着时取消 9001~9004）。

#### 2.2.1 iOS 实时活动（灵动岛，ADR 0012）

iOS 16.2+ 上停车倒计时另有系统托管的常驻实时卡片（锁屏 + 灵动岛 + 通知中心顶部），Android 零改动。链路：Dart 桥 `lib/core/platform/native_live_activities.dart`（非 iOS 自禁用）↔ SceneDelegate `lunio/native_live_activities` 通道 ↔ 执行体 `ios/Runner/ParkingCountdownActivityController.swift`；卡片 UI 在 Widget Extension target `ios/ParkingCountdownExtension/`；启停编排挂通知协调器。

| 事件 | 行为 |
|---|---|
| 保存倒计时 | 启动/重建活动（零更新渲染：剩余时间与进度条由系统组件自动走时，App 不推送任何更新；启动时设 `staleDate = 到点时刻`）。样式为"行式对照"（ADR 0012）：青色图标 + 灰色文案 + 金黄计时 + 白色状态 + 蓝色剩余递减进度条 + 黑底锁屏 |
| 到点（App 在前台，提醒页可见） | 停车卡片秒时钟跨越到点的那一刻经动作层 `notifyParkingCountdownExpired` 调协调器，**即时**把活动切成"已超时"正计时（红色状态，计时从入场时刻起算 = App 内"停车时长"） |
| 到点（App 不在跑/不在提醒页） | 卡片停在 00:00；**锁屏卡由系统自动置灰（staleDate），灵动岛无置灰表现**；不自动切正计时——ActivityKit 无本地定时更新手段，由回前台/冷启动对账兜底（接受的折衷，ADR 0012） |
| 回前台 / 冷启动 / 偏好变化 | 协调器 `reconcileParkingLiveActivity` 对账三态（真值直读偏好表，不走 provider 快照——避免 invalidate 后读到旧快照、把刚启动的活动当"偏好无"误撤，ADR 0012）：偏好无+活动在 → 撤；偏好有+活动丢（重启/系统收回）→ 剩余为正才补启；都有但形态漂移 → 过期切正计时、到点时刻对不上则重建/撤 |
| 结束 / 清空数据 | 协调器撤活动（`onParkingCountdownCleared` / `runAllDataClear`）；原生侧确认全部撤场后才算返回，且启/停/翻转都包 `beginBackgroundTask` 后台保活（ActivityKit 握手是异步的，退后台即挂起会让开始不上岛、结束留残卡，ADR 0012） |
| 删车 / 恢复备份 / 关通知总开关 | 不动实时活动（倒计时全局不挂车、备份不含倒计时偏好；实时活动与通知是系统设置里两个独立开关） |
| iOS < 16.2 / 系统关实时活动 / 活动超上限 | 通道返回"未启用"，静默降级为"只有通知"，不提示不报错 |

> 实时活动卡片不放开始/结束钟点、不放车辆名；活动有系统寿命上限（约 8~12 小时），超长倒计时活动被系统收回后由对账补启兜底（剩余为正时）。

> 已知问题：到期后倒计时不自动清除（须手动结束才能开始新的，R9/R17）。

### 2.3 新增保养记录入口

`reminder_page.dart:172` → 记录表单（完整流程见 §4.2）。

### 2.4 保养提醒列表（平铺清单，ADR 0018 修订）

| 步骤 | 代码位置 | 做了什么 |
|---|---|---|
| 1 | `reminder_list.dart:25 → ReminderList` | 自取 `reminderRowsProvider`（页面不透传数据）：加载中 → 菊花；加载失败 → "加载失败：…"（数据束四上游合并成一个 provider，出错不区分来源）；空态经 `classifyReminderRows` 单一出口：无任何记录 → "暂无保养记录"（产品约定：无记录不产生提醒）；无启用项目 → 引导去"我的"配置 |
| 2 | `reminder_rows.dart:112 → buildReminderRows` | 只取启用项目 → 逐项找最近记录（`RecordRules.latestRecordForItem`，domain 层；同项目同日唯一约束保证按日期可唯一定位，无"同日多条"并列）→ 调 **进度计算**（见下）→ 排序（状态→百分比→sortOrder）。通知侧 `maintenanceNotices` 复用同一函数 |
| 3 | `lib/domain/rules/maintenance_rules.dart:116 → progressForItem` | 里程维（当前里程−基线）/间隔、时间维（今天−基线日）/总天数，**双维取大**为展示进度；状态按项目阈值（默认 100 黄 / 125 红） |
| 4 | `reminder_rows.dart`（原 splitReminderRows 已删） | 2026-09-30 拍板去分组（ADR 0018 修订节）：不再分「需要处理/其余」两层、无折叠行与节头，全部行直接平铺；排序仍由 `buildReminderRows` 给出（状态差→百分比降序→sortOrder），行状态由 provider 最新数据驱动（保存记录/更新里程/跨天/切页进入都重算） |
| 5 | `reminder_list.dart → _buildBoard` | 全部量规行平铺（无节头、无折叠），行距 9；`ReminderList` 已简化为 StatelessWidget（不再持折叠 UI 态） |
| 6 | `reminder_list.dart → ReminderRow` | **横向量规行**（ADR 0018）：语义色圆角进度条 + 右侧百分比（固定槽 40 宽右对齐、单行不折行，右缘与上方状态徽章对齐），配状态徽章 + 剩余里程/时间文案（旧进度环保留给停车倒计时卡，`ReminderProgressRingPainter` 仍共用） |
| 7 | 点击行 → `reminder_list.dart:75 → showReminderRecordDetail` | 弹上次保养日期/里程 + 距上次时间/里程 sheet（距上次字段在 `buildReminderRows` 构造 `ReminderViewData` 时经 `RecordRules.daysSinceLast` / `kmSinceLast` 算好：基线记录 → 今天 / 当前里程；无记录或差值为负（补录乱序）已在 domain 折叠成 null，格式层只把 null 显示"—"）。折叠行里的项目先展开再点，行为同 |

---

## 3. 应用内提醒弹窗（snooze / ack）

**触发时机**：通知同步 engine 检测"应用内通知开 + 到期项变化/回到前台"（`reminders/notification_sync_engine.dart → NotificationSyncEngine` 的应用内 lane；`reminders/notification_sync_controller.dart → _showDueInAppNotifications` 只是 lane 执行体，变更判定与 per-lane 防重入在 engine）；检查链的全部决策——生效到期清单获取（GLOSSARY.md 词汇：**生效到期清单**；组装经单一出口 `reminder_notifications.dart → buildActiveDueList`，静默语义按通道绑定协调器两个静默读方法、系统通知组装同取一份，2026-10-19 收编）、弹窗动作分支、各检查点、动作后强制重排——收在决策体 `reminders/reminder_dialog_flow.dart → InAppReminderDialogFlow.checkAndPresent`（plain-Dart，不碰 BuildContext，静默读/弹窗呈现/抑制偏好写/重排全部经注入接缝，2026-10-15 收编；返回 `SyncLaneOutcome`：aborted 不记账、engine 下一轮补判；单测 `test/features/reminder_dialog_flow_test.dart` + `test/features/active_due_list_test.dart`，检查点位点已变异验证）。

**中间态守卫**：破坏性写库（恢复备份/清空数据/删除车辆，经协调器三个 run* 模板驱动守卫）的写库事务进行中，`syncFromProviders` 入口查守卫 `isDataResetInFlight` 旗直接丢弃（写库逐行插入会经 Drift 同连接流查询暴露未提交的半成品数据，拿它算提醒会得出"全部到期"的假结论）；决策体在静默判定每轮循环后（经生效清单单一出口 `buildActiveDueList` 的 shouldAbort 接缝）与弹窗展示前（保养弹窗返回后、里程弹窗展示前，与各自展示调用之间无 await）各问一次同步票 `run.isValid`（= 未销毁 && 无中间态旗 && 代数未变，见 6.3），封掉"检查开始后写库才开始/恰好结束"的窄窗。检查执行中来新请求由重入 harness 记 pending，本轮 finally 强制重跑，消除"弹窗开着时数据变化的那一拍被丢"整类问题。

| 步骤 | 代码位置 | 做了什么 | 数据变化 |
|---|---|---|---|
| 1 | `reminder_notifications.dart → buildActiveDueList`（生效到期清单单一出口）+ 决策体 `checkAndPresent` 消费 | 到期项收集（无记录直接空）+ 静默过滤 + 无 id 项目跳过 + 里程生效判定一次拿齐；静默判定经注入接缝（生产绑定协调器 `isSilencedForInAppDialog`，"稍后提醒"期内或今天已"知道了"即跳过），每轮静默读后经 shouldAbort 接缝问同步票（系统通知通道绑定 `isSilencedForSystemNotification` 同取一份） | — |
| 2 | `reminder_dialogs.dart:61 → showMaintenanceReminderDialog`（决策体经 `showMaintenanceDialog` 接缝呈现） | 弹保养提醒框（逐项列出；与里程弹窗共用 `_ReminderDialog` 骨架 + `LunioDialogCard` 卡片外壳） | — |
| 3a | 点"知道了" | 返回 acknowledged，决策体经 ack 写接缝（生产绑定协调器 `acknowledgeMaintenanceItem`）逐项写当日 ack | `maintenanceInAppReminderAcknowledgedOn:<itemId>` = 今天（当天不再弹，系统通知照发） |
| 3b | 点"15 天内不再提醒" | 弹窗内 `onSnooze` 经协调器 `snoozeMaintenanceItems` 写 snooze（snooze 写在弹窗呈现闭包内完成，不经决策体） | `maintenanceReminderSnoozedUntil:<itemId>` = 今天+15 天（系统+应用内一起静默） |
| 4 | 有动作后 | 决策体判 `changedSystemSchedule` → 经 `onForceReschedule` 接缝（控制器生产闭包）调 `engine.invalidateAllLanes()`（失效两条 lane 并立即重跑） | 系统通知按新抑制状态重排 |
| 5 | 里程更新弹窗同构 | `reminder_dialogs.dart:102 → showMileageUpdateReminderDialog`（决策体经 `showMileageDialog` 接缝呈现）；是否到期判定 `reminder_notifications.dart → mileageUpdateReminderDue`（上次里程更新日 = car.sync.updatedAt + 按记录频率推断的间隔） | `mileageUpdateSnoozedUntil:<carId>` / `mileageUpdateInAppAcknowledgedOn:<carId>`（经协调器 `snoozeMileageUpdate` / `acknowledgeMileageUpdate` 写入） |
| 6 | 回到前台 | `app_shell.dart → didChangeAppLifecycleState` 转交 `controller.onAppResumed()`：失效应用内 lane（`engine.invalidateInAppLane`）并立即重跑同步 | 强制重查（处理完离开再回来，到期会再弹） |

---

## 4. 记录页（/records）

页面装配：`lib/features/shell/records/records_page.dart → RecordsPreviewPage`（数据接缝 = 应用车辆数据束 `appliedCarBoardProvider`（providers.dart），任一上游未就绪整页 LoadingPage/ErrorPage 占位，三页统一形态；就绪后 LunioPage.slivers：头部固定 + 列表懒加载；头部"今年加油"另 watch 加油域 `appliedCarFuelRecordsProvider`，未就绪按 0）。空记录文案："暂无保养记录，可在提醒页点「新增保养记录」。"（真实入口指向提醒页）。

### 4.1 列表与筛选

| 用户操作 | 代码位置 | 做了什么 |
|---|---|---|
| 切换"按周期/按项目" | `records_page.dart:143`（LunioSegmentedControl） | `selectedMode` 0/1 |
| 年份/项目多选筛选 | `records_page.dart`（两个 `_FilterBar`，已回收为页面私有）+ `record_rows.dart`（口径规则） | `selectedYears`/`selectedItemIds` 集合仅由用户点击变更；渲染与过滤用派生集合（自动忽略已失效的年份/项目），下标映射、toggle 与有效性过滤收在 `record_rows.dart`（`validSelections`/`filterBarSelectionIndexes`/`toggleSetValue`） |
| 按周期视图 | `records_page.dart → RecordCycleCard`（SliverList.builder 逐条懒加载，ValueKey('record-<id>')） | 一条记录一张卡（日期+金额+里程+备注+项目 pills+编辑/删除）；日期旁黄角标 = 总费用≠项目费用合计（`RecordRules.totalCostMismatch`，纯提示不拦截，与详情弹窗同判定）；项目 pills 带费用（填了项目费用的项显示"项目名 · ¥x"，`formatters.dart → recordItemPillLabels`）；**整卡可点 → 记录详情弹窗（§4.4，ADR 0010）** |
| 按项目视图 | `records_page.dart → RecordItemRowCard`（SliverList.builder 逐条懒加载，ValueKey('record-<id>-item-<itemId>')） | 记录×项目展开成行，一行一卡（与按周期同族独立卡片；2026-10-01 回退掉分组块形态——展开仍走 `record_rows.dart → buildRecordItemRows`：记录序×itemIds 序，项目已删的行 item 为 null、渲染兜底"未知项目"），行=项目名 + 日期·里程 + 编辑/删除；**整行可点 → 只看该项目的详情弹窗（§4.4）**，可单独删某项 |
| 列表空态 | `record_rows.dart → classifyRecordListState`（sealed 分类） | 优先级：无车 > 无任何记录 > 筛选无结果 > 有数据（两视图行各自备好）；空态文案是 UI 决策，留在 `records_page.dart` 渲染 |

### 4.2 新增 / 编辑保养记录（两步表单）

**入口**：提醒页"新增保养记录"按钮（reminder_page.dart:172）或记录卡"编辑" → `records_page.dart → showMaintenanceRecordFormSheet`。新增模式带同日查重拦截（步骤 0b：打开时/选完日期后，重复日期弹"返回/去编辑"，可直接转编辑同日已有记录）；第一步「下一步」另有里程单调性软提示（步骤 2a，新增与编辑都查）。**两步表单的状态机（字段、步进、校验、两个软提示决策、查重循环驱动）收在 `records/record_form_controller.dart → RecordFormController`（plain-Dart，弹窗/日期选择器实现经 `RecordFormUi` 注入、已有记录经快照 getter 注入、单测 `test/features/record_form_controller_test.dart` 含变异验证 3/3）；表单 widget 只渲染两步视图、转发事件并持有弹窗实现与文案。**

| 步骤 | 代码位置 | 做了什么 | 数据变化 |
|---|---|---|---|
| 0 | `showMaintenanceRecordFormSheet` 的 `load`+`guard`（ADR 0016） | 预装载应用车辆数据束一次 read（车/项目/今天三件拿齐，失败 friendlyError toast 不开壳）；无车或无可用项目 → 守卫文案 toast 拦截 | — |
| 0b | widget 首帧后 → `RecordFormController.formOpened`；选完日期后控制器 `_pickRecordDate → _checkDuplicateAndOfferEdit`（record_form_controller.dart；widget `_pickRecordDate` 只转发） | **同日查重拦截（仅新增模式，编辑模式不查）**：`_findRecordOn` 经注入的记录快照 getter（`appliedCarRecordsProvider`）过滤同日期记录（{carId, date} 唯一约束最多一条；快照未就绪返回 null 跳过检查，保存时同日唯一校验兜底）。有记录 → `showConfirmDialog`"该日期已有保养记录"（按钮**返回/去编辑**；`showConfirmDialog` 的 `cancelLabel` 参数默认"取消"；弹窗实现作为 `RecordFormUi.askDuplicate` 注入）：「去编辑」→ `RecordFormUi.exitToEdit` → `onExitToEdit` 回调（sheet 入口接线，经 `handle.close()` 关新增 sheet）、用外层 context 重开该记录的编辑 sheet；「返回」/点遮罩 → 控制器驱动 `_pickRecordDate` 自动重开日期选择器换日期（选择器实现作为 `RecordFormUi.pickDate` 注入），选完再查一轮，循环到选出无重复日期或去编辑退出。拦截始终发生在第一步，不会带着重复日期进入第二步。分支/循环单测在 `test/features/record_form_controller_test.dart`，接线 smoke（去编辑跳转、返回换日）在 `test/widget/records_test.dart` | — |
| 1 | `MaintenanceRecordForm`（:482 起）第一步 | 日期（范围=上路日期~今天+365）、里程（默认车辆当前里程）、费用（元输入）、备注、**详细模式开关（ADR 0010，默认简洁、不持久化；编辑带项目费用的记录自动开启，控制器构造 → detailMode）**、项目多选 chip；编辑态可见"已禁用但被选过"的项目（`RecordFormController.availableItems`） | — |
| 1a | 详细模式费用行（`_ItemCostRow`，勾选项目 chip 下方逐项展开） | 每个项目"材料费/工时费/项目费用"三个数字框。**自动算链**：材料、工时**任一非空**（未填侧按 0 求和；两格都 0 填 0.00）→ 项目费用=两者之和；已填项目费用 → 总费用=合计。自动值可手改，**手改后不再自动覆盖**（清空=恢复自动；编辑记录打开时，存量项目费用≠材料+工时或存量总费用≠合计即视为已手改，避免预填的优惠价被自动算链冲掉）。算链、手改标记、费用草稿生命周期与提交清单收在 `records/record_cost_form_controller.dart → RecordCostFormController`（ADR 0010 唯一实现点，表单 State 只接线与重建；单测 `test/features/record_cost_form_controller_test.dart`）；**不一致纯提示**：项目费用≠材料+工时（任一非空时比，未填侧按 0）或总费用≠合计（有项目费用时）→ 该数字红字+框尾/行首黄色警告角标，不拦截保存（优惠等差异合法）。判定纯函数在 `record_rules.dart`（`itemCostMismatch`/`totalCostMismatch`/`sumItemCostCents`） | — |
| 1b | 行内"新增"项目 | `records_page.dart → _addMaintenanceItem` → 弹项目表单（§5.2.2）→ 重拉列表 → 控制器 `itemPoolRefreshed`（record_form_controller.dart）**diff 出新 id 自动勾选**（费用草稿随勾选集合同步） | 新项目已落库 |
| 2 | `RecordFormController.goToIntervalStep`（含 `_buildRecordDraft`，record_form_controller.dart）+ `_costForm.buildItemCosts()`；widget `_goToIntervalStep`（:752）只转发 | 控制器校验（里程非负/费用非负/至少一项；费用不一致**不做**校验）→ 构造记录草稿（含项目费用列表；全空草稿跳过；提交清单**原样交出原始三值**，"材料/工时有值但项目费用为空"由写 seam——关联行 companion 内置 `RecordRules.normalizeItemCost`——按材料+工时补齐（数据不变量由写 seam 单点保证）；正常交互下算链/打开回填已填好项目费用，绕过输入事件的路径由 seam 兜住；编辑打开时 `_backfillMissingCosts` 立即回填显示，所见即所得）→ 为每个选中项目建间隔输入草稿（草稿生命周期归控制器） | — |
| 2a | 控制器 `_findMileageConflict` → `RecordRules.conflictingMileageRecord`（domain 纯函数）；弹窗实现 `RecordFormUi.askMileageProceed` 注入 | **里程单调性软提示（新增与编辑都查——区别于步骤 0b 同日查重只查新增）**：草稿与该车全量记录构成"里程不随日期单调非降"（存在记录晚于草稿但里程更低，或早于草稿但里程更高；等里程不算冲突，同日跳过——同日由步骤 0b/唯一约束兜底；编辑经草稿自身 id 排除自己）→ `showConfirmDialog`"与已有记录不一致"（文案含参照记录日期+里程，按钮**仍要继续/返回修改**）：「仍要继续」→ 放行进第二步；「返回修改」/点遮罩 → 留在第一步改日期或里程。**纯提示不拦截保存、两分支都不写库**；记录快照未就绪跳过检查（保存时既有校验兜底）。规则单测（含变异验证）`test/domain/record_rules_test.dart`；分支流转（三态+编辑排除自身，变异 3/3 锁定）`test/features/record_form_controller_test.dart`；弹窗文案 smoke `test/widget/records_test.dart` | — |
| 3 | 第二步 `_buildIntervalStep`（:761） | 每个项目"按里程/按时间"间隔输入（预填当前值，可改，可返回上一步；间隔草稿持有权在控制器 `form.intervalDrafts`） | — |
| 4 | widget `_submit()`（:820）→ 控制器 `RecordFormController.submitPayload` → `records/record_interval_updates.dart → buildItemUpdates()` | 控制器把间隔草稿整理成待更新项目实体清单：正整数校验（规则收在 `MaintenanceRules.validateIntervals`，**与保养项目表单共用**，文案经 `intervalProblemText` 生成、带项目名前缀）；**有变化的项目**才生成 update 实体（注入时钟重建实体的 sync 元数据）。仍在第一步时先推进不自动提交（提交只能从第二步发起）。草稿类与清单生成收在 `record_interval_updates.dart`（单测 `test/features/record_interval_updates_test.dart`；校验规则单测在 `test/domain/maintenance_rules_test.dart`） | — |
| 5 | onSubmit（sheet 入口处）→ `shell_actions.dart → saveMaintenanceRecord`（动作层，ADR 0007） | 内部按 id 分流：新增 → `repository.saveMaintenanceRecordWithItemUpdates`（lunio_repository.dart:345）；编辑 → `updateMaintenanceRecordWithItemUpdates`(:361)。两个入口与基础版（不带间隔更新）共用私有写管线 `_writeRecord`（:384）——四个写入口共用它，新增写库不变量只改这一处。**单事务**：项目归属校验 → 同日唯一校验（`_ensureRecordIsUnique`，**同车同日只允许一条记录**，无论项目是否相同；已有记录即抛"这辆车当天已有保养记录，请编辑原记录"）→ 插/改主表+关联表（**费用三列按 itemId 从 `record.itemCosts` 取，`_insertRecordItemRowsInTransaction`**）→ 车辆里程只增同步 → 更新项目间隔；写完失效车辆家族 | `maintenance_records` + `maintenance_record_items`（含费用三列）；可能更新 `cars.current_mileage_km`、`maintenance_items` 间隔 |
| 6 | 提交成功关 sheet + toast"保养记录已保存"（表单运行时统一收口，ADR 0016） | 记录页/提醒页/通知同步全部刷新 | — |

### 4.3 删除记录

| 操作 | 代码位置 | 数据变化 |
|---|---|---|
| 按周期删整条 | `records_page.dart → deleteMaintenanceRecord` → 确认框 → `shell_actions.dart → removeMaintenanceRecord`（动作层：`repository.deleteMaintenanceRecord`，事务删主表+关联 + 失效） | 删 1 条记录 + N 条关联（含费用） |
| 按项目删单项 | `records_page.dart → deleteMaintenanceRecordItem` → 确认框（带项目名）→ `shell_actions.dart → removeMaintenanceRecordItem`（动作层：`repository.removeMaintenanceRecordItem`(:489)：**只剩这一项时连记录一起删**（返回 true），否则只删关联行 + 失效） | 删关联行（该项目的费用随行删除，总费用不动；或整条记录） |

### 4.4 记录详情弹窗（ADR 0010）

**入口**：按周期视图点记录卡任意位置或按项目视图点项目行（整卡可点结构统一在 `shared/shared_widgets.dart → LunioTappableCard`，`RecordCycleCard` / `RecordItemRowCard` 换用）→ `record_detail_sheet.dart → showRecordDetailSheet`（弹窗自取数据：自己 watch 该车**全量**记录与项目两个 provider——按项目视图找"上一条"必须用未筛选列表，按年份筛选会把上一条筛掉）。

| 视图 | 内容 | 展示规则 |
|---|---|---|
| 按周期（整条记录） | 标题"保养记录" + 副标题"整条记录总费用 ¥xx" + 日期/里程/总费用指标格 + 备注（有才显示）+ 项目费用清单（每勾选项目一行：项目名 + 项目费用，未填显示"—"，填了材料/工时的加小字"材料 xx / 工时 xx"） | 展示永远取存储值：单项目以项目费用为准、整条记录以总费用为准；不一致的项目费用/总费用加黄色警告角标，**不做读时修正** |
| 按项目（单项目） | 标题=项目名（无副标题）+ 日期/里程指标格 + 距上次时间/里程指标格 + 材料费/工时费一行（两者都未填整行不显示，只填一格另一格显示"—"）+ 项目费用格（保留不一致黄三角）。距上次参照点 = 该项目**上一条记录 → 本条**（`RecordRules.previousRecordForItem`：严格早于本条日期的最新一条，同车同日唯一保证可唯一定位；项目首条无上一条 → 两格都显示"—"） | 同上；差值经 `RecordRules.daysSinceLast` / `kmSinceLast` 计算，负值（补录乱序）/无上一条在 domain 折叠成 null，`formatters.dart → formatDaysSinceLast` / `formatKmSinceLast` 只把 null 显示"—" |

### 4.5 费用统计（今年保养/今年加油汇总行 + /cost-stats 统计页）

**纯读取聚合**：不动数据库、不走动作层（无写点）。聚合口径唯一实现在 `lib/features/shell/records/cost_stats.dart`（纯函数 `buildCostStats`，单测含变异验证 `test/features/cost_stats_test.dart`）：**总额/年度/月度用记录总费用（权威值）**，与项目费用合计不一致仍按总费用（ADR 0010 口径）；**项目计费值 = 项目费用**（没填即不参与，材料/工时不做读侧兜底——不变量由写 seam 单点保证：关联行 companion 内置 normalizeItemCost），按**项目名**聚合（清单外归"未知项目"），**全部项目列出不截断、按实付降序**；**年度走势**每年一点（= 该年总费用），跨度首条记录年 → 今年、无记录年补 0（无窗口切换；`addMonths` 的 floor 语义回归测试在 `test/domain/app_date_context_test.dart`；展示为坐标系年度柱状图，见下表）。**优惠分摊**：记录级总优惠 = Σ项目费用 − 记录总费用（负差值 = 无优惠按 0；无项目费用记录 Σ=0 自然不参与），按各项目费用权重分摊（`allocateDiscount` 泛型最大余数法，分摊合计与总优惠严格相等、每项分摊 ≤ 项目费用），纯读时派生不改存储值。**其他段守恒**：其他段 = 简洁模式记录的全部费用 + 单条记录"总费用超出项目费用合计"的差额，**总费用 ≡ Σ项目实付 + 其他段** 恒成立；词汇见 GLOSSARY.md「费用统计与优惠」。**汇总指标**：保养次数（总/今年）、单次均价（=总费用÷次数）、月均（=总费用÷首条记录月到当月的自然月数，全程摊薄、不随任何图表联动）、上次保养（`lastRecordDate` → 距今天数）。

| 用户操作 | 代码位置 | 做了什么 |
|---|---|---|
| 记录页头部汇总行（**保养或加油任一非空即显示**）："今年保养 ¥x" + "今年加油 ¥y"（**两段按域各自显隐**——无加油记录不显示"今年加油"，无保养记录对称隐藏"今年保养"，不留 ¥0.00 占位） | `records_page.dart → _CostSummaryRow`（保养口径 `costCentsForYear`、加油口径 `fuelCostCentsForYear`（`fuel_cost_stats.dart`，实付优先）；加油记录 watch `appliedCarFuelRecordsProvider`，未就绪按 0；生效今天未就绪兜底系统日期） | 整行可点 → `context.push('/cost-stats')` |
| 我的页「数据与工具」首行"费用统计 → 查看" | `profile_page.dart`（`ProfileSettingRow`，onTap `context.push`） | 进同一统计页 |
| 统计页作用域（**永远当前应用车辆，无"全部"/切车入口**） | `providers.dart → costStatsDataProvider`（2026-10-01 自 cost_stats_page.dart 迁入并并轨，**非 family**，车/记录/项目/生效今天经应用车辆数据束 `appliedCarBoardProvider` 拿齐；加油记录经 `appliedCarFuelRecordsProvider` 派生（与记录页头部汇总行同链，无车空表语义只有那一份）供加油费用卡，机制测试 `test/features/cost_stats_data_test.dart`；页面 watch 它一处**单门卫**收口——loading/error 随上游传导，页面不再叠数据束门卫） | 数据束未就绪（含应用车辆解析中）整页 loading，解析失败走错误页兜底（带返回键）；当前车辆名在标题副字"当前车辆：XX"展示；无车 → "请先新增车辆"空态 |
| 加油费用卡（ADR 0015；`fuelRecords` 非空才渲染，**固定页面最后**，卡内无任何按年统计） | 同页 `_FuelCostCard`（无内嵌 state；逐月聚合在 `fuel_cost_stats.dart` 纯函数 `fuelMonthlyCents(records, today)` → `FuelCostMonthPoint` 全历史序列，实付优先口径；卡头数字 `buildFuelCostStats(records, today)` 含月均） | 头部一行 = "总费用"标签 + 金额（15/w800，基线对齐）+ 右侧"月均 ¥y"（= 总费用 ÷ 首条加油记录月到当月的自然月数，全程摊薄，口径同保养月均）；月份图 = 首条加油月 → 当月**全历史连续月度柱**（共用的 `records/axes_column_chart.dart → AxesColumnChart`（2026-10-06 收编）：**纵轴固定左侧**三条刻度 + 虚线网格线，柱顶标 `formatMoneyCents` 全格式金额、0 元月灰色基线桩不标金额、轴标签"26.9"式；记录晚于生效今天（手动日期异常）时序列终点顺延不丢钱） |
| 汇总指标行 | 同页 `_buildMetricsCard` | 保养次数（副字"今年 n 次"）/ 单次均价 / 月均（全程摊薄定值）/ 上次保养（"n 天前"，当天为"今天"），四块一行 |
| 项目占比（**100% 堆叠条 + 紧凑明细行**）→ 点项目行 → 项目档案 sheet | 同页 `_buildProjectCard` + `_shareRow` + `_stackColor` → `cost_item_history_sheet.dart → showCostItemHistorySheet`（`buildItemHistories` 聚合，按项目名映射） | 头部一行 = "总费用"标签 + 金额（15/w800，基线对齐）+ 右侧"累计优惠 ¥x"小字（无优惠整段省略；守恒锚点：各行相加 ≡ 总费用）；**堆叠条**：一条 14dp 高的满宽条按实付降序分段（主色透明度深→浅、"其他"段灰），分段宽度 = 实付占比，入场随 `_entrance` 从左往右长出；**明细行** = 色点 | 项目名（截断）| 百分比 | 省额 | 实付——三个数值列**固定槽右对齐**（百分比 34 / 省额 52 / 实付 64，无优惠行省槽留空），百分比 = 实付 ÷ 总费用取整；行带 `cost-pct/cost-amt-<项目名>` key 供对齐断言，堆叠段带 `cost-seg-<项目名>` key；实付降序、全部项目不截断；末尾"其他"段（仅有缺口时出现）= 简洁模式费用 + 总费用超出项目合计的差额，不可下钻。档案头：次数/单次均价（累计实付÷次数）/累计计费三格 + 副字累计实付（有优惠附省额）；逐次明细日期倒序（日期、里程、实付 + 优惠小字）。费用全空的记录不进档案 |
| 保养费用（坐标系年度柱状图，图表行为与加油卡统一；≥2 条保养记录才展示，单年车多条记录也展示） | 同页 `_YearTrendCard` → 共用 `records/axes_column_chart.dart → AxesColumnChart`（`data.records.length >= 2` 门卫；数据复用 `stats.years` 年度聚合） | 每年一柱（= 该年总费用，无记录年灰桩补 0），柱色统一主色、无高亮；纵轴固定左侧三条刻度（0/半峰/峰，步进取整 ¥50→¥1 万档、峰刻度 ≥ 最大柱值；标尺计算 2026-10-01 收编在 `records/chart_scale.dart` 纯函数 `chartScaleFor`/`ChartScale.fractionOf`，直接单测 `test/features/chart_scale_test.dart`）+ 横向虚线网格线（模块内私有 `_DashedLinePainter`）；柱顶标金额，柱体带 `cost-year-bar-<年>` key 供 widget 断言 |
| 统计页内容（柱形为 Widget 组装 + 网格线自绘虚线 painter；一次性入场动画 700ms，各卡共用同一 AnimationController；坐标系柱状图渲染体 2026-10-06 收编为 `records/axes_column_chart.dart → AxesColumnChart`（与加油卡共用的命名模块，含柱数据项 `AxesColumnItem`、纵轴刻度、虚线网格 painter）行为统一：列基准宽 64、柱宽 16，放得下视口等分铺满无滚动条，放不下定宽横向滚动 + 底部 3dp 滚动条（与轴标签间距 6dp，滑动时才显示拇指；2026-10-01 垂直两处滚动窗口收编为 `shared/scroll_window.dart → LunioSnapScrollWindow` 后此处仍是独立副本——横向滚动/运行时校准列宽/底边让位/初始停最右与"定行高"前提不符未接入；滚动条样式常量 2026-10-06 起引用 `LunioSnapScrollWindow.scrollbarThickness/scrollbarRadius` 同一份，全局调滚动条手感只改 scroll_window.dart）+ 初始停最右且**停在整柱边界**（视口取整放下整数根柱、柱宽微调放大，滚动范围恒为柱宽整数倍——默认显示两缘都是完整的月/年，不露半根；取整校准收编在 `records/chart_scale.dart → calibrateColumnWidth`，返回 null=放得下铺满）+ **停稳吸附整柱**（`RowSnapScrollPhysics`，纯手势层对齐不记录），纵轴不随滚动消失） | 同页 `_buildSummaryCard` / `_buildMetricsCard` / `_buildProjectCard` / `_YearTrendCard` / `_FuelCostCard` → 图表统一在 `records/axes_column_chart.dart`（统计页文件只剩页面组装） | 汇总卡（**总费用 + 今年保养，有加油记录追加"今年加油"第三栏**，无加油记录不显示该栏）→ 指标行 → 项目占比（堆叠条 + 明细行）→ **保养费用卡**（≥2 条记录）→ **加油费用卡（固定页面最后，`fuelRecords` 非空才渲染）**；保养+加油都无记录 → 空态卡，只有加油 → 保养区降一行"暂无保养记录"轻提示，无车 → "请先新增车辆" |
| 返回 | 顶部栏 leading 返回键（`context.pop`）+ iOS 右滑返回（默认转场天然支持） | — |

**路由与安全区**：`lib/app/app_router.dart:64 → /cost-stats` 是第一个**不挂主壳层的 pushed 子页**（不渲染 AppShell 无底部导航，页面自带 Scaffold；builder 默认 MaterialPage 转场）。`LunioPage`/`LunioTopBar`为此增加可选 `leading` 位；**安全区由 `LunioPage` 内置 `SafeArea` 统一提供**——tab 页壳层（app_shell.dart:161）已包一层、嵌套幂等零行为变化，pushed 子页不挂壳层也能天生拿到顶部安全区与底部手势条避让。`initialLocation` 支持 `--dart-define=LUNIO_INITIAL_ROUTE=...` 覆盖（仅模拟器截图/验收用，默认 `/reminders` 行为不变）。widget 测试 `test/widget/cost_stats_test.dart`（渲染/指标行/占比堆叠条与三列对齐/守恒/单条记录保养费用卡隐藏/单年双条展示/项目档案/优惠/加油卡坐标系月度柱与初始停最右/空态/两入口跳转/返回键/错误页兜底）。

---

## 5. 我的页（/me）

页面装配：`lib/features/shell/profile/profile_page.dart:33 → ProfilePreviewPage`（结构：我的车辆 / 数据与工具——首行「费用统计」进统计页（§4.5）/ 版本 footer）。

### 5.1 车辆管理

#### 5.1.1 添加车辆（两步向导）

**入口**：我的页"我的车辆 → 添加"（profile_page.dart:87）或提醒页/我的页空卡片"新增车辆" → `vehicles.dart:255 → showAddCarSheet`。

| 步骤 | 代码位置 | 做了什么 | 数据变化 |
|---|---|---|---|
| 1 | `showLunioFormSheet` 预装载 `vehicleModelsProvider` + `effectiveTodayProvider`（ADR 0016：装载失败 toast 不开壳；目录为空守卫 toast"暂无可选车型"；装载结果类型化直达 guard/builder） | 装载结果（目录 + 生效今天）传给向导 | — |
| 2 | 第一步 `AddCarForm`（add_car_wizard.dart:48 起；字段决策收在 plain-Dart 控制器 `CarFormController`（car_form_controller.dart，单测 test/features/car_form_controller_test.dart），widget 只渲染转发） | 选品牌车型（`VehicleModelPicker`（vehicle_model_picker.dart:58）→ 双列选择 sheet `:117 → VehicleModelPickerSheet`，支持搜索——过滤/品牌派生/生效品牌回退是三个纯函数；**列表外可"＋ 自定义输入…"手输品牌车型**，ADR 0003）、**动力类型五选一 chip 行**（`PowertrainPicker`，按目录推荐值预选，换车型时重置推荐、用户可改）、当前里程、上路日期、加满可加油量 + 油箱总容积（均选填，升，1–999、最多四位小数；总容积不得小于可用，ADR 0022；`FuelRules.validateTankCapacity`/`validateTotalTankCapacity` 校验） | — |
| 3 | "下一步" → `AddCarWizardController.submitCarDraft`（add_car_wizard.dart:603；widget 侧 `_handleCarDraft` :438 只做刷新与 sheet 标题同步） | 草稿状态机（plain-Dart 控制器，单测 test/features/add_car_wizard_controller_test.dart）：同车型同动力复用草稿不重查、换键重转、竞态防御（等待中换车丢弃过期结果/过期失败）。模板加载/缓存归 `defaultItemsTemplateProvider`（providers.dart，**按"品牌·车型·所选动力类型"record 键缓存的 family**，内置只读数据不失效）：仓库 `resolveDefaultItems`（built_in_catalog_repository.dart，解析唯一入口）→ `ensureBootstrapData()` + **车型专属模板优先**（`listDefaultItemsForVehicleModel`：品牌+车型命中目录条目、条目带 itemTemplate、所选动力类型=推荐值三者都满足才命中，目前仅思域→civicFuel 14 项，ADR 0004；不落库）→ 未命中 `listDefaultItemsForPowertrain`（**按车的动力类型取**）；加载失败退回第一步、行内错误可见 | 只读，无写库 |
| 4 | 第二步 `AddCarMaintenanceItemsStep`（maintenance_items.dart:33，**纯事件转发**） | 默认项目草稿可编辑（草稿表单 `showDraftMaintenanceItemFormSheet`，由向导 State 打开，纯内存）/启停/删除——**变更与守卫收在控制器变更面** `editDraft/toggleDraft/removeDraft`（add_car_wizard.dart，`String?` 返回：停用/删除最后一个启用项被拒返回文案，向导 State 弹**轻提示**"至少保留一个可用保养项目"；编辑按 identity 替换、恒成功）/"恢复"补回被删默认项（`showRestoreDefaultItemsSheet` 勾选式） | 纯内存 |
| 5 | "保存车辆" → `AddCarWizardState._submit`（add_car_wizard.dart；零启用项已由变更面守卫杜绝、**提交不复查**）→ onSubmit（sheet 入口处）→ `shell_actions.dart → createCar`（动作层，ADR 0007） | `repository.createCarWithMaintenanceItems`（lunio_repository.dart:69，**单事务**：校验至少一个启用项目+逐项 validate → 插车辆 → 逐条插项目 → **无应用车辆时把新车设为当前**，仓库兜底不变）；写完失效车辆家族 | `cars` +1、`maintenance_items` +N、可能写 `appliedCarId` |
| 6 | 提交成功关 sheet + toast"车辆已保存"（表单运行时统一收口，ADR 0016） | 提醒页立即显示新车 | — |

#### 5.1.2 编辑车辆

车辆卡"编辑" → `vehicles.dart:295 → showEditCarSheet` → `AddCarForm` 编辑模式（**品牌车型与动力类型只读**——身份字段，ADR 0003；字段决策同走 `CarFormController`（car_form_controller.dart））→ `shell_actions.dart → updateCar`（动作层：`repository.updateCar`（lunio_repository.dart:121，写里程/日期/两个容积/sync）+ 失效车辆家族）→ 提交成功关 sheet + toast"车辆已保存"（表单运行时统一收口，ADR 0016）。⚠ 里程可改小（无回退限制）。加满可加油量/总容积在此可随时补填/修改（加油预估用，ADR 0002/0022）。

#### 5.1.3 删除车辆

车辆卡"删除" → `shell_actions.dart → deleteCar` → 确认框 → 协调器 `runCarDeletion`（`notification_coordinator.dart`：**guard.beginDataReset()**——先 bump() 通知同步代数作废在途任务，再置写库中间态旗（`isDataResetInFlight`，状态在守卫模块 `notification_sync_guard.dart`，见第 3 节），再执行 `repository.deleteCar`（lunio_repository.dart 主仓库，**事务级联**：记录关联→记录→项目→appliedCarId 偏好（仅当指向本车，经偏好门面）→加油预测行与加油记录（借道 `FuelRepository.deleteForCar`，ADR 0014）→车辆；删完按 AppliedCarRules 把应用车辆指向剩余第一辆，无剩余清空），删完 **取消保养/里程 8000/8900 系系统通知**——同步控制器在无车时短路不走重排，删最后一辆车后旧调度无人清理，必须显式取消；非最后一辆车的场景取消后会随 invalidate 触发的重排恢复。停车 9001~9004 与车辆无关，不在此处理。删库失败（异常）时旧通知原样保留）→ **删完已无车辆时断开 App 级 OBD 连接**（动作层读剩余车辆，空则 `disconnectManually()`；检测点已随车级联删除、提醒页不再推送轮询清单，连接不能留给无人消费的空转轮询，ADR 0027，与清空数据同口径）→ invalidate。收尾统一走 **guard.settleDataReset()**（finally：**再 bump 一次代数**——作废写库进行中才启动的同步任务——再关中间态旗；失败回滚时同样执行，对回滚后数据重算一轮无害）。

#### 5.1.4 切换当前应用车辆

| 入口 | 代码位置 |
|---|---|
| 提醒页右上角"切换车辆" | `vehicles.dart → showVehicleSwitcher`（async：先 await 车辆列表与应用车辆，加载失败 toast"车辆加载失败"；sheet 列车，点非当前车确认） |
| 车辆卡"应用"按钮 | `profile_page.dart` → `shell_actions.dart → applyCar`（动作层：经偏好门面 `LunioPreferences.setAppliedCarId` 写 `appliedCarId` + 失效车辆家族） |

切换 sheet 里的选中卡片同走 `applyCar`。

### 5.2 保养项目管理

#### 5.2.1 打开项目 sheet

车辆卡"项目" → `maintenance_items.dart:330 → showMaintenanceItemsSheet`（car 为空时管当前应用车辆）。sheet 项目列表 watch `providers.dart → maintenanceItemsForCarProvider`（**按车 family**，加载/竞态/缓存由 Riverpod 接管；`appliedCarMaintenanceItemsProvider` 也是它的派生），增删改经动作层失效车辆家族（含 family 整族失效）后列表自动重算，sheet 无本地刷新通道；重载中/重载失败保留旧列表（滚动位置不丢），失败时列表下方红条提示。

#### 5.2.2 各操作

| 操作 | 代码位置 | 数据变化 |
|---|---|---|
| 新增项目 | 卡片区"新增" → `:737 → showMaintenanceItemFormSheet`（表单：名称+里程/时间开关行+间隔，数字键盘；间隔正整数校验走 `MaintenanceRules.validateIntervals`，**与记录表单第二步共用**，文案经 `intervalProblemText` 生成、无项目名前缀）→ `shell_actions.dart → saveMaintenanceItem`（动作层，内部按 id 分流 `repository.saveMaintenanceItem`（lunio_repository.dart:214））→ 成功 toast"保养项目已保存" | `maintenance_items` +1 |
| 编辑项目 | 卡片"编辑" → 同上表单 → 同上动作层函数（`repository.updateMaintenanceItem`（:239）；停用态先过"至少一个启用"校验）→ 成功 toast"保养项目已保存" | 更新该行 |
| 启停项目 | 卡片"已启用/已禁用"按钮 → `:786 → toggleMaintenanceItem` → `shell_actions.dart → setMaintenanceItemEnabled`（动作层：`repository.setMaintenanceItemEnabled`（:278）+ 失效） | 更新 enabled |
| 删除项目 | 卡片"删除" → 确认框 → `:802 → deleteMaintenanceItem` → `shell_actions.dart → removeMaintenanceItem`（动作层：`repository.deleteMaintenanceItem`（:317，**有历史记录直接抛错**拒绝删除）+ 失效） | 删该行（或报错 toast） |

> "恢复默认"只存在于**添加向导草稿**内；已保存车辆没有该功能。

### 5.3 备份导出

我的页"备份数据" → `profile_page.dart → _exportBackup`（反馈薄壳）→ `shell_actions.dart → exportBackup`（动作层"备份与数据重置"分节）：

1. `backupRepository.exportBackupJson`——仓库内先 `exportBackupPayload`（4 张业务表 + 加油设置 + 加油记录 + 自定义检测点全量读（不含偏好/停车倒计时/油价缓存/目录/内置检测点），schemaVersion 固定 5（v2 条目含记录的项目费用 `itemCosts`，ADR 0010；v3 增加油记录数组 `fuelRecords`——条目为 ADR 0015 应付/实付结构 {carId, date, grade, unitPriceCents, payableCents, actualCents, volumeLiters, sync}，容积恢复时由实体按应付÷单价重算；v4 增自定义检测点数组 `diagnosticsProbes`——条目 {name, command, parseType, enabled, sync}、不带 id/catalogKey，段只导自定义项、内置八条不进备份（ADR 0021）；v5 给 cars 增 `totalTankCapacityLiters`，检测点条目增 `carId`/`refreshIntervalSeconds`/`header`（ADR 0021 修订节/0022））再 `BackupCodec().encode` 手写 JSON 序列化（编码收在 data 层，codec 不再出 data 层）；
2. `NativeFiles.exportJsonFile`（lib/core/platform/native_files.dart）——MethodChannel `lunio/native_files` → Android `MainActivity.kt`（ACTION_CREATE_DOCUMENT）/ iOS `SceneDelegate.swift`（临时文件+UIExporter）弹系统保存框，文件名 `lunio-backup-yyyyMMdd-HHmmss.json`（生成在动作层私有 `_backupFilename`）；
3. 返回值语义（动作层三函数统一）：`Future<bool>`——true=已保存 / false=用户取消保存框（静默，无 overlay）/ 失败异常穿透；成功"备份完成"与失败 toast 在页面薄壳。

### 5.4 恢复备份

我的页"恢复数据" → `profile_page.dart → _restoreBackup`（反馈薄壳）→ `shell_actions.dart → restoreBackupFromFile`（动作层；**确认框在动作层内弹**——deleteCar 同款破坏性例外）：

1. 确认框（明示"先清空本地车辆、保养项目、保养记录，再写入备份数据。**主题、通知等偏好设置会保留**"）；取消确认框/取消选文件静默返回 false、无 overlay；
2. `NativeFiles.pickJsonFile` 选文件 → `backupRepository.decodeBackupJson`（解码收在 data 层；版本∉{1,2,3,4,5} 抛 UnsupportedError；**v1–v4 备份兼容导入**——缺 `itemCosts` 字段等于项目费用全空（ADR 0010）、缺 `fuelRecords` 字段等于无加油记录（ADR 0014）、缺 `diagnosticsProbes` 字段等于无自定义检测点（ADR 0021）；v4 检测点无 carId 归第一辆车，v5 起带 carId/刷新间隔/header；纯增量缺失按空读入；**含旧结构加油条目的 v3 备份解码即拒**（ADR 0015）；
3. 协调器 `runBackupRestore`（`notification_coordinator.dart`）**guard.beginDataReset()**——先 bump() 通知同步代数（守卫模块 `notification_sync_guard.dart` 的 `notificationSyncGenerationProvider`，作废同步控制器在途任务）并**置写库中间态旗**（`isDataResetInFlight`，同步入口在此期间丢弃一切触发，见第 3 节）再执行恢复；
4. `backupRepository.restoreBackupPayload`——事务外**两层预校验**：引用完整性（`_validateBackupReferences`，含加油预测/加油记录的 carId 存在性）+ 业务规则（`_validateBackupBusinessRules`：逐条 `item.validate()` / `RecordRules.validateRecord` / 加油预测与加油记录实体 `validate()`，含项目费用金额非负且 itemId 在记录项目集合内；**末段做保养记录的同车同日查重**——跨行检查，表级唯一约束 {carId,date} 的业务前置检查、与手工录入 `_ensureRecordIsUnique` 同一条规则，真实导出的备份不可能触发（源库约束挡着），触发即文件被手工编辑过/外来，整文件拒绝；只查保养记录，加油记录无 {carId,date} 约束是 ADR 0014 有意设计；变异验证锁定）；**校验失败统一抛 typed `LunioErrorException(backupInvalidData)`**（ADR 0009 修订节），篡改备份直接拒绝且不碰库 → 单一大事务：`_clearRestorableDataInTransaction` **只清 7 张业务表（4 张主业务表 + 加油预测设置 + 加油记录 + 检测点，检测点内置八条随每车 bootstrap 重建、自定义项由备份 diagnosticsProbes 段按 carId 重映射重插，ADR 0021 修订节）+ 按前缀清提醒抑制键（snooze/ack），偏好整体保留** → cars→items→records→fuelPredictions→fuelRecords→diagnosticsProbes 逐行插入（id 全换新雪花 id，旧→新映射；检测点段按 carId 重映射到恢复后的新车辆 id，行 id 重新生成雪花；**项目费用按备份旧 itemId 查表、随关联行恢复，"材料/工时有值但项目费用为空"的旧备份条目由关联行 companion 内置 `RecordRules.normalizeItemCost` 按材料+工时补齐（写 seam 单点），恢复不把违规数据带进新库；加油预测/加油记录 carId 同表重映射**）→ 应用车辆指向第一辆；任何一行失败整体回滚（**事务边界经 `data/repositories/unique_constraint.dart` 的 `guardUniqueConstraint` 包裹**：撞唯一约束的驱动异常 `SqliteException(2067)` 翻译成 typed `uniqueConstraint`——进程内连接异常直接到达、生产后台 isolate 连接经 drift 远程协议包成 `DriftRemoteException`（remoteCause 才是 SqliteException）两种形态都认，ADR 0009 2026-10-01 修订节）；
5. 恢复成功后模板在**旗还举着时执行屏障重算**（`refreshProviders` 闭包）：`invalidateAllAppDataProviders` 全量失效 + 逐个 await 同步数据源清单（`notificationSyncSources`，与 `start()` 订阅同一份单一声明，2026-10-01 收编）内各数据源的新 future 全部落定（`notificationSettings` / 应用车辆数据束 `appliedCarBoard` / `parkingCountdown`——数据束落定即车/项目/记录/生效今天四上游全落定；单读失败不拦收尾）——屏障期间一切同步触发被入口早退丢弃，settle 时数据必然已收敛，"部分 provider 新、部分旧"的混合快照在结构上读不到；
6. 模板收尾：**guard.settleDataReset()**（finally：**再 bump 一次代数**作废写库期间启动的同步 + 关中间态旗；失败回滚同样执行）→ 取消旧数据残留的 8000/8900 系（停车 9001~9004 与 iOS 实时活动**都不动**——停车倒计时偏好保留且其通知/活动仍有效）；恢复失败（异常上抛）时不取消，旧通知原样保留；
7. 成功结局模板**强制补判一轮**（bump 守卫模块的显式同步信号 `notificationSyncSignalProvider`，同步控制器 `start()` 订阅它、收到即重跑一轮；2026-10-06 起取代"失效 `notificationSettingsProvider` 当信号"——补判通道与同步数据源清单解耦，调整清单不会顺手踢断补判）：屏障吞掉了窗口内全部重算触发，settle 后没有自然触发，系统通知重排与应用内弹窗检查由这一轮用收敛后的最终数据补跑；失败结局数据已回滚、快照与数据仍一致，不会出假弹窗也无需补判；
8. 失败分支（错误分类留页面薄壳，ADR 0009 修订节，2026-10-01 起全按类型分支）：**恢复预校验拒绝（typed backupInvalidData）→ 弹对话框给 throw 点具体原因**（同车同日重复=哪辆车哪天几条；实体校验失败=字段+原因；正文统一附"本次恢复未写入任何数据"）→ 驱动层唯一约束冲突（预校验拦不住的最后防线，恢复事务边界经 `guardUniqueConstraint` 包装成 typed `uniqueConstraint`）→ 按 kind 弹通用"本次恢复未写入任何数据"对话框 → 版本不支持（解码抛 `UnsupportedError`）→ 弹「不支持的备份文件」对话框（`backup_codec.decode` 约定文案，ADR 0005）→ 其他 → toast（`friendlyError` 同步收成纯类型识别，文本匹配缝已删）。

### 5.5 清空数据

我的页"清空数据" → `profile_page.dart → _clearAllData`（反馈薄壳）→ `shell_actions.dart → clearAllData`（动作层；**确认框在动作层内弹**，取消静默返回 false）→ 确认框（明示"默认车辆模型与默认保养项目目录会保留"）→ 协调器 `runAllDataClear`（`notification_coordinator.dart`：**guard.beginDataReset()**——先 bump() 通知同步代数 + 置写库中间态旗（见第 3 节）→ `backupRepository.clearAllData`（事务删 8 张表：4 张业务表 + 加油预测设置表 + 加油记录表 + 检测点表 + 偏好表，ADR 0014/0021）→ **guard.settleDataReset()** 收尾（再 bump + 关旗）→ **撤 iOS 实时活动** → 取消停车 9001~9004 与保养/里程 8000/8900 系系统通知——偏好已删，倒计时与通知开关都不复存在，残留通知与活动必须撤清；清库失败异常上抛、不撤不取消）→ **断开 App 级 OBD 连接**（偏好已删 = 使用模式回默认保养模式、设备记忆清空，连接不能留给无人消费的空转轮询，ADR 0027/0033）→ invalidate 全量（bootstrap 重灌车型目录；检测点种子在新增车辆时按车播种，清空后没有车、不再全局重灌）→ 成功 overlay"已清空数据"（失败 toast，反馈薄壳在 profile_page）。

### 5.6 通知设置

我的页"通知提醒" → `settings_notifications.dart → showNotificationSettingsSheet`：

1. `showLunioFormSheet` 的 `load` 预装载 `notificationSettingsProvider.future`（装载失败 friendlyError toast 且不开壳，杜绝 loading 期默认值覆盖真实设置；ADR 0016）；
2. 装载中协调器 `reconcileSystemEnabled`（`notification_coordinator.dart`）向系统查真实开关并回写偏好（不一致才写；查询失败回退偏好值，R14）；
3. 表单：系统通知状态行（只读）+ "系统设置"跳转（`NativeNotificationSettings` → 原生设置页，跳转后 sheet 关闭）+ 应用内通知开关 + 到期重复频率三段（每周/每 2 周/每月）；
4. 保存 → `shell_actions.dart → saveNotificationSettings`（动作层：先协调器 `reconcileSystemEnabled` 对账系统真值，再经偏好门面 `LunioPreferences.saveNotificationSettings`（**一个事务内批量写 3 个偏好 key**），协调器内部失效偏好缓存）→ 提交成功关 sheet + toast"设置已保存"（表单运行时统一收口，ADR 0016）→ 同步快照变化触发系统通知重排。

> 产品口径：保养到期提醒是 App 核心能力，**不提供用户关闭入口**（R5 确认；原 `maintenanceDueEnabled` 偏好已不存在，老库残留 key 无人读取）。

### 5.7 手动日期（开发者模式专属）

1. 开发者模式：版本 footer **连点 5 次** → `profile_page.dart → _handleVersionTap` → `shell_actions.dart → setDeveloperModeEnabled`（动作层：写 `developerModeEnabled`，关闭时**连带只清 `manualDateEnabled`/`manualDate`**——加油预测与车辆诊断已转正到设置页，不再受牵连，ADR 0028）；
2. "手动日期"行 → `settings_manual_date.dart → showManualDateSheet`：开关+日期（1990~今天+10 年）→ `shell_actions.dart → saveManualDate`（动作层：写 `manualDateEnabled`/`manualDate` + bump 偏好纪元（ADR 0017））→ 提交成功关 sheet + toast"手动日期已保存"（表单运行时统一收口，ADR 0016）→ **`effectiveTodayProvider`（providers.dart:275）重算**，所有提醒进度/表单默认日期/同步快照里的 today 全部按新日期。

### 5.8 主题切换

设置页"通用"分区的"主题模式"三段 → `settings_data.dart → ThemeModeSettingRow` → `shell_actions.dart → setThemeModePreference`（动作层）写偏好 `themeMode` → `themeModePreferenceProvider` 刷新 → `lunio_app.dart` MaterialApp.themeMode 生效（appRouter 单例保证不跳页）。入口：我的页"设置"行 → `/settings`（ADR 0028）。

### 5.8.1 使用模式（设置页，ADR 0033）

设置页"通用"分区第二行"使用模式"（在"通知提醒"行之后；`settings_page.dart → UsageModeSettingRow`，两段式分段控件复用 `LunioSegmentedControl`：保养模式 / 用车模式，默认保养模式）→ 切换经动作层 `shell_actions.dart → setUsageMode` 写偏好 `usageMode`（wire 值 `maintenance` / `driving`）+ bump 偏好纪元（ADR 0017）→ `usageModeProvider` 重算 → `AppShell` 底部导航立即重组。**从用车模式切回保养模式时**，动作层在偏好写入后若 App 级 OBD 连接仍在（任意相位）调用 `disconnectManually()` 释放会话与轮询，不能留下无人消费的空转连接（ADR 0027/0033）；**保养模式切到用车模式不自动连接、不触发扫描**，由用户点提醒页"连接OBD"或进诊断 tab 走原连接流程。旧偏好键 `diagnosticsEnabled` 不再写入，仅在 `usageMode` 缺失时一次性回退（`'true'`=用车模式，否则保养模式）；旧诊断开关行已从设置页删除，我的页"进入诊断页"行已删除（两种模式都不显示），车辆卡"检测点"按钮两种模式都保留。使用模式属本机偏好：不进备份、恢复备份保留当前模式、清空数据回默认保养模式。

底部导航：保养模式为「提醒 记录 [加油] 我的」，不显示本地插件；用车模式为「提醒 [本地插件…] 诊断 [加油] 我的」，本地插件按清单顺序插在提醒与诊断之间，加油仍由 `fuelPredictionEnabledProvider` 独立显隐。诊断 tab（`/diagnostics-tab`）在用车模式常驻、不依赖 OBD 连接相位（未连接/连接中/已连接/半连接/已断开都显示）；保养模式访问 `/diagnostics-tab`、用车模式访问 `/records`、或使用模式未就绪时访问这两条 tab 路由，壳层建帧后兜底回 `/reminders`。提醒页"连接OBD"按钮与油量水温信息卡仅用车模式显示（按钮还要求有设备记忆，卡片还要求全连接且两个探针有实时值）。

### 5.9 加油预测开关（设置页，ADR 0028）

设置页"功能开关"分区的"加油预测"开关行 → `settings_page.dart → _SettingsSwitchRow`，切换写偏好 `fuelPredictionEnabled`（动作层 `setFuelPredictionEnabled`）→ bump 偏好纪元 → **`fuelPredictionEnabledProvider`（providers.dart）重算**（ADR 0017） → `app_shell.dart` 底部导航实时插入/移除"加油"tab（无需重启 App）。开启 toast"已开启，底部新增加油入口"；不再挂开发者门控，正常模式可见；已填的加油数据保留。

### 5.10 车辆诊断（/diagnostics 三区页 + 检测点管理 + 调试终端，ADR 0028 转正）

"车辆诊断"独立开关与我的页"进入诊断页"入口行已删除（ADR 0033，修订 ADR 0028/0032）；诊断能力改由**使用模式**门控（见 5.8.1）：用车模式下底部常驻「诊断」tab（`/diagnostics-tab`，壳层渲染 `DiagnosticsPage(showBack: false)`，无返回键、带底部导航，不随连接相位显隐）；保养模式下不显示诊断 tab，也隐藏提醒页"连接OBD"按钮与油量水温信息卡。提醒页全连接信息卡整卡点击仍可 pushed 进入诊断页（`/diagnostics`，带返回键，ADR 0032）；从用车模式切回保养模式时动作层断开 App 级 OBD 连接（ADR 0027/0033）。原开关偏好 `diagnosticsEnabled` 仅作旧数据回退只读。进入诊断页（任意入口或诊断 tab）立即刷新一次数据：首帧后 `start()` + `requestImmediatePoll(manual: true)`。关闭开发者模式只清手动日期（ADR 0028），不影响使用模式。
页面三区（2026-11-17 重构，ADR 0029；2026-12-20 ADR 0032 半连接）：1) 连接状态条；2) 信息卡网格（检测点行列表已撤销，启用探针全员卡化）；3) 调试终端。**进入即刷新**：页面 initState 首帧后 `await _connection.start(); _connection.requestImmediatePoll(manual: true)`，从任意入口进入均立即刷新一次。**连接流程**（AT 序列 + ECU 握手 0100；有响应=「已连接」全连接绿色；无响应=「半连接」黄色，保留文案「适配器已连上，但 ECU 无响应（检查点火开关）」，不落「已断开」）。1) **连接状态条**：（未连接=黄/扫描中=黄/连接中=黄/已连接=绿/半连接=黄/已断开=红，`LunioStatusBadge` 语义三色）+ 说明文案；"已断开"追加错误文案；**整卡可点分派**：已连接或半连接=断开（`disconnectManually`）、已断开=重连（`start`）、未连接=start、扫描中/连接中无动作；行尾「重连」「断开」按钮已删；"未连接/扫描中"行尾是"选择设备"按钮、"已连接/半连接"行尾是立即刷新按钮（26 号，样式对齐提醒页信息卡）——点按 `disconnectManually`（controller 方法）释放会话（与离页断开同一 teardown 机制），落"未连接"相位（黄色"未连接适配器"+ "选择设备"按钮），不落红色"已断开"（手动断开不是异常）；设备记忆不清除，重进页面仍自动直连；连接中无行尾动作（拍板保持范围，不加取消）。连接生命周期归 **App 级** `DiagnosticsConnectionController`（ADR 0027：keepAlive provider `obdConnectionControllerProvider` 持有，提醒页快速连接与诊断页共享同一连接）：进页面 `start`（首帧后自动连接；已连接/连接中/扫描中守卫直接返回，App 级连接复用不重连）、**离开页面不断开**（dispose 只摘 UI 接缝、里程回调与作用域，轮询清单换回提醒页核心两条）、断开重连 = 丢弃旧会话新建实例；手动断开后会话置 null，迟到的断开事件不再改写相位（尝试代数 + 事件来源同一性守卫）；会话经 `obd_runtime.dart` 的会话工厂 provider 新建（**票 07 起默认装配 BLE 真链路 `BleObdTransport`，收目标设备标识；`--dart-define=LUNIO_OBD_MOCK=true` 整链回退 Mock 语料演示，模拟器视觉验收用**），连接级状态经 controller 的不可变 state（ChangeNotifier）传导到页面状态条。**连接流程（票 07，story 4/5/8）**：进页面自动连接与"重连"按钮走 `start`：读设备记忆偏好 `lastObdDeviceId` → 命中直连（状态条"连接中"）；无记忆 → `openScan`（先过适配器门禁 `ObdScanner.ensureReady`，门禁失败状态条按 `BleObdTransportException.statusCopy` 渲染文案、不落扫描）→ 自动开**扫描选择 sheet**（`ble_scan_sheet.dart`，**纯渲染器**：按 controller `state.scan` 渲染 entries/连接中行/提示，点选回 `pickDevice`；扫描启动/停止、失败回填与恢复扫描归 controller；**广播名为空的设备不进列表**（2026-11-15 拍板反转 story 5「全部显示防误伤」，过滤在扫描器数据源 `mergeScanEntries` 合并函数）、**行序首见定序**（位置在首次发现时定死，信号数字 ≤1Hz 刷新、不驱动排序；新设备按当下强度插入，同日拍板治行序乱跳）、点选行显"连接中…"；列表 `padding: EdgeInsets.zero` 去安全区垫入、空态占位紧凑上下 24dp）；直连失败（设备未扫到/建链失败）也自动落扫描 sheet；扫描点选走 `pickDevice` → controller 建链；"选择设备"按钮直接走 `openScan`（同一门禁检查后开 sheet）。蓝牙权限拒绝/蓝牙未开/不支持不落扫描，状态条渲染明确文案（story 8）；Android 的 `adapterState` 查询不申请运行时权限（权限在 `startScan`/`connect` 时请求，拒绝以平台异常返回），`ble_obd_platform_errors.dart` 按消息识别并统一归 `permissionDenied`（错误分类与状态条文案在 `ble_obd_errors.dart`），扫描启动时的门禁失败经 controller 关 sheet、状态条渲染文案。**扫描点选连接成功即写记忆**（App 级连接装配的 rememberDevice 接缝，`obd_runtime.dart`：写偏好 `lastObdDeviceId` + bump 偏好纪元，`lastObdDeviceIdProvider` 重算——提醒页「连接OBD」按钮即时出现），sheet 关闭、下次进页直连；点选失败行回可点态 + 失败文案进 sheet 顶部提示 + 恢复扫描（sheet 不关）；**连接中关闭 sheet = 取消本次连接**（controller 作废尝试代数、会话 dispose 收尾，页面回未连接，迟到失败不改写相位）。BLE 链路（ADR 0024 接缝）：`ble_obd_link.dart` 的 `BleObdScanner`/`BleObdTransport` 执行适配器门禁（支持/授权/开关三查）→ 定向扫描定位设备（按标识过滤，8 秒窗口）→ 建链（15 秒窗口）→ 发现服务 18F0/订阅通知 2AF0/写入 2AF1（带响应写）→ 断连监视（connectionState 断连 → 字节流 error → 会话链路丢失分支）；插件调用与 License.nonprofit/带响应写等细节在 `ble_obd_radio.dart`（`FlutterBluePlusObdRadio`），状态机不 import flutter_blue_plus；建链/释放竞态经每个 await 后的释放旗复检收尾（迟到连接与订阅当场清理）。
**第二区 · 信息卡网格**（2026-11-17 重构，ADR 0029 + 2026-11-18 修订节二：CVT 油温卡替换燃油修正卡）：内置启用探针各对一张固定卡（油量 | 水温 / 电压 | CVT 油温，两列网格、IntrinsicHeight 等高；燃油修正探针保留轮询但卡撤下——读数暂无展示位，调试终端可看），启用的自定义探针追加通用卡（名称+大字+时间；odometer 探针的"更新里程"确认式入口已取消，2026-11-18 ADR 0026 修订节）。卡 = 标题行（名称 + 右端最后更新时间 `formatReadingTime`）+ 大字值行，固定两段、无小字状态行（用户拍板：状态全靠色档）。染色口径（2026-11-18 五段拍板「最佳=绿、向外浮动黄、再浮动红」）：水温 <50 红（冷启动磨损窗口）/ 50-80 黄（升温中）/ 80-100 绿（最佳；一般汽油机最佳 85-95、本田 L15 共识 88-100、本车实测 86/95℃）/ 100-105 黄（风扇启动区间缓冲）/ >105 红；**CVT 油温** <60 红 / 60-75 黄 / 75-95 绿（最佳润滑区间 70-90）/ 95-115 黄 / >115 红（过热保护 ~120 之前；11-19 实测：冷车 12℃ 红档≈环温、怠速 69-76℃ 黄档、热车行驶后 91℃ 绿档——冷车裁决 session-20261119-072446.jsonl）；电压（`0142` ECM 模块电压口径，2026-11-20 换源；此前 ATRV 在 OBD 口取样、系统性低约 0.8V）<11.5 红 / 11.5~15.5 绿 / >15.5 红（上界 2026-11-21 由 14.8 上调，实测冷车高充 15.19~15.30）；燃油修正按 LTFT ±10 绿 / ±10~15 黄 / 超 ±15 红（**卡已撤下**，探针保留轮询，口径留档）；油量卡不染色；油量百分比经 ADR 0031 满箱标定（原始字节 238→100%、2026-12-17 临时零点 6.26→0%，卡片/落库/同步/会话日志 `v` 同源，原始帧 `raw` 不变）。染色实现以 readingFor 快照取值（2026-11-19 修订：回退场景从 display 文本解析数值兜底染色——`DiagnosticsRules.parseDisplayNumber`，修「进程重开回黑」；解析失败不染）；染色纯函数在 `domain/rules/diagnostics_rules.dart`。读数覆盖语义（2026-11-17 拍板）：实时有值优先、实时无数据不遮蔽持久化最后值（显旧值+旧时间戳），从未有过有效值才灰态"无数据"。最后读数持久化（2026-11-15，ADR 0021 修订节）：每个有效读数写一次库（`saveProbeReading` 只 UPDATE 最后读数三列、不盖同步章；无数据不写不覆盖），重进页面显上次有效值。ECU 里程同步（ADR 0026 修订节）：App 级回调常驻、只增不减守卫下沉到仓库条件 UPDATE（2026-11-18 深审 TOCTOU 修复），开关唯一控制。
**检测点表单（增改删，票 06）**：入口 = 检测点管理 sheet 顶部"新增"或卡片"编辑"（删除在卡片"删除"，见 5.10.1）。表单走表单 sheet 运行时统一出口（ADR 0016 `showLunioFormSheetNoLoad`：装载/守卫/pop/toast/键盘 inset 统一时序；副标题注明"仅用于读取类指令"——spec 拍板不做指令白名单，格式校验替代语义白名单）。字段 = 名称（必填）+ 指令原文（必填、**归一后仅 ASCII 字母与数字**；helper 示例"如 012F、ATRV，仅字母与数字"）+ 刷新间隔（秒，默认 60，范围 5–3600，ADR 0023；2026-11-21 起）+ 解析类型（14 项胶囊单选，枚举 label；**新增默认原始 hex**，story 24 兜底；"必选"由分段结构保证）+ 顶部"推荐模板"6 项（转速/车速/进气压力/节气门/发动机负荷/控制模块电压；01A6 已升内置从模板移除；`010F` 本车不支持，模板用支持的 `010B`；氧传感器系拍板不加，燃油修正 2026-11-17 转正为内置探针——评估见 docs/car_obd_link/docs/全量采集分析-2026-11-16.md）。**表单决策体收 plain-Dart 控制器 `probe_form_controller.dart → ProbeFormController`（FuelRecordFormController 先例）：名称 trim、指令归一（normalizeObdCommand 与解析模块同一份实现，大写+去全部空白，落库即发送文本；会话发送侧再规整一次是幂等兜底）、校验阶梯与中文行内错误、提交载荷构造（id/enabled/catalogKey 编辑守恒、sync 按新增/编辑取 pendingCreate/pendingUpdate），单测 `test/features/probe_form_controller_test.dart`（11 用例，含刷新间隔校验与模板回填）；表单 widget 只渲染字段与转发事件。**保存 → `shell_actions.dart → saveDiagnosticsProbe`（按 id 分派新增/编辑 → 逐出该车 family → 等重算落地再返回，列表即时可见）；编辑态删除 → 管理卡片"删除"（`probe_management_sheet.dart`，确认框"删除检测点"）→ `removeDiagnosticsProbe` → toast"检测点已删除"；保存成功 toast"检测点已保存"。校验失败行内错误文案、不弹窗。删除后重启不复活：种子对账不碰自定义行（test/data/diagnostics_probe_test.dart 已锁）。
页面测试 `test/widget/diagnostics_test.dart`（30 用例，2026-12-20 增半连接与电压双源：0100 无响应→半连接、只轮询 ATRV/适配器级、依赖 ECU 检测点旧值「上次读数」/无值「需 ECU」、电压卡 0142↔ATRV 切源与角标清除；2026-12-21 ADR 0033 增使用模式口径适配：诊断页作为用车模式底部 tab 进入、用车模式切回保养模式断开 App 级连接并隐藏入口；另含三区状态机（状态序列/油量卡无升数/无数据灰态/冷车红档染色/离页不断开[ADR 0027]/调试终端/一键检测接线）+ ECU 里程同步（守卫两路/静默写/管理 sheet 开关）+ ECU 油量同步（开关开写库/开关关不写，ADR 0030）+ 表单与管理 sheet（含 sheet 内启停下一轮生效）+ BLE 连接流程 5 + 最后读数持久化（重进显读数/有效值写不覆盖/实时无数据不遮蔽持久化最后值））与 `test/features/diagnostics_connection_controller_test.dart`（31 用例：直连与相位 8 + 扫描点选 6 + 最后读数 4（ADR 0027）+ 会话日志收尾 3 + 油量门限 4（2026-11-21）；原 widget 的 10 个决策与竞态用例迁此）与门闩夹具 `test/helpers/diagnostics_fixture.dart`（chunkGate/timeGate 双 completer 门闩控字节到达与会话定时 + FakeObdScanner 假扫描器（gateError/startError 模拟门禁与扫描失败，`emit` 走真扫描器同一合并函数 `mergeScanEntries` 保持契约镜像、start 复位定序）+ 建链即抛传输层桩，零真实定时器）。诊断页在用车模式下是带壳 tab（无返回键、底部导航常驻，ADR 0033），经 `/diagnostics-tab` 进入；仍保留 pushed 子页形态（默认转场 builder、页面自供 Scaffold、返回键在 LunioTopBar leading 位）供提醒页全连接信息卡整卡点击进入。路由常驻；默认保养模式下没有入口能进入诊断页，需先在设置页切到用车模式。关闭开发者模式只清手动日期，不影响使用模式（ADR 0028/0033）。**真机验收清单（票 07，模拟器无蓝牙）**：① 首次进诊断页 → 系统蓝牙权限弹窗 → 允许 → 扫描 sheet 出现设备列表 → 点选适配器 → 连接成功且重进页面自动直连（记忆生效）；② 油量/水温/电压/CVT 油温卡轮询值刷新 + 卡右上时间戳走动（冷车水温显红档）；③ 连接中拔掉适配器 → 状态条"已断开"+文案 + "重连"按钮 → 点重连恢复；④ 权限拒绝路径：系统设置关掉 Lunio 蓝牙权限 → 进页 → 状态条"蓝牙权限未授权"文案、不弹扫描；⑤ 蓝牙未开：控制中心关蓝牙 → 状态条"蓝牙未开启"文案；⑥ 离开页面 → 连接保持（ADR 0027：轮询换回提醒页核心两条，适配器指示灯不灭）；⑦ 已连接点「断开」→ 落"未连接适配器"相位 + "选择设备"按钮，重进页面仍自动直连（记忆未清）；⑧ 扫描 sheet：无名广播设备不出现在列表、提示行与首卡/空态占位无大段留白（2026-11-15 视觉复验）；⑨ 读数持久化：连上读到值后离页重进 → 信息卡显最后读数及时刻（今天 `HH:mm:ss`）；隔天重进 → 时刻带日期 `M/d HH:mm:ss`（2026-11-15 视觉复验）；⑩ 扫描顺序稳定：扫描期间行序不随信号抖动乱跳，信号数字照常走动，新设备出现时按强度插入一次、此后不动（2026-11-15 视觉复验）。

### 5.10.1 检测点管理、刷新规则与调试终端（2026-11-15）

- **每车一套检测点**（ADR 0021 修订节）：`diagnostics_probes` 挂 `car_id`；切车/删车随车变化，删车事务级联；`diagnosticsProbesProvider` 是按车 family；新增车辆时按车播种八条内置（`createCar` 动作收尾）：油量/水温/电压/两条燃油修正/**CVT 油温 222301（2026-11-18 实测转正）**/**里程表 01A6（2026-11-18 升内置，ADR 0026 修订节）**/**适配器电压 ATRV（2026-12-20 ADR 0032，半连接电压卡数据源）**；播种失败不阻断建车（车已入库，异常就地吞掉，种子由 bootstrap 按车补缺失兜底），水温 0105 存量迁移口径不变，bootstrap 不纠偏用户编辑。
- **检测点管理 sheet**：入口（2026-11-17 起，ADR 0029）在我的页车辆卡"检测点"按钮（"项目"后，按钮行改 Wrap 允许换行；锚定该车进 sheet）→ `probe_management_sheet.dart`；顶部"新增"、卡片 = 名称 + "每 N 秒刷新 · 解析类型" + 编辑/启停/删除；内置卡片"内置"标签、无删除；自定义可增改删；删除确认"删除检测点"。**「ECU 自动同步」开关行（ADR 0026 + 2026-11-18 修订节 + ADR 0030）**：页面级行开关，开 = **任何连接状态下**（提醒页背景三条含油量/水温/里程表、诊断页全量）两条静默写回——读到更大 ECU 里程写入车辆里程（App 级回调常驻，确认式入口已取消）；门限放行的、经 ADR 0031 满箱标定后的可用油量百分比四舍五入写入当前应用车的加油页剩余油量（ADR 0030/0031）。关（默认）= 两者都不写；偏好 `obdOdometerAutoSync`（键名沿用）不进备份，不随开发者模式连带（ADR 0028：关闭开发者模式只清手动日期）。
- **刷新规则**：每个检测点自己的 `refresh_interval_seconds`（默认 60，范围 5–3600，ADR 0023；2026-11-21 起 10→60，存量 10/30 秒由 v6→v7 迁移一次性改写）；`Elm327Session` 按 1 秒拍倒计时调度；已连接时状态条行尾刷新图标 → `requestImmediatePoll` 立即轮询全部启用项；**App 回前台（resumed）自动触发一次立即轮询**（2026-11-19 拍板，未连接静默）；调试原始命令/一键检测懒暂停轮询（命令返回/整段结束恢复）。
- **会话日志（2026-11-18 拍板）**：单次 OBD 连接的轮询读数记录为 JSONL 文件（App 文档目录 `obd_sessions/`，命名 `session-<日期时分秒>.jsonl`），值与无数据都记，一键检测整段日志追加进当次会话文件；保留策略 = 7 天 + 50 个文件双上限、超限删最旧（清理时机 = 每次新建会话时顺带清理，2026-11-18 深审统一口径）；入口 = 调试终端展开区"会话日志"行 → 列表 sheet（名称/条数/大小 + 导出/删除，导出复用备份导出的原生文件保存桥）；模块 `obd_session_log.dart`（store/recorder/生产 sink 三件）+ 列表 sheet `obd_session_log_sheet.dart`，controller 接缝 `sessionLogSink`（connected 起、读数追加、断开收尾）。
- **调试终端**：诊断页底部"调试"卡（`debug_panel.dart`）→ 展开 → "会话日志"入口行 + 自由命令（如 `0105`、`ATSH DA 60 F1`、`227029`）+ 发送；**懒暂停（2026-11-19 拍板，调试模式开关已删）**：发命令前暂停自动轮询、命令返回/失败即恢复；一键检测整段结束才恢复，完成态 = 按钮 busy + 日志尾"—— 一键检测完成 ——"行 + 成功 toast，日志区"清空"按钮与"复制日志"同排；"一键检测"（2026-11-16 精简起家；2026-11-17 快照 11 项；**2026-11-18 信息卡内置去重 + 私有候选段扩展**）发约 23 条命令约 5 秒：`ATI/ATDPN/ATRV` + 6 张位图（`0100–01A0`）+ **快照集 ∩ 本车位图支持集**（5 项标准 PID = 推荐模板减去内置轮询指令；内置八条 012F/0167/0142/0106/0107/222301/01A6/ATRV 已实时轮询不重复采，契约测试 `obd_snapshot_contract_test.dart` 对账）+ DTC `03/07/0A` + **私有 DID 两段只读**（仪表 DA60F1：`227029` 油量标定 / `22702A` 续航候选 / 227028 车外温度 / `227022` 里程表车速（`227060` 恒回 NRC 31，2026-11-21 撤除）；TCM DA1EF1：`222301` **已转正内置卡**；ECM 机油温度候选 `222666`/`22261A`/`22262A` 本车恒回 NRC 31，2026-11-20 起撤除）；09xx 车辆信息、06xx 排放、126 条私有 DID 清单已裁（需要时从 git 历史恢复），日志带时间戳与原始行、可复制；退出调试恢复 `ATSH DB 33 F1` 并重启轮询。run 协议归 `obd_verification_run.dart`（顶层 `runObdVerification`：命令序列 / 默认头恢复 / 日志组装；单条超时继续、链路失败中止，中止行在恢复尝试之后；日志格式是交付契约）。私有 DID 中 222301 已转正进正常轮询（内置卡，`ATSH DA1EF1` header 由轮询链路按需切换，2026-11-18 深审修复）；其余只验证（header 切换/多帧重组能力已在会话层实现，验证通过即可卡片化）。
- **车辆字段/油量**：车辆表单"油箱容积"改为"加满可加油量"，新增"油箱总容积"（ADR 0022）；加油页继续用加满可加油量，不改；诊断油量卡只显 012F 标定后的可用百分比、保留整数（2026-11-17 起可用/估算总展示已撤，2026-11-18 拍板取整；ADR 0031 满箱标定：原始 238→100%、2026-12-17 临时零点 6.26→0%，解析 percent 保留标定后的精度；`227029` 仍不接卡片）。
- 测试：`test/widget/diagnostics_test.dart` 30 用例（信息卡三态/半连接角标与电压双源/冷车红档、使用模式 tab 常驻与切回保养断连、调试终端、一键检测接线、管理 sheet 增改删、内置八条可编辑不可删、刷新间隔、无数据灰态、ECU 里程同步、ECU 油量同步）；`diagnostics_connection_controller_test.dart` 31 用例；`probe_form_controller_test.dart` 11 用例；`obd_verification_test.dart` 6 用例（位图解码、快照集 ∩ 位图过滤、私有 DID 组精简口径）+ `obd_snapshot_contract_test.dart` 3 用例（快照集单一来源对账）+ `obd_verification_run_test.dart` 6 用例（run 协议：格式逐字、超时继续、链路失败中止、恢复头与中止行时序）；`elm327_session_test.dart` 手动刷新/暂停原始命令；迁移/备份 v6/v5 用例。

### 5.11 加油页（/fuel，加油预测开关打开时可见）

页面：`fuel/fuel_page.dart → FuelPreviewPage`，**标题与底部导航同名"加油"**（开关叫"加油预测"，与使用模式相互独立，加油记录流水见 ADR 0014）。当前可见**三张卡**：油价卡 → 加满预估卡 → 加油记录卡（**加油记录卡为 ADR 0015 应付/实付模型**）。数据规则（词汇表 GLOSSARY.md / ADR 0001 / ADR 0002 / ADR 0006 / ADR 0015）：

1. **油价卡**：手填价优先于数据源价；"刷新" → `FuelPriceController.manualRefresh`（失败保留旧数据并 toast）；**价格行右侧动作按钮按状态切换（同一位置同一个按钮；价格文字与"— 元/升"占位价纯展示不可点）**：无手填价显示"手填"（主动作样式，唯一编辑入口）→ 点了 `showLunioFormSheet → _ManualPriceForm` 编辑油价（**输入框每次留空，不预填**；留空提交按校验错误"请输入价格"处理；装载/pop/toast 时序归表单运行时，ADR 0016），保存走 `shell_actions.dart → saveFuelManualPrice`（动作层：写 `fuelManualPrices` 偏好（按"省+油品"组合，`setFuelManualPrice`）+ bump 偏好纪元，ADR 0017）+ toast"手填油价已保存"；有手填价显示"重置"（弱化样式；**改手填价须先重置再重新手填**）→ 重置同样走动作层 `shell_actions.dart → saveFuelManualPrice`（pricePerLiter 传 null 删该组合键恢复数据源价 + bump 偏好纪元，ADR 0017）+ toast"已恢复数据源价"；**没拉到数据（无缓存/拉取失败/该省该油品无报价）时显示"— 元/升"占位价 + "暂无数据"胶囊，编辑同样走"手填"按钮**（油价获取中的加载态无按钮，不可点）。数据源是 `QiyouJiaFuelPriceSource`（qiyoujiage 网页宽松解析，**按当前省份抓详情页** `/hubei.shtml` 等，一次一省 + 调价预告，见 ADR 0006/0011；`fuelPriceSourceProvider` 在 `fuel/fuel_prices.dart`，注入可换源）。自动更新：AppShell/加油页 watch `fuelPriceControllerProvider`（`fuel/fuel_prices.dart`，缓存优先/新鲜期/换省守卫/自动拉取的编排都在它的 build），缓存距上次拉取 ≥10 个自然日或无缓存时静默拉取（缓存是**单省价表**：换省后缓存省份不匹配 → 油价卡按"暂无数据"展示、**不自动拉取，点"刷新"再拉新省**；价格里的省份守卫保证旧省缓存不透出），失败退回旧缓存。站点改版解析不到油价主体时抛 `FuelSourceException` → 控制器退回旧缓存；网络层已对字节流显式按 UTF-8 解码（该站响应头不带 charset），明文 http 在 iOS 走 ATS 例外域、Android 9+ 走 network security config 只对该域放行（见 ADR 0006）。
2. **预估下次油价块**（油价卡内，价格行下方）：标题"预估下次油价"（与"当前油价"同字号）；数值 = 生效价（手填优先）+ 调价预告变动中值（`FuelRules.predictedPricePerLiter`，先取整到分），价格旁带**涨跌箭头**（`Icons.trending_up`/`trending_down`，方向取预告 `trend`，与预估价的正负号同源；**红涨绿跌**复用语义 token：涨 `tokens.danger`、跌 `tokens.success`，见 DESIGN.md），右侧日期胶囊"X月X日调价"；展示样式与价格行一致（`_TagPill` 复用）。无预告/无基准价时显示"暂无调价预测"占位（无箭头），不算错误。**过期预告按无预告同占位**（调价日早于当前应用日期 `effectiveTodayProvider` 即过期，调价日当天仍有效；无年份预告按"离今天最近的同月日"定年，判定在 `FuelRules.isForecastExpired`，过滤统一走 `fuel/fuel_prices.dart → effectiveFuelForecastProvider`，ADR 0011）。
3. **省份/油品编辑**（并入油价卡，无独立设置区）：副标题"湖北 · 92#"两段各自可点（`_SettingHotspot`）→ 弹对应选择 sheet，单选即写偏好并关 sheet。省份用列表（`_SheetOptionList`，领域清单 `fuelProvinces` 31 项限高 320 可滚动、打开时定位到当前项；清单归属见 ADR 0001 附注）；油品固定 4 项，用一行胶囊单选（`_GradeChip`，sheet 贴内容收缩、无滚动无留白）。省份写 `fuelProvince`（默认湖北，偏好门面兜底），油品写 `fuelGrade`（默认 92#），写完 bump 偏好纪元（ADR 0017，偏好派生 provider 自动重算）。
4. **加满预估卡（滚动定档）**：表头五列"档位 / 当前油量 / 可加油量 / 加满价格 / 调价后价格"（`_TierHeaderRow`，列宽比例与 `_TierRow` 一致）。全量档位列表（`FuelRules.allTierPercents`，100%→0% 每 2% 一档共 51 档），窗口可见 5 档、整表上下滚动，滚动窗口三明治（定 5 行高视口、**右侧 3dp 滚动条、滑动时才显示拇指**、拇指让位缩进）2026-10-01 起收编为共享组件 `shared/scroll_window.dart → LunioSnapScrollWindow`（加油记录卡同用；费用统计图表横向是独立副本、仅滚动条样式常量引用组件同一份；本处多传底部让位让 0% 档滚到第一行；表头右缩进引用组件同一份 `thumbInset` 常量、列对齐不受影响）；`RowSnapScrollPhysics`（`shared/scroll_snap.dart` 共享，组件内部按行高组装、统计图表直接用）吸附整行边界（**按父物理自然弹道投射停点再取最近整行**，照搬官方 `FixedExtentScrollPhysics` 模式——快速甩动可连滚多档、慢速就近弹回，停点严格对齐整行），`ScrollEnd` 后第一行档位 = 剩余油量，经动作层 `shell_actions.dart → saveFuelBaseline`（ADR 0007）写 `fuel_predictions`——仓库 `saveFuelPrediction` 同值 no-op（返回 false 即不失效 `appliedCarFuelPredictionProvider`），失败 toast「油量保存失败，请重试」留在本卡（默认 50%，初始定位不落库；无存档时停稳含 50% 也物化一行，见 ADR 0002 更新节）；进入页面定位到已存档位在第一行；卡片 key 只挂车 id（换车 → State 重建按新车档位定位），已存档位的异步变化（换车后旧值→真值、恢复备份、error→data）由 `fuel_tier_list_controller.dart → FuelTierListController.onSavedPercentChanged` 静默重定位（2026-10-01 起定档/重定位决策收编在该 plain-Dart 控制器：三向换算、停稳落库、重定位守卫，`fuel_page.dart` 的 widget 只转发滚动事件并渲染，单测 `test/features/fuel_tier_list_controller_test.dart`；此前决策写在 State 的 `didUpdateWidget`/换算函数里）——与当前第一行相同不动作（自己停稳写库的回读）、拖动/惯性中不抢位置（2026-10-01 修复连续滚动：此前 key 挂"车id:档位"，每次停稳写库回读后 key 变化销毁重建整个列表，第二次拖动手势随旧元素解散、被外层页面抢走）。右上角返回图标（置灰条件：已停在 50%）→ `animateTo` 滚回 50% 在第一行，停稳后写库。当前油量 = 档位/100 × 容积（`FuelRules.litersInTank`）；可加油量 =（100−档位）/100 × 容积（`FuelRules.litersToFill`）；加满价格 = 可加油量 × 生效价（`FuelRules.fullTankCostCents`，分存储）；调价后价格 = 可加油量 × 预估价（`fuel_prices.dart → predictedFuelPriceProvider`，无预告时显示"—"）；第一行档位文字主色高亮（无整行底色）、无"（当前）"文字。**OBD 油量同步（ADR 0030，2026-11-21）**：同一张表的第二写源——「ECU 自动同步」开关开且连接时，门限放行的仪表油量（3 拍窗口、极差 ≤5、同侧取中位数）四舍五入后写库（App 级回调在 `obd_runtime.dart`，动作层 `shell_actions.dart → syncFuelPercentFromEcu`），档位卡经 `onSavedPercentChanged` 静默重定位；只认内置 `probe:fuelLevel` 与当前应用车；后写者胜（手动档位最多维持到下一次放行读数）；升数口径仍按 40.487 L（ADR 0022）；百分比与可用容积的换算 2026-12-08 已按 ADR 0031 满箱标定修正（满箱 100%）。
5. **加满可加油量入口在车辆管理**：添加/编辑车辆表单填写（选填，见 5.1.1/5.1.2）；未填时加满预估卡显示引导"先在'我的 → 车辆管理'里填写加满可加油量，才能估算加满金额"，不显示金额列表（ADR 0022：字段语义是 0% 到跳枪的可用容积）。
6. **加油记录卡**（`fuel/fuel_records_card.dart → FuelRecordsCard`，ADR 0015）：
   - **摘要行**：`累计加油 ¥x · n 笔`，金额口径 = 实付优先、没填取应付（`FuelRecord.effectiveCostCents`）。
   - **记录行**：日期（ISO 紧凑形态）· 油品（92# 等）+ 金额（实付优先）；下行 `¥x.xx/升`，实付低于应付时带"省 ¥x"小字（实付 ≥ 应付不算省）。**行点按进编辑**（无冗余编辑图标）。列表倒序（最近优先）；超过 **5** 条收进固定 5 行高的**卡内滚动窗口**（2026-10-01 起与加满预估档位列表共用共享组件 `shared/scroll_window.dart → LunioSnapScrollWindow`：右侧 3dp 滚动条、滑动时才显示拇指、内容右缩进给拇指让位——右对齐金额不与滚动条重叠、滚动停稳**吸附整行**（`RowSnapScrollPhysics` 纯手势对齐不记录）；无展开/收起按钮）；不超过 5 条按实际行数自然排布、无滚动条；空态一行文案"还没有加油记录，点「记一笔」开始记录"。
   - **记一笔/编辑表单**（`showFuelRecordFormSheet`，新增与编辑共用一个 sheet）：五项字段——加油日期（`showSimpleDatePicker`，**上路日期起、上限今天，不能选未来**（与保养记录同规则）；**无同日查重**——同车同日多箱合法）+ 油品（一行胶囊 92#/95#/98#/0#，**默认 92#**）+ 单价（`LunioNumberField` 元/升两位小数；**新增态且表单油品 = 油价卡油品时预填生效价**（手填价 > 数据源价，`showFuelRecordFormSheet` 里读 `effectiveFuelPriceProvider`），只在开表单时生效一次、切油品不重算，可改）+ 应付金额（必填，元两位小数）→ **箭头按钮（Icons.east，tooltip"同应付"）** → 实付金额（**选填**，点箭头一键回填应付值；留空 = 无优惠存 null）。校验：单价/应付必须大于 0、实付填了必须非负。**表单决策体（字段态、回填优先级、预填一次性语义、快捷回填守卫、校验与提交载荷构造）收在 `fuel/fuel_record_form_controller.dart → FuelRecordFormController`（plain-Dart，日期选择器实现经 `FuelRecordFormUi` 注入、日期边界由控制器算好传入，单测 `test/features/fuel_record_form_controller_test.dart`）；表单 widget 只渲染字段、注入选择器实现并转发事件（同 5.4 RecordFormController 口径）。**保存提交生命周期走表单运行时把手 `FormSheetHandle`（ADR 0016）→ `shell_actions.dart → saveFuelRecord`（动作层按 id 分新增/编辑 + 整族失效，ADR 0007）→ toast"加油记录已保存"。容积 = 应付÷单价由实体构造时算好落库**预留**，页面任何地方不展示。
   - **删除**：只在编辑态出现（表单底部 danger 按钮）→ 确认框"删除加油记录"（确认框在调用方弹，动作经动作层 `removeFuelRecord`）→ toast"加油记录已删除"。
   - **不联动**：保存加油记录**不更新**车辆当前里程（保养记录是常规写源，ECU 里程同步是第二写源，ADR 0026）；加油记录不进保养费用统计（统计页另立加油费用卡，见 4.5）。加油记录不含里程/是否加满，没有油耗口径。

---

### 5.12 设置页（/settings，ADR 0028；2026-12-21 ADR 0033 增使用模式）

我的页"设置"行尾"查看" → `settings_page.dart → SettingsPage`（pushed 子页，形态同费用统计页：默认转场、自供 Scaffold、返回键在 LunioTopBar leading 位）。

| 分区 | 行 | 行为 |
|---|---|---|
| 通用 | 通知提醒 | 行尾"设置" → `showNotificationSettingsSheet`（sheet 形态不变，见 5.6） |
| 通用 | 使用模式 | 行内两段分段控件（保养模式 / 用车模式，见 5.8.1）；切换即持久化并重组底部导航，切回保养模式时断开 App 级 OBD 连接（ADR 0033） |
| 通用 | 主题模式 | 行内三段即改（见 5.8） |
| 功能开关 | 加油预测 | 行内开关即改（见 5.9）；开启 toast"已开启，底部新增加油入口" |

> 我的页「数据与工具」区行序（ADR 0028；2026-12-21 ADR 0033 删「进入诊断页」行）：设置、备份数据（行尾"备份"，原"导出"）、恢复数据、清空数据、手动日期（开发者模式专属）；诊断页入口已收进用车模式的底部「诊断」tab，车辆卡「检测点」按钮两种模式都保留；费用统计行已删（记录页头部汇总行是既有入口）。

> 本地插件入口（ADR 0033/0034）：安装包嵌入本地插件清单（`local_plugins.json`）时，仅用车模式的底部导航在「提醒」与「诊断」之间按清单顺序追加全部插件 tab（如 HCC），保养模式不显示；未嵌入时无变化，设置页不再列插件入口。嵌入插件（框架同时导出嵌入符号，`list.embedded=true`）点击后在底栏上方内容区以平台视图 `lunio/local_plugin_view` 渲染，底栏常驻；切换其他 tab 隐藏 HCC 页面（原生可见性置 0），再次点 HCC 复用同一控制器（可见性置 1），切 tab 不停止投屏。隐藏时插件收到启动/诊断 URL 或 App Intent，先保存待执行命令再通过宿主 `requestActivate` 请求切回 HCC tab；宿主经原生→Dart `activate` 事件让 AppShell 跳 `/local-plugin?id=…`（用车模式才接受；保养模式拒绝且插件清掉启动命令，不弹全屏、不切 tab）。`stop` 始终可清理，不请求激活。没有嵌入符号的旧式插件仍经 `LocalPlugins.open` 全屏打开，行为不变。AppShell 启动/模式变化时同步 `LocalPlugins.configure(driving:)`；宿主在 `configure` 时为主线程所有嵌入插件预创建控制器，以覆盖冷启动 URL/Intent。本地插件由构建阶段从 Git 忽略的 `ios/LocalPlugins/<id>/` 目录嵌入（每插件含 `manifest.json`、`Frameworks/`、`Resources/` 与可选 `Info.plist` 片段）；插件系统声明（权限、URL scheme、后台模式等）由本地插件脚本在 enable 时合并进源码 `ios/Runner/Info.plist`、disable 时按备份精确还原（加载后被手工改过则拒绝覆盖），构建阶段不处理 Info.plist；卸载插件后下一次构建自动清理 App 产物里嵌入的框架与资源。冷启动 URL 属于本地插件 scheme 时，`LocalPluginSceneBridge` 会先向 Flutter 认领本次连接，Flutter 不再把插件链接当页面路由；`lunio:///reminders` 小组件深链仍由 Flutter 处理。iOS 侧实现：`ios/Runner/LocalPluginHost.swift`（嵌入运行时/平台视图/激活回调）、`SceneDelegate.swift`（configure、暂存插件 URL、activate 发送）、`AppDelegate.swift`（注册平台视图工厂）；契约见 ADR 0034 与 `lib/core/platform/local_plugins.dart`。

## 6. 主壳层与通知同步引擎

### 6.1 底部导航

两种使用模式（ADR 0033，设置页"通用"第二行切换（通知提醒行之后），默认保养模式）：保养模式为「提醒 记录 [加油] 我的」，不显示诊断与本地插件；用车模式为「提醒 [本地插件…] 诊断 [加油] 我的」，本地插件按 `localPluginsProvider` 清单顺序排在中部，诊断 tab 常驻、不依赖 OBD 连接相位。条件入口"加油"由 `fuelPredictionEnabledProvider` 独立控制（两模式均在记录/诊断之后、我的之前；路由 /fuel 常驻，开关关闭时 AppShell 兜底重定向回 /me）。

`lib/features/shell/app_shell.dart → build`：按 `usageModeProvider`（未就绪按保养模式兜底）、`localPluginsProvider` 与 `fuelPredictionEnabledProvider` 组装 `_BottomNavItem`：提醒(0) → 用车模式时按清单顺序追加本地插件（嵌入插件 `embedded=true` 点击走 `/local-plugin?id=<id>`，`activePlugin` 命中时内容区渲染 `LocalPluginTabPage`（`local_plugin_tab.dart`，平台视图，无返回键、底栏保留）；旧式插件仍 `LocalPlugins.open`；清单未就绪/使用模式未就绪时该路由按住不渲染、壳层建帧后兜底 `/reminders`；未知/商城未选 id 兜底 `/reminders`）→ 用车模式「诊断」(4，`/diagnostics-tab`) / 保养模式「记录」(1) → 加油(2，开关开时) → 我的(3)。`/local-plugin` 为 `NoTransitionPage`（`AppShell.pluginId`，`localPluginTabIndex=5`）；AppShell initState 订阅 `LocalPlugins.activations` 并在用车模式切到对应插件 tab。壳层建帧后兜底：加油关闭时的 `/fuel` → `/me`；保养模式访问 `/diagnostics-tab`、用车模式访问 `/records`、或使用模式未就绪时访问这两条 tab 路由 → `/reminders`；`/local-plugin` 在保养模式或清单不匹配时同样兜底 `/reminders`。点击 → `dismissTransientUi`（收键盘/toast/snackbar，modal_feedback.dart）→ `context.go('/xx')` → NoTransitionPage 重建 AppShell。

### 6.2 生命周期与跨零点刷新

`app_shell.dart → didChangeAppLifecycleState`：resumed（回前台）转交 `_notificationSync.onAppResumed()`（对账系统通知真值——用户在系统设置里改过权限时回写偏好并触发重排；失效应用内 lane 并立即重跑同步，强制重查弹窗）+ 刷新 Android 导航 inset。Android 三键导航 inset 适配在 `_refreshAndroidSystemNavigationInset`（requestId+mounted 双检查）。

**跨零点静默刷新**：`_AppShellState._scheduleMidnightDateRefresh`（initState 启动）排一个对准下一个 00:00:00 的 Timer，触发时 `ref.invalidate(effectiveTodayProvider)`（"今天"是 FutureProvider 只算一次，跨零点不失效会让提醒页到期概览/待关注项目、"我的"页车龄停在昨天）→ 各 watch 方自动重建（应用车辆数据束 watch 它，提醒页与两个同步控制器随之刷新；通知同步控制器经数据束静默重排系统通知）→ 重新排次日零点。App 在后台时 Timer 挂起，回前台瞬间补触发。手动日期开启时重算结果不变，无害。dispose 取消 Timer。

### 6.3 系统通知同步引擎（核心机制）

**位置**：装配外壳 `lib/features/shell/reminders/notification_sync_controller.dart → NotificationSyncController`（AppShell 的 initState 创建并 `start()`，dispose 关闭；build 只渲染，无同步副作用）+ 变更判定与分发 `reminders/notification_sync_engine.dart → NotificationSyncEngine`（2026-11-15 收编：同步快照、两条 lane 判定、成功记账、per-lane pending；守卫/代数/显式信号协议不变）。应用内弹窗检查链的决策收在 `reminders/reminder_dialog_flow.dart → InAppReminderDialogFlow`（plain-Dart 决策体，接缝注入，2026-10-15 收编，见第 3 节）。

**触发**：`start()` 对同步数据源清单 `notificationSyncSources`（模块内单一声明：通知设置 / **应用车辆数据束** `appliedCarBoardProvider`（providers.dart，车/项目/记录/生效今天四件套一次拿齐）/ 停车倒计时——恢复备份屏障的等待名单 `waitForNotificationSyncSources` 与它同源推导，2026-10-01 收编）逐个 `ref.listenManual(..., fireImmediately: true)`——任何一个变化（含首拍）都调 `syncFromProviders`。清单之外另有两条控制面订阅：停车实时活动对账（`parkingCountdownProvider`，ADR 0012），与**显式同步信号** `notificationSyncSignalProvider`（守卫模块，2026-10-06）——协调器恢复备份屏障重算后 bump 它强制补判一轮（见 5.4 第 7 步），信号是控制面触发不是数据源、不进清单（清单类型擦到 `FutureProvider<Object?>`，屏障侧要逐个 await `.future`，Notifier 形态进不去也是防呆）。

```
provider 变化 / 首拍 / 回前台（onAppResumed）
  → syncFromProviders（控制器薄外壳）：系统开关开 → 首启权限链
    （真的弹过授权 → 失效系统 lane）
  → engine.sync()：入口早退（已销毁 / 写库中间态旗 isDataResetInFlight，
    见第 3 节）→ 读「同步快照」NotificationSyncSnapshot（GLOSSARY 词条：
    通知设置 + 应用车辆数据束（无车/未就绪 → 本轮不跑）+ 停车倒计时）
  → 系统通知 lane：sameSystemLane 与上次成功消费的快照比较
      （开关关 → 折叠为「关」；开 → 重复频率 + 停车到点时刻 + 数据面）
      不等价 → _applySystemNotificationSchedule（控制器侧 lane 执行体）
             ├─ 开关关 → cancelLunioNotifications（全取消）→ applied
             ├─ 协调器 ensureSystemNotificationsSchedulable（查系统开关、
             │   必要时补请求/回写偏好，仍不可用则回写关并取消）→ skipped
             ├─ buildScheduledNotifications（reminder_notifications.dart）
             │    ├─ buildActiveDueList 生效到期清单（单一出口，应用内
             │    │  弹窗通道同取一份；"稍后提醒"过滤，经协调器静默读）
             │    ├─ 生效保养项 ≥1 → 汇总通知 id 8000
             │    └─ 里程更新生效 → id 8900（9:05 错峰）
             └─ Android 申请精确闹钟 → reschedule 前再问一次同步票 isValid
                  → rescheduleNotifications（lunio_notification_service.dart：
                     id/渠道/次数/payload 登记在槽位台账（LunioNotificationSlot），
                     先精确取消 16 个在用 id（8000-8007/8900-8907，R10 收紧），
                     再每条通知排 8 次重复，
                     避开停车到点时刻 ±5 分钟步进错峰；月/日步进按日历字段
                     计算（R34：月末钳制 + 不做 24 小时累加））
                  → applied（aborted 不记账、下一轮补判；skipped 记账）
      执行中又有新快照 → per-lane GuardedOp 置 pending，本轮结束用最新
      快照重跑（不丢更新，R3）
  → 应用内 lane：sameInAppLane 比较（应用内开关 + 数据面）
      不等价 → 决策体 checkAndPresent（见第 3 节）→ applied / aborted
```

**防竞态四层**（状态与票的单一事实来源：`reminders/notification_sync_guard.dart → NotificationSyncGuard`，协调器是唯一写者，两个 lane 执行体与协调器读票）：① 同步代数（`notificationSyncGenerationProvider`，定义在守卫模块而非 providers.dart；删车/恢复/清空由协调器 run* 模板经 guard.begin/settle 在写库前后各 bump 一次——前者作废写库前已在途的任务，后者作废写库进行中才启动的任务）；② 中间态守卫（破坏性写库事务进行中，engine 入口查守卫 `isDataResetInFlight` 旗直接丢弃、应用内弹窗检查链在静默循环与弹窗展示前再复查——检查点在决策体 `reminder_dialog_flow.dart`，静默循环内位点经生效清单单一出口 `buildActiveDueList` 的 shouldAbort 接缝注入，见第 3 节）；③ 执行中 pending 重跑（不丢更新，engine 的两个 per-lane `GuardedOp`（`guarded_op.dart`，小组件快照控制器同款，2026-10-06 从控制器私有 `_GuardedOp` 收编）；成功才记账让重跑无需清签名，失效代数保证在途轮次不吞掉强制重跑，2026-11-15）；④ `_disposed` 检查（控制器随主壳层销毁后所有 await 检查点放弃）。①②④ 合成一张同步票 **SyncRun**：各异步任务开工时 `guard.acquire()` 领票（可注入 disposed），每个不可逆副作用（排通知/弹窗）之前问一次 `run.isValid`（= 未销毁 && 无旗 && 代数未变）——检查点不再手抄协议（GLOSSARY.md 词汇：**同步守卫**）。

> 通知域协议（权限真值对账、删车/恢复/清空的通知清扫、"稍后提醒/知道了"静默读写）的执行体集中在 `reminders/notification_coordinator.dart → LunioNotificationCoordinator`（GLOSSARY.md 词汇：**通知协调器**）；控制器保留被动监听外壳，停车倒计时的通知尾巴由协调器 `onParkingCountdownSaved/Cleared` 承接。

**一句话：任何数据/偏好变化 → provider 变更 → listenManual 回调 → 同步快照 + 两条 lane diff → 重排系统通知 / 重查应用内弹窗。**

### 6.4 系统通知 id 分配表

| id 段 | 用途 | channel |
|---|---|---|
| 8000-8007 | 保养到期汇总通知（8 次重复） | lunio_maintenance_due_heads_up |
| 8900-8907 | 里程更新提醒（9:05 起，8 次重复） | lunio_mileage_update_heads_up |
| 9001 | 停车到点闹钟 | lunio_parking_due_heads_up（alarm，显示名"Lunio 停车提醒"） |
| 9002 | Android 停车进行中常驻通知（chronometer 倒计时，到点自毁） | lunio_parking_ongoing |
| 9003 | 停车预警：剩 15 分钟（保存时剩余 ≥ 30 分钟才排） | lunio_parking_due_heads_up（alarm） |
| 9004 | 停车预警：剩 5 分钟（同上，与 9003 成对） | lunio_parking_due_heads_up（alarm） |

> iOS 停车实时活动（ADR 0012）不走通知 id 体系：活动由 ActivityKit 管理、系统托管展示，见 §2.2.1。

### 6.5 桌面小组件快照同步（iOS，ADR 0013）

保养提醒桌面小组件（`LunioWidgetsExtension`：小/中两档，小=概览+top4 密集单行、中=车名+概览+top3 两行项目行）只渲染快照、不做计算。快照链路：

```
数据变化（记保养/改项目/改里程/切车/手动日期/跨零点…）
  → 应用车辆数据束 provider（appliedCarBoardProvider，车/项目/记录/
    生效今天四件套）重算
  → WidgetSnapshotController（widget_snapshot_controller.dart，AppShell initState 挂载，
     listenManual fireImmediately 监听数据束，模式同 §6.3 通知同步）
      ├─ 数据束未就绪（任一上游 loading/error）→ 跳过，等就绪那一拍补写
      ├─ buildWidgetSnapshotJson（widget_snapshot.dart 纯函数）：
      │    当前应用车辆 + 有效今天 → top4 行 + 概览 + 空态（复用 reminder_rows
      │    组装/分类单一出口）+ 未来 14 天逐日条目（预生成窗口，逐日重算）
      │    （行详情按轴到期表达：哪轴到期说哪轴、都到期都说，未到期回退
      │     里程优先的剩余行——ReminderViewData.dueDetailText）
      ├─ 内容与上次相同 → 不重写；写入失败 → 不记账，下个触发点重试
      └─ lunio/native_widgets 通道 → LunioWidgetSnapshotStore.save
           （App Group `group.com.example.lunio` 的 UserDefaults）+ reloadAllTimelines
```

小组件扩展侧（`MaintenanceOverviewWidget.swift`）：快照条目 → 各日本地午夜时间轴，系统到点自动换页（App 不在也翻页）；窗口耗尽停在最后一条、半天兜底重试；无快照/契约版本不符（`schemaVersion` ≠ 1）渲染"打开 Lunio 同步车况"占位；空态三态渲染引导文案。点击小组件经 `widgetURL`（`lunio:///reminders`）唤起 App：冷启落默认首屏（提醒页），热启经 Flutter scene delegate 转发给 go_router 跳回提醒页。

**改快照 JSON 契约**：`widgetSnapshotSchemaVersion` +1 → 同步 Swift 侧 `LunioWidgetSnapshot` 模型 → 两端测试同改；快照 key/存取只在 `LunioWidgetSnapshotStore.swift`，App Group 标识跟 bundle id 走（改 bundle id 时两个 entitlements + `appGroupId` 常量一起改）。

**一句话：任何提醒数据变化 → provider 变更 → 监听器自动重写 App Group 快照并请求系统刷新；业务动作层（§0）对此零感知。**

---

## 7. 数据与偏好速查表

### 7.1 数据库表（schemaVersion = 7，`lib/data/database/app_database.dart`）

| 表 | 内容 | 关键唯一约束 |
|---|---|---|
| cars | 车辆（含加满可加油量/油箱总容积；含动力类型，默认 fuel） | {brand, model, roadDate} |
| vehicle_models | 内置车型目录（bootstrap 灌入，含推荐动力类型 template） | {catalogId}, {brand, model} |
| vehicle_default_maintenance_items | 默认项目模板，**按动力类型分组**（五组共 46 项，bootstrap 灌入） | {catalogId}, {powertrainType, itemName} |
| maintenance_items | 车辆保养项目 | {carsId, name}；普通索引 cars_id |
| maintenance_records | 保养记录主表 | **{carId, date}（一天一条）**；普通索引 car_id |
| maintenance_record_items | 记录-项目关联 + **项目费用三列**（材料/工时/项目费用，单位分可空，ADR 0010） | {carId, date, itemId}；普通索引 maintenance_record_id |
| app_preferences | 偏好 KV | {key} |
| fuel_predictions | 加油预测设置（剩余油量=基准档，容积在 cars） | {carId} |
| fuel_records | 加油记录（ADR 0015 应付/实付模型：日期/油品/单价/应付/实付，容积=应付÷单价落列预留） | 无（故意不设 {carId, date}，同车同日多箱合法）；普通索引 car_id |
| diagnostics_probes | 车辆诊断检测点（每车一套，挂 car_id；内置八条按车播种，含 2026-12-20 新增适配器电压 ATRV，可编辑不可删，自定义可增改删；含刷新间隔/header 与最后读数三列，ADR 0021 修订节/0023/0029/0032） | {carId, catalogKey}（自定义行 catalogKey 为 NULL）；索引 car_id |

### 7.2 偏好 key 清单（app_preferences 表；key 常量与编解码的唯一出口：`lib/data/preferences/app_preferences.dart → LunioPreferences`）

| key | 含义 | 写入点 |
|---|---|---|
| `appliedCarId` | 当前应用车辆 id | applyCar / getAppliedCar 回退 / 删车 / 恢复备份（恢复只替换业务数据，偏好保留） |
| `themeMode` | light/dark/system | 主题切换 |
| `systemNotificationsEnabled` | 系统通知开关 | 通知协调器（reconcile 回写 / saveNotificationSettings / 被拒回写） |
| `systemNotificationPermissionRequested` | 是否请求过权限 | 通知协调器 requestPermission |
| `inAppNotificationsEnabled` | 应用内弹窗开关 | 通知协调器 saveNotificationSettings |
| `maintenanceDueRepeat` | 到期重复频率 | 通知协调器 saveNotificationSettings |
| `developerModeEnabled` | 开发者模式 | 动作层 setDeveloperModeEnabled（入口：版本连点） |
| `manualDateEnabled` / `manualDate` | 手动日期 | 动作层 saveManualDate（手动日期 sheet / 关开发者模式连带） |
| `parkingCountdown` | 停车倒计时 JSON（**不进备份**） | 停车保存/结束 |
| `fuelPredictionEnabled` | 加油预测功能开关（本机偏好，不进备份、恢复保留、清空回默认） | 动作层 setFuelPredictionEnabled |
| `fuelProvince` | 加油预测省份（默认湖北，**进备份**） | 加油页省份 sheet / 恢复备份 |
| `fuelGrade` | 加油预测油品 code（**进备份**） | 加油页油品分段 / 恢复备份 |
| `fuelPriceCache` | 油价缓存 JSON（当前省价表 + 调价预告，**不进备份**；ADR 0011） | FuelPriceController 拉取成功 |
| `fuelManualPrices` | 手填油价 JSON（**不进备份**） | 加油页手填/清除手填 |
| `usageMode` | 使用模式：`maintenance` 保养模式（默认）/ `driving` 用车模式（ADR 0033；本机偏好，不进备份、恢复保留、清空回默认） | 动作层 setUsageMode（写偏好 + bump 偏好纪元；从用车切回保养时断开 App 级 OBD 连接） |
| `diagnosticsEnabled` | 旧「车辆诊断」开关键（新代码不写入，仅遗留数据） | 只读回退：仅当 `usageMode` 缺失时，`'true'` 视为用车模式，其余视为保养模式（一次性回退，不回写；ADR 0033） |
| `lastObdDeviceId` | 上次连接的 OBD 适配器标识（扫描点选成功后写；记忆直连只读） | 动作层 rememberObdDevice（扫描点选连接成功即写） |
| `maintenanceReminderSnoozedUntil:<itemId>` | 保养项 snooze 截止日 | 通知协调器 snoozeMaintenanceItems（应用内弹窗调用） |
| `maintenanceInAppReminderAcknowledgedOn:<itemId>` | 保养项当日 ack | 通知协调器 acknowledgeMaintenanceItem |
| `mileageUpdateSnoozedUntil:<carId>` | 里程提醒 snooze | 通知协调器 snoozeMileageUpdate |
| `mileageUpdateInAppAcknowledgedOn:<carId>` | 里程提醒当日 ack | 通知协调器 acknowledgeMileageUpdate |

### 7.3 原生桥（MethodChannel）

| channel | Dart 侧 | 原生侧 |
|---|---|---|
| `lunio/native_files` | core/platform/native_files.dart | Android MainActivity.kt / iOS SceneDelegate.swift |
| `lunio/local_plugins` | core/platform/local_plugins.dart | 仅 iOS（AppDelegate 注册 `LocalPluginViewFactory`，SceneDelegate.swift → LocalPluginHost；读 App 包内 `local_plugins.json` 清单，清单由构建阶段从 `ios/LocalPlugins/<id>/` 合并；list 返回 `{id,title,embedded}`；`configure {driving}` 记录使用模式并预创建嵌入控制器，切回保养仅拒绝后续激活、不销毁控制器；`open {id}` 旧式插件全屏打开；原生→Dart `activate {id}` 请求切到嵌入插件 tab，主线程回调、只在 `configure(driving:true)` 时接受，发送前校验通道已挂载；平台视图 `lunio/local_plugin_view` 参数 `{id}`，根视图进出 window 调 `local_plugin_set_embedding_visible`；嵌入框架导出 `local_plugin_create_embedding_controller` 与 `local_plugin_set_embedding_visible`，`local_plugin_present`/`local_plugin_handle_url` 保留；插件 Info.plist 片段由本地插件脚本在 enable/disable 时合并/还原源码 Info.plist；未嵌入本地插件时 list 空表 / open false） |
| `lunio/native_notification_settings` | core/platform/native_notification_settings.dart | 同上 |
| `lunio/native_system_ui` | core/platform/native_system_ui.dart | 仅 Android（iOS 返回 null 容错） |

---

## 8. 手册维护规则

1. **何时必须更新本手册**：改动涉及以下任一项——
   - 页面入口/操作步骤增删（新增按钮、改交互流程）；
   - 数据写点变化（新增偏好 key、改表结构、改 Repository 写方法的事务范围）；
   - 通知行为变化（id 分配、调度/取消时机、channel）；
   - Provider 依赖关系调整（新增/改名/改失效入口）。
2. **如何更新**：以"文件 + 函数名"为主锚点修正描述；行号尽量同步（`rg -n "函数名" 路径` 一查即得）。只改函数内部实现、不改流程时无需更新。
3. **关联文档**：视觉/token 改动同步 `DESIGN.md`；数据库结构改动同步 `docs/migration/current-database-schema.md`；已知问题与修复状态见 `docs/code-review-report.md`（修复后请把对应条目标记为已修复并注明版本）。
