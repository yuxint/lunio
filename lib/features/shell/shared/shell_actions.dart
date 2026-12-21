// shell 层保存动作层（≈ Spring 里一组薄 Service 方法）：每个业务变更
// 一个具名函数，内部固定编排"写库 → bump 数据纪元 →（需要时）通知域
// 收尾"。providers.dart 顶部的缓存逐出约定由此收口：车辆/项目/记录/
// 加油写点 bump 车辆数据纪元（vehicleDataEpochProvider，ADR 0017
// 2026-10-06 修订节，原 invalidateVehicleProviders 名单已删除）、偏好类
// 写点 bump 偏好纪元（ADR 0017），UI 不再手排失效序列，新保存路径进
// 这里，不会漏调。
//
// 与调用方的分工（ADR 0007，破坏性操作的例外见下段）：
//  - 本层只收 WidgetRef（纯 Dart 编排，不碰 BuildContext、不弹 UI）；
//  - 确认框、关 sheet、成功 toast 留在调用方（pop 用 sheet 的 context，
//    toast 用打开 sheet 前的外层 context，见 fuel_page 的双 context 写法）；
//  - 异常按"没抛即成功"穿透，由表单的行内错误机制翻译展示（本层不吞）。
//
// 与通知协调器（LunioNotificationCoordinator）的分工：协调器拥有通知域
// 协议（权限对账、通知清扫、抑制读写），本层在业务动作内部组合协调器，
// 是它的上层入口。deleteCar / restoreBackupFromFile / clearAllData 例外地
// 保留了确认框：三者都是破坏性操作，确认文案属于 UI 决策（2026-09-25
// 备份与数据重置收编时扩到后两者）。
//
// 分域分节：车辆 / 保养记录 / 保养项目 / 偏好 / 加油 / 通知设置 /
// 备份与数据重置。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app/providers.dart';
import '../../../core/date/local_date.dart';
import '../../../core/platform/native_files.dart';
import '../../../domain/entities/car.dart';
import '../../../domain/entities/diagnostics_probe.dart';
import '../../../domain/entities/fuel_price.dart';
import '../../../domain/entities/fuel_prediction.dart';
import '../../../domain/entities/fuel_record.dart';
import '../../../domain/entities/maintenance_item.dart';
import '../../../domain/entities/maintenance_record.dart';
import '../../../domain/entities/notification_settings.dart';
import '../../../domain/entities/parking_countdown.dart';
import '../../../domain/entities/sync_metadata.dart';
import '../../../domain/entities/usage_mode.dart';
import '../diagnostics/obd_runtime.dart';
import '../reminders/notification_coordinator.dart';
import '../reminders/notification_sync_controller.dart';
import 'modal_feedback.dart';

// ---- 车辆 ----

/// 切换当前应用车辆：写 appliedCarId 偏好 + bump 车辆数据纪元
/// （appliedCar 重做回退解析、按车派生链全体重算）。
Future<void> applyCar(WidgetRef ref, int carId) async {
  await ref.read(lunioPreferencesProvider).setAppliedCarId(carId);
  ref.read(vehicleDataEpochProvider.notifier).bump();
}

/// 新增车辆（含向导整组保养项目）：走 Repository 的建车事务 →
/// bump 车辆数据纪元（车辆列表、车型目录查询、当前应用车辆一起刷新）。
Future<void> createCar(
  WidgetRef ref,
  Car car,
  List<MaintenanceItem> items,
) async {
  final carId = await ref
      .read(lunioRepositoryProvider)
      .createCarWithMaintenanceItems(car, items);
  // 每车一套检测点（ADR 0021 修订节）：建车收尾按车播种内置七条；失败
  // 由 bootstrap 兜底补种，不让建车本身回滚。播种是建车事务之后的
  // 附加步骤，异常必须就地吞掉——否则车已入库、UI 却报建车失败且纪元
  // 不 bump，用户重试会建出重复车辆。
  try {
    await ref
        .read(diagnosticsRepositoryProvider)
        .seedBuiltInProbesForCar(carId);
  } catch (error) {
    debugPrint('建车后播种内置检测点失败，交由 bootstrap 兜底：$error');
  }
  ref.invalidate(diagnosticsProbesProvider);
  ref.read(vehicleDataEpochProvider.notifier).bump();
}

