// 本地插件底部 tab 的 Flutter 侧渲染面（通用能力，不包含任何具体插件信息）。
//
// 为什么是独立文件：主壳层 AppShell 负责把插件放在底部导航里，但真正
// 显示插件界面的是 iOS 原生平台视图（Flutter 的 UiKitView）。把「视图
// 工厂」收成一个可替换的 Provider，生产环境走 UiKitView，widget 测试
// 可注入普通占位 Widget 验证 tab 切换、底部导航与原生 configure/activate
// 交互，不需要真实平台视图。
//
// 原生侧对应：ios/Runner/LocalPluginHost.swift 注册的 FlutterPlatformView
// 工厂与 SceneDelegate 挂载的 `lunio/local_plugins` 通道。平台视图参数只有
// 一个 `id`（插件稳定标识），宿主按它在嵌入控制器缓存里找到对应插件。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/platform/local_plugins.dart';

/// 插件页构建函数：参数是插件描述符；返回的 Widget 会占满主壳层内容区。
typedef LocalPluginViewBuilder =
    Widget Function(BuildContext context, LocalPlugin plugin);

/// 原生平台视图工厂（可测试替换）。
///
/// 默认实现使用 UiKitView，viewType 固定为 `lunio/local_plugin_view`，
/// creationParams 传 `{'id': plugin.id}`，codec 为标准 MethodCodec。
/// 插件视图自行处理安全区（非全屏 tab 嵌入，顶部由原生视图避开状态栏）。
final localPluginViewBuilderProvider = Provider<LocalPluginViewBuilder>((ref) {
  return (BuildContext context, LocalPlugin plugin) {
    return UiKitView(
      viewType: 'lunio/local_plugin_view',
      creationParams: <String, Object>{'id': plugin.id},
      creationParamsCodec: const StandardMessageCodec(),
      layoutDirection: Directionality.of(context),
    );
  };
});

/// 插件 tab 内容：按当前插件 id 构建平台视图，切换插件时通过 Key 重建。
///
/// 不包 SafeArea：内嵌插件原生视图自己消费安全区（例如 HCC 的
/// NavigationStack），若 Flutter 再缩一圈会让原生页面顶部重复留白。
class LocalPluginTabPage extends ConsumerWidget {
  const LocalPluginTabPage({super.key, required this.plugin});

  final LocalPlugin plugin;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final builder = ref.watch(localPluginViewBuilderProvider);
    return SizedBox.expand(
      child: KeyedSubtree(
        key: ValueKey<String>('local-plugin-view-${plugin.id}'),
        child: builder(context, plugin),
      ),
    );
  }
}
