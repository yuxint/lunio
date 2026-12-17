// 加油预测的业务规则（≈ Java 里的计算/校验工具类，纯函数可测试）。
//
// 覆盖五块：
//  1. 加满金额与所需油量的计算（分=cent 存 int，避免浮点累加误差）；
//  2. 档位表（100% 到 0% 每 2% 一档，滚动定档用，见 GLOSSARY.md"档位"）；
//  3. 油价缓存"该不该重新拉"的判断（10 个自然日规则，见 ADR 0001）。
//  4. 两个容积校验（可用容积与总容积在 Car 上，写库/恢复备份前调用；
//     双油量口径见 ADR 0022）。
//  5. 仪表油量百分比标定（012F 满箱/见底两锚点，ADR 0031）。
//  6. 预估下次油价（调价预告变动中值参与计算，见 ADR 0006）。
// （满箱段油耗口径随加油记录模型重定义删除，见 ADR 0015。）
import '../../core/date/local_date.dart';
import '../entities/fuel_price.dart';

class FuelRules {
  FuelRules._();

  /// 剩余油量的档位步进（%）。
  static const int percentStep = 2;

  /// 油价缓存的"新鲜期"（自然日）。距上次成功拉取超过该天数就重新拉。
  /// 真实调价窗口是 10 个工作日，这里放宽到 10 个自然日，
  /// 宁可多拉一两次也不让缓存过期没发现。
  static const int priceRefreshDays = 10;

  /// 全量档位表：100% 到 0% 每 [percentStep] 一档，共 51 档。
  /// 加满预估列表按它渲染；列表第一行停在哪档，剩余油量就是哪档。
  static List<int> get allTierPercents => [
    for (var percent = 100; percent >= 0; percent -= percentStep) percent,
  ];

  /// 满箱标定（ADR 0031）：本车 `012F` 原始浮子百分比的满箱锚点。
  ///
  /// 2026-12-08 用户加满油后实测原始字节 `0xEE`=238（标准公式 93.33%），
  /// 连续 8 分钟稳定；本车仪表此时显示 100%，因此该点标定为 100%。
  static const double gaugeFullRawPercent = 238 * 100 / 255;

  /// 见底锚点（2026-12-17 临时修订）：2026-12-16 加油时旧标定显示约
  /// 22%（对应原始字节约 78.1），按实加 224 元多、8.03 元/L 反推实际
  /// 剩余约 31%。以「满箱 238→100%」和「旧标定 22%→31%」两点定线，
  /// 反推零点约为原始字节 6.26（原始百分比约 2.46%）。低于该点一律按
  /// 0% 显示。这是临时取值，待 12-16 会话日志确认原始帧后再按 ADR
  /// 0031 修订节调整。
  static const double gaugeEmptyRawPercent = 6.26 * 100 / 255;

  /// 仪表油量原始百分比 → 加油页「可用油量」百分比（ADR 0031）。
  ///
  /// 加油页的剩余油量口径是 0% = 仪表见底（仍有储备）、100% = 跳枪满箱；
  /// `012F` 的原始百分比是浮子位置（满箱只到 93.33%，0% 落在储备区下方），
  /// 两者不能直接相减。这里用满箱、见底两个锚点做线性映射并夹到 0–100：
  ///
  ///  - 原始 238（0xEE，93.33%）→ 100%
  ///  - 原始 6.26（约 2.46%，2026-12-17 临时点）→ 0%
  ///
  /// 2026-12-08 满箱数据之前，代码直接把原始百分比当剩余油量用，满箱
  /// 只能显示 93%；低油量时又会把储备油量算进可用部分。满箱锚点是实测；
  /// 见底锚点原由 ADR 0022 的储备容积推算（33 字节），2026-12-17 按
  /// 12-16 加油反推临时改为 6.26 字节（证据与置信度见 ADR 0031 修订节）。
  static double calibratedGaugePercent(double rawPercent) {
    if (rawPercent <= gaugeEmptyRawPercent) {
      return 0;
    }
    if (rawPercent >= gaugeFullRawPercent) {
      return 100;
    }
    return (rawPercent - gaugeEmptyRawPercent) *
        100 /
        (gaugeFullRawPercent - gaugeEmptyRawPercent);
  }

  /// 标定后的仪表油量（`012F` 可用百分比）→ 加油页剩余油量基准
  /// （ADR 0030/0031）：四舍五入到整百分点，越界夹回 0–100。只取整与
  /// 夹取，不做档位吸附——列表按 [percentStep] 就近取整展示，两处取整
  /// 规则互不重复。
  static int baselinePercentFromGauge(double gaugePercent) {
    return gaugePercent.round().clamp(0, 100);
  }

  /// 加满可加油量校验（Car.tankCapacityLiters，写库/恢复备份前调用）：
  /// null 合法（未填写）；有值时 1–999 升，最多四位小数。
  static void validateTankCapacity(double? liters) {
    _validateCapacityValue(liters, 'tankCapacityLiters');
  }

