// 车辆诊断页（/diagnostics 与 /diagnostics-tab）：用车模式下的诊断入口，
// 经 BLE OBD 适配器读取车辆实时数据（GLOSSARY「车辆诊断」「诊断连接编排」
// 词条，ADR 0020；入口与使用模式规则见 ADR 0033）。
//
// 页面只做三件事：数据门禁（当前应用车辆 + 每车检测点清单）、渲染
// controller 状态、把用户动作转发给 controller。连接编排（相位机、尝试
// 代数、直连/扫描分流、取消与重连、最后读数合并与落库）全部收在
// diagnostics_connection_controller.dart（plain-Dart，构造注入会话工厂/
// 扫描器/设备记忆/读数落库/ECU 里程回调与两个 UI 动作）。
//
// 三区布局（2026-11-17 拍板，ADR 0029：检测点行列表撤销、全员信息卡化）：
//   1. 连接状态条：未连接/扫描中/连接中/已连接/已断开 + 错误文案；行尾
//      动作按相位：已断开=重连、未连接/扫描中=选择设备、已连接=断开。
//   2. 信息卡网格 2×2：油量 | 水温 / 电压 | 燃油修正（内置启用探针各
//      对应一张固定卡；水温/电压/燃油修正按读数染语义色，油量不染；
//      无小字状态行，状态全靠色档）。启用的自定义探针追加通用卡（名
//      称+大字+时间，odometer 探针带「更新里程」确认入口）。显示语义：
//      实时有值优先，实时无数据不遮蔽持久化最后值（只显旧值+旧时间，
//      不染色），从未有过有效值才灰态「无数据」。启停与管理入口在
//      「我的」页车辆卡的「检测点」按钮（诊断页不再有启停与管理行）。
//   3. 调试终端（debug_panel.dart，ADR 0023）：折叠展开，连接后可暂停
//      自动轮询、发原始命令、跑一键检测并复制日志。
//
// ≈ Java 的 View：State 只持有 controller 与扫描 sheet 句柄（UI 资源），
// 业务决策一律转发；controller 经 ChangeNotifier 通知重建（ListenableBuilder）。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../app/providers.dart';
import '../../../core/format/clock.dart';
import '../../../core/theme/lunio_tokens.dart';
import '../../../core/widgets/lunio_components.dart';
import '../../../data/repositories/diagnostics_repository.dart'
    show DiagnosticsRepository;
import '../../../domain/entities/car.dart';
import '../../../domain/entities/diagnostics_probe.dart';
import '../../../domain/rules/diagnostics_rules.dart';
import '../shared/shell_shared.dart';
import 'ble_scan_sheet.dart';
import 'debug_panel.dart';
import 'diagnostics_connection_controller.dart';
import 'elm327_parser.dart' show ObdNoData, ObdValue;
import 'obd_runtime.dart';
import 'obd_session_log_sheet.dart';

/// 车辆诊断页主组件。同一页面有两种壳：
/// - pushed 子页 `/diagnostics`：默认形态，LunioTopBar 带返回键、无底部
///   导航（提醒页油量水温信息卡入口，用车模式全连接时显示，ADR 0027）；
/// - 底部诊断 tab（`/diagnostics-tab` → AppShell selectedIndex=4，ADR
///   0033）：用车模式常驻底部导航，`showBack: false`，外层 AppShell 提供
///   底部导航，进入时同样触发一次立即刷新。
class DiagnosticsPage extends ConsumerStatefulWidget {
  const DiagnosticsPage({super.key, this.showBack = true});

  /// pushed 子页显示返回键；嵌入 AppShell 的诊断 tab 隐藏。
  final bool showBack;

  @override
  ConsumerState<DiagnosticsPage> createState() => DiagnosticsPageState();
}

class DiagnosticsPageState extends ConsumerState<DiagnosticsPage> {
  /// 连接编排控制器（App 级，ADR 0027）：从 obdConnectionControllerProvider
  /// 取唯一实例，页面只挂/摘接缝与作用域，不创建不释放。
  late final DiagnosticsConnectionController _connection;

  /// 扫描 sheet 句柄（非 null = sheet 在栈顶；onClosed 清空）。controller
  /// 经 UI port 的 open/close 驱动，句柄只是页面侧的 UI 资源。
  BleScanSheetHandle? _scanSheetHandle;

