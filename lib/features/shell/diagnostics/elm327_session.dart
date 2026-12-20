// ELM327 会话决策体（ADR 0020）：连接→AT 初始化序列→串行轮询编排的
// plain-Dart 解析控制器。不碰 BuildContext；transport、超时、轮询间
// 隔、延时与时钟经构造注入（接法同记录表单控制器先例），单测零真实
// 等待、completer 驱动 await 边界。
//
// ≈ Java 的有状态 Service + ScheduledExecutorService：connect ≈ 建连
// +握手，startPolling ≈ 调度串行任务循环，disconnect ≈ 取消任务；事
// 件经 broadcast Stream 广播（≈ ApplicationEvent）。
//
// 会话是一次性对象：connect → (startPolling)* → disconnect；重连 =
// 新建会话实例（story 7 手动重连由页面新建，本类不自动重连，ADR
// 0020"不自动重连、不做后台保活"）。构造后状态 idle；disconnect 后
// 状态终态 disconnected，不可再 connect。
import 'dart:async';
import 'dart:convert';
import 'dart:collection';
import 'dart:typed_data';

import '../../../domain/entities/diagnostics_probe.dart';
import '../../../domain/rules/diagnostics_rules.dart';
import 'elm327_parser.dart';
import 'obd_transport.dart';

/// 会话级可辨识错误（票 04 验收：序列失败上抛可辨识错误）。初始化失
/// 败、发送失败、主动断开中断在途请求，统一翻译成本类型。
class Elm327SessionException implements Exception {
  const Elm327SessionException(this.message, [this.cause]);

  final String message;
  final Object? cause;

  @override
  String toString() =>
      'Elm327SessionException: $message${cause == null ? '' : ' ($cause)'}';
}

/// 单条指令等提示符超时（[Elm327SessionException] 子类）：轮询侧映射
/// 行级"无数据"，连接初始化侧归并进初始化失败。
class Elm327TimeoutException extends Elm327SessionException {
  Elm327TimeoutException(String command) : super('指令 $command 等提示符超时');
}

/// 会话状态：idle（未连）→ connecting → connected（全连接 = 适配器 +
/// ECU 均应答）或 halfConnected（半连接 = 适配器在线但 ECU 未应答，
/// 2026-12-20 拍板）；链路失败/主动断开 → disconnected（终态）。
///
/// 半连接与全连接之间可在轮询期间自动升降级（ECU 点火开关变化）：
/// 半连接后台周期重试 0100 握手，成功转全连接；全连接每个自动轮次
/// 开头复检 0100，失效则转半连接。
enum Elm327SessionState {
  idle,
  connecting,
  halfConnected,
  connected,
  disconnected,
}

/// 会话事件（[Elm327Session.events] 流广播；页面状态条/值卡/行列表
/// 消费）。
sealed class Elm327SessionEvent {
  const Elm327SessionEvent();
}

/// 连接成功（AT 序列完成 + ECU 握手 0100 有 41 00 数据行，ADR 0029）。
final class Elm327Connected extends Elm327SessionEvent {
  const Elm327Connected();
}

/// 半连接（2026-12-20 拍板）：AT 序列完成（适配器在线），但 ECU 握手
/// 0100 超时或返回 NO DATA/UNABLE TO CONNECT。此时只轮询适配器级检测
/// 点（AT 指令，如 ATRV），后台周期重试握手，成功后补发
/// [Elm327Connected] 并恢复全量轮询。
final class Elm327HalfConnected extends Elm327SessionEvent {
  const Elm327HalfConnected();
}

/// 半连接后台重试 0100 仍未等到 ECU（仍停留半连接）。控制器收到后清掉
/// 本次进入/手动刷新的油量放行旗，避免 ECU 很久以后才恢复时把那次刷新
/// 之外的第一条自动油量读数当成手动值直显并写库。
final class Elm327EcuRetryFailed extends Elm327SessionEvent {
  const Elm327EcuRetryFailed();
}

/// 连接断开（初始化失败/链路错误/显式断开）。[cause] 供状态条错误文
/// 案与日志。
final class Elm327Disconnected extends Elm327SessionEvent {
  const Elm327Disconnected(this.cause);

  final Object? cause;
}

/// 单条检测点一轮读取结果（值或行级无数据）。
final class Elm327ProbeReading extends Elm327SessionEvent {
  const Elm327ProbeReading({
    required this.probeId,
    required this.reading,
    required this.at,
    this.frameText,
    required this.header,
  });

  /// 检测点行 id（轮询快照来自库表，恒有 id）。
  final int probeId;
  final ObdReading reading;

