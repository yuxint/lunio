// 主壳层：按使用模式切换底部 tab 的页面骨架（ADR 0033）。
//
// 职责（≈ 主页面 Controller + 布局）：
//  1. 挂载当前 tab 页面 + 自绘悬浮底部导航栏（go_router 路由切换）；
//  2. 生命周期监听（WidgetsBindingObserver ≈ Android Activity 的
//     onResume/onPause 回调）：前台恢复时转交通知同步控制器、刷新导航 inset；
//  3. Android 三键导航栏 inset 适配（三键模式下补导航栏高度）；
//  4. 通知同步引擎已抽到 NotificationSyncController（reminders/
//     notification_sync_controller.dart）：initState 创建并 start
//     （listenManual 驱动），build 不再承担任何同步副作用，只渲染。
//
// ConsumerStatefulWidget = "有状态 + 能用 Riverpod 容器"的组件。
// State 的字段（下划线开头）≈ Controller 的私有成员变量。
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../core/platform/local_plugins.dart';
import '../../core/platform/native_system_ui.dart';
import '../../core/theme/lunio_tokens.dart';
import '../../domain/entities/usage_mode.dart';
import 'diagnostics/diagnostics_page.dart';
import 'diagnostics/obd_runtime.dart';
import 'fuel/fuel_page.dart';
import 'fuel/fuel_prices.dart';
import 'profile/profile_page.dart';
import 'records/records_page.dart';
import 'reminders/notification_sync_controller.dart';
import 'reminders/reminder_page.dart';
import 'reminders/widget_snapshot_controller.dart';
import 'shared/local_plugin_tab.dart';
import 'shared/shell_shared.dart';

/// 主壳层组件。selectedIndex 是"固定 tab 位"：
/// 0=提醒 1=记录 2=加油 3=我的 4=诊断 5=本地插件（配合 [pluginId]）。
///
/// 底部导航按[UsageMode]（ADR 0033）组装：
///  - 保养模式（默认）：提醒 / 记录 / [加油] / 我的；不显示诊断与本地插件。
///  - 用车模式：提醒 / [本地插件，按清单顺序] / 诊断 / [加油] / 我的；
///    「诊断」常驻，不再由 OBD 连接相位决定显隐。
/// 加油位仍只在"加油预测"开关打开时出现（两种模式一致）。
///
/// 路由常驻、由本组件兜底重定向：/fuel 在加油开关关闭时回 /me；/records
/// 在用车模式（记录 tab 不在）与 /diagnostics-tab 在保养模式（诊断 tab
/// 不在）回 /reminders。初始使用模式未读到前按保养模式布局，避免诊断页
/// 被提前实例化触发连接。
///
/// 本地插件 tab（ADR 0033 + 本地插件嵌入契约）：
///  - 只有用车模式显示插件 tab；embedded=true 的插件点按后切到
///    `/local-plugin?id=<id>`，这里渲染原生平台视图占位；
///  - embedded=false 的旧式插件仍调用原生 `open` 全屏 modal；
///  - 清单未就绪时停在插件路由先渲染提醒页等待；清单失败/插件不存在/
///    当前是保养模式时兜底回 /reminders；插件路由不暴露给保养模式；
///  - 原生宿主可经 `lunio/local_plugins.activate` 请主壳层把被 URL/
///    AppIntent 唤起的插件 tab 切到前台（仅用车模式有效，原生侧同样按
///    configure 的用车模式状态拒绝保养模式请求）。
class AppShell extends ConsumerStatefulWidget {
  const AppShell({super.key, required this.selectedIndex, this.pluginId});

  /// 本地插件路由使用的固定 tab 位（不占 pages 下标，单独渲染）。
  static const int localPluginTabIndex = 5;

  final int selectedIndex;

  /// selectedIndex == [localPluginTabIndex] 时的插件稳定 id。
  final String? pluginId;

  @override
  ConsumerState<AppShell> createState() => _AppShellState();
}

