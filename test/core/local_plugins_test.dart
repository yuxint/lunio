// LocalPlugins 桥的单元测试：通道名/方法名/参数、列表清洗与异常降级。
//
// 锁法与 native_files_test 一致：
//  - list 无参数，解析原生 [{id,title,embedded}]，非法条目跳过；
//  - configure 传 {driving}，失败/缺通道回 false；
//  - open 传 {id}，原样回传原生 bool；
//  - 原生 activate 事件经 broadcast stream 交给主壳层；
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

    test(
      'parses embedded capability and defaults unknown values to false',
      () async {
        responder = (call) => [
          {'id': 'embedded', 'title': 'Embedded', 'embedded': true},
          {'id': 'legacy', 'title': 'Legacy'},
          {'id': 'bad-flag', 'title': 'Bad', 'embedded': 'true'},
        ];

        final plugins = await LocalPlugins.list();

        expect(plugins, [
          const LocalPlugin(id: 'embedded', title: 'Embedded', embedded: true),
          const LocalPlugin(id: 'legacy', title: 'Legacy'),
          const LocalPlugin(id: 'bad-flag', title: 'Bad'),
        ]);
        expect(plugins[0].embedded, isTrue);
        expect(plugins[1].embedded, isFalse);
        expect(plugins[2].embedded, isFalse);
      },
    );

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

  group('configure', () {
    test('sends driving flag and returns native result', () async {
      responder = (call) => true;

      expect(await LocalPlugins.configure(driving: true), isTrue);
      expect(calls.single.method, 'configure');
      expect(calls.single.arguments, {'driving': true});

      calls.clear();
      expect(await LocalPlugins.configure(driving: false), isTrue);
      expect(calls.single.method, 'configure');
      expect(calls.single.arguments, {'driving': false});
    });

    test('native null is false', () async {
      responder = (call) => null;

      expect(await LocalPlugins.configure(driving: true), isFalse);
    });

    test('translates a platform exception into false', () async {
      responder = (call) =>
          throw PlatformException(code: 'bad_configure', message: '配置异常');

      expect(await LocalPlugins.configure(driving: true), isFalse);
    });

    test('translates a missing channel into false', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);

      expect(await LocalPlugins.configure(driving: true), isFalse);
    });
  });

  group('activations', () {
    test('forwards native activate id to subscribers', () async {
      final received = <String>[];
      final subscription = LocalPlugins.activations.listen(received.add);
      addTearDown(subscription.cancel);

      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('activate', {'id': 'alpha'}),
            ),
            (_) {},
          );
      await Future<void>.delayed(Duration.zero);

      expect(received, ['alpha']);
    });

    test('ignores malformed activate arguments', () async {
      final received = <String>[];
      final subscription = LocalPlugins.activations.listen(received.add);
      addTearDown(subscription.cancel);

      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      for (final args in [
        null,
        <String, Object>{'id': ''},
        <String, Object>{'id': 42},
        'alpha',
      ]) {
        await messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            MethodCall('activate', args),
          ),
          (_) {},
        );
      }
      await Future<void>.delayed(Duration.zero);

      expect(received, isEmpty);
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