  /// 读取时间（story 14 行尾"最后更新时间"的数据源；注入时钟）。
  final DateTime at;

  /// 提示符前的完整帧文本（多 ECU/多行帧原样，含 `0:` 行号）；
  /// 超时等「没有帧」的情形为 null。会话日志的 `raw` 字段取它——
  /// 2026-11-21 拍板「日志要原始的」：解析值只影响卡片，原始字节
  /// 必须留档，否则离线无法复核解析是否误杀、帧是否完整。
  final String? frameText;

  /// 本条读取时实际生效的请求头（规整形态，无 ATSH 前缀）。私有 DID
  /// 走物理寻址，事后分析必须知道当时的头，否则复现不了。
  final String header;
}

/// 调试终端一次原始往返（2026-11-21）：命令 + 提示符前的完整帧 +
/// 当时生效的头；失败时 [error] 非空、[frameText] 为 null。
///
/// 只用于落会话日志。一键检测整段已含全部往返，它的执行器传
/// `logExchange: false` 抑制本事件，避免同一份数据写两遍。
final class Elm327RawExchange extends Elm327SessionEvent {
  const Elm327RawExchange({
    required this.command,
    required this.header,
    required this.at,
    this.frameText,
    this.error,
  });

  final String command;
  final String header;
  final DateTime at;
  final String? frameText;
  final Object? error;
}

/// ELM327 会话控制器（职责与生命周期见文件头）。
class Elm327Session {
  Elm327Session({
    required this._transport,
    DateTime Function()? now,
    Future<void> Function(Duration)? delay,
    this.responseTimeout = const Duration(seconds: 5),
  }) : _now = now ?? DateTime.now,
       _delay = delay ?? _realDelay;

  final OBDTransport _transport;
  final DateTime Function() _now;
  final Future<void> Function(Duration) _delay;

  /// 响应超时（单条指令等 `>` 的上限；真机联调再定）。
  final Duration responseTimeout;

  /// 轮询调度拍（ADR 0023）：每个检测点自己的 [DiagnosticsProbe
  /// .refreshIntervalSeconds] 按这个 1 秒拍倒计时，默认 60 秒
  /// （2026-11-21 起；此前 10）。
  static const Duration pollTick = Duration(seconds: 1);

  static Future<void> _realDelay(Duration d) => Future<void>.delayed(d);

  /// AT 初始化序列（实车验证口径，ADR 0020 决定 2）：ATZ 复位 →
  /// ATE0 关回显 → ATL0 关行馈送 → ATSP 7 显式指定 CAN 协议。ATSP 7
  /// 必发不省略（实车验证：协议复位后发 PID 全 NO DATA）。发送前逐条
  /// 规整（normalizeObdCommand）。
  static const List<String> initSequence = ['ATZ', 'ATE0', 'ATL0', 'ATSP 7'];

  /// ECU 握手探测指令（2026-11-18 深审修复顺带补全被截断的注释）：OBD-II
  /// 法规强制的支持位图查询（0100），所有 OBD-II 车必响应——本车实测三
  /// ECU 各回一行 `41 00 xx xx xx xx`。AT 序列成功只证明适配器在线，
  /// ECU 睡眠（点火 OFF）时发 PID 会回 NO DATA/UNABLE TO CONNECT 或超时。
  static const String ecuHandshakeCommand = '0100';

  /// 半连接后台重试 ECU 握手的间隔秒数（2026-12-20 拍板）。半连接时
  /// 只有适配器级检测点（如 ATRV）在轮询；到点重发 0100，成功即升级全
  /// 连接并恢复全部启用检测点轮询。
  static const int ecuHandshakeRetrySeconds = 6;

  /// 默认功能寻址头（2026-11-18 深审修复）：ATSP 7（29-bit CAN）下适配
  /// 器出厂默认头 = DB 33 F1（诊断仪功能寻址）。轮询/原始命令统一以它
  /// 为「当前头」跟踪基准，探针带 header 时先切再发。
  static const String defaultHeader = 'DB33F1';

  /// 当前适配器请求头跟踪值（规整形态，无 ATSH 前缀；connect 重置为
  /// [defaultHeader]）。轮询链路按探针 header 按需切换（见 _ensureHeader），
  /// 调试终端 ATSH 原始命令经 sendRawCommand 登记，跟踪不脱钩。
  String _activeHeader = defaultHeader;

  final _events = StreamController<Elm327SessionEvent>.broadcast();

  /// 会话事件流（broadcast；不重放历史，页面 initState 先听后连）。
  Stream<Elm327SessionEvent> get events => _events.stream;

  Elm327SessionState _state = Elm327SessionState.idle;

