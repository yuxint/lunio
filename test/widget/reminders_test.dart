// reminders 域 widget 测试（共享夹具见 test/helpers/widget_app.dart）。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:lunio/app/providers.dart';
import 'package:lunio/core/date/app_date_context.dart';

import 'package:lunio/core/date/local_date.dart';
import 'package:lunio/data/database/app_database.dart';
import 'package:lunio/data/preferences/app_preferences.dart';
import 'package:lunio/features/shell/diagnostics/diagnostics_connection_controller.dart';
import 'package:lunio/features/shell/reminders/obd_quick_connect.dart';
import 'package:lunio/domain/entities/car.dart';
import 'package:lunio/domain/entities/maintenance_record.dart';
import 'package:lunio/domain/entities/sync_metadata.dart';
import 'package:lunio/domain/entities/usage_mode.dart';
import '../helpers/builders.dart';
import '../helpers/diagnostics_fixture.dart';
import '../helpers/widget_app.dart';

void main() {
  testWidgets('reminder action row opens maintenance and parking sheets', (
    tester,
  ) async {
    await pumpApp(tester);
    await createDefaultCar(tester);
    await gotoTab(tester, '提醒');

    expect(find.byType(FloatingActionButton), findsNothing);
    expect(find.widgetWithText(FilledButton, '新增保养记录'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '停车倒计时'), findsOneWidget);
    final addRecordButton = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '新增保养记录'),
    );
    final parkingButton = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, '停车倒计时'),
    );
    expect(parkingButton.style, addRecordButton.style);

    await tester.tap(find.widgetWithText(FilledButton, '新增保养记录'));
    await tester.pumpAndSettle();

    expect(find.text('新增保养记录'), findsWidgets);
    expect(find.text('下一步'), findsOneWidget);
    expect(find.text('保存记录'), findsNothing);
    expect(find.byType(BackdropFilter), findsOneWidget);
    final sheetFrame = find.byWidgetPredicate(
      (widget) => widget is FractionallySizedBox && widget.widthFactor == 1,
    );
    expect(
      tester.getRect(sheetFrame.last).bottom,
      tester.view.physicalSize.height / tester.view.devicePixelRatio,
    );

    // 记录表单是编辑表单（barrierDismissible=false）：点遮罩关不掉，
    // 走取消按钮关闭。
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('下一步'), findsNothing);

    await tester.tap(find.widgetWithText(FilledButton, '停车倒计时'));
    await tester.pumpAndSettle();
    expect(find.text('停车计时'), findsOneWidget);
    expect(find.text('入场时间'), findsOneWidget);
    expect(find.text('0.5 小时'), findsOneWidget);
  });

  testWidgets('reminders without records show empty due overview', (
    tester,
  ) async {
    await pumpApp(tester);
    await createDefaultCar(tester);

    await gotoTab(tester, '提醒');

    expect(find.text('到期概览'), findsOneWidget);
    expect(find.text('暂无'), findsOneWidget);
    expect(find.text('暂无保养记录'), findsOneWidget);
    expect(find.text('管理项目'), findsNothing);
    expect(find.text('按当前应用车辆计算里程与时间进度'), findsNothing);
  });

  testWidgets('in-app reminders wait for the first maintenance record', (
    tester,
  ) async {
    final database = AppDatabase.inMemory();
    addTearDown(database.close);
    final repository = testRepository(database);
    await repository.ensureBootstrapData();
    final sync = SyncMetadata(
      status: SyncStatus.pendingCreate,
      updatedAt: DateTime(2026, 5, 19),
    );
    final carId = await createCarWithDefaultItems(
      database,
      Car(
        brand: '本田',
        model: '思域（燃油版）',
        currentMileageKm: 0,
        roadDate: const LocalDate(2020, 1, 1),
        sync: sync,
      ),
    );
    await repository.setAppliedCarId(carId);
    await repository.setPreferenceValue('inAppNotificationsEnabled', 'true');

    await pumpApp(tester, database: database, inAppNotificationsEnabled: true);
    await tester.pumpAndSettle();
    await gotoTab(tester, '提醒');

    expect(find.text('暂无保养记录'), findsOneWidget);
    expect(find.text('15 天内不再提醒'), findsNothing);
  });

  testWidgets('deleting the last car cancels reminder notifications', (
    tester,
  ) async {
    final notificationCalls = <MethodCall>[];
    final cleanupNotifications = mockAndroidNotifications(notificationCalls);
    try {
      final database = await pumpApp(
        tester,
        dateContext: AppDateContext(readSystemNow: () => DateTime.now()),
        systemNotificationsEnabled: true,
      );
      await createDefaultCar(tester);

      // 车辆创建触发的首轮调度结束后清空调用记录，只看删除动作的取消。
      await tester.pump(const Duration(milliseconds: 300));
      notificationCalls.clear();

      await tester.tap(find.widgetWithText(TextButton, '删除').first);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();

      // R1：同步控制器在无车时短路不走重排，删除动作必须显式取消
      // 8000/8900 系旧调度，否则最后一辆车删完后通知残留。
      final cancelledIds = notificationCalls
          .where((call) => call.method == 'cancel')
          .map((call) => (call.arguments as Map<Object?, Object?>)['id'])
          .whereType<int>()
          .toSet();
      expect(
        cancelledIds,
        containsAll(<int>[
          for (var index = 0; index < 8; index++) 8000 + index,
          for (var index = 0; index < 8; index++) 8900 + index,
        ]),
      );
      expect(await database.select(database.cars).get(), isEmpty);
    } finally {
      cleanupNotifications();
    }
  });

  testWidgets('notification sync queues a pending reschedule instead of '
      'dropping it', (tester) async {
    final notificationCalls = <MethodCall>[];
    final cleanupNotifications = mockAndroidNotifications(notificationCalls);
    try {
      final database = await pumpApp(tester, systemNotificationsEnabled: true);
      await createDefaultCar(tester);

      // 首轮调度稳定结束后清空调用记录，只看本用例触发的重排。
      await tester.pump(const Duration(milliseconds: 300));
      notificationCalls.clear();

      final container = ProviderScope.containerOf(
        tester.element(find.byType(MaterialApp)),
      );
      final repository = testRepository(database);
      final car = (await repository.listCars()).first;
      final items = await repository.listMaintenanceItemsForCar(car.id!);

      // 闸门：第一轮重排的第一个 cancel 挂起不返回，制造"重排仍在
      // 进行中"的时间窗口（R3 竞态的复现条件）。
      final gate = Completer<void>();
      var gateUsed = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(notificationsChannel, (call) async {
            if (call.method == 'cancel' && !gateUsed) {
              gateUsed = true;
              notificationCalls.add(call);
              await gate.future;
              return null;
            }
            notificationCalls.add(call);
            return switch (call.method) {
              'initialize' => true,
              'requestNotificationsPermission' => true,
              'areNotificationsEnabled' => true,
              'canScheduleExactNotifications' => true,
              'requestExactAlarmsPermission' => true,
              _ => null,
            };
          });

      // 变更 1：保存一条记录（数据签名变化）→ 第一轮重排启动并卡在闸门。
      await repository.saveMaintenanceRecord(
        MaintenanceRecord(
          carId: car.id!,
          date: const LocalDate(2026, 5, 19),
          itemIds: [items.first.id!],
          costCents: 10000,
          mileageKm: 13000,
          sync: car.sync,
        ),
      );
      // 失效按生产口径打在整族 family 上（生产写点 bump 车辆数据纪元，
      // family 的 watch 行随纪元整族重算，本处直击 family 等价）：
      // applied 记录派生 watch family，单失效派生会读到 family 的
      // 旧缓存（2026-10-01 数据束收编后的传导语义）。
      container.invalidate(recordsForCarProvider);
      for (var i = 0; i < 30 && notificationCalls.isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(notificationCalls.map((call) => call.method), contains('cancel'));

      // 变更 2（第一轮仍未结束）：再保存一条不同日期的记录 → 新签名
      // 只能排队等待，不允许被丢弃（R3）。
      await repository.saveMaintenanceRecord(
        MaintenanceRecord(
          carId: car.id!,
          date: const LocalDate(2026, 5, 18),
          itemIds: [items.first.id!],
          costCents: 20000,
          mileageKm: 13100,
          sync: car.sync,
        ),
      );
      container.invalidate(recordsForCarProvider);
      await tester.pump(const Duration(milliseconds: 100));

      // 打开闸门 → 第一轮收尾 → finally 里按 pending 用最新数据重跑一轮。
      gate.complete();
      await tester.pumpAndSettle();

      // R10 后每轮重排精确取消 16 个在用 id：两轮都发生 → cancel 恰好
      // 32 次；若第二轮被丢弃则只有 16 次。
      final cancelCount = notificationCalls
          .where((call) => call.method == 'cancel')
          .length;
      expect(cancelCount, 32);
      expect(
        await repository.listMaintenanceRecordsForCar(car.id!),
        hasLength(2),
      );
    } finally {
      cleanupNotifications();
    }
  });

  testWidgets('reminders use current car records and thresholds', (
    tester,
  ) async {
    await pumpApp(
      tester,
      dateContext: AppDateContext(
        readSystemNow: () => DateTime(2026, 5, 23),
        manualDate: const LocalDate(2026, 5, 23),
      ),
    );
    await createDefaultCar(tester);
    await createDefaultRecord(tester);

    await gotoTab(tester, '提醒');

    expect(find.text('保养提醒'), findsWidgets);
    // 2026-09-30 起去分组平铺：超期项与正常项都在同一列表里直接可见，
    // 无「一切正常」折叠行（ADR 0018 修订）。
    expect(find.textContaining('一切正常'), findsNothing);
    expect(find.text('机油'), findsOneWidget);
    expect(find.text('0%'), findsWidgets);
    expect(find.text('里程：距离下次约 5,000 公里'), findsOneWidget);
  });

  testWidgets('reminders use manual date for time progress', (tester) async {
    final database = await pumpApp(
      tester,
      dateContext: AppDateContext(readSystemNow: () => DateTime(2026, 5, 19)),
    );
    await createDefaultCar(tester);
    await createDefaultRecord(tester);

    await pumpApp(
      tester,
      database: database,
      dateContext: AppDateContext(
        readSystemNow: () => DateTime(2026, 5, 19),
        manualDate: const LocalDate(2027, 5, 19),
      ),
    );
    await gotoTab(tester, '提醒');

    expect(find.text('超期'), findsWidgets);
    expect(find.textContaining('已超期'), findsNothing);
    expect(find.text('时间：已超 6个月'), findsWidgets);

    // 2026-09-30 起去分组平铺：机油行直接在列表里，无需先展开折叠组。
    await tester.tap(find.text('机油').first);
    await tester.pumpAndSettle();
    expect(find.text('上次保养日期'), findsOneWidget);
    expect(find.text('2026-05-19'), findsOneWidget);
    expect(find.text('上次保养里程'), findsOneWidget);
    expect(find.text('13,000 km'), findsOneWidget);
    // 距上次时间 = 2026-05-19 → 手动日期 2027-05-19 共 365 天 → "1年"。
    expect(find.text('距上次时间'), findsOneWidget);
    expect(find.text('1年'), findsOneWidget);
    // 记录保存时车辆里程被同步提升到 13,000（里程只增规则）→ 差值 0。
    expect(find.text('距上次里程'), findsOneWidget);
    expect(find.text('0 km'), findsOneWidget);
  });

  testWidgets(
    'in-app reminder can snooze maintenance item and mileage update',
    (tester) async {
      final database = AppDatabase.inMemory();
      addTearDown(database.close);
      final repository = testRepository(database);
      await repository.ensureBootstrapData();
      final sync = SyncMetadata(
        status: SyncStatus.pendingCreate,
        updatedAt: DateTime(2026, 4, 1),
      );
      final carId = await createCarWithDefaultItems(
        database,
        Car(
          brand: '本田',
          model: '思域（燃油版）',
          currentMileageKm: 0,
          roadDate: const LocalDate(2026, 5, 19),
          sync: sync,
        ),
      );
      await repository.setAppliedCarId(carId);
      final car = (await repository.listCars()).single;
      final item = (await repository.listMaintenanceItemsForCar(
        car.id!,
      )).firstWhere((item) => item.remindByTime);
      await repository.saveMaintenanceRecord(
        MaintenanceRecord(
          carId: car.id!,
          date: const LocalDate(2025, 5, 19),
          itemIds: [item.id!],
          costCents: 0,
          mileageKm: 0,
          sync: sync,
        ),
      );
      await repository.setPreferenceValue('inAppNotificationsEnabled', 'true');

      await pumpApp(
        tester,
        database: database,
        inAppNotificationsEnabled: true,
      );
      await tester.pumpAndSettle();

      expect(find.text('保养提醒'), findsWidgets);
      expect(find.text(item.name), findsWidgets);
      expect(find.textContaining('已超'), findsWidgets);
      expect(find.textContaining('时间到期已超'), findsNothing);
      expect(find.textContaining('里程已超'), findsNothing);
      expect(find.text('更新当前里程'), findsNothing);
      expect(find.text('15 天内不再提醒'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilledButton, '15 天内不再提醒'));
      await tester.pumpAndSettle();
      expect(
        await repository.getPreferenceValue(
          'maintenanceReminderSnoozedUntil:${item.id}',
        ),
        '2026-06-03',
      );

      expect(find.text('更新当前里程'), findsOneWidget);
      expect(
        find.descendant(of: find.byType(Dialog), matching: find.text('保养提醒')),
        findsNothing,
      );
      await tester.tap(find.widgetWithText(FilledButton, '15 天内不再提醒'));
      await tester.pumpAndSettle();
      expect(
        await repository.getPreferenceValue(
          'mileageUpdateSnoozedUntil:${car.id}',
        ),
        '2026-06-03',
      );
    },
  );

  testWidgets('mileage update reminder waits for car updated_at cadence', (
    tester,
  ) async {
    final database = AppDatabase.inMemory();
    addTearDown(database.close);
    final repository = testRepository(database);
    await repository.ensureBootstrapData();
    final sync = SyncMetadata(
      status: SyncStatus.pendingCreate,
      updatedAt: DateTime(2026, 5),
    );
    final carId = await createCarWithDefaultItems(
      database,
      Car(
        brand: '本田',
        model: '思域（燃油版）',
        currentMileageKm: 0,
        roadDate: const LocalDate(2026, 5, 19),
        sync: sync,
      ),
    );
    await repository.setAppliedCarId(carId);
    final car = (await repository.listCars()).single;
    final item = (await repository.listMaintenanceItemsForCar(
      car.id!,
    )).firstWhere((item) => item.remindByTime);
    await repository.saveMaintenanceRecord(
      MaintenanceRecord(
        carId: car.id!,
        date: const LocalDate(2025, 5, 19),
        itemIds: [item.id!],
        costCents: 0,
        mileageKm: 0,
        sync: sync,
      ),
    );
    await repository.setPreferenceValue('inAppNotificationsEnabled', 'true');

    await pumpApp(tester, database: database, inAppNotificationsEnabled: true);
    await tester.pumpAndSettle();

    expect(find.text('保养提醒'), findsWidgets);
    await tester.tap(find.widgetWithText(FilledButton, '15 天内不再提醒'));
    await tester.pumpAndSettle();

    expect(find.text('更新当前里程'), findsNothing);
  });

  testWidgets(
    'in-app reminder acknowledgement suppresses reminders for the day',
    (tester) async {
      final notificationCalls = <MethodCall>[];
      final cleanupNotifications = mockAndroidNotifications(notificationCalls);
      try {
        final database = AppDatabase.inMemory();
        addTearDown(database.close);
        final repository = testRepository(database);
        await repository.ensureBootstrapData();
        final sync = SyncMetadata(
          status: SyncStatus.pendingCreate,
          updatedAt: DateTime(2026, 4, 1),
        );
        final carId = await createCarWithDefaultItems(
          database,
          Car(
            brand: '本田',
            model: '思域（燃油版）',
            currentMileageKm: 0,
            roadDate: const LocalDate(2026, 5, 19),
            sync: sync,
          ),
        );
        await repository.setAppliedCarId(carId);
        final car = (await repository.listCars()).single;
        final item = (await repository.listMaintenanceItemsForCar(
          car.id!,
        )).firstWhere((item) => item.remindByTime);
        await repository.saveMaintenanceRecord(
          MaintenanceRecord(
            carId: car.id!,
            date: const LocalDate(2025, 5, 19),
            itemIds: [item.id!],
            costCents: 0,
            mileageKm: 0,
            sync: sync,
          ),
        );
        await repository.setPreferenceValue(
          'inAppNotificationsEnabled',
          'true',
        );

        await pumpApp(
          tester,
          database: database,
          systemNotificationsEnabled: true,
          inAppNotificationsEnabled: true,
        );
        await tester.pumpAndSettle();

        expect(find.text('保养提醒'), findsWidgets);
        notificationCalls.clear();
        await tester.tap(find.widgetWithText(FilledButton, '知道了'));
        await tester.pumpAndSettle();
        expect(
          await repository.getPreferenceValue(
            'maintenanceInAppReminderAcknowledgedOn:${item.id}',
          ),
          '2026-05-19',
        );
        expect(find.text('更新当前里程'), findsOneWidget);
        await tester.tap(find.widgetWithText(FilledButton, '知道了'));
        await tester.pumpAndSettle();
        expect(
          await repository.getPreferenceValue(
            'mileageUpdateInAppAcknowledgedOn:${car.id}',
          ),
          '2026-05-19',
        );
        expect(
          notificationCalls
              .where((call) => call.method == 'zonedSchedule')
              .map((call) => call.arguments as Map<Object?, Object?>)
              .map((arguments) => arguments['title']),
          contains('保养提醒'),
        );

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();

        expect(find.widgetWithText(FilledButton, '知道了'), findsNothing);
        expect(find.text('更新当前里程'), findsNothing);

        await pumpApp(
          tester,
          database: database,
          inAppNotificationsEnabled: true,
        );
        await tester.pumpAndSettle();

        expect(find.widgetWithText(FilledButton, '知道了'), findsNothing);
        expect(find.text('更新当前里程'), findsNothing);
      } finally {
        cleanupNotifications();
      }
    },
  );

  testWidgets('reminder list shows all items flat without folding', (
    tester,
  ) async {
    final database = AppDatabase.inMemory();
    addTearDown(database.close);
    final repos = testRepository(database);
    await repos.ensureBootstrapData();
    final carId = await repos.insertCarForTest(
      Car(
        brand: '本田',
        model: '思域（燃油版）',
        currentMileageKm: 10000,
        roadDate: const LocalDate(2020, 1, 1),
        sync: SyncMetadata(
          status: SyncStatus.pendingCreate,
          updatedAt: DateTime(2026, 4, 1),
        ),
      ),
    );
    // 机油：上次 2026-03-01 → 今天(2026-09-10) 时间维已超 9 天 = 需要处理。
    final oilId = await repos.saveItem(carId, '机油', 1);
    // 空调滤芯：上次 2026-08-15 → 双维远未到 = 正常（应折叠）。
    final filterId = await repos.saveItem(carId, '空调滤芯', 2);
    await repos.repository.saveMaintenanceRecord(
      defaultRecord(
        carId: carId,
        date: const LocalDate(2026, 3, 1),
        itemIds: [oilId],
        costCents: 10000,
        mileageKm: 5000,
      ),
    );
    await repos.repository.saveMaintenanceRecord(
      defaultRecord(
        carId: carId,
        date: const LocalDate(2026, 8, 15),
        itemIds: [filterId],
        costCents: 5000,
        mileageKm: 9500,
      ),
    );
    await repos.setAppliedCarId(carId);

    await pumpApp(
      tester,
      database: database,
      dateContext: AppDateContext(
        readSystemNow: () => DateTime(2026, 9, 10),
        manualDate: const LocalDate(2026, 9, 10),
      ),
    );
    await tester.pumpAndSettle();
    await gotoTab(tester, '提醒');

    // 2026-09-30 起去分组平铺（ADR 0018 修订）：超期项与正常项同一列表
    // 直接可见，无节头无折叠行。
    expect(find.textContaining('需要处理'), findsNothing);
    expect(find.textContaining('一切正常'), findsNothing);
    expect(find.text('机油'), findsOneWidget);
    expect(find.text('空调滤芯'), findsOneWidget);
    // 正常项行也可直接点开详情 sheet。
    await tester.tap(find.text('空调滤芯'));
    await tester.pumpAndSettle();
    expect(find.text('上次保养日期'), findsOneWidget);
  });

  testWidgets(
    'reminder list lays all items flat when nothing needs attention',
    (tester) async {
      final database = AppDatabase.inMemory();
      addTearDown(database.close);
      final repos = testRepository(database);
      await repos.ensureBootstrapData();
      final carId = await repos.insertCarForTest(
        Car(
          brand: '本田',
          model: '思域（燃油版）',
          currentMileageKm: 6000,
          roadDate: const LocalDate(2020, 1, 1),
          sync: SyncMetadata(
            status: SyncStatus.pendingCreate,
            updatedAt: DateTime(2026, 4, 1),
          ),
        ),
      );
      final oilId = await repos.saveItem(carId, '机油', 1);
      await repos.repository.saveMaintenanceRecord(
        defaultRecord(
          carId: carId,
          date: const LocalDate(2026, 9, 1),
          itemIds: [oilId],
          costCents: 10000,
          mileageKm: 6000,
        ),
      );
      await repos.setAppliedCarId(carId);

      await pumpApp(
        tester,
        database: database,
        dateContext: AppDateContext(
          readSystemNow: () => DateTime(2026, 9, 10),
          manualDate: const LocalDate(2026, 9, 10),
        ),
      );
      await tester.pumpAndSettle();
      await gotoTab(tester, '提醒');

      // 全正常：同样平铺，无任何节头/折叠行（去分组后形态唯一）。
      expect(find.textContaining('需要处理'), findsNothing);
      expect(find.textContaining('一切正常'), findsNothing);
      expect(find.textContaining('全部项目'), findsNothing);
      expect(find.text('机油'), findsOneWidget);
    },
  );

  testWidgets('row status refreshes after a fresh record is saved', (
    tester,
  ) async {
    // 去分组平铺后的数据驱动锁定：保存记录（写库 + 失效 provider）后
    // 行状态立即重算——超期徽章翻转为正常，行始终在列表里可见。
    final database = AppDatabase.inMemory();
    addTearDown(database.close);
    final repos = testRepository(database);
    await repos.ensureBootstrapData();
    final carId = await repos.insertCarForTest(
      Car(
        brand: '本田',
        model: '思域（燃油版）',
        currentMileageKm: 10000,
        roadDate: const LocalDate(2020, 1, 1),
        sync: SyncMetadata(
          status: SyncStatus.pendingCreate,
          updatedAt: DateTime(2026, 4, 1),
        ),
      ),
    );
    final oilId = await repos.saveItem(carId, '机油', 1);
    // 初始：唯一记录在 9 个月前 → 时间维超期 → 需要处理。
    await repos.repository.saveMaintenanceRecord(
      defaultRecord(
        carId: carId,
        date: const LocalDate(2025, 12, 10),
        itemIds: [oilId],
        costCents: 10000,
        mileageKm: 9000,
      ),
    );
    await repos.setAppliedCarId(carId);

    await pumpApp(
      tester,
      database: database,
      dateContext: AppDateContext(
        readSystemNow: () => DateTime(2026, 9, 10),
        manualDate: const LocalDate(2026, 9, 10),
      ),
    );
    await tester.pumpAndSettle();
    await gotoTab(tester, '提醒');

    expect(find.textContaining('需要处理'), findsNothing);
    expect(find.text('机油'), findsOneWidget);
    expect(find.text('超期'), findsOneWidget);

    // 保存一条今天的记录（写库 + 失效 provider，同动作层保存后的路径）：
    // 最新记录变为今天 → 徽章立即翻转为正常，行仍在列表里。
    await repos.repository.saveMaintenanceRecord(
      defaultRecord(
        carId: carId,
        date: const LocalDate(2026, 9, 10),
        itemIds: [oilId],
        costCents: 10000,
        mileageKm: 10000,
      ),
    );
    ProviderScope.containerOf(
      tester.element(find.byType(MaterialApp)),
    ).invalidate(recordsForCarProvider);
    await tester.pumpAndSettle();

    expect(find.textContaining('需要处理'), findsNothing);
    expect(find.text('机油'), findsOneWidget);
    expect(find.text('正常'), findsOneWidget);
  });

  testWidgets('quick mileage update saves higher mileage directly', (
    tester,
  ) async {
    final database = AppDatabase.inMemory();
    addTearDown(database.close);
    final repository = testRepository(database);
    await repository.ensureBootstrapData();
    final carId = await createCarWithDefaultItems(
      database,
      Car(
        brand: '本田',
        model: '思域（燃油版）',
        currentMileageKm: 10000,
        roadDate: const LocalDate(2020, 1, 1),
        sync: SyncMetadata(
          status: SyncStatus.pendingCreate,
          updatedAt: DateTime(2026, 5, 19),
        ),
      ),
    );
    await repository.setAppliedCarId(carId);
    await pumpApp(tester, database: database);
    await gotoTab(tester, '提醒');

    expect(find.text('更新里程'), findsOneWidget);
    await tester.tap(find.text('更新里程'));
    await tester.pumpAndSettle();

    // sheet 打开：副标题带当前里程；输入框默认留空 + autofocus 拿到焦点
    // （数字键盘自动弹出），键盘是纯整数数字键盘。
    expect(find.text('当前 10,000km，输入新的当前里程'), findsOneWidget);
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller?.text, '');
    expect(field.keyboardType.decimal, isFalse);
    // autofocus 生效：输入连接已建立（数字键盘自动弹出）。
    expect(tester.testTextInput.hasAnyClients, isTrue);

    // 调高里程：不弹确认框，直接保存并刷新英雄卡。
    await tester.enterText(find.byType(TextField), '12500');
    await tester.tap(find.widgetWithText(FilledButton, '保存里程'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(FilledButton, '保存里程'), findsNothing);
    expect(find.text('里程已更新'), findsOneWidget);
    expect(find.text('12,500'), findsOneWidget);
    final cars = await repository.listCars();
    expect(cars.single.currentMileageKm, 12500);
  });

  testWidgets('quick mileage update warns when mileage is not raised', (
    tester,
  ) async {
    final database = AppDatabase.inMemory();
    addTearDown(database.close);
    final repository = testRepository(database);
    await repository.ensureBootstrapData();
    final carId = await createCarWithDefaultItems(
      database,
      Car(
        brand: '本田',
        model: '思域（燃油版）',
        currentMileageKm: 10000,
        roadDate: const LocalDate(2020, 1, 1),
        sync: SyncMetadata(
          status: SyncStatus.pendingCreate,
          updatedAt: DateTime(2026, 5, 19),
        ),
      ),
    );
    await repository.setAppliedCarId(carId);
    await pumpApp(tester, database: database);
    await gotoTab(tester, '提醒');
    await tester.tap(find.text('更新里程'));
    await tester.pumpAndSettle();

    // 未调高（10,000 → 9,999）：先弹确认框警示而不是直接保存。
    await tester.enterText(find.byType(TextField), '9999');
    await tester.tap(find.widgetWithText(FilledButton, '保存里程'));
    await tester.pumpAndSettle();
    expect(find.text('里程未调高'), findsOneWidget);
    expect(find.textContaining('不高于当前里程'), findsOneWidget);

    // 取消：对话框关掉，sheet 留着，库里里程不变。
    await tester.tap(
      find.descendant(of: find.byType(Dialog), matching: find.text('取消')),
    );
    await tester.pumpAndSettle();
    expect(find.text('里程未调高'), findsNothing);
    expect(find.widgetWithText(FilledButton, '保存里程'), findsOneWidget);
    expect((await repository.listCars()).single.currentMileageKm, 10000);

    // 再保存并确认"仍要保存"：允许强保（与编辑车辆允许改小一致）。
    await tester.tap(find.widgetWithText(FilledButton, '保存里程'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '仍要保存'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(FilledButton, '保存里程'), findsNothing);
    expect((await repository.listCars()).single.currentMileageKm, 9999);
  });

  testWidgets('quick mileage update validates empty input', (tester) async {
    final database = AppDatabase.inMemory();
    addTearDown(database.close);
    final repository = testRepository(database);
    await repository.ensureBootstrapData();
    final carId = await createCarWithDefaultItems(
      database,
      Car(
        brand: '本田',
        model: '思域（燃油版）',
        currentMileageKm: 10000,
        roadDate: const LocalDate(2020, 1, 1),
        sync: SyncMetadata(
          status: SyncStatus.pendingCreate,
          updatedAt: DateTime(2026, 5, 19),
        ),
      ),
    );
    await repository.setAppliedCarId(carId);
    await pumpApp(tester, database: database);
    await gotoTab(tester, '提醒');
    await tester.tap(find.text('更新里程'));
    await tester.pumpAndSettle();

    // 留空提交：行内校验错误，不进确认框，sheet 不关。
    await tester.tap(find.widgetWithText(FilledButton, '保存里程'));
    await tester.pumpAndSettle();
    expect(find.text('请输入当前里程'), findsOneWidget);
    expect(find.text('里程未调高'), findsNothing);
    expect(find.widgetWithText(FilledButton, '保存里程'), findsOneWidget);
    expect((await repository.listCars()).single.currentMileageKm, 10000);
  });
  group('OBD 快速连接（ADR 0027）', () {
    /// 播种一辆车 + 用车模式 + 设备记忆 dev-1，泵起 App（提醒页首屏）。
    Future<AppDatabase> seedReady() async {
      final database = AppDatabase.inMemory();
      addTearDown(database.close);
      final repository = testRepository(database);
      await repository.ensureBootstrapData();
      final carId = await repository.insertCarForTest(defaultCar());
      await repository.setAppliedCarId(carId);
      await repository.setPreferenceValue(
        LunioPreferences.usageModeKey,
        UsageMode.driving.wire,
      );
      await repository.setPreferenceValue('lastObdDeviceId', 'dev-1');
      return database;
    }

    /// 读「连接OBD」按钮的背景色（MaterialStateProperty 解析默认态）。
    Color obdButtonBackground(WidgetTester tester) {
      final button = tester.widget<TextButton>(
        find.ancestor(
          of: find.text('连接OBD'),
          matching: find.byType(TextButton),
        ),
      );
      return button.style!.backgroundColor!.resolve(const {})!;
    }

    testWidgets('保养模式有设备记忆也不显示按钮，且无诊断 tab', (tester) async {
      final database = AppDatabase.inMemory();
      addTearDown(database.close);
      final repository = testRepository(database);
      await repository.ensureBootstrapData();
      final carId = await repository.insertCarForTest(defaultCar());
      await repository.setAppliedCarId(carId);
      await repository.setPreferenceValue('lastObdDeviceId', 'dev-1');
      await pumpApp(tester, database: database);

      expect(find.text('连接OBD'), findsNothing);
      expect(find.byType(ObdReadingsCard), findsNothing);
      expect(find.text('诊断'), findsNothing);
      expect(find.text('记录'), findsOneWidget);
    });

    testWidgets('用车模式无设备记忆：按钮不显示，诊断 tab 仍在', (tester) async {
      final database = AppDatabase.inMemory();
      addTearDown(database.close);
      final repository = testRepository(database);
      await repository.ensureBootstrapData();
      final carId = await repository.insertCarForTest(defaultCar());
      await repository.setAppliedCarId(carId);
      await repository.setPreferenceValue(
        LunioPreferences.usageModeKey,
        UsageMode.driving.wire,
      );
      await pumpApp(tester, database: database);

      expect(find.text('连接OBD'), findsNothing);
      expect(find.text('诊断'), findsOneWidget);
      expect(find.text('记录'), findsNothing);
    });

    testWidgets('用车模式 + 有记忆：按钮显示（白态），直连成功转绿 + 信息卡', (tester) async {
      final database = await seedReady();
      final rig = DiagnosticsRig();
      await pumpApp(tester, database: database, extraOverrides: rig.overrides);

      expect(find.text('连接OBD'), findsOneWidget);
      // 白态（idle）：英雄卡「更新里程」同款白 16% 底。
      expect(obdButtonBackground(tester), Colors.white.withValues(alpha: 0.16));

      // 点击 → 直连 → 已连接：信息卡出现，读数是 rig 语料值。
      await tester.tap(find.text('连接OBD'));
      await rig.advanceUntil(tester, find.text('39%'));
      // 水温指令还在字节门闩上：再放一拍收齐两条核心读数。
      await rig.deliverChunks(tester);
      expect(find.text('39%'), findsOneWidget);
      expect(find.text('95℃'), findsOneWidget);
      expect(find.text('油量'), findsOneWidget);
      expect(find.text('水温'), findsOneWidget);
      expect(
        obdButtonBackground(tester),
        isNot(Colors.white.withValues(alpha: 0.16)),
      );

      // 绿态点击 = 断开：信息卡消失，按钮回白态。
      await tester.tap(find.text('连接OBD'));
      await tester.pump();
      await tester.pump();
      expect(find.byType(ObdReadingsCard), findsNothing);
      expect(obdButtonBackground(tester), Colors.white.withValues(alpha: 0.16));
    });

    testWidgets('点击信息卡进诊断页（诊断页复用同一连接）', (tester) async {
      final database = await seedReady();
      final rig = DiagnosticsRig();
      await pumpApp(tester, database: database, extraOverrides: rig.overrides);
      await tester.tap(find.text('连接OBD'));
      await rig.advanceUntil(tester, find.text('39%'));

      await tester.tap(find.text('油量'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      // 诊断页在栈顶（CVT 油温卡标题唯一；连接复用，不再走扫描）。
      expect(find.text('CVT 油温'), findsOneWidget);
      expect(find.text('已连接'), findsOneWidget);
    });

    testWidgets('用车模式诊断 tab 与连接无关常驻；点诊断立即刷新全量，断开仍留在诊断 tab', (tester) async {
      final database = await seedReady();
      final rig = DiagnosticsRig();
      await pumpApp(tester, database: database, extraOverrides: rig.overrides);
      // ADR 0033：用车模式底部常驻诊断 tab，不依赖 OBD 是否连接。
      expect(find.text('记录'), findsNothing);
      expect(find.text('诊断'), findsOneWidget);
      expect(find.text('连接OBD'), findsOneWidget);

      await tester.tap(find.text('连接OBD'));
      await rig.advanceUntil(tester, find.text('39%'));
      await rig.deliverChunks(tester);
      // 排干提醒页后台轮询（油量/水温/里程）再切 tab，进诊断页的立即
      // 刷新应把全量启用检测点各读一遍（含背景已在用的里程 01A6）。
      await rig.drainPendingChunks(tester);
      // 连接成功后 tab 结构不变。
      expect(find.text('记录'), findsNothing);
      expect(find.text('诊断'), findsOneWidget);

      final before = rig.mock.sentCommands.length;
      await tester.tap(find.text('诊断'));
      await tester.pump();
      await tester.pump();
      await rig.advanceUntil(tester, find.text('69℃'));
      await rig.drainPendingChunks(tester);
      expect(find.text('CVT 油温'), findsOneWidget);
      expect(find.text('已连接'), findsOneWidget);
      // 作为 tab 进入无返回键；进页立即刷新把全量启用检测点各读一遍。
      expect(find.byTooltip('返回'), findsNothing);
      expect(find.text('记录'), findsNothing);
      final tail = rig.mock.sentCommands.skip(before);
      expect(
        tail,
        containsAll(['012F', '0167', '0142', 'ATRV', '222301', '01A6']),
      );

      // 诊断 tab 上点已连接 = 手动断开：不再兜底切回提醒页（ADR 0033），
      // 相位落未连接但 tab 结构只由使用模式决定。
      await tester.tap(find.text('已连接'));
      await tester.pump();
      await tester.pump();
      expect(find.text('已连接'), findsNothing);
      expect(find.text('诊断'), findsOneWidget);
      expect(find.text('记录'), findsNothing);

      // 切回提醒页：白态按钮仍在、信息卡消失；诊断 tab 继续存在。
      await tester.tap(find.text('提醒'));
      await tester.pumpAndSettle();
      expect(find.text('连接OBD'), findsOneWidget);
      expect(find.byType(ObdReadingsCard), findsNothing);
      expect(obdButtonBackground(tester), Colors.white.withValues(alpha: 0.16));
      expect(find.text('诊断'), findsOneWidget);
      expect(find.text('记录'), findsNothing);
    });

    testWidgets('半连接：快速连接算成功（黄态无信息卡），诊断 tab 始终在', (tester) async {
      final database = await seedReady();
      final rig = DiagnosticsRig();
      rig.mock.responses['0100'] = rigResp('NO DATA\r\r>');
      await pumpApp(tester, database: database, extraOverrides: rig.overrides);
      expect(find.text('记录'), findsNothing);
      expect(find.text('诊断'), findsOneWidget);

      await tester.tap(find.text('连接OBD'));
      // 用车模式下「诊断」tab 从首帧就在，不能再拿它当半连接完成的信号；
      // 改为逐拍递送至控制器相位真正落到 halfConnected。
      var phase = DiagnosticsConnectionPhase.idle;
      for (var step = 0; step < 20; step++) {
        phase = tester
            .widget<ObdQuickConnectButton>(find.byType(ObdQuickConnectButton))
            .phase;
        if (phase == DiagnosticsConnectionPhase.halfConnected) {
          break;
        }
        await rig.deliverChunks(tester);
      }
      expect(phase, DiagnosticsConnectionPhase.halfConnected);
      expect(find.text('记录'), findsNothing);
      expect(find.text('诊断'), findsOneWidget);
      // 半连接非全连接：提醒页油量水温信息卡不显示，按钮转黄。
      expect(find.byType(ObdReadingsCard), findsNothing);
      expect(
        obdButtonBackground(tester),
        isNot(Colors.white.withValues(alpha: 0.16)),
      );
    });
  });
}
