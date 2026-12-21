// 路由配置（相当于 Java Web 里 Spring MVC 的 Router/Controller 映射表）。
//
// 本 App 是"单壳层 + 平级入口"结构：提醒、记录、加油、我的、诊断，
// 以及用车模式下按插件清单动态出现的本地插件 tab（`/local-plugin?id=`，
// 承载原生嵌入平台视图）。没有嵌套子路由，各入口各自渲染 AppShell，仅
// selectedIndex（及插件 id）不同，由 AppShell 内部的底部导航按使用模式
// （保养/用车）组装并高亮对应 tab（ADR 0033 + 本地插件嵌入契约）。
//
// 加油 tab（selectedIndex=2）只有"加油预测"开关打开时才出现在底部
// 导航里（开关在设置页「功能开关」分区）；路由本身常驻，开关关闭时
// AppShell 会把 /fuel 重定向回 /me（见 app_shell.dart）。
//
// /cost-stats（费用统计）与 /diagnostics（车辆诊断）是不挂主壳层的
// pushed 子页：不渲染 AppShell（无底部导航），分别从记录页汇总行、
// 提醒页油量水温信息卡（用车模式且全连接）push 进栈，默认转场
// （MaterialPage，iOS 右滑返回天然可用），返回键在页面 LunioTopBar 的
// leading 位。其余 tab 路由约定不变。
//
// 关键设计：appRouter 是**顶层全局单例**（不是每次 build 新建）。
// 这样主题切换时 MaterialApp.router 重建也不会重建路由对象，
// 避免切主题导致页面跳回默认 tab（/reminders）。
import 'package:go_router/go_router.dart';

import '../features/shell/app_shell.dart';
import '../features/shell/diagnostics/diagnostics_page.dart';
import '../features/shell/profile/settings_page.dart';
import '../features/shell/records/cost_stats_page.dart';

/// 全局路由单例。修改主题偏好 → LunioApp 重建 → 复用同一个 router 实例
/// → 当前所在页面保持不变。不要把它挪进任何 Widget/Provider 内部。
final appRouter = buildAppRouter();

/// 构建 GoRouter 实例。底部导航入口的 selectedIndex 语义：0=提醒
/// 1=记录 2=加油 3=我的 4=诊断（是否显示由 AppShell 按使用模式与加油
/// 预测开关决定；/records 在用车模式、/diagnostics-tab 在保养模式都
/// 兜底回 /reminders）；另有 pushed 子页 /cost-stats（费用统计）、
/// /diagnostics（车辆诊断）与 /settings（设置）。
GoRouter buildAppRouter() {
  return GoRouter(
    // 冷启动后的初始页面：提醒页（产品默认首屏）。可用 dart-define 覆盖
    //（仅模拟器截图/验收用；正常构建与测试不带该参数，行为不变）：
    // flutter build ios --simulator --dart-define=LUNIO_INITIAL_ROUTE=/cost-stats
    initialLocation: const String.fromEnvironment(
      'LUNIO_INITIAL_ROUTE',
      defaultValue: '/reminders',
    ),
    routes: [
      GoRoute(
        path: '/reminders',
        // NoTransitionPage：切换 tab 时不播放转场动画，行为像普通 App 底部导航。
        // selectedIndex 传给 AppShell 用于高亮底部导航栏的对应项。
        pageBuilder: (context, state) =>
            const NoTransitionPage(child: AppShell(selectedIndex: 0)),
      ),
      GoRoute(
        path: '/records',
        pageBuilder: (context, state) =>
            const NoTransitionPage(child: AppShell(selectedIndex: 1)),
      ),
      GoRoute(
        path: '/fuel',
        pageBuilder: (context, state) =>
            const NoTransitionPage(child: AppShell(selectedIndex: 2)),
      ),
      GoRoute(
        // 诊断 tab（ADR 0033）：用车模式下常驻底部导航（保养模式隐藏），
        // 占据原「记录」tab 的位置；仍是 AppShell 壳层，带底部导航。
        path: '/diagnostics-tab',
        pageBuilder: (context, state) =>
            const NoTransitionPage(child: AppShell(selectedIndex: 4)),
      ),
      GoRoute(
        // 本地插件 tab（用车模式且插件 embedded=true 时由底部导航进入）。
        // id 放 query：AppShell 校验插件存在且内嵌后渲染原生平台视图；
        // 保养模式/未知插件/清单失败兜底回 /reminders。
        path: '/local-plugin',
        pageBuilder: (context, state) => NoTransitionPage(
          child: AppShell(
            selectedIndex: AppShell.localPluginTabIndex,
            pluginId: state.uri.queryParameters['id'],
          ),
        ),
      ),
      GoRoute(
        path: '/me',
        pageBuilder: (context, state) =>
            const NoTransitionPage(child: AppShell(selectedIndex: 3)),
      ),
      GoRoute(
        // pushed 子页先例：用 builder（默认 MaterialPage 转场），不用
        // NoTransitionPage——进入/返回要有页面推入动画，区别于切 tab。
        path: '/cost-stats',
        builder: (context, state) => const CostStatsPage(),
      ),
      GoRoute(
        // 车辆诊断 pushed 子页（不带底部导航）：入口在提醒页油量水温
        // 信息卡（用车模式全连接时，ADR 0027 + ADR 0033）；「我的」页的
        // 「进入诊断页」行已删除（ADR 0033）。
        path: '/diagnostics',
        builder: (context, state) => const DiagnosticsPage(),
      ),
      GoRoute(
        // 设置页（ADR 0028）：我的页的二级整合页面（通知提醒/主题模式/
        // 使用模式/功能开关），pushed 子页形态，入口在我的页「设置」行。
        path: '/settings',
        builder: (context, state) => const SettingsPage(),
      ),
    ],
  );
}