  @override
  void initState() {
    super.initState();
    _connection = ref.read(obdConnectionControllerProvider);
    // 挂 UI 接缝（扫描 sheet 开/关）与诊断作用域（轮询清单换全量启用
    // 清单）；页面销毁时全部摘除（ADR 0027 换防）。ECU 里程静默同步
    // 回调已提 App 级（runtime 装配，2026-11-18，不随页面挂摘）。
    _connection.attachUi(
      DiagnosticsConnectionUi(
        openScanSheet: _showScanSheet,
        closeScanSheet: _closeScanSheet,
      ),
    );
    _connection.setDiagnosticsScope(true);
    // 首帧先渲染「未连接」，连接动作延到首帧之后启动——状态机起点状态
    // 真实可达（widget 测试能按序断言全状态序列）。已连接/连接中/扫描中
    // 时 start 内部守卫直接返回（App 级连接复用，不重连）。
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _connection.start();
      // 进入诊断页即刷新一次（2026-12-20 拍板）：默认间隔 60s（2026-11-21
      // 起），已连接复用时不复位倒计时，进页面可能看到最多一分钟前的值。
      // manual=true：本次立即轮询的全量启用检测点里油量绕过门限直显原始
      // 值并重置基准（等同手动刷新一次）；半连接时先重试 0100 握手。
      _connection.requestImmediatePoll(manual: true);
    });
  }

  @override
  void dispose() {
    // App 级连接不随页面销毁（ADR 0027）：只摘接缝与作用域，轮询清单
    // 换回提醒页的核心两条（若连接还在，提醒页信息卡数据源接续）。
    _connection
      ..detachUi()
      ..setDiagnosticsScope(false);
    super.dispose();
  }

  /// UI port：开扫描 sheet。sheet 数据来自 controller 的 state.scan（纯
  /// 渲染器），关闭（任何方式）回告 controller 收尾。
  ///
  /// 返回 **false = 此刻开不了**：栈顶被别的 sheet 占着（调试终端的会话
  /// 日志 sheet 走 showGeneralDialog 压了一条路由）。此时不叠加，交给
  /// controller 撤销这次扫描、落可恢复态（2026-11-21 拍板）。
  bool _showScanSheet() {
    if (_scanSheetHandle != null) {
      return true;
    }
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) {
      return false;
    }
    _scanSheetHandle = showBleScanSheet(
      context,
      controller: _connection,
      onClosed: () {
        _scanSheetHandle = null;
        _connection.onScanSheetDismissed();
      },
    );
    return true;
  }

  /// UI port：关扫描 sheet（controller 主动关闭：点选成功/门禁失败）。
  void _closeScanSheet() {
    _scanSheetHandle?.close();
  }

  /// 返回键（pushed 子页，LunioTopBar leading 位，费用统计页先例）。
  Widget? _backKey() => widget.showBack
      ? LunioIconButton(
          icon: Icons.arrow_back_ios_new,
          tooltip: '返回',
          onPressed: () => context.pop(),
        )
      : null;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<LunioTokens>()!;
    // 检测点列表单门卫收口（费用统计页先例）：loading/error 整页占位。
    // 检测点每车一套（ADR 0021 修订节）：先取当前应用车辆，再 watch
    // 它自己的 family；无车时页面只给空态提示。
    final appliedCarAsync = ref.watch(appliedCarProvider);
    final appliedCar = appliedCarAsync.maybeWhen(
      data: (car) => car,
      orElse: () => null,
    );
    final carId = appliedCar?.id;
    final Widget body;
    if (appliedCarAsync.isLoading && !appliedCarAsync.hasValue) {
      body = const LoadingPage(title: '车辆诊断');
    } else if (appliedCarAsync.hasError && !appliedCarAsync.hasValue) {
      body = ErrorPage(
        title: '车辆诊断',
        error: appliedCarAsync.error!,
        leading: _backKey(),
      );
    } else if (carId == null) {
      body = LunioPage(
        title: '车辆诊断',
        leading: _backKey(),
        // 空态占位统一走 LunioEmptyCard（记录/加油/费用统计三页同文案
        // 先例），不手写 Padding + Center + Text。
        children: const [LunioEmptyCard('请先新增车辆')],
      );
    } else {
      final probesAsync = ref.watch(diagnosticsProbesProvider(carId));
      body = probesAsync.when(
        // skipLoadingOnReload：启停写库后的列表重算窗口保持旧内容渲染
        //（逐出重算只是换数据源，不该整页闪加载占位），fresh 到达自然重绘。
        skipLoadingOnReload: true,
        loading: () => const LoadingPage(title: '车辆诊断'),
        error: (error, stackTrace) =>
            ErrorPage(title: '车辆诊断', error: error, leading: _backKey()),
        data: (probes) {
          // 轮询快照与读数回退的数据源（不触发通知：列表由 provider 驱动）。
          _connection.setProbes(probes);
          return ListenableBuilder(
            listenable: _connection,
            builder: (context, _) => _buildContent(context, probes, appliedCar),
          );
        },
      );
    }
    // pushed 子页不经过 AppShell，Scaffold（页面底色）要自己提供——
    // 页内 InkWell/chips 需要 Material 祖先，与 AppShell 同款底色。
    return Scaffold(backgroundColor: tokens.background, body: body);
  }

  /// 三区内容组装：状态条 → 信息卡网格 → 调试终端。
  Widget _buildContent(
    BuildContext context,
    List<DiagnosticsProbe> probes,
    Car? appliedCar,
  ) {
    return LunioPage(
      title: '车辆诊断',
      leading: _backKey(),
      bottomPadding: 24,
      children: [
        _buildStatusCard(context),
        const SizedBox(height: 12),
        _buildInfoCards(context, probes, appliedCar),
        const SizedBox(height: 18),
        DiagnosticsDebugPanel(
          session: _connection.session,
          connected:
              _connection.state.phase == DiagnosticsConnectionPhase.connected,
          carLabel: '${appliedCar?.brand ?? ''} ${appliedCar?.model ?? ''}'
              .trim(),
          onVerificationLog: _connection.appendVerificationLog,
          onOpenSessionLogs: () => unawaited(
            showObdSessionLogSheet(
              context,
              currentRecordingFileName:
                  _connection.sessionLogSink?.currentRecordingFileName,
            ),
          ),
        ),
      ],
    );
  }

  /// 信息卡网格（2026-11-17 ADR 0029）：内置启用探针各对一张固定卡
  /// （油量 | 水温 / 电压 | 燃油修正），启用的自定义探针追加通用卡；
  /// 两张一行、IntrinsicHeight + Row stretch 等高（油量/水温卡高度不
  /// 一致的历史问题在此根治：所有卡统一「标题+右端时间 | 大字」两段
  /// 结构；滚动列表里 Row 自身拿到无界高度，必须先经 IntrinsicHeight
  /// 定高才能 stretch）。启用探针的
  /// 顺序保持 listProbes 的排序（内置按种子序、自定义按创建序）。
  Widget _buildInfoCards(
    BuildContext context,
    List<DiagnosticsProbe> probes,
    Car? appliedCar,
  ) {
    final halfConnected =
        _connection.state.phase == DiagnosticsConnectionPhase.halfConnected;
    final fuelProbe = _probeByCatalogKey(
      probes,
      DiagnosticsRepository.builtInFuelLevelKey,
    );
    final coolantProbe = _probeByCatalogKey(
      probes,
      DiagnosticsRepository.builtInCoolantKey,
    );
    final voltageProbe = _probeByCatalogKey(
      probes,
      DiagnosticsRepository.builtInVoltageKey,
    );
    final adapterVoltageProbe = _probeByCatalogKey(
      probes,
      DiagnosticsRepository.builtInAdapterVoltageKey,
    );
    final cvtProbe = _probeByCatalogKey(
      probes,
      DiagnosticsRepository.builtInCvtTempKey,
    );
    // 电压双源单卡（2026-12-20 拍板）：全连接读内置「电压」0142，半连接
    // 读内置「适配器电压」ATRV；管理页两条独立启停，诊断页始终只渲染
    // 一张「电压」卡，标题行角标标出当前来源。
    final activeVoltageProbe = halfConnected
        ? adapterVoltageProbe
        : voltageProbe;
    final fuelSnapshot = fuelProbe == null
        ? null
        : _connection.readingFor(fuelProbe);
    final coolantSnapshot = coolantProbe == null
        ? null
        : _connection.readingFor(coolantProbe);
    final cvtSnapshot = cvtProbe == null
        ? null
        : _connection.readingFor(cvtProbe);
    final voltageSnapshot = activeVoltageProbe == null
        ? null
        : _connection.readingFor(activeVoltageProbe);
    // 半连接车辆检测点角标：从未有过有效值 → 「需 ECU」；有旧实时/持久
    // 化值 → 「上次读数」（保留旧值、旧时间戳，不被半连接清空）。适配器级
    // 检测点仍正常轮询，不加半连接角标。
    String? halfVehicleBadge(ProbeReadingSnapshot? snapshot) {
      if (!halfConnected) {
        return null;
      }
      return snapshot == null ? '需 ECU' : '上次读数';
    }

    final cards = <Widget>[
      if (fuelProbe != null && fuelProbe.enabled)
        _ReadingCard(
          title: fuelProbe.name,
          snapshot: fuelSnapshot,
          badge: halfVehicleBadge(fuelSnapshot),
        ),
      if (coolantProbe != null && coolantProbe.enabled)
        _ReadingCard(
          title: coolantProbe.name,
          snapshot: coolantSnapshot,
          badge: halfVehicleBadge(coolantSnapshot),
          tone: _toneOf(coolantProbe, (v) {
            final c =
                v.celsius ??
                DiagnosticsRules.parseDisplayNumber(v.display, '℃');
            return c == null
                ? null
                : DiagnosticsRules.coolantTempTone(c.round());
          }),
        ),
      if (activeVoltageProbe != null && activeVoltageProbe.enabled)
        _ReadingCard(
          title: '电压',
          snapshot: voltageSnapshot,
          badge: halfConnected ? '适配器' : 'ECU',
          tone: _toneOf(activeVoltageProbe, (v) {
            final volts =
                v.volts ?? DiagnosticsRules.parseDisplayNumber(v.display, 'V');
            return volts == null
                ? null
                : halfConnected
                ? DiagnosticsRules.adapterVoltageTone(volts)
                : DiagnosticsRules.batteryVoltageTone(volts);
          }),
        ),
      if (cvtProbe != null && cvtProbe.enabled)
        _ReadingCard(
          title: cvtProbe.name,
          snapshot: cvtSnapshot,
          badge: halfVehicleBadge(cvtSnapshot),
          tone: _toneOf(cvtProbe, (v) {
            final c =
                v.celsius ??
                DiagnosticsRules.parseDisplayNumber(v.display, '℃');
            return c == null
                ? null
                : DiagnosticsRules.cvtOilTempTone(c.round());
          }),
        ),
      ...probes.where((probe) => probe.enabled && probe.catalogKey == null).map(
        (probe) {
          final snapshot = _connection.readingFor(probe);
          final vehicleProbe =
              halfConnected &&
              !DiagnosticsRules.isAdapterLevelCommand(probe.command);
          return _CustomProbeCard(
            probe: probe,
            snapshot: snapshot,
            badge: vehicleProbe ? halfVehicleBadge(snapshot) : null,
          );
        },
      ),
    ];
    return Column(
      children: [
        for (var i = 0; i < cards.length; i += 2) ...[
          if (i > 0) const SizedBox(height: 12),
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: cards[i]),
                if (i + 1 < cards.length) ...[
                  const SizedBox(width: 12),
                  Expanded(child: cards[i + 1]),
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  /// 读数色档判定：实时有效读数优先；**持久化回退也染**（2026-11-18
  /// 深审收敛口径：ADR 0029 决定 4「percent 持久化→回退按旧值染」以
  /// 实现为准补齐）——燃油修正 percent 持久化，回退显旧值+旧色档；
  /// 水温/电压 celsius/volts 不持久化，回退场景由 [valuePick] 内部从
  /// display 文本解析兜底（DiagnosticsRules.parseDisplayNumber，2026-11-19
  /// 拍板修复「进程重开回黑」）。[valuePick] 返回 null（解析也失败）时
  /// 不染（ink 色）。
  DiagnosticsReadingTone? _toneOf(
    DiagnosticsProbe probe,
    DiagnosticsReadingTone? Function(ObdValue) valuePick,
  ) {
    final reading = _connection.readingFor(probe)?.reading;
    if (reading is! ObdValue) {
      return null;
    }
    return valuePick(reading);
  }

  /// 按内置 catalogKey 定位内置检测点（信息卡数据源；key 常量与种子
  /// 对账共用一份，DiagnosticsRepository 单一事实源）。
  DiagnosticsProbe? _probeByCatalogKey(
    List<DiagnosticsProbe> probes,
    String catalogKey,
  ) {
    for (final probe in probes) {
      if (probe.catalogKey == catalogKey) {
        return probe;
      }
    }
    return null;
  }

  /// 状态条（第一区，2026-11-19 拍板改版）：整卡可点分派连接/断开/
  /// 重连（相位矩阵：已连接/半连接=断开、已断开=重连、未连接=start、
  /// 扫描中/连接中无动作），右侧行尾只留进行性动作：已连接/半连接=放大
  /// 刷新按钮（与提醒页信息卡同一份样式：26 号 refresh 图标、primary
  /// 色）、未连接/扫描中=选择设备、连接中/已断开无行尾。
  Widget _buildStatusCard(BuildContext context) {
    final tokens = Theme.of(context).extension<LunioTokens>()!;
    final state = _connection.state;
    final (label, tone) = switch (state.phase) {
      DiagnosticsConnectionPhase.idle => ('未连接', LunioStatusTone.warning),
      DiagnosticsConnectionPhase.scanning => ('扫描中', LunioStatusTone.warning),
      DiagnosticsConnectionPhase.connecting => ('连接中', LunioStatusTone.warning),
      DiagnosticsConnectionPhase.connected => ('已连接', LunioStatusTone.normal),
      DiagnosticsConnectionPhase.halfConnected => (
        '半连接',
        LunioStatusTone.warning,
      ),
      DiagnosticsConnectionPhase.disconnected => (
        '已断开',
        LunioStatusTone.danger,
      ),
    };
    final hintText = switch (state.phase) {
      DiagnosticsConnectionPhase.idle => '未连接适配器',
      DiagnosticsConnectionPhase.scanning => obdScanningHint,
      DiagnosticsConnectionPhase.connecting => '正在建立连接…',
      DiagnosticsConnectionPhase.connected => '已连接 · 正在轮询启用检测点',
      DiagnosticsConnectionPhase.halfConnected => '适配器已连上，但 ECU 无响应（检查点火开关）',
      DiagnosticsConnectionPhase.disconnected => state.statusError ?? '连接已断开',
    };
    // 整卡点击分派（进行中相位无动作防误触，2026-11-19 拍板矩阵）。
    void onCardTap() {
      switch (state.phase) {
        case DiagnosticsConnectionPhase.connected:
        case DiagnosticsConnectionPhase.halfConnected:
          unawaited(_connection.disconnectManually());
        case DiagnosticsConnectionPhase.disconnected:
        case DiagnosticsConnectionPhase.idle:
          unawaited(_connection.start());
        case DiagnosticsConnectionPhase.scanning:
        case DiagnosticsConnectionPhase.connecting:
          break;
      }
    }

    // 行尾动作（按相位显隐）：已连接/半连接=立即刷新（样式对齐提醒页
    // 信息卡 IconButton refresh 26）；未连接/扫描中=选择设备（重开扫描
    // sheet 的再入口）；连接中/已断开无行尾（重连走整卡点击）。
    return LunioTappableCard(
      onTap: onCardTap,
      child: Row(
        children: [
          LunioStatusBadge(label: label, tone: tone),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              hintText,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: tokens.muted),
            ),
          ),
          if (state.phase == DiagnosticsConnectionPhase.connected ||
              state.phase == DiagnosticsConnectionPhase.halfConnected)
            IconButton(
              tooltip: '立即刷新',
              // 手动刷新 = 直显当前状态（油量不过门限，2026-11-21 拍板）。
              onPressed: () => _connection.requestImmediatePoll(manual: true),
              icon: const Icon(Icons.refresh, size: 26),
              color: tokens.primary,
            ),
          if (state.phase == DiagnosticsConnectionPhase.idle ||
              state.phase == DiagnosticsConnectionPhase.scanning)
            TextButton(
              onPressed: () => unawaited(_connection.openScan()),
              style: TextButton.styleFrom(
                backgroundColor: tokens.surface2,
                foregroundColor: tokens.primary,
                minimumSize: const Size(0, 34),
                padding: const EdgeInsets.symmetric(horizontal: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(tokens.radiusSmall),
                  side: BorderSide(color: tokens.line),
                ),
              ),
              child: const Text('选择设备'),
            ),
        ],
      ),
    );
  }
}