  /// 当前会话状态。
  Elm327SessionState get state => _state;

  /// 轮询循环是否已启动（控制器在升级事件里判断是否需要首次 startPolling）。
  bool get isPolling => _pollLoop != null;

  bool get _linkReady =>
      _state == Elm327SessionState.connected ||
      _state == Elm327SessionState.halfConnected;

  StreamSubscription<Uint8List>? _byteSub;
  final _assembler = ObdFrameAssembler();
  final _frames = Queue<String>();
  bool _stopPolling = false;
  bool _skipNextEcuCheck = false;
  int _handshakeRetrySeconds = 0;
  Future<void>? _pollLoop;
  Completer<String>? _frameWaiter;
  int _generation = 0;

  /// 每个检测点剩余秒数（ADR 0023，每车检测点独立间隔）。
  final Map<int, int> _remainingSeconds = {};

  /// 调试模式暂停旗：true 时自动轮询停拍，等待恢复。
  bool _paused = false;

  /// 可被手动刷新/暂停/停止提前唤醒的一秒睡眠。
  Completer<void>? _wakeSleep;

  /// 唤醒请求在睡眠尚未挂起时到达（例如轮询正等当前应答/下一拍即将
  /// 进入睡眠）：先记下，下一次 [_sleepPoll] 直接返回，避免丢失唤醒
  /// 白等一整秒。手动刷新/进页面/回前台都走 [_wakePoll]，不能漏。
  bool _wakeRequested = false;

  /// 已释放旗（dispose 首行置位）：之后禁止状态回写与事件投递——迟到
  /// 的建链成功、断开、轮询结果都不得再碰已关闭的事件流（否则
  /// StateError 经 unawaited 链逃逸）。
  bool _disposed = false;

  /// 事件投递单一出口：释放后/流关闭后静默丢弃。
  void _emit(Elm327SessionEvent event) {
    if (_disposed || _events.isClosed) {
      return;
    }
    _events.add(event);
  }

  /// 释放后安全退出（每个 await 后复检；页面退出/关闭 sheet 取消连接
  /// 的竞态窗）。
  void _throwIfDisposed() {
    if (_disposed) {
      throw const Elm327SessionException('会话已释放');
    }
  }

  /// 连接并跑完 AT 初始化序列 + ECU 握手。AT 序列成功且 ECU 握手有
  /// 0100 数据行 → connected + [Elm327Connected]；AT 序列成功但 ECU
  /// 无应答（超时/全错误行）→ halfConnected + [Elm327HalfConnected]
  /// （2026-12-20 拍板：不再当连接失败）；AT 序列或传输失败 → 状态
  /// disconnected、发 [Elm327Disconnected]，并上抛
  /// [Elm327SessionException]。
  ///
  /// AT 序列逐条"发指令 → 等提示符帧"（每条成功 = 收到 `>`，不校验
  /// banner/OK 内容——适配器差异大，内容校验脆弱）。序列末尾追加
  /// ECU 握手（[_probeEcuHandshake]）：决定全连接还是半连接。
  Future<void> connect() async {
    if (_state != Elm327SessionState.idle) {
      throw StateError('connect() 只允许从 idle 进入（当前 $_state）');
    }
    if (_disposed) {
      throw const Elm327SessionException('会话已释放');
    }
    _state = Elm327SessionState.connecting;
    // 头跟踪重置（会话一次性对象，重连 = 新实例；防御直连复用场景）：
    // ATZ 复位后适配器回出厂默认功能寻址头。
    _activeHeader = defaultHeader;
    try {
      await _transport.connect();
      _throwIfDisposed();
      // 先订阅再发首条指令，ATZ 横幅早到不丢字节。
      _byteSub = _transport.byteStream.listen(
        _onBytes,
        onError: _onLinkLost,
        onDone: () => _onLinkLost('字节流关闭'),
        cancelOnError: true,
      );
      for (final command in Elm327Session.initSequence) {
        await _request(normalizeObdCommand(command));
        _throwIfDisposed();
      }
      final ecuOnline = await _probeEcuHandshake();
      _throwIfDisposed();
      if (ecuOnline) {
        _state = Elm327SessionState.connected;
        _skipNextEcuCheck = true;
        _emit(const Elm327Connected());
      } else {
        _state = Elm327SessionState.halfConnected;
        _handshakeRetrySeconds = ecuHandshakeRetrySeconds;
        _emit(const Elm327HalfConnected());
      }
      return;
    } catch (e) {
      _markDisconnected(e);
      await _teardown();
      throw Elm327SessionException('AT 初始化序列失败', e);
    }
  }