/// 编辑车辆（里程/上路日期/油箱容积）：写库 → bump 车辆数据纪元。
Future<void> updateCar(WidgetRef ref, Car car) async {
  await ref.read(lunioRepositoryProvider).updateCar(car);
  ref.read(vehicleDataEpochProvider.notifier).bump();
}

/// 删除车辆：先弹确认对话框，确认后走协调器的删车清扫模板
/// （内部先升同步代数作废在途任务（R8），删库后取消保养/里程提醒族
/// 系统通知（R1：删最后一辆车后同步控制器无车短路不重排，必须显式
/// 取消））；删掉最后一辆车时顺带断开 App 级 OBD 连接，再 bump 车辆
/// 数据纪元（appliedCar 回退逻辑在 Repository 内处理）。
Future<void> deleteCar(BuildContext context, WidgetRef ref, Car car) async {
  final confirmed = await showConfirmDialog(
    context: context,
    title: '删除车辆',
    message: '确定删除 ${car.brand} ${car.model}？相关项目和记录会同步删除。',
    confirmLabel: '删除',
  );
  if (confirmed != true || car.id == null) {
    return;
  }
  await ref
      .read(notificationCoordinatorProvider)
      .runCarDeletion(
        () => ref.read(lunioRepositoryProvider).deleteCar(car.id!),
      );
  // 删最后一辆车：检测点已随车级联删除，提醒页没有车辆可服务、不会再
  // 推送轮询清单，App 级连接会变成无人消费的空转轮询。与切到保养模式、
  // 清空数据同一口径（ADR 0027：连接不留给无人消费的空转轮询）。
  final remainingCars = await ref.read(lunioRepositoryProvider).listCars();
  if (remainingCars.isEmpty) {
    await ref.read(obdConnectionControllerProvider).disconnectManually();
  }
  ref.read(vehicleDataEpochProvider.notifier).bump();
}

// ---- 保养记录 ----

/// 保存保养记录（含项目同步更新）：内部按 id 判断新增/编辑，都走
/// Repository 的"记录+项目"事务 → bump 车辆数据纪元（记录列表与提醒页
/// 的进度环都挂在按车记录 family 上，随纪元重算）。
Future<void> saveMaintenanceRecord(
  WidgetRef ref,
  MaintenanceRecord record,
  List<MaintenanceItem> itemUpdates,
) async {
  final repository = ref.read(lunioRepositoryProvider);
  if (record.id == null) {
    await repository.saveMaintenanceRecordWithItemUpdates(
      record: record,
      itemUpdates: itemUpdates,
    );
  } else {
    await repository.updateMaintenanceRecordWithItemUpdates(
      record: record,
      itemUpdates: itemUpdates,
    );
  }
  ref.read(vehicleDataEpochProvider.notifier).bump();
}

/// 删除整条保养记录（确认框由调用方负责弹）。
Future<void> removeMaintenanceRecord(WidgetRef ref, int recordId) async {
  await ref.read(lunioRepositoryProvider).deleteMaintenanceRecord(recordId);
  ref.read(vehicleDataEpochProvider.notifier).bump();
}

/// 从记录移除单个项目（只剩一项时 Repository 会连记录一起删；
/// 确认框由调用方负责弹）。
Future<void> removeMaintenanceRecordItem(
  WidgetRef ref, {
  required int recordId,
  required int itemId,
}) async {
  await ref
      .read(lunioRepositoryProvider)
      .removeMaintenanceRecordItem(recordId: recordId, itemId: itemId);
  ref.read(vehicleDataEpochProvider.notifier).bump();
}