/// 信息卡通用组件（2026-11-17 ADR 0029）：固定两段结构——标题行（标
/// 题 + 右端最后更新时间）+ 大字值行，所有卡等高（Row stretch）。
/// 显示语义与 DiagnosticsConnectionController.readingFor 同源：实时有
/// 值优先、实时无数据不遮蔽持久化最后值（显示旧值+旧时间；色档按回退
/// 值算，燃油修正 percent 持久化按旧值染、水温/电压数值不持久化自然
/// 不染——见 [_toneOf]）、从未有过有效值才灰态「无数据」。
class _ReadingCard extends StatelessWidget {
  const _ReadingCard({
    required this.title,
    required this.snapshot,
    this.badge,
    this.tone,
  });

  /// 卡标题（内置卡显短标题：油量/水温/电压/燃油修正）。
  final String title;

  /// 读取调用（实时优先、持久化回退；null = 从未有过有效值 → 灰态）。
  final ProbeReadingSnapshot? snapshot;

  /// 标题行来源/半连接角标（2026-12-20 拍板）：电压卡「适配器」/「ECU」；
  /// 半连接时车辆检测点「需 ECU」（从未读到）或「上次读数」（保留旧值）。
  final String? badge;

  /// 色档（null = 不染色，ink 色）。只对实时有效读数判定（见
  /// _toneOf）；celsius/volts 不持久化，回退显示自然不染。
  final DiagnosticsReadingTone? tone;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<LunioTokens>()!;
    final snapshot = this.snapshot;
    final reading = snapshot?.reading;
    final isNoData = reading is ObdNoData || snapshot == null;
    final timeText = snapshot == null
        ? '未更新'
        : formatReadingTime(snapshot.at, now: DateTime.now());
    final valueColor = isNoData
        ? tokens.subtle
        : switch (tone) {
            DiagnosticsReadingTone.normal => tokens.success,
            DiagnosticsReadingTone.warning => tokens.warning,
            DiagnosticsReadingTone.danger => tokens.danger,
            _ => tokens.ink,
          };
    final valueLine = <Widget>[
      Expanded(
        child: Text(
          reading?.display ?? '—',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.headlineMedium?.copyWith(
            fontWeight: FontWeight.w800,
            color: valueColor,
          ),
        ),
      ),
    ];
    return LunioCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(title, style: Theme.of(context).textTheme.bodySmall),
              if (badge != null) ...[
                const SizedBox(width: 6),
                _ProbeBadge(text: badge!),
              ],
              const Spacer(),
              Text(
                timeText,
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: tokens.muted),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(children: valueLine),
        ],
      ),
    );
  }
}