  /// ECU 握手探测（2026-11-17 拍板，ADR 0029）：发 [ecuHandshakeCommand]
  /// （0100），强正向判定 ECU 在线。判定口径：
  /// - 超时（连 `>` 都没等到）= ECU 无响应；
  /// - 帧到达但没有 `41 00` 数据行（NO DATA / UNABLE TO CONNECT / 过程
  ///   行）= ECU 无响应（半连接）；
  /// - 匹配到 0100 支持位图响应行 = ECU 在线（全连接）。
  ///
  /// 2026-12-20 起不再上抛错误：返回 false 由 connect 落半连接，轮询
  /// 期间周期重试。发送/链路级异常仍照常上抛（整条连接失败）。
  Future<bool> _probeEcuHandshake() async {
    String frame;
    try {
      frame = await _request(Elm327Session.ecuHandshakeCommand);
    } on Elm327TimeoutException {
      return false;
    }
    final lines = obdFrameLines(
      frame,
      sentCommand: Elm327Session.ecuHandshakeCommand,
    );
    // 强正向判定（2026-11-18 深审）：必须匹配到 0100 的数据行（形如
    // `41 00 ...`，matchResponseLine 按 service|0x40 + pid 提取）才算
    // ECU 在线。弱正向（"存在非错误行"）会被 SEARCHING.../BUS INIT...
    // 等过程行击穿；负向（"全是错误行"）会在过程行+错误行混合时漏判
    // ——只有见到 ECU 的 0100 支持位图响应本身才算 ECU 在线，其余落
    // 半连接（适配器可继续跑适配器级检测点）。
    return matchResponseLine(lines, Elm327Session.ecuHandshakeCommand) != null;
  }

  /// 启动串行轮询循环（要求 connected 或 halfConnected；已启动再调抛
  /// StateError）。
  /// 每轮开头经 [enabledProbes] 取一次"启用检测点"快照——启停下一轮
  /// 生效、不中断当前轮；一轮 = 串行发全部启用项，每条等响应或超时
  /// （单条超时 → 行级无数据、不阻塞后续），单条链路级失败 → 整轮退
  /// 出 + 断开事件。停轮/断开在探测点边界与轮间延时后检查点退出。
  void startPolling({
    required List<DiagnosticsProbe> Function() enabledProbes,
  }) {
    if (_state != Elm327SessionState.connected &&
        _state != Elm327SessionState.halfConnected) {
      throw StateError('startPolling() 要求已连接（当前 $_state）');
    }
    if (_pollLoop != null) {
      throw StateError('轮询已启动，不要重复调用');
    }
    _stopPolling = false;
    _paused = false;
    _remainingSeconds.clear();
    _pollLoop = _poll(enabledProbes);
  }

  /// 停轮：不中断当前条请求（等它响应或超时），检查点退出循环。可重
  /// 入，幂等。
  void stopPolling() {
    _stopPolling = true;
    _wakePoll();
  }

  /// 手动刷新（ADR 0023）：把所有已知检测点的倒计时清零并唤醒睡眠，
  /// 下一拍立即轮询全部启用项；自动间隔随之重置。
  void requestImmediatePoll() {
    for (final id in _remainingSeconds.keys.toList()) {
      _remainingSeconds[id] = 0;
    }
    // 半连接时刷新/进页面也立即重试一次 ECU 握手，成功即升级全连接。
    if (_state == Elm327SessionState.halfConnected) {
      _handshakeRetrySeconds = 0;
    } else if (_state == Elm327SessionState.connected) {
      // 手动刷新/进页面/回前台补的这一轮不插 0100 复检：只抓当前读数，
      // 复检留给下一个自然到点的自动轮次。
      _skipNextEcuCheck = true;
    }
    _wakePoll();
  }

  /// 调试模式暂停（ADR 0023）：置暂停旗并等在途请求收尾；之后自动轮
  /// 询不再发新请求，原始命令可以独占链路。可重复调用。
  Future<void> pausePolling() async {
    _paused = true;
    _wakePoll();
    while (_frameWaiter != null && !_disposed) {
      await _delay(const Duration(milliseconds: 50));
    }
  }

  /// 恢复自动轮询（调试退出/一键采集收尾）。
  void resumePolling() {
    _paused = false;
    if (_state == Elm327SessionState.connected) {
      _skipNextEcuCheck = true;
    }
    _wakePoll();
  }

