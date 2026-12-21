// 使用模式偏好层测试（ADR 0033）：LunioPreferences 的 usageMode 读写与
// 旧 diagnosticsEnabled 键的一次性回退口径。
//
// 背景：旧版本设置页的「车辆诊断」开关存的是 diagnosticsEnabled。新版本
// 用 usageMode（'maintenance' / 'driving'）替代，首次升级且新 key 缺失时
// 旧值 'true' 视为用车模式，其余（含缺失、'false'）视为保养模式；一旦
// 新 key 存在就完全以新值为准，即使值损坏也不回看旧键。
import 'package:flutter_test/flutter_test.dart';
import 'package:lunio/data/database/app_database.dart';
import 'package:lunio/data/preferences/app_preferences.dart';
import 'package:lunio/domain/entities/usage_mode.dart';

void main() {
  late AppDatabase database;
  late LunioPreferences preferences;

  setUp(() {
    database = AppDatabase.inMemory();
    preferences = LunioPreferences(database);
  });

  tearDown(() => database.close());

  group('使用模式偏好（ADR 0033）', () {
    test('全新安装默认保养模式，且读取不写库', () async {
      expect(await preferences.getUsageMode(), UsageMode.maintenance);
      expect(await preferences.readRaw(LunioPreferences.usageModeKey), isNull);
      expect(
        await preferences.readRaw(LunioPreferences.diagnosticsEnabledKey),
        isNull,
      );
    });

    test('旧诊断开关 true 回退为用车模式，false 回退保养模式', () async {
      await preferences.writeRaw(
        LunioPreferences.diagnosticsEnabledKey,
        'true',
      );
      expect(await preferences.getUsageMode(), UsageMode.driving);

      await preferences.writeRaw(
        LunioPreferences.diagnosticsEnabledKey,
        'false',
      );
      expect(await preferences.getUsageMode(), UsageMode.maintenance);
    });

    test('新 usageMode 存在时优先于旧诊断键', () async {
      await preferences.writeRaw(
        LunioPreferences.diagnosticsEnabledKey,
        'true',
      );
      await preferences.writeRaw(LunioPreferences.usageModeKey, 'maintenance');
      expect(await preferences.getUsageMode(), UsageMode.maintenance);

      await preferences.writeRaw(
        LunioPreferences.diagnosticsEnabledKey,
        'false',
      );
      await preferences.writeRaw(LunioPreferences.usageModeKey, 'driving');
      expect(await preferences.getUsageMode(), UsageMode.driving);
    });

    test('新值无法识别时按保养模式处理，不回看旧键', () async {
      await preferences.writeRaw(
        LunioPreferences.diagnosticsEnabledKey,
        'true',
      );
      await preferences.writeRaw(LunioPreferences.usageModeKey, 'unknown');
      expect(await preferences.getUsageMode(), UsageMode.maintenance);
    });

    test('setUsageMode 持久化 wire 值，旧诊断键不再被写入', () async {
      await preferences.setUsageMode(UsageMode.driving);
      expect(
        await preferences.readRaw(LunioPreferences.usageModeKey),
        'driving',
      );
      expect(
        await preferences.readRaw(LunioPreferences.diagnosticsEnabledKey),
        isNull,
      );

      await preferences.setUsageMode(UsageMode.maintenance);
      expect(
        await preferences.readRaw(LunioPreferences.usageModeKey),
        'maintenance',
      );
    });
  });
}