class _AppShellState extends ConsumerState<AppShell>
    with WidgetsBindingObserver {
  /// 通知同步控制器：提醒数据 → 系统通知重排/应用内弹窗的协调器。
  /// initState 创建并 start（订阅 6 个 provider），dispose 关闭。
  late final NotificationSyncController _notificationSync;

  /// 桌面小组件快照同步控制器：提醒数据 → 小组件快照重写（ADR 0013）。
  /// 与通知同步 watch 同一组上游但互不相干；initState 创建并 start。
  late final WidgetSnapshotController _widgetSnapshot;

  /// 原生激活事件订阅（插件请求切到前台）。
  late final StreamSubscription<String> _localPluginActivations;

  /// 使用模式变化 → 原生宿主 configure 的订阅。
  ProviderSubscription? _usageModeConfigSubscription;

  /// 上一次同步给原生宿主的使用模式（按是否用车模式去重，避免偏好
  /// 纪元刷新时重复发通道调用）。
  bool? _configuredDriving;

  // ---- Android 三键导航 inset 适配 ----
  double _androidThreeButtonNavigationInset = 0.0;

  /// 异步刷新的请求序号：只接受最新一次请求的结果
  /// （requestId + mounted 双检查防竞态，写法正确）。
  int _systemNavigationRequestId = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _notificationSync = NotificationSyncController(
      ref: ref,
      shellContext: () => mounted ? context : null,
    );
    _notificationSync.start();
    _widgetSnapshot = WidgetSnapshotController(
      ref: ref,
      isAlive: () => mounted,
    );
    _widgetSnapshot.start();
    _localPluginActivations = LocalPlugins.activations.listen(
      _handleLocalPluginActivation,
    );
    _usageModeConfigSubscription = ref.listenManual<AsyncValue<UsageMode>>(
      usageModeProvider,
      (_, next) {
        final mode = next.value;
        if (mode == null || !mounted) return;
        final driving = mode.diagnosticsEnabled;
        if (_configuredDriving == driving) return;
        _configuredDriving = driving;
        unawaited(LocalPlugins.configure(driving: driving));
      },
      fireImmediately: true,
    );
    _refreshAndroidSystemNavigationInset();
  }

  @override
  void dispose() {
    _usageModeConfigSubscription?.close();
    _localPluginActivations.cancel();
    _notificationSync.dispose();
    _widgetSnapshot.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// 回到前台：清空应用内提醒签名（强制重新检查弹窗，实现"用户处理完
  /// 提醒离开再回来，若又到期会再次提醒"），并刷新导航 inset
  /// （用户可能在系统设置里切了导航方式）。OBD 连接着时触发一次立即
  /// 轮询（2026-11-19 拍板：后台期间 Dart 循环可能被系统挂起，回前台
  /// 读数是后台遗留旧值，≤1 拍拿新鲜值；未连接时静默）。
  ///
  /// 每个状态先记一行会话日志（2026-11-20）：OBD 轮询在后台被挂起时
  /// 日志会出现分钟级空档，只有 paused/resumed 成对行才能把它与"链路
  /// 卡死"区分开（后者每条指令都留超时行）。未连接时 sink 侧丢弃。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    ref.read(obdConnectionControllerProvider).logAppLifecycle(state.name);
    if (state == AppLifecycleState.resumed) {
      _notificationSync.onAppResumed();
      _refreshAndroidSystemNavigationInset();
      ref.read(obdConnectionControllerProvider).requestImmediatePoll();
    }
  }

  @override
  void didChangeMetrics() {
    _refreshAndroidSystemNavigationInset();
  }

  /// 每帧 build：渲染当前 tab 页 + 底部导航。
  /// 通知同步已由控制器 listenManual 驱动，这里不做任何同步副作用。
  ///
  /// 加油预测开关打开时还顺带 watch 油价控制器（≈ 启动时检查油价：
  /// 缓存过期/换省/无缓存就静默拉一次，见 fuel_price_controller）。
  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<LunioTokens>()!;
    // 开关未就绪（首次加载 / 偏好纪元重算）时不能当成"已关闭"：
    // 否则任何偏好写入都会把停在加油页的用户踢回 /me。只有明确读到
    // false 才做兜底重定向。
    final fuelEnabled = ref
        .watch(fuelPredictionEnabledProvider)
        .maybeWhen<bool?>(data: (value) => value, orElse: () => null);
    if (fuelEnabled == true) {
      ref.watch(fuelPriceControllerProvider);
    }
    // 使用模式：maybeWhen 默认 skipLoadingOnRefresh，偏好纪元刷新时沿用
    // 上一次有效值，诊断 tab/插件不会闪断；首次加载完成前为 null（按
    // 保养模式布局）。设备诊断能力只在用车模式开启。
    final usageMode = ref
        .watch(usageModeProvider)
        .maybeWhen<UsageMode?>(data: (value) => value, orElse: () => null);
    final drivingMode = usageMode?.diagnosticsEnabled == true;
    final pages = [
      const ReminderPreviewPage(),
      const RecordsPreviewPage(),
      const FuelPreviewPage(),
      const ProfilePreviewPage(),
      const DiagnosticsPage(showBack: false),
    ];
    final localPluginsAsync = ref.watch(localPluginsProvider);
    final localPlugins = localPluginsAsync.maybeWhen<List<LocalPlugin>>(
      data: (plugins) => plugins,
      orElse: () => const <LocalPlugin>[],
    );
    final plugins = drivingMode ? localPlugins : const <LocalPlugin>[];

    final selectedIndex = widget.selectedIndex;
    final isLocalPluginTab = selectedIndex == AppShell.localPluginTabIndex;
    // 首次加载插件清单：空车/空表也可能是合法空态，必须等 future 完成
    // 后再判断插件是否存在，所以加载中先按住路由。
    final localPluginsPending =
        drivingMode &&
        !localPluginsAsync.hasValue &&
        !localPluginsAsync.hasError;
    LocalPlugin? activePlugin;
    if (isLocalPluginTab && drivingMode && !localPluginsPending) {
      for (final plugin in plugins) {
        if (plugin.id == widget.pluginId && plugin.embedded) {
          activePlugin = plugin;
          break;
        }
      }
    }
    // 插件路由：使用模式尚未读到或清单首次加载中先按提醒页渲染（等待），
    // 不提前发重定向；模式就绪后不满足条件才兜底。
    final holdingLocalPluginRoute =
        isLocalPluginTab && (usageMode == null || localPluginsPending);
    final invalidLocalPluginRoute =
        isLocalPluginTab && !holdingLocalPluginRoute && activePlugin == null;
    // 兜底 1：加油 tab 只在开关打开时存在；关闭后若仍停在 /fuel（如冷启动
    // 恢复了旧路由），渲染提醒页并跳回 /me。
    final onDisabledFuel = selectedIndex == 2 && fuelEnabled == false;
    // 兜底 2（ADR 0033）：/records 只在保养模式存在（用车模式让位给诊断）。
    final onRecordsInDrivingMode =
        selectedIndex == 1 && usageMode == UsageMode.driving;
    // 兜底 3：/diagnostics-tab 只在用车模式存在；保养模式回提醒页。
    final onDiagnosticsOutsideDrivingMode =
        selectedIndex == 4 && usageMode == UsageMode.maintenance;
    // 使用模式首次加载完成前，若命中的是诊断路由，先渲染提醒页；等模式
    // 就绪后再决定展示诊断还是重定向——避免保养模式下短暂启动 OBD。
    final holdingDiagnosticsRoute = selectedIndex == 4 && usageMode == null;
    final redirectToReminders =
        onRecordsInDrivingMode ||
        onDiagnosticsOutsideDrivingMode ||
        invalidLocalPluginRoute;
    final effectiveIndex =
        onDisabledFuel ||
            redirectToReminders ||
            holdingDiagnosticsRoute ||
            holdingLocalPluginRoute
        ? 0
        : selectedIndex;
    if (onDisabledFuel) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && context.mounted) {
          context.go('/me');
        }
      });
    } else if (redirectToReminders) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && context.mounted) {
          context.go('/reminders');
        }
      });
    }
    return Scaffold(
      backgroundColor: tokens.background,
      body:
          effectiveIndex == AppShell.localPluginTabIndex && activePlugin != null
          ? LocalPluginTabPage(plugin: activePlugin)
          : SafeArea(child: pages[effectiveIndex]),
      bottomNavigationBar: Padding(
        padding: EdgeInsets.fromLTRB(
          14,
          0,
          14,
          12 + _androidThreeButtonNavigationInset,
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: tokens.surface.withValues(alpha: 0.88),
            borderRadius: BorderRadius.circular(tokens.radiusXl),
            border: Border.all(color: tokens.line.withValues(alpha: 0.9)),
            boxShadow: [
              BoxShadow(
                color: tokens.ink.withValues(alpha: 0.16),
                blurRadius: 46,
                offset: const Offset(0, 16),
              ),
            ],
          ),
          child: Padding(
            padding: const EdgeInsets.all(8),
            child: Row(
              children: [
                _BottomNavItem(
                  icon: Icons.home_repair_service_outlined,
                  selectedIcon: Icons.home_repair_service,
                  label: '提醒',
                  selected: effectiveIndex == 0,
                  onTap: () {
                    dismissTransientUi(context);
                    context.go('/reminders');
                  },
                ),
                const SizedBox(width: 6),
                for (final plugin in plugins) ...[
                  _BottomNavItem(
                    icon: Icons.extension_outlined,
                    selectedIcon: Icons.extension,
                    label: plugin.title,
                    selected:
                        effectiveIndex == AppShell.localPluginTabIndex &&
                        activePlugin?.id == plugin.id,
                    onTap: () => _selectLocalPlugin(
                      context,
                      plugin,
                      alreadySelected:
                          effectiveIndex == AppShell.localPluginTabIndex &&
                          activePlugin?.id == plugin.id,
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                if (drivingMode)
                  _BottomNavItem(
                    icon: Icons.monitor_heart_outlined,
                    selectedIcon: Icons.monitor_heart,
                    label: '诊断',
                    selected: effectiveIndex == 4,
                    onTap: () {
                      dismissTransientUi(context);
                      context.go('/diagnostics-tab');
                    },
                  )
                else
                  _BottomNavItem(
                    icon: Icons.format_list_bulleted_outlined,
                    selectedIcon: Icons.format_list_bulleted,
                    label: '记录',
                    selected: effectiveIndex == 1,
                    onTap: () {
                      dismissTransientUi(context);
                      context.go('/records');
                    },
                  ),
                if (fuelEnabled == true) ...[
                  const SizedBox(width: 6),
                  _BottomNavItem(
                    icon: Icons.local_gas_station_outlined,
                    selectedIcon: Icons.local_gas_station,
                    label: '加油',
                    selected: effectiveIndex == 2,
                    onTap: () {
                      dismissTransientUi(context);
                      context.go('/fuel');
                    },
                  ),
                ],
                const SizedBox(width: 6),
                _BottomNavItem(
                  icon: Icons.person_outline,
                  selectedIcon: Icons.person,
                  label: '我的',
                  selected: effectiveIndex == 3,
                  onTap: () {
                    dismissTransientUi(context);
                    context.go('/me');
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 原生请求把插件切到前台（URL/AppIntent 在后台唤到插件时由宿主转发）。
  /// 只有用车模式接受；保养模式忽略（原生侧也会按 configure 拒绝）。
  void _handleLocalPluginActivation(String pluginId) {
    if (!mounted) return;
    final mode = ref.read(usageModeProvider).value;
    if (mode != UsageMode.driving) return;
    final location = Uri(
      path: '/local-plugin',
      queryParameters: <String, String>{'id': pluginId},
    ).toString();
    final current = GoRouterState.of(context).uri;
    if (current.path == '/local-plugin' &&
        current.queryParameters['id'] == pluginId) {
      return;
    }
    dismissTransientUi(context);
    context.go(location);
  }

  /// 点按本地插件 tab：内嵌插件切到平台视图 tab 路由；旧式插件仍走
  /// 原生 open 全屏 modal（兼容旧 ABI）。
  void _selectLocalPlugin(
    BuildContext context,
    LocalPlugin plugin, {
    required bool alreadySelected,
  }) {
    if (!plugin.embedded) {
      _openLocalPlugin(context, plugin);
      return;
    }
    if (alreadySelected) return;
    dismissTransientUi(context);
    context.go(
      Uri(
        path: '/local-plugin',
        queryParameters: <String, String>{'id': plugin.id},
      ).toString(),
    );
  }

  /// 打开本地插件页面。插件不在固定 tab 索引集合内，打开失败给轻量错误提示。
  Future<void> _openLocalPlugin(
    BuildContext context,
    LocalPlugin plugin,
  ) async {
    dismissTransientUi(context);
    final opened = await LocalPlugins.open(plugin.id);
    if (!opened && context.mounted) {
      showStatusOverlay(
        context,
        '无法打开插件「${plugin.title}」',
        StatusOverlayTone.error,
      );
    }
  }

  /// 查询 Android 导航模式并更新 inset（异步，带 requestId 防乱序）。
  /// 三键导航 → inset = 导航栏高度；手势导航 → 0。
  Future<void> _refreshAndroidSystemNavigationInset() async {
    final requestId = ++_systemNavigationRequestId;
    if (defaultTargetPlatform != TargetPlatform.android) {
      _updateAndroidSystemNavigationInset(0.0, requestId);
      return;
    }

    final info = await NativeSystemUi.getSystemNavigationInfo();
    if (!mounted || requestId != _systemNavigationRequestId) {
      return;
    }
    final nextInset = info?.usesThreeButtonNavigation == true
        ? info!.navigationBarHeight
        : 0.0;
    _updateAndroidSystemNavigationInset(nextInset, requestId);
  }

  void _updateAndroidSystemNavigationInset(double nextInset, int requestId) {
    if (!mounted || requestId != _systemNavigationRequestId) {
      return;
    }
    if (_androidThreeButtonNavigationInset == nextInset) {
      return;
    }
    setState(() => _androidThreeButtonNavigationInset = nextInset);
  }
}

/// 底部导航单个 tab 项（图标 + 文字，选中态主色胶囊底）。
class _BottomNavItem extends StatelessWidget {
  const _BottomNavItem({
    required this.icon,
    required this.selectedIcon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<LunioTokens>()!;
    final foreground = selected ? Colors.white : tokens.muted;
    return Expanded(
      child: Semantics(
        button: true,
        selected: selected,
        label: label,
        excludeSemantics: true,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(18),
          child: Container(
            height: 56,
            decoration: BoxDecoration(
              color: selected ? tokens.primary : Colors.transparent,
              borderRadius: BorderRadius.circular(18),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  selected ? selectedIcon : icon,
                  color: foreground,
                  size: 21,
                ),
                const SizedBox(height: 4),
                Text(
                  label,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: foreground,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