  /// 调试终端原始命令（ADR 0023）：规整后走与轮询同一条串行链路，
  /// 返回提示符前的完整帧文本。调用方应先 [pausePolling]，避免与自动
  /// 轮询抢占；未连接抛会话异常。
  ///
  /// [logExchange]（2026-11-21）：成功/失败都发一条 [Elm327RawExchange]
  /// 供会话日志落盘。一键检测把整段日志（含全部往返）单独写入会话文件，
  /// 它的执行器传 false 抑制，避免同一份数据写两遍。
  Future<String> sendRawCommand(
    String command, {
    bool logExchange = true,
  }) async {
    if (!_linkReady) {
      throw const Elm327SessionException('未连接');
    }
    final normalized = normalizeObdCommand(command);
    if (normalized.isEmpty) {
      throw ArgumentError('指令不能为空');
    }
    try {
      final frame = await _request(normalized);
      // ATSH 原始命令登记跟踪头（2026-11-18 深审修复，问题 3）：调试
      // ATSH 绕过轮询链路的 _ensureHeader，成功后登记防跟踪脱钩；失败
      // （异常穿出）不登记——适配器状态未知，下一轮按需重切。
      final match = _atshPattern.firstMatch(normalized);
      if (match != null) {
        _activeHeader = match.group(1)!;
      }
      if (logExchange) {
        _emit(
          Elm327RawExchange(
            command: normalized,
            header: _activeHeader,
            at: _now(),
            frameText: frame,
          ),
        );
      }
      return frame;
    } catch (error) {
      // 失败也留档：调试时最想知道的恰恰是「这条为什么没回来」。
      if (logExchange) {
        _emit(
          Elm327RawExchange(
            command: normalized,
            header: _activeHeader,
            at: _now(),
            error: error,
          ),
        );
      }
      rethrow;
    }
  }

  /// ATSH 原始命令匹配（规整后无空格形态，如 ATSHDA1EF1 / ATSHDB33F1）。
  static final RegExp _atshPattern = RegExp(r'^ATSH([0-9A-F]+)$');

  Future<void> _poll(List<DiagnosticsProbe> Function() enabledProbes) async {
    try {
      while (!_stopPolling && !_disposed) {
        if (!_linkReady) {
          return;
        }
        if (_paused) {
          await _sleepPoll();
          continue;
        }
        // 半连接后台重试 ECU 握手（每 [ecuHandshakeRetrySeconds] 拍一次）：
        // 成功即升级全连接并补轮询车辆检测点，失败保持半连接。
        if (_state == Elm327SessionState.halfConnected &&
            _handshakeRetrySeconds <= 0) {
          final online = await _runHandshakeCheck();
          if (online == null) {
            return;
          }
          if (online) {
            _promoteToFull();
          } else {
            _handshakeRetrySeconds = ecuHandshakeRetrySeconds;
            _emit(const Elm327EcuRetryFailed());
          }
        }
        if (!_linkReady || _paused) {
          await _sleepPoll();
          continue;
        }
        final allProbes = enabledProbes()
            .where((probe) => probe.id != null)
            .toList();
        // 全连接复检（2026-12-20 拍板）：每个自动轮次起点发一次 0100，
        // 确认 ECU 仍在线；点火关闭/ECU 掉线时降级为半连接，只保留
        // 适配器级轮询。刚完成握手的那一轮跳过，不重复发。
        if (_state == Elm327SessionState.connected) {
          final fullDue = [
            for (final probe in allProbes)
              if ((_remainingSeconds[probe.id!] ?? 0) <= 0) probe,
          ];
          if (fullDue.isNotEmpty) {
            if (_skipNextEcuCheck) {
              _skipNextEcuCheck = false;
            } else {
              final online = await _runHandshakeCheck();
              if (online == null) {
                return;
              }
              if (!online) {
                _downgradeToHalf();
              }
            }
          }
        }
        if (!_linkReady || _paused) {
          await _sleepPoll();
          continue;
        }
        // 半连接只轮询适配器级检测点（AT 指令）；依赖 ECU 的车辆检测点
        // 不轮询，升级后因无倒计时记录而立即补跑。
        final probes = _state == Elm327SessionState.halfConnected
            ? allProbes
                  .where(
                    (probe) =>
                        DiagnosticsRules.isAdapterLevelCommand(probe.command),
                  )
                  .toList()
            : allProbes;
        for (final probe in probes) {
          _remainingSeconds.putIfAbsent(probe.id!, () => 0);
        }
        final ids = {for (final probe in probes) probe.id!};
        _remainingSeconds.removeWhere((id, _) => !ids.contains(id));
        final due = [
          for (final probe in probes)
            if ((_remainingSeconds[probe.id!] ?? 0) <= 0) probe,
        ];
        if (due.isEmpty) {
          _tickRemaining(ids);
          _tickHandshakeRetry();
          await _sleepPoll();
          continue;
        }
        final dueIds = {for (final probe in due) probe.id!};
        for (final probe in due) {
          if (_stopPolling || _disposed || !_linkReady) {
            return;
          }
          if (_paused) {
            // 暂停时停止本轮余下条目；它们的倒计时保持 0，恢复后立即
            // 补跑（调试终端独占链路）。
            break;
          }
          final keep = await _pollOne(probe);
          if (!keep) {
            return;
          }
          _remainingSeconds[probe.id!] = probe.refreshIntervalSeconds;
        }
        for (final id in ids) {
          if (!dueIds.contains(id)) {
            final value = _remainingSeconds[id] ?? 0;
            if (value > 0) {
              _remainingSeconds[id] = value - 1;
            }
          }
        }
        _tickHandshakeRetry();
        await _sleepPoll();
      }
    } finally {
      _pollLoop = null;
    }
  }

