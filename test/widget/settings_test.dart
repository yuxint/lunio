// settings 域 widget 测试（共享夹具见 test/helpers/widget_app.dart）。
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:lunio/app/providers.dart';
import 'package:lunio/data/backup/backup_codec.dart';

import 'package:lunio/core/date/local_date.dart';
import 'package:lunio/data/database/app_database.dart';
import 'package:lunio/data/preferences/app_preferences.dart';
import 'package:lunio/data/repositories/backup_repository.dart';
import 'package:lunio/domain/entities/car.dart';
import 'package:lunio/domain/entities/maintenance_item.dart';
import 'package:lunio/domain/entities/maintenance_record.dart';
import 'package:lunio/domain/entities/notification_settings.dart';
import 'package:lunio/domain/entities/sync_metadata.dart';
import 'package:lunio/domain/entities/usage_mode.dart';
import '../helpers/builders.dart';
import '../helpers/diagnostics_fixture.dart';
import '../helpers/widget_app.dart';

/// 打开设置页（真实入口）：我的页 →「设置」行尾「查看」按钮 → pushed
/// 子页。一拍时长泵走完 300ms 转场（零时长泵不动动画）。
Future<void> openSettingsPage(WidgetTester tester) async {
  await gotoTab(tester, '我的');
  await tester.tap(find.text('查看'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// 从 pushed 设置页返回我的页（真实返回键，三拍走完转场与路由移除帧）。
Future<void> leaveSettingsPage(WidgetTester tester) async {
  await tester.tap(find.byTooltip('返回'));
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  test(
    'notification settings default to system notifications enabled',
    () async {
      final database = AppDatabase.inMemory();
      addTearDown(database.close);
      final container = ProviderContainer(
        overrides: [appDatabaseProvider.overrideWithValue(database)],
      );
      addTearDown(container.dispose);

      final settings = await container.read(
        notificationSettingsProvider.future,
      );

      expect(settings.systemNotificationsEnabled, isTrue);
      expect(settings.inAppNotificationsEnabled, isTrue);
      expect(settings.dueRepeatFrequency.value, 'weekly');
    },
  );

  testWidgets('profile backup exports json through native file saver', (
    tester,
  ) async {
    final calls = <MethodCall>[];
    mockNativeFiles((call) async {
      calls.add(call);
      return true;
    });
    await pumpApp(tester);

    await gotoTab(tester, '我的');
    expect(find.text('备份数据'), findsOneWidget);
    expect(find.text('JSON 备份'), findsNothing);

    await tester.tap(find.text('备份数据'));
    await tester.pumpAndSettle();
    expect(calls, isEmpty);

    await tester.tap(find.widgetWithText(TextButton, '备份').first);
    await tester.pump(const Duration(milliseconds: 250));

    expect(calls.single.method, 'exportJsonFile');
    final arguments = calls.single.arguments as Map<Object?, Object?>;
    expect(
      arguments['filename'],
      matches(RegExp(r'^lunio-backup-\d{8}-\d{6}\.json$')),
    );
    expect(arguments['content'], isA<String>());
    expect(find.text('备份完成'), findsOneWidget);
    expect(find.text('数据备份'), findsNothing);
    expect(find.text('备份 JSON'), findsNothing);
  });

  testWidgets('profile backup cancel does not show success feedback', (
    tester,
  ) async {
    mockNativeFiles((call) async {
      if (call.method == 'exportJsonFile') {
        return false;
      }
      return null;
    });
    await pumpApp(tester);

    await gotoTab(tester, '我的');
    await tester.tap(find.widgetWithText(TextButton, '备份').first);
    await tester.pump(const Duration(milliseconds: 250));

    expect(find.text('备份完成'), findsNothing);
  });

  testWidgets('profile restore confirms before picking a file', (tester) async {
    // 恢复成功后会显式取消系统通知；未 mock 的通道在测试里永不回包，
    // 会让流程挂起，所以这里要挂上通知/时区 mock。
    final notificationCalls = <MethodCall>[];
    final cleanupNotifications = mockAndroidNotifications(notificationCalls);
    mockNativeFiles((call) async {
      if (call.method == 'pickJsonFile') {
        return const BackupCodec().encode(
          const BackupPayload(schemaVersion: 1),
        );
      }
      return null;
    });
    try {
      final database = await pumpApp(tester);
      await createDefaultCar(tester);

      // 行标题"恢复数据"是不可点的纯文本，点它不会打开确认弹窗；
      // 弹窗标题也是"恢复数据"，所以用弹窗副标题区分弹窗是否出现。
      await tester.tap(find.text('恢复数据').first);
      await tester.pumpAndSettle();
      expect(find.textContaining('恢复会先清空本地'), findsNothing);

      await tester.tap(find.widgetWithText(TextButton, '恢复').first);
      await tester.pumpAndSettle();
      expect(find.textContaining('恢复会先清空本地'), findsOneWidget);
      // 恢复语义文案：明示只清业务数据、偏好保留（R2 口径）。
      expect(find.textContaining('偏好设置会保留'), findsOneWidget);

      await tester.tap(find.text('恢复').last);
      await tester.pump(const Duration(milliseconds: 250));

      expect(await database.select(database.cars).get(), isEmpty);
      expect(find.text('恢复完成'), findsOneWidget);
      expect(find.text('数据恢复'), findsNothing);
      expect(find.text('备份 JSON'), findsNothing);
    } finally {
      cleanupNotifications();
    }
  });

  testWidgets('profile restore confirm cancel keeps current data', (
    tester,
  ) async {
    var pickCallCount = 0;
    mockNativeFiles((call) async {
      if (call.method == 'pickJsonFile') {
        pickCallCount++;
      }
      return null;
    });
    final database = await pumpApp(tester);
    await createDefaultCar(tester);

    await tester.tap(find.widgetWithText(TextButton, '恢复').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    expect(pickCallCount, 0);
    expect(await database.select(database.cars).get(), hasLength(1));
  });

  testWidgets('profile restore file cancel keeps current data', (tester) async {
    var pickCallCount = 0;
    mockNativeFiles((call) async {
      if (call.method == 'pickJsonFile') {
        pickCallCount++;
      }
      return null;
    });
    final database = await pumpApp(tester);
    await createDefaultCar(tester);

    await tester.tap(find.widgetWithText(TextButton, '恢复').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复').last);
    await tester.pumpAndSettle();

    expect(pickCallCount, 1);
    expect(await database.select(database.cars).get(), hasLength(1));
  });

  testWidgets('profile restore unsupported version shows documented message', (
    tester,
  ) async {
    // 版本不支持属预期拒绝（backup_codec.decode 注释：UI 提示「不支持的
    // 备份文件」，ADR 0005）；不能把 UnsupportedError 的英文 toString
    // 直接丢给用户。
    mockNativeFiles((call) async {
      if (call.method == 'pickJsonFile') {
        return '{"schemaVersion": 99}';
      }
      return null;
    });
    final database = await pumpApp(tester);
    await createDefaultCar(tester);

    await tester.tap(find.widgetWithText(TextButton, '恢复').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复').last);
    await tester.pumpAndSettle();

    expect(find.text('恢复失败'), findsOneWidget);
    expect(find.textContaining('不支持的备份文件'), findsOneWidget);
    expect(find.textContaining('Unsupported'), findsNothing);
    // 版本不支持在解码阶段即被拒：库未被清空。
    expect(await database.select(database.cars).get(), hasLength(1));
  });

  testWidgets('profile restore backup conflict shows one-button dialog', (
    tester,
  ) async {
    final sync = SyncMetadata(
      status: SyncStatus.synced,
      updatedAt: DateTime(2026),
    );
    final database = await pumpApp(tester);
    await createDefaultCar(tester);
    final existingCar = (await database.select(database.cars).get()).single;
    mockNativeFiles((call) async {
      if (call.method == 'pickJsonFile') {
        return const BackupCodec().encode(
          BackupPayload(
            schemaVersion: 1,
            cars: [
              Car(
                id: 99,
                brand: '本田',
                model: '思域（燃油版）',
                currentMileageKm: 12000,
                roadDate: LocalDate.parse(existingCar.roadDate),
                sync: sync,
              ),
              Car(
                id: 100,
                brand: '本田',
                model: '思域（燃油版）',
                currentMileageKm: 13000,
                roadDate: LocalDate.parse(existingCar.roadDate),
                sync: sync,
              ),
            ],
            // 每车带一个启用项目：先过业务预校验，让重复车辆走到
            // 事务里的唯一约束（本用例锁的是预校验拦不住的最后防线）。
            maintenanceItems: [
              defaultOilItem(carsId: 99).copyWith(id: 199),
              defaultOilItem(carsId: 100).copyWith(id: 200),
            ],
          ),
        );
      }
      return null;
    });

    await tester.tap(find.widgetWithText(TextButton, '恢复').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复').last);
    await tester.pumpAndSettle();

    expect(await database.select(database.cars).get(), hasLength(1));
    expect(find.text('恢复失败'), findsOneWidget);
    expect(find.text('确认'), findsOneWidget);
    expect(find.text('取消'), findsNothing);
  });

  testWidgets('profile restore typed rejection shows reason dialog', (
    tester,
  ) async {
    // 预校验拒绝（typed backupInvalidData，ADR 0009 修订节）：对话框给
    // throw 点的具体原因（哪辆车哪天几条），并统一带"未写入任何数据"
    // 安抚句；驱动层文本识别只做最后防线，不再承担已知拒绝。
    final sync = SyncMetadata(
      status: SyncStatus.synced,
      updatedAt: DateTime(2026),
    );
    final database = await pumpApp(tester);
    await createDefaultCar(tester);
    final existingCar = (await database.select(database.cars).get()).single;
    mockNativeFiles((call) async {
      if (call.method == 'pickJsonFile') {
        return const BackupCodec().encode(
          BackupPayload(
            schemaVersion: 1,
            cars: [
              Car(
                id: 99,
                brand: '本田',
                model: '思域（燃油版）',
                currentMileageKm: 12000,
                roadDate: LocalDate.parse(existingCar.roadDate),
                sync: sync,
              ),
            ],
            maintenanceItems: [
              MaintenanceItem(
                id: 199,
                carsId: 99,
                name: '机油',
                enabled: true,
                remindByMileage: true,
                remindByTime: false,
                mileageIntervalKm: 5000,
                sortOrder: 1,
                sync: sync,
              ),
            ],
            records: [
              MaintenanceRecord(
                id: 299,
                carId: 99,
                date: const LocalDate(2026, 5, 20),
                itemIds: const [199],
                costCents: 12000,
                mileageKm: 12000,
                sync: sync,
              ),
              MaintenanceRecord(
                id: 300,
                carId: 99,
                date: const LocalDate(2026, 5, 20),
                itemIds: const [199],
                costCents: 15000,
                mileageKm: 13000,
                sync: sync,
              ),
            ],
          ),
        );
      }
      return null;
    });

    await tester.tap(find.widgetWithText(TextButton, '恢复').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复').last);
    await tester.pumpAndSettle();

    expect(await database.select(database.cars).get(), hasLength(1));
    expect(find.text('恢复失败'), findsOneWidget);
    expect(find.textContaining('有 2 条'), findsOneWidget);
    expect(find.textContaining('本次恢复未写入任何数据'), findsOneWidget);
    expect(find.text('确认'), findsOneWidget);
  });

  // 2026-09-26 用户复现：恢复"与当前数据相同"的备份后，弹出全部项目
  // 按无历史基线（上路日/里程0）计算的假到期"保养提醒"弹窗。本用例复刻
  // 该场景：播种 0 到期基线 → 导出当前数据为备份 → 走真实 UI 恢复同一份
  // 备份 → 断言不弹任何保养提醒弹窗。
  testWidgets('restore identical backup does not pop fake due dialog', (
    tester,
  ) async {
    final notificationCalls = <MethodCall>[];
    final cleanupNotifications = mockAndroidNotifications(notificationCalls);
    try {
      final database = await pumpApp(
        tester,
        systemNotificationsEnabled: true,
        inAppNotificationsEnabled: true,
      );
      final repos = testRepository(database);
      final sync = SyncMetadata(
        status: SyncStatus.synced,
        updatedAt: DateTime.now(),
      );
      final carId = await repos.createCarWithMaintenanceItems(
        defaultCar(
          model: '思域',
          currentMileageKm: 60778,
          roadDate: const LocalDate(2021, 10, 31),
          sync: sync,
        ),
        [
          defaultOilItem(
            remindByMileage: false,
            mileageIntervalKm: null,
            timeIntervalMonths: 12,
            sortOrder: 0,
            sync: sync,
          ),
          defaultOilItem(
            name: '刹车油',
            remindByMileage: false,
            mileageIntervalKm: null,
            timeIntervalMonths: 36,
            sortOrder: 1,
            sync: sync,
          ),
          defaultOilItem(
            name: '空调滤芯',
            remindByMileage: false,
            mileageIntervalKm: null,
            timeIntervalMonths: 12,
            sortOrder: 2,
            sync: sync,
          ),
        ],
      );
      final items = await repos.listMaintenanceItemsForCar(carId);
      // 每个项目一条近期的记录（夹具固定"今天"=2026-05-19；同车同日有
      // 唯一约束，错开日期）→ 恢复前 0 到期。
      final recordDates = [
        const LocalDate(2026, 5, 19),
        const LocalDate(2026, 5, 12),
        const LocalDate(2026, 5, 5),
      ];
      for (var i = 0; i < items.length; i++) {
        await repos.saveMaintenanceRecord(
          defaultRecord(
            carId: carId,
            date: recordDates[i % recordDates.length],
            itemIds: [items[i].id!],
            costCents: 0,
            mileageKm: 60778,
            sync: sync,
          ),
        );
      }

      // 导出当前数据为备份 JSON（="一样的备份数据"）。
      final backupJson = await BackupRepository(
        database,
        LunioPreferences(database),
      ).exportBackupJson();

      mockNativeFiles((call) async {
        if (call.method == 'pickJsonFile') {
          return backupJson;
        }
        return null;
      });

      await gotoTab(tester, '我的');
      await tester.tap(find.widgetWithText(TextButton, '恢复').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('恢复').last);
      await tester.pumpAndSettle();
      // 恢复确实发生（车辆换了新雪花 id）。
      final restoredCar = (await database.select(database.cars).get()).single;
      expect(restoredCar.id, isNot(carId));
      expect(
        await repos.listMaintenanceRecordsForCar(restoredCar.id),
        hasLength(items.length),
      );
      // 恢复后的链接完整性：关联行必须全部指向新项目/新记录（孤儿行会把
      // 项目打回无历史基线，弹出全部到期的假提醒）。
      final orphans = await database
          .customSelect(
            'SELECT COUNT(*) AS c FROM maintenance_record_items '
            'WHERE item_id NOT IN (SELECT id FROM maintenance_items) '
            'OR maintenance_record_id NOT IN (SELECT id FROM maintenance_records) '
            'OR car_id NOT IN (SELECT id FROM cars)',
          )
          .getSingle();
      expect(orphans.data['c'], 0);
      expect(find.text('恢复完成'), findsOneWidget);

      // 弹窗链是跨事件轮代异步链，pumpAndSettle 会提前停；多泵若干轮
      // 再断言假弹窗永不出现。
      for (var frame = 0; frame < 20; frame++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text('保养提醒'), findsNothing);
    } finally {
      cleanupNotifications();
    }
  });

  testWidgets('profile can enable manual date preference', (tester) async {
    final database = await pumpApp(tester);
    await createDefaultCar(tester);
    await enableDeveloperMode(tester);

    await tester.tap(find.widgetWithText(TextButton, '设置').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存日期'));
    await tester.pumpAndSettle();

    final preferences = await database.select(database.appPreferences).get();
    expect(
      preferences.map((preference) => '${preference.key}:${preference.value}'),
      containsAll(['manualDateEnabled:true', 'manualDate:2026-05-19']),
    );
  });

  testWidgets('profile hides manual date behind developer mode', (
    tester,
  ) async {
    final database = await pumpApp(tester);
    await createDefaultCar(tester);

    expect(find.text('版本 1.0.0'), findsOneWidget);
    expect(find.text('手动日期'), findsNothing);

    await enableDeveloperMode(tester);
    await tester.tap(find.widgetWithText(TextButton, '设置').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存日期'));
    await tester.pumpAndSettle();

    for (var index = 0; index < 5; index++) {
      await tester.tap(find.text('版本 1.0.0 · 开发者模式'));
      await tester.pumpAndSettle();
    }

    expect(find.text('手动日期'), findsNothing);
    expect(
      await testRepository(database).getPreferenceValue('manualDateEnabled'),
      'false',
    );
    expect(
      await testRepository(database).getPreferenceValue('manualDate'),
      isNull,
    );
  });

  testWidgets(
    'settings page shows usage mode and only fuel switch without developer mode',
    (tester) async {
      await pumpApp(tester);
      await createDefaultCar(tester);

      // 使用模式替代车辆诊断开关（ADR 0033）：设置页「通用」行序为通知
      // 提醒、使用模式、主题模式；「功能开关」只留加油预测，且不经开发者
      // 模式即可见。
      await openSettingsPage(tester);
      expect(find.text('通用'), findsOneWidget);
      expect(find.text('使用模式'), findsOneWidget);
      expect(find.text('保养模式'), findsOneWidget);
      expect(find.text('用车模式'), findsOneWidget);
      final notifyTop = tester.getTopLeft(find.text('通知提醒')).dy;
      final usageTop = tester.getTopLeft(find.text('使用模式')).dy;
      final themeTop = tester.getTopLeft(find.text('主题模式')).dy;
      expect(notifyTop, lessThan(usageTop));
      expect(usageTop, lessThan(themeTop));
      expect(find.text('功能开关'), findsOneWidget);
      expect(find.text('加油预测'), findsOneWidget);
      expect(find.text('车辆诊断'), findsNothing);
      expect(find.byType(Switch), findsOneWidget);
      // 返回我的页：「进入诊断页」入口已随 ADR 0033 永久删除。
      await leaveSettingsPage(tester);
      expect(find.text('进入诊断页'), findsNothing);
    },
  );

  testWidgets('settings usage mode switches bottom tabs and persists', (
    tester,
  ) async {
    final database = AppDatabase.inMemory();
    addTearDown(database.close);
    final repository = testRepository(database);
    await repository.ensureBootstrapData();
    await pumpApp(tester, database: database);

    // 默认保养模式：底部只有记录，没有诊断。
    expect(find.text('记录'), findsOneWidget);
    expect(find.text('诊断'), findsNothing);

    await openSettingsPage(tester);

    // 切到用车模式：新偏好落库 'driving'，不再写旧诊断开关 key。
    await tester.tap(find.text('用车模式'));
    await tester.pumpAndSettle();
    expect(await repository.getUsageMode(), UsageMode.driving);
    expect(
      await repository.getPreferenceValue(LunioPreferences.usageModeKey),
      'driving',
    );
    expect(
      await repository.getPreferenceValue('diagnosticsEnabled'),
      isNull,
      reason: '新写入只走 usageMode key',
    );

    // 返回我的页：用车模式底部显示「诊断」而非「记录」，无「进入诊断页」行。
    await leaveSettingsPage(tester);
    expect(find.text('诊断'), findsOneWidget);
    expect(find.text('记录'), findsNothing);
    expect(find.text('进入诊断页'), findsNothing);

    // 再进设置切回保养模式：偏好落库 'maintenance'，底部恢复记录。
    await openSettingsPage(tester);
    await tester.tap(find.text('保养模式'));
    await tester.pumpAndSettle();
    expect(await repository.getUsageMode(), UsageMode.maintenance);
    expect(
      await repository.getPreferenceValue(LunioPreferences.usageModeKey),
      'maintenance',
    );
    await leaveSettingsPage(tester);
    expect(find.text('记录'), findsOneWidget);
    expect(find.text('诊断'), findsNothing);
    expect(find.text('进入诊断页'), findsNothing);
  });

  testWidgets(
    'driving mode diagnostics tab opens real page without back key or profile entry',
    (tester) async {
      final database = AppDatabase.inMemory();
      addTearDown(database.close);
      final repository = testRepository(database);
      // 诊断页每车一套检测点（ADR 0021 修订节）：先播种应用车辆，bootstrap
      // 才有宿主可灌内置三条。
      final carId = await repository.insertCarForTest(defaultCar());
      await repository.setAppliedCarId(carId);
      await repository.ensureBootstrapData();
      // ADR 0033：使用模式=用车；无记忆进诊断页会自动开扫描 sheet，种设备
      // 记忆让页面走直连，本用例只验导航与页面形态。
      await repository.setPreferenceValue(
        LunioPreferences.usageModeKey,
        'driving',
      );
      await repository.setPreferenceValue('lastObdDeviceId', 'dev-1');
      final rig = DiagnosticsRig();
      await pumpApp(tester, database: database, extraOverrides: rig.overrides);
      expect(find.text('诊断'), findsOneWidget);
      expect(find.text('记录'), findsNothing);

      // 点底部「诊断」tab 进带壳诊断页。
      await tester.tap(find.text('诊断'));
      // 不用 pumpAndSettle：会话轮询持续出帧 settle 不了；一拍时长泵走完
      // 首帧连接启动（tab 本身无转场）。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      // 诊 tab 内三区渲染（状态条 + 信息卡 + 调试终端），不带返回键。
      expect(find.text('车辆诊断'), findsOneWidget);
      expect(find.text('CVT 油温'), findsOneWidget);
      expect(find.text('油量'), findsOneWidget);
      expect(find.text('水温'), findsOneWidget);
      expect(find.text('电压'), findsOneWidget);
      expect(find.byTooltip('返回'), findsNothing);

      // 切回我的页：车辆卡「检测点」常驻；「进入诊断页」行已删除。
      await tester.tap(find.text('我的'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('检测点'), findsOneWidget);
      expect(find.text('进入诊断页'), findsNothing);
    },
  );

  testWidgets(
    'developer mode off keeps usage mode and feature prefs (ADR 0033)',
    (tester) async {
      // 种子：开发者模式 + 用车模式 + 转正偏好都先开（经仓库直写偏好）。
      final database = AppDatabase.inMemory();
      addTearDown(database.close);
      final repository = testRepository(database);
      await repository.ensureBootstrapData();
      await repository.setPreferenceValue('developerModeEnabled', 'true');
      await repository.setPreferenceValue(
        LunioPreferences.usageModeKey,
        'driving',
      );
      await repository.setPreferenceValue('fuelPredictionEnabled', 'true');
      await repository.setPreferenceValue(
        LunioPreferences.obdOdometerAutoSyncKey,
        'true',
      );
      await pumpApp(tester, database: database);
      await gotoTab(tester, '我的');
      expect(find.text('诊断'), findsOneWidget);
      expect(find.text('记录'), findsNothing);
      expect(find.text('进入诊断页'), findsNothing);

      // 连点版本号 5 次关闭开发者模式：ADR 0028 拍板连带只清手动日期，
      // 转正项（使用模式/加油预测/ECU 里程自动同步）不受牵连。
      await tester.ensureVisible(find.text('版本 1.0.0 · 开发者模式'));
      await tester.pumpAndSettle();
      for (var index = 0; index < 5; index++) {
        await tester.tap(find.text('版本 1.0.0 · 开发者模式'));
        await tester.pumpAndSettle();
      }

      // 手动日期仍被清（开发者区块专属，ADR 0028 保留这一层）。
      expect(
        await testRepository(database).getPreferenceValue('manualDateEnabled'),
        'false',
      );
      // 转正项不受牵连。
      expect(await testRepository(database).getUsageMode(), UsageMode.driving);
      expect(
        await testRepository(
          database,
        ).getPreferenceValue('fuelPredictionEnabled'),
        'true',
      );
      expect(
        await testRepository(
          database,
        ).getPreferenceValue(LunioPreferences.obdOdometerAutoSyncKey),
        'true',
      );
      expect(
        await testRepository(database).getPreferenceValue('diagnosticsEnabled'),
        isNull,
      );
      // 用车模式保持 → 底部诊断 tab 仍在，记录不出现。
      expect(find.text('诊断'), findsOneWidget);
      expect(find.text('记录'), findsNothing);
    },
  );
  testWidgets('profile can save maintenance notification settings', (
    tester,
  ) async {
    final notificationCalls = <MethodCall>[];
    final cleanupNotifications = mockAndroidNotifications(notificationCalls);
    try {
      final database = await pumpApp(tester, inAppNotificationsEnabled: true);
      await createDefaultCar(tester);

      await openSettingsPage(tester);
      expect(find.text('手机系统通知、应用内通知'), findsOneWidget);
      expect(find.textContaining('到期后：每周'), findsNothing);
      expect(find.text('到期后提醒次数'), findsNothing);

      await tester.tap(find.widgetWithText(TextButton, '设置').first);
      await tester.pumpAndSettle();
      expect(find.text('手机系统通知'), findsOneWidget);
      expect(find.text('应用内通知'), findsOneWidget);
      expect(find.text('到期后提醒次数'), findsOneWidget);
      expect(find.text('每周'), findsOneWidget);
      expect(find.text('每 2 周'), findsOneWidget);
      expect(find.text('每月'), findsOneWidget);
      expect(find.text('每天'), findsNothing);
      expect(find.text('系统 App 通知'), findsNothing);
      expect(find.text('打开 App 弹窗通知'), findsNothing);
      expect(find.text('到期提醒'), findsNothing);
      expect(find.text('提前提醒'), findsNothing);
      expect(find.text('超期提醒'), findsNothing);
      expect(find.text('达到后的提醒次数'), findsNothing);

      await tester.tap(find.text('每 2 周'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存设置'));
      await tester.pumpAndSettle();

      final repository = testRepository(database);
      expect(
        await repository.getPreferenceValue('inAppNotificationsEnabled'),
        'true',
      );
      expect(
        await repository.getPreferenceValue('maintenanceDueRepeat'),
        'everyTwoWeeks',
      );
      expect(find.text('手机系统通知、应用内通知'), findsOneWidget);
      expect(find.textContaining('到期后：每 2 周'), findsNothing);
      expect(find.text('通知设置已保存'), findsNothing);
      expect(
        await repository.getPreferenceValue('maintenanceEarlyEnabled'),
        isNull,
      );
      expect(
        await repository.getPreferenceValue(
          'maintenanceNotificationEarlyPercent',
        ),
        isNull,
      );
      expect(
        await repository.getPreferenceValue('maintenanceOverdueEnabled'),
        isNull,
      );
    } finally {
      cleanupNotifications();
    }
  });

  testWidgets(
    'notification settings refresh system permission status on open',
    (tester) async {
      final notificationCalls = <MethodCall>[];
      final cleanupNotifications = mockAndroidNotifications(
        notificationCalls,
        notificationsEnabled: false,
      );
      try {
        final database = AppDatabase.inMemory();
        addTearDown(database.close);
        final repository = testRepository(database);
        await repository.setPreferenceValue(
          'systemNotificationPermissionRequested',
          'true',
        );

        await pumpApp(
          tester,
          database: database,
          systemNotificationsEnabled: true,
        );

        await gotoTab(tester, '我的');
        await openSettingsPage(tester);
        notificationCalls.clear();
        await tester.tap(find.widgetWithText(TextButton, '设置').first);
        await tester.pumpAndSettle();

        expect(
          notificationCalls.map((call) => call.method),
          contains('areNotificationsEnabled'),
        );
        expect(
          await repository.getPreferenceValue('systemNotificationsEnabled'),
          'false',
        );
      } finally {
        cleanupNotifications();
      }
    },
  );

  testWidgets('notification settings opens system notification settings', (
    tester,
  ) async {
    final notificationCalls = <MethodCall>[];
    final cleanupNotifications = mockAndroidNotifications(notificationCalls);
    var openSettingsCount = 0;
    mockNativeNotificationSettings((call) async {
      if (call.method == 'openNotificationSettings') {
        openSettingsCount++;
        return true;
      }
      return null;
    });
    try {
      await pumpApp(tester, inAppNotificationsEnabled: true);
      await openSettingsPage(tester);

      await tester.tap(find.widgetWithText(TextButton, '设置').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('系统设置'));
      await tester.pumpAndSettle();

      expect(openSettingsCount, 1);
    } finally {
      cleanupNotifications();
    }
  });
}
