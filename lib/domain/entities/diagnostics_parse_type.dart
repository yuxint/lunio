// 检测点解析类型枚举（ADR 0021 决定 5、ADR 0023）：一条 OBD 响应如何
// 翻译成页面上的数值。覆盖内置三条、推荐模板六项与常见标准 PID；自由
// 公式表达式是 v2（避免背上 DSL 安全与校验负担）。
//
// Java 对照：JPA @Enumerated(EnumType.STRING) 枚举列——wire 值显式收在
// 枚举里（数据库 diagnostics_probes.parseType 列、备份 JSON 诊断段的
// parseType 字段、表单选项），序列化/反序列化不用反射。
//
// 解析语义（协议事实见 docs/car_obd_link/）：
//  - 油量百分比：Mode 01 `012F`，响应 `41 2F` 后首字节 A，原始值
//    A×100/255，再经满箱标定折算成加油页可用油量百分比（ADR 0031）；
//  - 温度：Mode 01 `0105`，响应 `41 05` 后首字节 A，温度 = A − 40 ℃；
//  - 转速：`010C` 两字节 (A×256+B)/4 rpm；
//  - 车速：`010D` 首字节 A km/h；
//  - 进气温度：`010F` 首字节 A − 40 ℃；
//  - 节气门：`0111` 首字节 A×100/255 %；
//  - 发动机负荷：`0104` 首字节 A×100/255 %；
//  - 模块电压：`0142` 两字节 (A×256+B)/1000 V；
//  - 电压文本：AT 命令（如 `ATRV`）直接返回文本（如 "12.5V"）；
//  - 原始 hex：未知指令的兜底，响应原文照显（story 24）。
//
// 注意：本枚举只声明"怎么解析"，不含解析实现——PID 公式、hex 提取
// 等纯函数在诊断域的解析模块（后续票），此处不放逻辑。
enum DiagnosticsParseType {
  /// 油量百分比（内置种子 `012F`）。原始浮子位置 A×100/255 经
  /// `FuelRules.calibratedGaugePercent` 折算成加油页口径：满箱原始
  /// 字节 238（93.33%）→ 100%，临时零点原始字节 6.26（2.46%）→ 0%
  /// （2026-12-08 满箱实测，2026-12-17 临时修订，ADR 0031）。
  fuelLevel('fuelLevel', '油量百分比'),

  /// 温度（A−40 ℃，`0105`；本车不支持，保留作通用公式）。
  coolantTemp('coolantTemp', '温度（A−40）'),

  /// 辅助水温（第 2 数据字节 − 40 ℃，内置种子 `0167`）。`0167` 响应
  /// `41 67` 后首字节是传感器位图（本车实测 0x03），温度从第 2 字节起：
  /// B−40 为 A 传感器、C−40 为 B 传感器；本探针只取 A 传感器（首个
  /// 温度字节）单值展示，B 传感器不展示。
  coolantTempAux('coolantTempAux', '水温（第 2 字节−40，适配 0167）'),

  /// 转速（`010C` 两字节 ÷4，rpm）。
  rpm('rpm', '转速'),

  /// 车速（`010D` 首字节，km/h）。
  speed('speed', '车速'),

  /// 进气温度（`010F` 首字节 A−40，℃）。
  intakeTemp('intakeTemp', '进气温度（A−40）'),

  /// 进气歧管绝对压力（`010B` 首字节 A，kPa）。
  mapPressure('mapPressure', '进气压力（kPa）'),

  /// 节气门开度（`0111` 首字节 ×100/255，%）。
  throttlePercent('throttlePercent', '节气门（%）'),

  /// 发动机负荷（`0104` 首字节 ×100/255，%）。
  engineLoad('engineLoad', '发动机负荷（%）'),

  /// 控制模块电压（`0142` 两字节 ÷1000，V）。2026-11-20 起是内置电压
  /// 卡的取数口径：由 ECU 直接测量供电轨、1mV 分辨率。原内置的 ATRV
  /// （[voltageText]）是适配器自身 ADC 在 OBD 口取样，系统性低 0.8V，
  /// 已降级为自定义项可选项。
  moduleVoltage('moduleVoltage', '模块电压'),

  /// 里程表（`01A6` 4 数据字节 ÷10 km，J1979 标准；11-16 实车语料
  /// `41 A6 00 0A 14 C8` → 66,068 km，与 CarScanner 互证）。
  odometer('odometer', '里程表（÷10 km）'),

  /// 燃油修正（2026-11-17 拍板转正，ADR 0029）：`0106` 短期（STFT
  /// Bank 1）/`0107` 长期（LTFT Bank 1），公式 (A−128)×100/128 %，
  /// 可负。染色按 LTFT：±10% 内绿、±10~15% 黄、超 ±15% 红（2026-11-17
  /// 用户拍板口径）。实时值同时填 [ObdValue.percent] 供卡片染色。
  fuelTrimPercent('fuelTrimPercent', '燃油修正（%）'),

  /// 电压文本（AT 命令如 `ATRV`，响应即文本）。2026-11-20 起不再作
  /// 内置电压卡的取数口径（改 0142，见 [moduleVoltage]）：ATRV 在 OBD
  /// 口取样且未经校准，实测比 ECU 自测电压低 0.75–0.85V。保留枚举值
  /// 是因为 wire 值进备份契约，且自定义项仍可能用它读适配器侧电压。
  voltageText('voltageText', '电压文本'),

  /// CVT 油温（2026-11-18 实车验证转正，ADR 0029 修订节）：本田私有
  /// DID `222301`（ATSH DA1EF1 物理寻址，TCM）。ISO-TP 多行帧（`N: `
  /// 行编号），全部行的 hex 字节顺序拼接后 = `62 23 01` 头 + 数据区；
  /// 温度 = 数据区第 26 字节（0 基）− 40。2026-11-18 实测布局交叉验证
  /// 成功（转速槽 723 与 010C 一致）：热车怠速 104℃。
  cvtOilTemp('cvtOilTemp', 'CVT 油温（222301）'),

  /// 原始 hex 兜底：未知指令的响应原文照显。
  rawHex('rawHex', '原始 hex');

  const DiagnosticsParseType(this.wire, this.label);

  /// 存储/序列化值（数据库 parseType 列、备份 JSON、表单选项）。
  /// 备份 v4 起该值进 JSON 契约，改值=破坏备份兼容，须慎之又慎。
  final String wire;

  /// UI 展示文案（检测点表单的解析类型选项）。
  final String label;

  /// 按存储值解析；未知值抛 ArgumentError（fail-fast，坏数据不静默降级，
  /// 与 PowertrainType.byWire 同先例）。
  static DiagnosticsParseType byWire(String wire) {
    return DiagnosticsParseType.values.firstWhere(
      (type) => type.wire == wire,
      orElse: () => throw ArgumentError('Unknown diagnostics parse type: $wire'),
    );
  }
}