  /// 轮询期间执行一次 0100 握手检查：true = ECU 在线；false = 无响应/
  /// 无 41 00 行；null = 轮已停或链路级失败（已标记断开）。
  Future<bool?> _runHandshakeCheck() async {
    try {
      final online = await _probeEcuHandshake();
      if (_stopPolling || _disposed) {
        return null;
      }
      return online;
    } on Elm327SessionException {
      _markDisconnected(const Elm327SessionException('轮询中链路失败'));
      return null;
    }
  }

  void _promoteToFull() {
    _state = Elm327SessionState.connected;
    _skipNextEcuCheck = true;
    _handshakeRetrySeconds = 0;
    _emit(const Elm327Connected());
  }

  void _downgradeToHalf() {
    _state = Elm327SessionState.halfConnected;
    _handshakeRetrySeconds = ecuHandshakeRetrySeconds;
    _emit(const Elm327HalfConnected());
  }

  void _tickHandshakeRetry() {
    if (_state == Elm327SessionState.halfConnected &&
        _handshakeRetrySeconds > 0) {
      _handshakeRetrySeconds--;
    }
  }

  /// 每秒一拍的倒计时（ADR 0023）：每个检测点按自己的
  /// `refreshIntervalSeconds` 到期。
  void _tickRemaining(Set<int> ids) {
    for (final id in ids) {
      final value = _remainingSeconds[id] ?? 0;
      if (value > 0) {
        _remainingSeconds[id] = value - 1;
      }
    }
  }

  /// 单条检测点读取：值/无数据都发事件；链路级失败标记断开并返回
  /// false（整轮退出）。
  ///
  /// header 切换（2026-11-18 深审修复，问题 3）：探针带 header 时先
  /// ATSH 切头再发指令，无 header 探针先恢复默认功能寻址头——否则
  /// 222301（须 ATSH DA1EF1 物理寻址）在默认功能头下永久 NO DATA
  /// （实车日志确认）。当前头一致时零开销跳过，普通 mode 01 探针零
  /// 新增总线流量。头切换超时与指令超时同档：单条无数据、不连坐。
  Future<bool> _pollOne(DiagnosticsProbe probe) async {
    final probeId = probe.id!;
    final command = normalizeObdCommand(probe.command);
    try {
      await _ensureHeader(_targetHeaderOf(probe));
      final frame = await _request(command);
      final reading = parseProbeResponse(
        command: command,
        parseType: probe.parseType,
        frameText: frame,
      );
      _emit(
        Elm327ProbeReading(
          probeId: probeId,
          reading: reading,
          at: _now(),
          frameText: frame,
          header: _activeHeader,
        ),
      );
      return true;
    } on Elm327TimeoutException {
      _emit(
        Elm327ProbeReading(
          probeId: probeId,
          reading: const ObdNoData('超时'),
          at: _now(),
          header: _activeHeader,
        ),
      );
      return true;
    } on Elm327SessionException {
      // 链路/会话级失败（send 失败、断开中断、头切换链路失败）：整轮
      // 退出 + 断开事件，连接级语义（story 16）。
      _markDisconnected(const Elm327SessionException('轮询中链路失败'));
      return false;
    } catch (e) {
      // 其他异常（解析缺陷等非链路问题）归单条无数据，不连坐断连语义、
      // 不中断轮询。
      _emit(
        Elm327ProbeReading(
          probeId: probeId,
          reading: ObdNoData('读取失败：$e'),
          at: _now(),
          header: _activeHeader,
        ),
      );
      return true;
    }
  }