/// 自定义探针通用卡（2026-11-17 ADR 0029）：名称 + 当前值 + 时间。
/// ECU 里程同步已 App 级静默（2026-11-18 修订节），卡上无确认入口。
class _CustomProbeCard extends StatelessWidget {
  const _CustomProbeCard({
    required this.probe,
    required this.snapshot,
    this.badge,
  });

  final DiagnosticsProbe probe;

  final ProbeReadingSnapshot? snapshot;

  /// 半连接且车辆级指令：`需 ECU` / `上次读数`；适配器级指令为 null。
  final String? badge;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<LunioTokens>()!;
    final snapshot = this.snapshot;
    final reading = snapshot?.reading;
    final isNoData = reading is ObdNoData || snapshot == null;
    final timeText = snapshot == null
        ? '未更新'
        : formatReadingTime(snapshot.at, now: DateTime.now());
    return LunioCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  probe.name,
                  style: Theme.of(context).textTheme.bodySmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (badge != null) ...[
                const SizedBox(width: 6),
                _ProbeBadge(text: badge!),
                const SizedBox(width: 6),
              ],
              Text(
                timeText,
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: tokens.muted),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Text(
                  reading?.display ?? '—',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                    fontWeight: FontWeight.w800,
                    color: isNoData ? tokens.subtle : tokens.ink,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 信息卡标题行小角标（2026-12-20 拍板）。低对比中性底，不抢值行色档的
/// 语义；用 `labelSmall` 保证与标题/时间戳同一 title 行不挤爆。
class _ProbeBadge extends StatelessWidget {
  const _ProbeBadge({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final tokens = Theme.of(context).extension<LunioTokens>()!;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: tokens.surface2,
        borderRadius: BorderRadius.circular(tokens.radiusSmall),
        border: Border.all(color: tokens.line),
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: tokens.muted,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