// ---- 保养项目 ----

/// 保存保养项目：内部按 id 判断新增/编辑 → bump 车辆数据纪元。
Future<void> saveMaintenanceItem(WidgetRef ref, MaintenanceItem item) async {
  final repository = ref.read(lunioRepositoryProvider);
  if (item.id == null) {
    await repository.saveMaintenanceItem(item);
  } else {
    await repository.updateMaintenanceItem(item);
  }
  ref.read(vehicleDataEpochProvider.notifier).bump();
}

/// 启停保养项目（停用最后一个启用项会抛错，由调用方翻译展示）。
Future<void> setMaintenanceItemEnabled(
  WidgetRef ref,
  MaintenanceItem item,
  bool enabled,
) async {
  await ref
      .read(lunioRepositoryProvider)
      .setMaintenanceItemEnabled(
        itemId: item.id!,
        enabled: enabled,
        sync: SyncMetadata(
          status: SyncStatus.pendingUpdate,
          updatedAt: DateTime.now(),
        ),
      );
  ref.read(vehicleDataEpochProvider.notifier).bump();
}

/// 删除保养项目（有历史记录会抛错，由调用方翻译展示）。
Future<void> removeMaintenanceItem(WidgetRef ref, int itemId) async {
  await ref.read(lunioRepositoryProvider).deleteMaintenanceItem(itemId);
  ref.read(vehicleDataEpochProvider.notifier).bump();
}

// ---- 偏好 ----

/// 写主题偏好 + bump 偏好纪元（偏好派生 provider 自动重算，ADR 0017）。
/// themeModePreferenceProvider 重算 → LunioApp 重建（router 单例不变，
/// 当前页面保持）。
Future<void> setThemeModePreference(WidgetRef ref, ThemeMode mode) async {
  await ref.read(lunioPreferencesProvider).setThemeMode(mode);
  ref.read(preferencesEpochProvider.notifier).bump();
}

/// 保存手动日期（null = 关闭）：manualDateEnabled 与 manualDate 两个
/// key 的成对写收在偏好门面 saveManualDateOverride 里 → bump 偏好纪元
/// （生效日期上下文随 provider 重算）。
Future<void> saveManualDate(WidgetRef ref, LocalDate? date) async {
  await ref.read(lunioPreferencesProvider).saveManualDateOverride(date);
  ref.read(preferencesEpochProvider.notifier).bump();
}

/// 开关开发者模式。2026-11-16 起加油预测、车辆诊断已转正到设置页
/// （ADR 0028；车辆诊断后由使用模式取代，ADR 0033），关闭开发者模式不再
/// 连带清它们与 ECU 里程自动同步——只清手动日期（手动日期行仍只在开发
/// 者模式里可见，ADR 0028 保留这一层）。这条连带规则收在本函数，UI 不再
/// 各自记得写哪些 key。
Future<void> setDeveloperModeEnabled(WidgetRef ref, bool enabled) async {
  final preferences = ref.read(lunioPreferencesProvider);
  if (enabled) {
    await preferences.setDeveloperModeEnabled(true);
  } else {
    await preferences.setDeveloperModeEnabled(false);
    await preferences.saveManualDateOverride(null);
  }
  ref.read(preferencesEpochProvider.notifier).bump();
}

/// 切换使用模式（设置页"通用"分区第二行、通知提醒之后，ADR 0033）：写偏好 + bump 偏好
/// 纪元（usageModeProvider 随纪元重算，底部导航、提醒页快速连接按钮
/// 与路由兜底随之切换）。切到保养模式时的收尾：断开 App 级诊断连接
/// （ADR 0027）——提醒页按钮、读数卡与诊断 tab 都随模式消失，连接不
/// 留给无人消费的空转轮询；切到用车模式不自动连接 OBD，由用户进诊断
/// tab 或点快速连接时再走既有连接流程。
Future<void> setUsageMode(WidgetRef ref, UsageMode mode) async {
  await ref.read(lunioPreferencesProvider).setUsageMode(mode);
  ref.read(preferencesEpochProvider.notifier).bump();
  if (!mode.diagnosticsEnabled) {
    await ref.read(obdConnectionControllerProvider).disconnectManually();
  }
}