  /// 探针目标头（规整形态）：probe.header 有值取其规整值（去空白+大
  /// 写），否则默认功能寻址头（[defaultHeader]）。
  String _targetHeaderOf(DiagnosticsProbe probe) {
    final header = probe.header?.trim();
    if (header == null || header.isEmpty) {
      return defaultHeader;
    }
    var value = header.replaceAll(' ', '').toUpperCase();
    // 兼容存成完整命令形态（ATSH DA1EF1）的 header 值：剥掉前缀只留头值。
    if (value.startsWith('ATSH')) {
      value = value.substring(4);
    }
    return value;
  }

  /// 确保适配器当前头 = target（2026-11-18 深审修复，问题 3）：一致零
  /// 开销跳过；不一致发 ATSH 并登记跟踪值。失败（超时/链路失败）不登
  /// 记——适配器状态未知，下一轮按需重切。ATSH 也经调试终端原始命令
  /// 进来，sendRawCommand 成功后统一登记（防跟踪脱钩）。
  Future<void> _ensureHeader(String target) async {
    if (_activeHeader == target) {
      return;
    }
    await _request('ATSH$target');
    _activeHeader = target;
  }

  /// 可被手动刷新/暂停/停止提前唤醒的一秒睡眠。
  Future<void> _sleepPoll() async {
    if (_wakeRequested) {
      _wakeRequested = false;
      return;
    }
    final wake = Completer<void>();
    _wakeSleep = wake;
    final delayFuture = _delay(pollTick);
    await Future.any([delayFuture, wake.future]);
    if (identical(_wakeSleep, wake)) {
      _wakeSleep = null;
    }
  }

  void _wakePoll() {
    final wake = _wakeSleep;
    if (wake != null && !wake.isCompleted) {
      wake.complete();
    } else {
      _wakeRequested = true;
    }
  }

  /// 单条指令"发送 → 等提示符帧"（严格串行：同时只能有一条在途，重
  /// 入抛 StateError）。超时走注入延时接缝竞速（不用 future.timeout，
  /// 定时器形态可被测试零等待驱动）；超时即清缓冲与帧队列（迟到碎片
  /// 整体丢弃，防串扰下一条指令）。返回提示符前的完整帧文本。
  ///
  /// 超时对 send 阶段同样生效：BLE 半开链路下写挂的 send 可能永不返回，
  /// 超时（及链路丢失/断开）必须以错误收尾整条请求、在 finally 释放
  /// 串行槽——否则后续请求全部撞「串行违规」、pausePolling 死循环。
  /// 帧先到也立即收尾 send 阶段（帧到达即证明写入已送达），挂死的写
  /// 回调不占串行槽。
  Future<String> _request(String command) async {
    if (_frameWaiter != null) {
      throw StateError('上一条指令未完成，串行违规');
    }
    // 串行语义：请求起点还压在队列里的帧必是上一条的残留（超时清
    // 缓冲竞态窗口漏网的迟到完整帧），不属于本条指令，丢弃防占位。
    _frames.clear();
    final completer = Completer<String>();
    _frameWaiter = completer;
    // 标记错误已处理：断开/链路丢失可能在 send 还没回来、外层尚未
    // await completer.future 时就 completeError（无监听者 → 未处理异
    // 步错误）。ignore 只切断"无人监听"的报错通道，后续 await 仍能收
    // 到错误。
    completer.future.ignore();
    final gen = _generation;
    unawaited(_runTimeout(gen, completer, command));

    Future<void> send() async {
      try {
        await _transport.send(latin1.encode('$command\r'));
      } catch (e) {
        throw Elm327SessionException('发送失败', e);
      }
    }

    final sendFuture = send();
    // send 迟到失败（超时/帧已赢下本条请求）无归属，不上报未处理异步错误。
    sendFuture.ignore();
    // send 阶段与"请求收尾信号"竞速：completer 收尾（帧到达或超时/链路
    // 丢失/断开）时立即退出 send 阶段，send 在后台自生自灭。帧到达即
    // 证明写入已送达——写回调挂死的半开链路窄时序下，等 send 返回会
    // 永久占用串行槽。
    final sendPhase = Completer<void>();
    unawaited(
      sendFuture.then(
        (_) {
          if (!sendPhase.isCompleted) {
            sendPhase.complete();
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!sendPhase.isCompleted) {
            sendPhase.completeError(error, stackTrace);
          }
        },
      ),
    );
    unawaited(
      completer.future.then(
        (_) {
          if (!sendPhase.isCompleted) {
            sendPhase.complete();
          }
        },
        onError: (Object error, StackTrace stackTrace) {
          if (!sendPhase.isCompleted) {
            sendPhase.completeError(error, stackTrace);
          }
        },
      ),
    );
    try {
      await sendPhase.future;
      return await completer.future;
    } finally {
      if (_frameWaiter == completer) {
        _frameWaiter = null;
      }
    }
  }

