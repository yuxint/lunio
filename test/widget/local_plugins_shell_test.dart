// 本地插件嵌入 tab 的主壳层交互测试：用车模式平台视图、兜底路由、
// 原生 activate 事件与使用模式切换时的 configure 同步。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:lunio/data/database/app_database.dart';
import 'package:lunio/data/preferences/app_preferences.dart';
import 'package:lunio/domain/entities/usage_mode.dart';
import 'package:lunio/features/shell/shared/local_plugin_tab.dart';

import '../helpers/widget_app.dart';

void main() {
  late List<MethodCall> calls;
  late List<Object?> pluginList;

  setUp(() {
    calls = <MethodCall>[];
    pluginList = [
      {'id': 'sample', 'title': '扩展', 'embedded': true},
    ];
  });

  Future<Object?> handlePluginCall(MethodCall call) async {
    calls.add(call);
    switch (call.method) {
      case 'list':
        return pluginList;
      case 'configure':
        return true;
      case 'open':
        return true;
      default:
        return false;
    }
  }

  Future<AppDatabase> pumpWithMode(
    WidgetTester tester,
    UsageMode mode, {
    bool useEmbeddedPlugin = true,
  }) async {
    final database = AppDatabase.inMemory();
    addTearDown(database.close);
    await testRepository(
      database,
    ).setPreferenceValue(LunioPreferences.usageModeKey, mode.wire);
    pluginList = [
      {'id': 'sample', 'title': '扩展', 'embedded': useEmbeddedPlugin},
    ];
    await pumpApp(
      tester,
      database: database,
      localPluginHandler: handlePluginCall,
      extraOverrides: [
        localPluginViewBuilderProvider.overrideWithValue((context, plugin) {
          return Center(child: Text('插件视图:${plugin.id}'));
        }),
      ],
    );
    return database;
  }

  Future<void> sendActivate(String pluginId) async {
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          'lunio/local_plugins',
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('activate', <String, Object>{'id': pluginId}),
          ),
          (_) {},
        );
  }

  List<MethodCall> configureCalls() =>
      calls.where((call) => call.method == 'configure').toList();

  testWidgets('嵌入插件作为用车模式底部 tab，可切走并由原生激活切回', (tester) async {
    await pumpWithMode(tester, UsageMode.driving);

    expect(configureCalls().first.arguments, {'driving': true});
    expect(find.text('扩展'), findsOneWidget);
    expect(find.text('诊断'), findsOneWidget);
    expect(find.text('记录'), findsNothing);

    await tester.tap(find.text('扩展'));
    await tester.pumpAndSettle();

    expect(find.text('插件视图:sample'), findsOneWidget);
    expect(find.text('提醒'), findsOneWidget);
    expect(find.text('扩展'), findsOneWidget);
    expect(find.text('诊断'), findsOneWidget);
    expect(find.text('我的'), findsOneWidget);
    // 嵌入插件不调用旧式 open 全屏入口。
    expect(calls.where((call) => call.method == 'open'), isEmpty);

    await tester.tap(find.text('提醒'));
    await tester.pumpAndSettle();
    expect(find.text('保养提醒'), findsWidgets);
    expect(find.text('插件视图:sample'), findsNothing);

    // 原生（HCC URL/AppIntent）请求切回插件 tab。
    await sendActivate('sample');
    await tester.pumpAndSettle();
    expect(find.text('插件视图:sample'), findsOneWidget);
    expect(find.text('保养提醒'), findsNothing);
    expect(calls.where((call) => call.method == 'open'), isEmpty);

    await tester.tap(find.text('我的'));
    await tester.pumpAndSettle();
    expect(find.text('个人中心'), findsOneWidget);
    expect(find.text('插件视图:sample'), findsNothing);

    await sendActivate('sample');
    await tester.pumpAndSettle();
    expect(find.text('插件视图:sample'), findsOneWidget);
  });

  testWidgets('嵌入插件路由未知 id 时兜底提醒页，有效 id 可达', (tester) async {
    await pumpWithMode(tester, UsageMode.driving);

    await pushRouteViaNavigationChannel('lunio:///local-plugin?id=missing');
    await tester.pumpAndSettle();
    expect(find.text('保养提醒'), findsWidgets);
    expect(find.text('插件视图:missing'), findsNothing);

    await pushRouteViaNavigationChannel('lunio:///local-plugin?id=sample');
    await tester.pumpAndSettle();
    expect(find.text('插件视图:sample'), findsOneWidget);
  });

  testWidgets('保养模式访问插件路由与原生激活均不显示插件页', (tester) async {
    await pumpWithMode(tester, UsageMode.maintenance);

    expect(find.text('扩展'), findsNothing);
    expect(find.text('诊断'), findsNothing);
    expect(configureCalls().first.arguments, {'driving': false});

    await pushRouteViaNavigationChannel('lunio:///local-plugin?id=sample');
    await tester.pumpAndSettle();
    expect(find.text('保养提醒'), findsWidgets);
    expect(find.text('插件视图:sample'), findsNothing);

    await sendActivate('sample');
    await tester.pumpAndSettle();
    expect(find.text('保养提醒'), findsWidgets);
    expect(find.text('插件视图:sample'), findsNothing);
    expect(calls.where((call) => call.method == 'open'), isEmpty);
  });

  testWidgets('非嵌入插件路由不作为平台视图渲染，旧式 open 仍在', (tester) async {
    await pumpWithMode(tester, UsageMode.driving, useEmbeddedPlugin: false);

    expect(find.text('扩展'), findsOneWidget);
    await pushRouteViaNavigationChannel('lunio:///local-plugin?id=sample');
    await tester.pumpAndSettle();
    expect(find.text('保养提醒'), findsWidgets);
    expect(find.text('插件视图:sample'), findsNothing);

    await tester.tap(find.text('扩展'));
    await tester.pumpAndSettle();
    final openCalls = calls.where((call) => call.method == 'open').toList();
    expect(openCalls, hasLength(1));
    expect(openCalls.single.arguments, {'id': 'sample'});
    expect(find.text('插件视图:sample'), findsNothing);
  });

  testWidgets('设置页切换使用模式时向原生同步 configure 并更新插件 tab', (tester) async {
    await pumpWithMode(tester, UsageMode.driving);
    expect(find.text('扩展'), findsOneWidget);

    await gotoTab(tester, '我的');
    await tester.tap(find.text('查看'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('使用模式'), findsOneWidget);

    await tester.tap(find.text('保养模式'));
    await tester.pumpAndSettle();
    expect(configureCalls().last.arguments, {'driving': false});

    await tester.tap(find.byTooltip('返回'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('扩展'), findsNothing);
    expect(find.text('诊断'), findsNothing);
    expect(find.text('记录'), findsOneWidget);

    await tester.tap(find.text('查看'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('用车模式'));
    await tester.pumpAndSettle();
    expect(configureCalls().last.arguments, {'driving': true});

    await tester.tap(find.byTooltip('返回'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('扩展'), findsOneWidget);
    expect(find.text('诊断'), findsOneWidget);
    expect(find.text('记录'), findsNothing);
  });
}