/// 启停检测点（诊断页行开关，票 05）：写库 → 逐出检测点列表 provider
/// （写点直失效模型，同 parkingCountdown 先例，ADR 0021）。轮询快照
/// getter（`DiagnosticsConnectionController._enabledProbesSnapshot`）每轮
/// 开头读页面推入的最新检测点快照（不读 provider 的 AsyncValue.value，
/// 失效后的读侧是陈旧值）——启停下一轮生效、不打断当前轮（会话契约，
/// ADR 0020）。
Future<void> setDiagnosticsProbeEnabled(
  WidgetRef ref,
  DiagnosticsProbe probe,
  bool enabled,
) async {
  await ref
      .read(diagnosticsRepositoryProvider)
      .setProbeEnabled(probe.id!, enabled);
  final provider = diagnosticsProbesProvider(probe.carId);
  ref.invalidate(provider);
  // 等重算落地再返回：启停下一轮生效的快照时序窗口收窄到动作完成点
  //（页面数据分支此刻已拿到 fresh 清单，轮询快照 getter 读它）。
  await ref.read(provider.future);
}

/// 保存检测点（票 06 表单提交）：按 id 分派新增/编辑（saveMaintenanceItem
/// 先例）→ 逐出检测点列表 provider（写点直失效）→ 等重算落地再返回
/// （表单 sheet 在 fresh 清单落地后才 pop，列表即时可见的时序窗口收窄
/// 到动作完成点，同 [setDiagnosticsProbeEnabled]）。
Future<void> saveDiagnosticsProbe(WidgetRef ref, DiagnosticsProbe probe) async {
  final repository = ref.read(diagnosticsRepositoryProvider);
  if (probe.id == null) {
    await repository.saveProbe(probe);
  } else {
    await repository.updateProbe(probe);
  }
  final provider = diagnosticsProbesProvider(probe.carId);
  ref.invalidate(provider);
  await ref.read(provider.future);
}

/// 删除自定义检测点（管理卡片删除入口）：仓库拒绝内置行（ADR 0021
/// 修订节：内置可编辑、不可删），UI 侧删除入口只挂自定义行。逐出 +
/// 等重算落地同 [saveDiagnosticsProbe]。
Future<void> removeDiagnosticsProbe(
  WidgetRef ref,
  DiagnosticsProbe probe,
) async {
  await ref.read(diagnosticsRepositoryProvider).deleteProbe(probe.id!);
  final provider = diagnosticsProbesProvider(probe.carId);
  ref.invalidate(provider);
  await ref.read(provider.future);
}

/// ECU 里程同步（ADR 0026 + 2026-11-18 修订节）：车辆里程的第二写源。
/// 只增不减守卫下沉到仓库条件 UPDATE（2026-11-18 深审 TOCTOU 修复：
/// 读-判-写窗口内手动里程更新不再被旧快照覆盖），动作层只编排「条件写
/// → 写了才 bump 车辆数据纪元」。**收 [Ref] 不收 WidgetRef**（唯一调用
/// 方 = App 级连接装配的静默同步回调，ADR 0027 页面接缝无法常驻；
/// AGENTS.md 动作层条款已注记此例外）。确认式入口已取消
/// （2026-11-18 拍板：App 级常驻后确认框会很吵），开关唯一控制。
Future<bool> syncCarMileageFromEcu(Ref ref, int carId, int ecuKm) async {
  final changed = await ref
      .read(lunioRepositoryProvider)
      .updateCarMileageIfGreater(carId, ecuKm);
  if (!changed) {
    return false;
  }
  ref.read(vehicleDataEpochProvider.notifier).bump();
  return true;
}

