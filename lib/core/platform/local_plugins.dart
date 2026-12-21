// 本地插件桥（通用能力，不包含任何具体插件信息）。
//
// 本地插件是安装包构建时嵌入的可选原生插件：清单在 App 包内，原生宿主
// （ios/Runner/LocalPluginHost.swift）读取后向 Dart 暴露「有哪些插件入口」
// 与「打开指定插件页面」两个动作。底部导航只在用车模式（ADR 0033）下按
// 清单把插件 tab 插在「提醒」与「诊断」之间；保养模式不显示插件 tab。
// 没有本地插件时 list 返回空表，App 行为与未接入插件前完全一致。
//
// 通道 `lunio/local_plugins`：
//  - list：返回 [{id, title}]；
//  - open：参数 {id}，返回 bool 表示是否已交给插件处理。
// 与其它原生桥一致，平台/通道异常由 guardedChannelCall 翻译为哨兵值。
import 'package:flutter/services.dart';

import 'native_channel.dart';

/// 一个本地插件入口（底部导航 tab 的标识与显示文案）。
class LocalPlugin {
  const LocalPlugin({required this.id, required this.title});

  /// 插件稳定标识（清单里的 id）。
  final String id;

  /// tab 显示文案（清单里的 title）。
  final String title;

  @override
  bool operator ==(Object other) =>
      other is LocalPlugin && other.id == id && other.title == title;

  @override
  int get hashCode => Object.hash(id, title);
}

/// 本地插件原生桥。
class LocalPlugins {
  LocalPlugins._();

  static const MethodChannel _channel = MethodChannel('lunio/local_plugins');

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
          plugins.add(LocalPlugin(id: id, title: title));
        }
        return List.unmodifiable(plugins);
      },
    );
  }

  /// 打开指定本地插件页面；未装载/打开失败返回 false。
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