  /// 超时竞速任务：等注入延时到点，若指令仍未应答完成 completer 为超
  /// 时错误。代数（generation）守卫：断开/清尾后代数已变，迟到的超时
  /// 任务对完成态 completer 与新代数请求都无副作用。
  Future<void> _runTimeout(
    int gen,
    Completer<String> completer,
    String command,
  ) async {
    await _delay(responseTimeout);
    if (gen == _generation &&
        !completer.isCompleted &&
        _frameWaiter == completer) {
      _assembler.clear();
      _frames.clear();
      completer.completeError(
        Elm327TimeoutException(command),
        StackTrace.current,
      );
    }
  }

  /// 字节到达：喂组帧缓冲、入帧队列、唤醒等帧的在途请求（取队列最老
  /// 帧——多余帧留给下一条指令，独立提示符帧不丢不粘）。
  void _onBytes(List<int> bytes) {
    // 空白帧（纯提示符残留，如超时清缓冲后迟到的 `\r>`）不入队——
    // 在途请求会被它打断、把空帧当响应消费，读数错位（story 15）。
    // 合法响应帧必有内容（OK/banner/数据行）。
    _frames.addAll(
      _assembler.push(bytes).where((frame) => frame.trim().isNotEmpty),
    );
    final waiter = _frameWaiter;
    if (waiter != null && !waiter.isCompleted && _frames.isNotEmpty) {
      waiter.complete(_frames.removeFirst());
    }
  }

  /// 链路丢失（字节流 error/done）：标记断开 + 中断在途请求（在途请
  /// 求以会话异常穿出，轮询侧走断开分支退出整轮）。
  void _onLinkLost(Object? cause) {
    _markDisconnected(cause ?? '字节流关闭');
    final waiter = _frameWaiter;
    if (waiter != null && !waiter.isCompleted) {
      waiter.completeError(
        const Elm327SessionException('字节流 error/done'),
        StackTrace.current,
      );
    }
  }

  /// 进入/确认断开态：只在 connecting/connected → disconnected 的首跳
  /// 发断开事件（事件与状态永相容，页面状态条单一事实源），重复调用
  /// 幂等。
  void _markDisconnected(Object? cause) {
    if (_state == Elm327SessionState.connecting ||
        _state == Elm327SessionState.halfConnected ||
        _state == Elm327SessionState.connected) {
      _state = Elm327SessionState.disconnected;
      _emit(Elm327Disconnected(cause));
    }
  }

  /// 断开会话（幂等，终态）：停轮 + 中断在途请求 + 释放传输层与字节
  /// 流订阅。idle 直接静默置 disconnected（无链路可释放；页面从 idle
  /// 关闭时调它，不造伪事件）。
  Future<void> disconnect() async {
    _stopPolling = true;
    _wakePoll();
    final waiter = _frameWaiter;
    if (waiter != null && !waiter.isCompleted) {
      waiter.completeError(
        const Elm327SessionException('会话已断开'),
        StackTrace.current,
      );
    }
    if (_state == Elm327SessionState.idle) {
      _state = Elm327SessionState.disconnected;
      return;
    }
    _markDisconnected(const Elm327SessionException('主动断开'));
    await _teardown();
  }

  /// 释放全部资源（页面 dispose 调用）：disconnect + 关闭事件流。幂
  /// 等；之后 events 流关闭、连接级事件不再产生。释放旗在首行置位：
  /// 在途 connect/poll 的迟到回写经 [_throwIfDisposed] 与 [_emit] 丢弃。
  Future<void> dispose() async {
    _disposed = true;
    await disconnect();
    if (!_events.isClosed) {
      unawaited(_events.close());
    }
  }

  /// 清尾：停轮旗 + 代数推进（迟到的超时任务失效）+ 清帧队列与缓冲
  /// + transport 断开 + 退订字节流。幂等。
  ///
  /// 传输层断开在字节流退订之前且退订不等待完成——订阅 cancel 的完成
  /// 时机在假异步环境（widget 测试 FakeAsync）里落在用例泵帧预算之外，
  /// await 它会拖住整条 dispose 链（离开页断开的可观察出口）；真机语
  /// 义不变：清尾状态先行、断开紧随、退订收尾（迟到字节对已清的帧队
  /// 列与已失效的等待者无害）。
  Future<void> _teardown() async {
    _stopPolling = true;
    _wakePoll();
    _generation++;
    _frames.clear();
    _assembler.clear();
    final sub = _byteSub;
    _byteSub = null;
    await _transport.disconnect();
    unawaited(sub?.cancel());
  }
}