/// 开关 ECU 自动同步（ADR 0026 + ADR 0030，检测点管理 sheet 行开关；键
/// 沿用 `obdOdometerAutoSync`）：一个开关同时管里程与油量两条静默同步。
/// 偏好门面 typed 写 → bump 偏好纪元（消费方经 obdOdometerAutoSyncProvider
/// 自动重算）。
Future<void> setObdOdometerAutoSync(WidgetRef ref, bool value) async {
  await ref.read(lunioPreferencesProvider).setObdOdometerAutoSyncEnabled(value);
  ref.read(preferencesEpochProvider.notifier).bump();
}

/// 开关加油预测（底部"加油"tab 的显隐开关，AppShell watch 该 provider
/// 实时增删 tab）。
Future<void> setFuelPredictionEnabled(WidgetRef ref, bool value) async {
  await ref.read(lunioPreferencesProvider).setFuelPredictionEnabled(value);
  ref.read(preferencesEpochProvider.notifier).bump();
}

/// 保存停车倒计时（开始计时的完整动作链）：写临时偏好 parkingCountdown
/// → 失效 provider（卡片立即出现）→ 通知尾巴委托协调器
/// onParkingCountdownSaved：请求权限（被拒回写"系统通知关闭"）、比对
/// 同步代数（R8）、申请精确闹钟、调度停车族通知（到点闹钟 + Android
/// 常驻 + 两条剩余时长预警；保存时还剩 ≥ 30 分钟才启用，
/// 见通知服务层）。倒计时走系统真实时间，编排不依赖任何页面存活。
Future<void> saveParkingCountdown(
  WidgetRef ref,
  ParkingCountdown countdown,
) async {
  await ref.read(lunioPreferencesProvider).saveParkingCountdown(countdown);
  ref.invalidate(parkingCountdownProvider);
  await ref
      .read(notificationCoordinatorProvider)
      .onParkingCountdownSaved(countdown);
}

/// 结束停车倒计时：删临时偏好 → 失效 provider → 通知收尾委托协调器
/// （系统通知开着时取消停车族系统通知，关着时本来就没调度过）。
Future<void> clearParkingCountdown(WidgetRef ref) async {
  await ref.read(lunioPreferencesProvider).clearParkingCountdown();
  ref.invalidate(parkingCountdownProvider);
  await ref.read(notificationCoordinatorProvider).onParkingCountdownCleared();
}

/// 停车倒计时到点（App 在前台时由停车卡片的秒时钟跨越到点的那一刻
/// 触发）：把灵动岛实时活动切成"已超时"正计时形态。App 不在前台时
/// 系统不会唤醒 App（本地无定时更新手段），该场景由回前台/冷启动的
/// 实时活动对账兜底（ADR 0012 决定 5）。原生侧幂等，重复触发无害。
Future<void> notifyParkingCountdownExpired(WidgetRef ref) async {
  await ref
      .read(notificationCoordinatorProvider)
      .markParkingLiveActivityExpired();
}

// ---- 加油 ----

/// 保存加油记录（按 id 分新增/编辑）：写库 → bump 车辆数据纪元。加油
/// 记录不联动车辆当前里程（保养记录是常规写源，ECU 里程同步是第二
/// 写源，ADR 0014/0026）。确认框/关 sheet/toast 留调用方。
Future<void> saveFuelRecord(WidgetRef ref, FuelRecord record) async {
  final repository = ref.read(fuelRepositoryProvider);
  if (record.id == null) {
    await repository.saveFuelRecord(record);
  } else {
    await repository.updateFuelRecord(record);
  }
  ref.read(vehicleDataEpochProvider.notifier).bump();
}