  /// 油箱总容积校验（Car.totalTankCapacityLiters，ADR 0022）：null 合法；
  /// 有值时 1–999 升、最多四位小数，且与可用容积同时有值时不得小于
  /// 可用容积（储备油量 = 总容积 − 可用容积，负数无意义）。
  static void validateTotalTankCapacity(
    double? liters, {
    double? usableCapacityLiters,
  }) {
    _validateCapacityValue(liters, 'totalTankCapacityLiters');
    if (liters != null &&
        usableCapacityLiters != null &&
        liters < usableCapacityLiters) {
      throw ArgumentError.value(
        liters,
        'totalTankCapacityLiters',
        'must not be less than usable capacity',
      );
    }
  }

  /// 两个容积共用的数值规则：1–999 升，最多四位小数。
  /// （小数位数判定：放大 10000 倍取整再回除，能还原说明小数不超过 4 位；
  /// 直接比较乘积会有浮点误差，如 55.1 × 10000 不精确等于 551000。）
  static void _validateCapacityValue(double? liters, String name) {
    if (liters == null) {
      return;
    }
    if (liters < 1 || liters > 999) {
      throw ArgumentError.value(liters, name, 'must be between 1 and 999');
    }
    if ((liters * 10000).roundToDouble() / 10000 != liters) {
      throw ArgumentError.value(liters, name, 'at most four decimal places');
    }
  }

  /// 需要加的油量（升）=（100 − 剩余油量）÷ 100 × 油箱容积。
  static double litersToFill({
    required int fuelPercent,
    required double tankCapacityLiters,
  }) {
    return (100 - fuelPercent) / 100 * tankCapacityLiters;
  }

  /// 油箱里当前的油量（升）= 剩余油量 ÷ 100 × 油箱容积。
  /// 加满预估表头"当前油量"列的取值，与 [litersToFill] 互补。
  static double litersInTank({
    required int fuelPercent,
    required double tankCapacityLiters,
  }) {
    return fuelPercent / 100 * tankCapacityLiters;
  }

  /// 加满金额（分）= 油量 × 每升价 × 100，四舍五入到分。
  /// 用 int 分承载金额，与保养记录 costCents 的约定一致。
  static int fullTankCostCents({
    required int fuelPercent,
    required double tankCapacityLiters,
    required double pricePerLiter,
  }) {
    return (litersToFill(
              fuelPercent: fuelPercent,
              tankCapacityLiters: tankCapacityLiters,
            ) *
            pricePerLiter *
            100)
        .round();
  }

  /// 油价缓存是否需要重新拉取：没有缓存，或距上次拉取超过
  /// [priceRefreshDays] 个自然日，都算需要。
  /// （缓存是当前省份的单省价表，换省由控制器按省份不匹配另行处理，
  /// 见 docs/adr/0011。）
  static bool shouldRefreshFuelPrices({
    required DateTime? lastFetchedAt,
    required DateTime now,
  }) {
    if (lastFetchedAt == null) {
      return true;
    }
    return now.difference(lastFetchedAt).inDays >= priceRefreshDays;
  }

  /// 预估调价后每升价 = 当前生效价 + 涨跌方向 × 变动中值，
  /// 四舍五入到分。"调价后价格"列与"预估下次油价"块都基于它，
  /// 先取整到分保证两处展示一致。
  static double predictedPricePerLiter({
    required double currentPricePerLiter,
    required FuelAdjustmentForecast forecast,
  }) {
    final signedChange = forecast.trend == FuelPriceTrend.up
        ? forecast.midChangePerLiter
        : -forecast.midChangePerLiter;
    final predicted = currentPricePerLiter + signedChange;
    return (predicted * 100).round() / 100;
  }

  /// 调价预告是否已过期（ADR 0011 修订，2026-09-12）：调价日早于
  /// [today] 即过期，按无预告处理（"预估下次油价"块与"调价后价格"列
  /// 都回落到占位）。调价发生在预告日 24 时（当天末尾），预告日
  /// 当天价格未变，仍算有效。
  ///
  /// 预告原文只有月/日没有年份；调价窗口约 10 个工作日（≤16 自然日），
  /// 预告日只可能在今天前后一个月内，按"离今天最近的同月日"定年——
  /// 跨年缓存（今天 1 月、缓存里"12月28日"）自然落到去年判过期，
  /// 反之 12 月底读到"1月5日"的预告落到明年判有效。
  static bool isForecastExpired({
    required FuelAdjustmentForecast forecast,
    required LocalDate today,
  }) {
    final todayDate = DateTime(today.year, today.month, today.day);
    DateTime candidateFor(int year) =>
        DateTime(year, forecast.month, forecast.day);
    var nearest = candidateFor(today.year);
    for (final year in [today.year - 1, today.year + 1]) {
      final candidate = candidateFor(year);
      if (candidate.difference(todayDate).abs() <
          nearest.difference(todayDate).abs()) {
        nearest = candidate;
      }
    }
    return nearest.isBefore(todayDate);
  }
}
