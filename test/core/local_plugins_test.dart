// LocalPlugins 桥的单元测试：通道名/方法名/参数、列表清洗与异常降级。
//
// 锁法与 native_files_test 一致：
//  - list 无参数，解析原生 [{id,title}]，非法条目跳过；
//  - open 传 {id}，原样回传原生 bool；
//  - 原生 null / PlatformException / MissingPluginException 均翻译为
//    空表或 false，不上抛。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lunio/core/platform/local_plugins.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('lunio/local_plugins');
  late List<MethodCall> calls;
  Object? Function(MethodCall call)? responder;

  setUp(() {
    calls = <MethodCall>[];
    responder = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return responder?.call(call);
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('list', () {
    test('parses valid entries and skips malformed rows', () async {
      responder = (call) => [
        {'id': 'alpha', 'title': 'Alpha'},
        {'id': '', 'title': 'Empty'},
        {'id': 'beta', 'title': 42},
        'bad',
      ];

      final plugins = await LocalPlugins.list();

      expect(plugins, [const LocalPlugin(id: 'alpha', title: 'Alpha')]);
      expect(calls.single.method, 'list');
      expect(calls.single.arguments, isNull);
    });

    test('native null returns empty list', () async {
      responder = (call) => null;

      expect(await LocalPlugins.list(), isEmpty);
    });

    test('translates a platform exception into empty list', () async {
      responder = (call) =>
          throw PlatformException(code: 'bad_list', message: '列表异常');

      expect(await LocalPlugins.list(), isEmpty);
    });

    test('translates a missing channel into empty list', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);

      expect(await LocalPlugins.list(), isEmpty);
    });
  });

  group('open', () {
    test('sends id and returns the native result', () async {
      responder = (call) => true;

      expect(await LocalPlugins.open('alpha'), isTrue);
      expect(calls.single.method, 'open');
      expect(calls.single.arguments, {'id': 'alpha'});
    });

    test('native false stays false', () async {
      responder = (call) => false;

      expect(await LocalPlugins.open('alpha'), isFalse);
    });

    test('native null is false', () async {
      responder = (call) => null;

      expect(await LocalPlugins.open('alpha'), isFalse);
    });

    test('translates a platform exception into false', () async {
      responder = (call) =>
          throw PlatformException(code: 'open_failed', message: '打不开');

      expect(await LocalPlugins.open('alpha'), isFalse);
    });

    test('translates a missing channel into false', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);

      expect(await LocalPlugins.open('alpha'), isFalse);
    });
  });
}
