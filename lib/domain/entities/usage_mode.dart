// 使用模式枚举：设置页「使用模式」两选一（ADR 0033）。
//
// 它决定底部导航的形态与车辆诊断能力的总开关：
//  - 保养模式（默认）：提醒 / 记录 / [加油] / 我的；诊断入口与本地插件隐藏。
//  - 用车模式：提醒 / [本地插件] / 诊断 / [加油] / 我的；可连接 OBD 查看诊断。
//
// Java 对照：类似 @Enumerated(EnumType.STRING) 枚举列，wire 值是偏好表
// app_preferences 里的存储值（usageMode key）。
enum UsageMode {
  maintenance('maintenance', '保养模式'),
  driving('driving', '用车模式');

  const UsageMode(this.wire, this.label);

  /// 存储值（app_preferences.usageMode）。
  final String wire;

  /// UI 展示文案（设置页选择器）。
  final String label;

  /// 车辆诊断能力是否开启：只有用车模式才展示诊断入口并允许连接 OBD。
  bool get diagnosticsEnabled => this == UsageMode.driving;

  /// 按存储值解析；缺失或未知值返回 null，由偏好门面按默认语义兜底。
  static UsageMode? tryParse(String? wire) {
    for (final mode in UsageMode.values) {
      if (mode.wire == wire) {
        return mode;
      }
    }
    return null;
  }
}