/// 删除加油记录：写库 → bump 车辆数据纪元（确认框由调用方负责弹）。
Future<void> removeFuelRecord(WidgetRef ref, int recordId) async {
  await ref.read(fuelRepositoryProvider).deleteFuelRecord(recordId);
  ref.read(vehicleDataEpochProvider.notifier).bump();
}

/// 保存档位基准（加油页滚轮停稳后第一行档位落库，ADR 0002）：写库 →
/// 按仓库返回值精准失效预测设置缓存。仓库同值 no-op（返回 false 不
/// 失效），停稳调用高频、同档重复停稳零开销；这张表不是偏好表，偏好
/// 纪元管不到（ADR 0017），写点直接单点失效——该行只有
/// appliedCarFuelPredictionProvider 一个读者，无需牵动油价家族。
/// toast 留调用方（滚动停稳无表单，失败反馈在档位卡内）。
Future<void> saveFuelBaseline(
  WidgetRef ref, {
  required int carId,
  required int percent,
}) async {
  final changed = await ref
      .read(fuelRepositoryProvider)
      .saveFuelPrediction(FuelPrediction(carId: carId, fuelPercent: percent));
  if (changed) {
    ref.invalidate(appliedCarFuelPredictionProvider);
  }
}

/// ECU 油量同步（ADR 0030，标定见 ADR 0031）：加油页剩余油量的第二写源，
/// 与里程同步共用「ECU 自动同步」开关。**收 [Ref] 不收 WidgetRef**（唯一
/// 调用方 = App 级连接装配的静默同步回调，例外同 [syncCarMileageFromEcu]，
/// AGENTS.md 动作层条款已注记）。[percent] 是门限放行、满箱标定后的可用
/// 油量百分比；写库靠仓库同值 no-op 挡轮询重复；写了才单点失效
/// appliedCarFuelPredictionProvider（档位卡是唯一读者，不牵动油价家族、
/// 不 bump 车辆数据纪元）。失败不提示（静默档语义），下一轮轮询再试。
Future<bool> syncFuelPercentFromEcu(
  Ref ref, {
  required int carId,
  required int percent,
}) async {
  final changed = await ref
      .read(fuelRepositoryProvider)
      .saveFuelPrediction(FuelPrediction(carId: carId, fuelPercent: percent));
  if (!changed) {
    return false;
  }
  ref.invalidate(appliedCarFuelPredictionProvider);
  return true;
}

/// 保存省份选择：写全局偏好 + bump 偏好纪元（加油域偏好派生 provider
/// watch 纪元自动重算，ADR 0017）。缓存是单省价表（ADR 0011），换省后
/// 缓存省份不匹配 → 油价卡按"暂无数据"展示，由用户点"刷新"显式拉
/// 新省价格（用户决策 2026-09-12，不自动发请求）。
Future<void> saveFuelProvince(WidgetRef ref, String province) async {
  await ref.read(lunioPreferencesProvider).setFuelProvince(province);
  ref.read(preferencesEpochProvider.notifier).bump();
}

/// 保存油品选择：写全局偏好 + bump 偏好纪元（同上）。
Future<void> saveFuelGrade(WidgetRef ref, FuelGrade grade) async {
  await ref.read(lunioPreferencesProvider).setFuelGrade(grade);
  ref.read(preferencesEpochProvider.notifier).bump();
}

/// 保存手填油价（pricePerLiter 传 null 表示重置回数据源价格）：写临时
/// 偏好 + bump 偏好纪元（2026-09-26 起手填价缓存由纪元统一逐出，原
/// 单点失效并入纪元，ADR 0017；多出的重算都是本地单行读，无风险面）。
Future<void> saveFuelManualPrice(
  WidgetRef ref, {
  required String province,
  required FuelGrade grade,
  required double? pricePerLiter,
}) async {
  await ref
      .read(fuelRepositoryProvider)
      .setFuelManualPrice(
        province: province,
        grade: grade,
        pricePerLiter: pricePerLiter,
      );
  ref.read(preferencesEpochProvider.notifier).bump();
}

