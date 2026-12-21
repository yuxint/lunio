// 本地插件桥（通用能力，不包含任何具体插件信息）。
//
// 本地插件是安装包构建时嵌入的可选原生插件：清单在 App 包内，原生宿主
// （ios/Runner/LocalPluginHost.swift）读取后向 Dart 暴露「有哪些插件入口」
// 「同步使用模式」「请求把插件 tab 切到前台」以及「打开旧式插件页面」。
// 底部导航只在用车模式（ADR 0033）下按清单把插件 tab 插在「提醒」与
// 「诊断」之间；保养模式不显示插件 tab。没有本地插件时 list 返回空表，
// App 行为与未接入插件前完全一致。
//
// 通道 `lunio/local_plugins`（Dart → 原生）：
//  - list：返回 [{id, title, embedded?}]；embedded 为 true 表示框架实现了
//    嵌入 ABI，可作为同一 App 内的底部 tab 平台视图显示，否则仍走 open；
//  - configure：参数 {driving: bool}，告知原生宿主当前是否用车模式；
//  - open：参数 {id}，返回 bool 表示是否已交给插件处理（旧式全屏 modal）。
// 反方向激活（原生 → Dart）：方法 `activate`，参数 {id}；由宿主在插件请求
// 切到前台且底层平台视图就绪时发出，Dart 侧经 [LocalPlugins.activations]
// 交给主壳层切到插件 tab 路由。与其它原生桥一致，Dart → 原生调用遇到
// 平台/通道异常由 guardedChannelCall 翻译为哨兵值。
import 'dart:async';

import 'package:flutter/services.dart';

import 'native_channel.dart';

/// 一个本地插件入口（底部导航 tab 的标识与显示文案）。
class LocalPlugin {
  const LocalPlugin({
    required this.id,
    required this.title,
    this.embedded = false,
  });

  /// 插件稳定标识（清单里的 id）。
  final String id;

  /// tab 显示文案（清单里的 title）。
  final String title;

  /// 是否实现了宿主内嵌平台视图 ABI（true = 可作为底部 tab 内嵌显示，
  /// false = 旧式全屏 modal，经 [LocalPlugins.open] 打开）。
  final bool embedded;

  @override
  bool operator ==(Object other) =>
      other is LocalPlugin &&
      other.id == id &&
      other.title == title &&
      other.embedded == embedded;

  @override
  int get hashCode => Object.hash(id, title, embedded);
}

/// 本地插件原生桥。
class LocalPlugins {
  LocalPlugins._();

  static const MethodChannel _channel = MethodChannel('lunio/local_plugins');
  static final StreamController<String> _activationController =
      StreamController<String>.broadcast(sync: true);

  /// 原生宿主请求把指定插件 tab 切到前台的事件流（元素 = 插件 id）。
  ///
  /// 只应在主壳层存在期间订阅；访问 getter 时会安装通道的 `activate`
  /// 处理器（幂等），宿主在底层平台视图就绪且当前为用车模式时才发该事件。
  static Stream<String> get activations {
    _ensureActivationHandler();
    return _activationController.stream;
  }

  /// 安装原生 → Dart 的 `activate` 方法处理器；重复调用覆盖同一处理器，
  /// 保证测试或引擎重建后仍能收到事件。
  static void _ensureActivationHandler() {
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'activate') return null;
      final arguments = call.arguments;
      if (arguments is Map) {
        final id = arguments['id'];
        if (id is String && id.isNotEmpty) {
          _activationController.add(id);
        }
      }
      return true;
    });
  }

  /// 读取当前安装包内可用的本地插件清单；无插件或通道失败返回空表。
  static Future<List<LocalPlugin>> list() {
    return guardedChannelCall<List<LocalPlugin>>(
      channel: _channel.name,
      method: 'list',
      fallback: const <LocalPlugin>[],
      invoke: () async {
        final raw = await _channel.invokeMethod<List<dynamic>>('list');
        if (raw == null) return const <LocalPlugin>[];
        final plugins = <LocalPlugin>[];
        for (final entry in raw) {
          if (entry is! Map) continue;
          final id = entry['id'];
          final title = entry['title'];
          if (id is! String || id.isEmpty) continue;
          if (title is! String || title.isEmpty) continue;
          plugins.add(
            LocalPlugin(
              id: id,
              title: title,
              embedded: entry['embedded'] == true,
            ),
          );
        }
        return List.unmodifiable(plugins);
      },
    );
  }

  /// 把当前使用模式同步给原生宿主（ADR 0033）：driving=true 为用车模式，
  /// false 为保养模式。宿主按它决定插件请求切前台时是否接受激活；失败
  /// 回 false，原生侧按保养模式保守处理。
  static Future<bool> configure({required bool driving}) {
    return guardedChannelCall<bool>(
      channel: _channel.name,
      method: 'configure',
      fallback: false,
      invoke: () async {
        final configured = await _channel.invokeMethod<bool>(
          'configure',
          <String, Object>{'driving': driving},
        );
        return configured ?? false;
      },
    );
  }

  /// 打开指定本地插件页面；未装载/打开失败返回 false。
  ///
  /// 仅用于未实现内嵌 ABI 的旧式插件；embedded 插件由主壳层切到
  /// `/local-plugin` 平台视图 tab，不经过这里。
  static Future<bool> open(String id) {
    return guardedChannelCall<bool>(
      channel: _channel.name,
      method: 'open',
      fallback: false,
      invoke: () async {
        final opened = await _channel.invokeMethod<bool>(
          'open',
          <String, Object>{'id': id},
        );
        return opened ?? false;
      },
    );
  }
}
