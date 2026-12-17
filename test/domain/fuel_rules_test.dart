// 加油预测领域规则测试：全量档位表、OBD 油量满箱标定（ADR 0031）与取整
// （ADR 0030）、金额/油量计算、油价刷新判断、容积校验（Car 上）与加油
// 预测实体校验。（满箱段油耗测试已随 ADR 0015 模型重定义删除。）
import 'package:flutter_test/flutter_test.dart';
import 'package:lunio/core/date/local_date.dart';
import 'package:lunio/domain/entities/fuel_prediction.dart';
import 'package:lunio/domain/entities/fuel_price.dart';
import 'package:lunio/domain/entities/sync_metadata.dart';
import 'package:lunio/domain/rules/fuel_rules.dart';

void main() {
  group('FuelRules.allTierPercents', () {
    test('全量档位表：100% 到 0% 每 2% 一档，共 51 档', () {
      final tiers = FuelRules.allTierPercents;
      expect(tiers.length, 51);
      expect(tiers.first, 100);
      expect(tiers.last, 0);
      // 首尾与中间抽查：每档严格 -2。
      expect(tiers[1], 98);
      expect(tiers[25], 50);
      expect(tiers[50], 0);
      for (var i = 1; i < tiers.length; i++) {
        expect(tiers[i - 1] - tiers[i], FuelRules.percentStep);
      }
    });

    test('50% 的下标是 25（默认档定位用）', () {
      expect(FuelRules.allTierPercents.indexOf(50), 25);
    });
  });

  group('FuelRules.calibratedGaugePercent（ADR 0031 满箱标定，2026-12-17 临时零点）', () {
    test('满箱实测锚点：原始字节 238（0xEE）→ 100%', () {
      expect(
        FuelRules.calibratedGaugePercent(238 * 100 / 255),
        closeTo(100, 0.0001),
      );
      // 略低于满箱锚点：237 字节按线性映射 99.568%，卡片仍取整 100%。
      expect(
        FuelRules.calibratedGaugePercent(237 * 100 / 255),
        closeTo(99.5685, 0.0001),
      );
    });

    test('临时零点（2026-12-17）：原始字节 6 及以下 → 0%', () {
      expect(
        FuelRules.calibratedGaugePercent(6 * 100 / 255),
        closeTo(0, 0.0001),
      );
      expect(FuelRules.calibratedGaugePercent(0), 0);
      expect(FuelRules.calibratedGaugePercent(7 * 100 / 255), closeTo(0.3193, 0.0001));
      expect(
        FuelRules.calibratedGaugePercent(33 * 100 / 255),
        closeTo(11.5388, 0.0001),
      );
    });

    test('中段线性映射（实测 0x60 / 0x30 / 0x36 / 0x2B）', () {
      expect(
        FuelRules.calibratedGaugePercent(96 * 100 / 255),
        closeTo(38.7244, 0.0001),
      );
      expect(
        FuelRules.calibratedGaugePercent(48 * 100 / 255),
        closeTo(18.0116, 0.0001),
      );
      expect(
        FuelRules.calibratedGaugePercent(54 * 100 / 255),
        closeTo(20.6007, 0.0001),
      );
      expect(
        FuelRules.calibratedGaugePercent(43 * 100 / 255),
        closeTo(15.8540, 0.0001),
      );
    });

    test('2026-12-17 临时修订：旧标定 22% 的原始 78/79 字节 → 31%', () {
      expect(
        FuelRules.calibratedGaugePercent(78 * 100 / 255),
        closeTo(30.9571, 0.0001),
      );
      expect(
        FuelRules.calibratedGaugePercent(79 * 100 / 255),
        closeTo(31.3886, 0.0001),
      );
      expect(
        FuelRules.baselinePercentFromGauge(
          FuelRules.calibratedGaugePercent(78 * 100 / 255),
        ),
        31,
      );
      expect(
        FuelRules.baselinePercentFromGauge(
          FuelRules.calibratedGaugePercent(79 * 100 / 255),
        ),
        31,
      );
    });

    test('原始百分比越界夹回 0–100', () {
      expect(FuelRules.calibratedGaugePercent(-5), 0);
      expect(FuelRules.calibratedGaugePercent(100), 100);
    });
  });

  group('FuelRules.baselinePercentFromGauge（ADR 0030 OBD 油量同步）', () {
    test('四舍五入到整百分点：信息卡显示多少就写多少', () {
      expect(FuelRules.baselinePercentFromGauge(30.7317), 31);
      expect(FuelRules.baselinePercentFromGauge(23.1), 23);
      expect(FuelRules.baselinePercentFromGauge(23.5), 24);
      expect(FuelRules.baselinePercentFromGauge(50), 50);
    });

    test('越界夹回 0–100', () {
      expect(FuelRules.baselinePercentFromGauge(-3.2), 0);
      expect(FuelRules.baselinePercentFromGauge(100.4), 100);
      expect(FuelRules.baselinePercentFromGauge(255), 100);
    });
  });

  group('FuelRules.validateTankCapacity', () {
    test('null 合法（未填写）', () {
      expect(() => FuelRules.validateTankCapacity(null), returnsNormally);
    });

    test('1–999、最多四位小数，合法值通过', () {
      for (final liters in [1.0, 55.0, 64.5, 55.1234, 999.0]) {
        expect(
          () => FuelRules.validateTankCapacity(liters),
          returnsNormally,
          reason: '$liters 应合法',
        );
      }
    });

    test('越界/超过四位小数抛 ArgumentError', () {
      expect(() => FuelRules.validateTankCapacity(0.5), throwsArgumentError);
      expect(() => FuelRules.validateTankCapacity(1000), throwsArgumentError);
      expect(
        () => FuelRules.validateTankCapacity(55.55555),
        throwsArgumentError,
      );
    });
  });

  group('FuelRules 金额计算', () {
    test('加满油量 = (100-剩余)/100 × 容积', () {
      expect(
        FuelRules.litersToFill(fuelPercent: 50, tankCapacityLiters: 55),
        27.5,
      );
      expect(
        FuelRules.litersToFill(fuelPercent: 0, tankCapacityLiters: 55),
        55,
      );
      expect(
        FuelRules.litersToFill(fuelPercent: 100, tankCapacityLiters: 55),
        0,
      );
    });

    test('加满金额四舍五入到分', () {
      // 27.5 升 × 7.45 元 = 204.875 → 20488 分（四舍五入）。
      expect(
        FuelRules.fullTankCostCents(
          fuelPercent: 50,
          tankCapacityLiters: 55,
          pricePerLiter: 7.45,
        ),
        20488,
      );
      // 整数 case：20 升 × 7.50 元 = 150.00 元。
      expect(
        FuelRules.fullTankCostCents(
          fuelPercent: 80,
          tankCapacityLiters: 100,
          pricePerLiter: 7.5,
        ),
        15000,
      );
    });
  });

  group('FuelRules.shouldRefreshFuelPrices', () {
    final now = DateTime(2026, 8, 31, 12);

    test('无缓存需要拉取', () {
      expect(
        FuelRules.shouldRefreshFuelPrices(lastFetchedAt: null, now: now),
        isTrue,
      );
    });

    test('10 个自然日内不需要拉取，满 10 天需要', () {
      final nineDaysAgo = now.subtract(const Duration(days: 9));
      final tenDaysAgo = now.subtract(const Duration(days: 10));
      expect(
        FuelRules.shouldRefreshFuelPrices(
          lastFetchedAt: nineDaysAgo,
          now: now,
        ),
        isFalse,
      );
      expect(
        FuelRules.shouldRefreshFuelPrices(
          lastFetchedAt: tenDaysAgo,
          now: now,
        ),
        isTrue,
      );
    });
  });

  group('FuelRules.litersInTank', () {
    test('当前油量 = 剩余油量 × 容积，与 litersToFill 互补', () {
      // 50% × 55 升 = 27.5 升。
      expect(
        FuelRules.litersInTank(fuelPercent: 50, tankCapacityLiters: 55),
        27.5,
      );
      // 满箱/空箱两端。
      expect(
        FuelRules.litersInTank(fuelPercent: 100, tankCapacityLiters: 55),
        55,
      );
      expect(
        FuelRules.litersInTank(fuelPercent: 0, tankCapacityLiters: 55),
        0,
      );
      // 互补关系：当前油量 + 需加油量 = 容积。
      final capacity = 48.0;
      expect(
        FuelRules.litersInTank(fuelPercent: 36, tankCapacityLiters: capacity) +
            FuelRules.litersToFill(
              fuelPercent: 36,
              tankCapacityLiters: capacity,
            ),
        capacity,
      );
    });
  });

  group('FuelRules.predictedPricePerLiter', () {
    test('区间取中值：8.10 + (0.05~0.06 的中值 0.055) → 四舍五入到分 8.15', () {
      final forecast = FuelAdjustmentForecast(
        month: 9,
        day: 11,
        trend: FuelPriceTrend.up,
        minChangePerLiter: 0.05,
        maxChangePerLiter: 0.06,
      );
      expect(
        FuelRules.predictedPricePerLiter(
          currentPricePerLiter: 8.10,
          forecast: forecast,
        ),
        8.15,
      );
    });

    test('下调取负向：7.50 − 0.10 → 7.40', () {
      final forecast = FuelAdjustmentForecast(
        month: 9,
        day: 11,
        trend: FuelPriceTrend.down,
        minChangePerLiter: 0.10,
        maxChangePerLiter: 0.10,
      );
      expect(
        FuelRules.predictedPricePerLiter(
          currentPricePerLiter: 7.50,
          forecast: forecast,
        ),
        7.40,
      );
    });
  });

  group('FuelPrediction 实体校验', () {
    final sync = SyncMetadata(status: SyncStatus.synced, updatedAt: DateTime(2026));

    test('剩余油量 0-100 合法值通过', () {
      expect(
        () => FuelPrediction(carId: 1, fuelPercent: 50, sync: sync),
        returnsNormally,
      );
      expect(
        () => FuelPrediction(carId: 1, fuelPercent: 0, sync: sync),
        returnsNormally,
      );
      expect(
        () => FuelPrediction(carId: 1, fuelPercent: 100, sync: sync),
        returnsNormally,
      );
    });

    test('剩余油量超出 0-100 抛 ArgumentError', () {
      expect(
        () => FuelPrediction(carId: 1, fuelPercent: 101, sync: sync),
        throwsArgumentError,
      );
      expect(
        () => FuelPrediction(carId: 1, fuelPercent: -1, sync: sync),
        throwsArgumentError,
      );
    });
  });

  group('FuelRules.isForecastExpired', () {
    FuelAdjustmentForecast forecast(int month, int day) =>
        FuelAdjustmentForecast(
          month: month,
          day: day,
          trend: FuelPriceTrend.up,
          minChangePerLiter: 0.05,
          maxChangePerLiter: 0.06,
        );

    test('调价日当天仍有效（调价发生在 24 时，当天价格未变）', () {
      expect(
        FuelRules.isForecastExpired(
          forecast: forecast(9, 11),
          today: const LocalDate(2026, 9, 11),
        ),
        isFalse,
      );
    });

    test('调价日次日过期（9-11 调价，9-12 即过期）', () {
      expect(
        FuelRules.isForecastExpired(
          forecast: forecast(9, 11),
          today: const LocalDate(2026, 9, 12),
        ),
        isTrue,
      );
    });

    test('未来预告有效，定年取离今天最近的同月日（不是想当然取明年）', () {
      // 今天 5-19，"9月11日"最近的候选是当年 9-11（未来）→ 有效；
      // 若错取明年会仍是未来碰巧同结论，用次日过期案反向锁死定年：
      // 今天 9-12 时"9月11日"必须落到当年（昨天）判过期而非明年（未来）。
      expect(
        FuelRules.isForecastExpired(
          forecast: forecast(9, 11),
          today: const LocalDate(2026, 5, 19),
        ),
        isFalse,
      );
    });

    test('跨年缓存过期：今天 1 月，缓存里"12月28日"落到去年判过期', () {
      expect(
        FuelRules.isForecastExpired(
          forecast: forecast(12, 28),
          today: const LocalDate(2027, 1, 3),
        ),
        isTrue,
      );
    });

    test('跨年缓存有效：12 月底读到"1月5日"预告落到明年判有效', () {
      expect(
        FuelRules.isForecastExpired(
          forecast: forecast(1, 5),
          today: const LocalDate(2026, 12, 30),
        ),
        isFalse,
      );
    });
  });

  group('FuelGrade', () {
    test('code 往返解析', () {
      for (final grade in FuelGrade.values) {
        expect(FuelGrade.tryParse(grade.code), grade);
      }
    });
  });
}