// ---- 通知设置 ----

/// 保存通知设置：先对账系统真实开关（用户可能刚从系统设置页返回，
/// 以系统为准），再经协调器一个事务批量写 3 个偏好 key（协调器内部
/// bump 偏好纪元，本函数不再单独失效）。
Future<void> saveNotificationSettings(
  WidgetRef ref,
  LunioNotificationSettings settings,
) async {
  final coordinator = ref.read(notificationCoordinatorProvider);
  final systemNotificationsEnabled = await coordinator.reconcileSystemEnabled();
  await coordinator.saveNotificationSettings(
    settings.copyWith(systemNotificationsEnabled: systemNotificationsEnabled),
  );
}

// ---- 备份与数据重置 ----
//
// 编排从 settings_data.dart 收编（2026-09-25）：确认框 → 原生文件桥 →
// 协调器 run* 模板 → invalidateAllAppDataProviders 的整链只有这一份；
// 2026-09-26 起恢复路径例外——失效+等落定（屏障重算）经 refreshProviders
// 闭包传入模板、在写库中间态旗内执行，settle 后由模板强制补判（ADR 0007
// 修订节），清空/删车仍走模板后失效的旧链形。
// codec 的编码/解码下沉 BackupRepository（exportBackupJson /
// decodeBackupJson），BackupCodec 不再出 data 层。
//
// 返回值语义（对文件头"全部 Future<void>"的一处偏离，ADR 0007 修订节
// 有记）：Future<bool>——true=完成、false=用户取消（确认框/选文件/
// 保存框取消都静默）、异常=失败穿透。确认框收进动作函数后，调用方
// 必须能区分"取消"与"完成"才能决定是否弹成功 overlay。

/// 备份文件名：lunio-backup-20260825-143025.json（保存框默认名）。
String _backupFilename(DateTime dateTime) {
  String twoDigits(int value) => value.toString().padLeft(2, '0');
  return 'lunio-backup-'
      '${dateTime.year}'
      '${twoDigits(dateTime.month)}'
      '${twoDigits(dateTime.day)}-'
      '${twoDigits(dateTime.hour)}'
      '${twoDigits(dateTime.minute)}'
      '${twoDigits(dateTime.second)}.json';
}

/// 导出备份：仓库读表编码成 JSON（编码在仓库内）→ 原生文件桥弹系统
/// 保存框。非破坏性操作，无确认框。
Future<bool> exportBackup(WidgetRef ref) async {
  final json = await ref.read(backupRepositoryProvider).exportBackupJson();
  return NativeFiles.exportJsonFile(
    filename: _backupFilename(DateTime.now()),
    content: json,
  );
}

/// 恢复备份（破坏性操作，确认框在动作层内弹——deleteCar 同款例外）：
/// 确认框（明示"先清空业务数据、偏好保留"，不可撤销）→ 原生文件桥
/// 选文件（取消静默返回 false）→ 仓库解码（版本不符抛 UnsupportedError）
/// → 协调器 runBackupRestore：升同步代数 + 置写库中间态旗 → restore
/// 事务恢复（偏好保留，抑制键清除）→ refreshProviders 屏障重算（旗内
/// 失效全量 provider 并等同步数据源清单内全部数据源——通知设置 / 应用
/// 车辆数据束 / 停车倒计时——落定，等待名单与同步引擎的监听清单同源
/// 推导，见 notification_sync_controller.dart；期间触发的同步轮被入口
/// 早退丢弃；混合快照在结构上读不到，2026-09-26 真机复现残余漏洞的
/// 修复）→ _settleDataReset 收尾（再升一次代数 + 关旗）→ 取消
/// 保养/里程提醒族旧数据残留通知（空备份时同步引擎不会重排，显式
/// 取消；停车族不动——倒计时偏好保留且仍有效）→ 模板强制补判一轮
/// （重排系统通知 + 应用内弹窗检查用最终数据）。
/// 唯一约束冲突的"未写入任何数据"对话框属 UI 反馈决策，由调用方按
/// typed kind（uniqueConstraint，恢复事务边界包装）分类。
Future<bool> restoreBackupFromFile(BuildContext context, WidgetRef ref) async {
  final confirmed = await showConfirmDialog(
    context: context,
    title: '恢复数据',
    message:
        '恢复会先清空本地车辆、保养项目、保养记录，再写入备份文件中的数据。'
        '主题、通知等偏好设置会保留。该操作不可撤销。',
    confirmLabel: '恢复',
  );
  if (confirmed != true) {
    return false;
  }
  final json = await NativeFiles.pickJsonFile();
  if (json == null) {
    return false;
  }
  final payload = ref.read(backupRepositoryProvider).decodeBackupJson(json);
  await ref
      .read(notificationCoordinatorProvider)
      .runBackupRestore(
        () => ref.read(backupRepositoryProvider).restoreBackupPayload(payload),
        refreshProviders: () async {
          invalidateAllAppDataProviders(ref);
          // 屏障：等同步数据源清单内全部数据源重算落定（此刻写库中间态
          // 旗还举着）。等待名单不再出现在这里——从同步控制器模块的
          // 单一声明推导（notificationSyncSources，与 start() 的订阅
          // 同源，2026-10-01 收编；此前这里手抄过一份逐项枚举）。数据束
          // future 落定 = 车/项目/记录/生效今天四上游全部落定。逐个
          // await、单读失败不拦收尾的口径收在 waitForNotificationSyncSources
          // 内——provider 出错时同步控制器本来就走 null 早退，与旧行为
          // 一致。
          await waitForNotificationSyncSources(
            (source) => ref.read(source.future),
          );
        },
      );
  return true;
}

/// 清空数据（破坏性操作，确认框在动作层内弹——deleteCar 同款例外）：
/// 确认框（明示目录表保留，不可撤销）→ 协调器 runAllDataClear：升同步
/// 代数（作废在途通知任务，R8）→ clearAllData 事务删 7 张表（业务
/// 4 张 + 加油预测设置 + 加油记录 + 偏好）→ 撤实时活动 + 取消停车
/// 停车族与保养/里程提醒族系统通知（偏好已删，残留通知必须
/// 显式取消）→ 断开 App 级 OBD 连接 → invalidateAllAppDataProviders
/// 全量刷新（bootstrap provider 失效后车型目录自动重灌）。
///
/// 断开 OBD 的理由与 [setUsageMode] 切到保养模式时同一条（ADR 0027 +
/// ADR 0033）：偏好表被清后使用模式回到默认保养模式、lastObdDeviceId
/// 也没了，提醒页按钮/信息卡与诊断入口全部隐藏；连接若留着就变成
/// 无人消费的空转轮询（且设备记忆已删、无法从 UI 察觉）。
Future<bool> clearAllData(BuildContext context, WidgetRef ref) async {
  final confirmed = await showConfirmDialog(
    context: context,
    title: '清空数据',
    message:
        '确定清空本地车辆、保养项目、保养记录和偏好设置？'
        '默认车辆模型与默认保养项目目录会保留。该操作不可撤销。',
    confirmLabel: '清空',
  );
  if (confirmed != true) {
    return false;
  }
  await ref
      .read(notificationCoordinatorProvider)
      .runAllDataClear(() => ref.read(backupRepositoryProvider).clearAllData());
  // 偏好已删 = 使用模式已回到默认保养模式：释放 App 级连接，语义与
  // 设置页手动切到保养模式（setUsageMode(maintenance)）一致。
  await ref.read(obdConnectionControllerProvider).disconnectManually();
  invalidateAllAppDataProviders(ref);
  return true;
}
