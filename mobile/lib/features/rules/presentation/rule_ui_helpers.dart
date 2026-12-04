import '../../../ui/nexa_status_badge.dart';
import '../data/rule_draft_models.dart';
import '../data/rule_draft_validator.dart';
import 'rule_draft_state.dart';

/// Nhãn các thứ trong tuần theo quy ước `0 = Chủ nhật .. 6 = Thứ bảy` của hợp đồng v1.
const List<({int value, String label})> ruleWeekdayOptions = [
  (value: 0, label: 'CN'),
  (value: 1, label: 'T2'),
  (value: 2, label: 'T3'),
  (value: 3, label: 'T4'),
  (value: 4, label: 'T5'),
  (value: 5, label: 'T6'),
  (value: 6, label: 'T7'),
];

/// Ánh xạ trạng thái `RuleStatus` sang sắc thái màu/biểu tượng thống nhất của Nexa.
/// Input
/// Param: status — trạng thái vòng đời hiện tại của Rule.
/// Output: `NexaStatusTone` tương ứng.
NexaStatusTone getRuleStatusTone(RuleStatus status) => switch (status) {
  RuleStatus.enabled => NexaStatusTone.success,
  RuleStatus.draft => NexaStatusTone.info,
  RuleStatus.disabled => NexaStatusTone.neutral,
  RuleStatus.errorDisabled => NexaStatusTone.danger,
  RuleStatus.archived => NexaStatusTone.warning,
};

/// Rút gọn UUID thiết bị hoặc tên hiển thị nếu đã nạp trong catalog cục bộ.
/// Input
/// Param: deviceId — UUID thiết bị cần hiển thị.
/// Param: sources — map thiết bị đã nạp trong RAM.
/// Output: nhãn dạng `Tên (xxxxxxxx)` hoặc UUID rút gọn an toàn.
String formatRuleDeviceLabel(
  String deviceId,
  Map<String, PinnedRuleDeviceSource> sources,
) {
  final source = sources[deviceId.toLowerCase()] ?? sources[deviceId];
  final shortId = deviceId.length >= 8 ? deviceId.substring(0, 8) : deviceId;
  if (source == null) return shortId;
  return '${source.name} ($shortId)';
}

/// Tạo chuỗi mô tả ngắn gọn cho `RuleTrigger` để hiển thị trong bảng đối chiếu 412.
/// Input
/// Param: trigger — biến thể trigger cần tóm tắt.
/// Output: mô tả plain text rõ nghĩa.
String formatRuleTriggerSummary(RuleTrigger trigger) => switch (trigger) {
  ManualTrigger() => 'MANUAL (Chạy tay)',
  ConnectivityTrigger(:final deviceId, :final transition) =>
    'CONNECTIVITY · ${deviceId.substring(0, 8)} · ${transition.wireValue}',
  ThresholdTrigger(
    :final deviceId,
    :final stream,
    :final operator,
    :final value,
    :final clearOperator,
    :final clearValue,
    :final holdSeconds,
  ) =>
    'THRESHOLD · ${deviceId.substring(0, 8)}.$stream ${operator.wireValue} $value (clear ${clearOperator.wireValue} $clearValue, hold ${holdSeconds}s)',
  ScheduleDailyTrigger(:final timezone, :final localTime) =>
    'SCHEDULE DAILY · $localTime ($timezone)',
  ScheduleWeeklyTrigger(:final timezone, :final localTime, :final weekdays) =>
    'SCHEDULE WEEKLY · $localTime · [${weekdays.join(",")}] ($timezone)',
  ScheduleOnceTrigger(:final timezone, :final localTime, :final date) =>
    'SCHEDULE ONCE · $date $localTime ($timezone)',
};

/// Tạo chuỗi tóm tắt cấu trúc cây điều kiện `AND`/`OR` để hiển thị khi đối chiếu 412.
/// Input
/// Param: group — nhóm điều kiện gốc.
/// Output: chuỗi mô tả đệ quy cấu trúc điều kiện.
String formatRuleConditionsSummary(RuleConditionGroup group) {
  if (group.children.isEmpty) {
    return '${group.op.wireValue} (trống → TRUE)';
  }
  final parts = <String>[];
  for (final child in group.children) {
    switch (child) {
      case RuleConditionGroup():
        parts.add('(${formatRuleConditionsSummary(child)})');
      case ValueConditionLeaf(
        :final deviceId,
        :final stream,
        :final operator,
        :final value,
      ):
        parts.add(
          'VALUE(${deviceId.substring(0, 8)}.$stream ${operator.wireValue} $value)',
        );
      case DeviceStateConditionLeaf(:final deviceId, :final operator, :final value):
        parts.add(
          'DEVICE_STATE(${deviceId.substring(0, 8)} ${operator.wireValue} ${value.wireValue})',
        );
      case TimeWindowConditionLeaf(
        :final start,
        :final end,
        :final weekdays,
        :final timezone,
      ):
        parts.add(
          'TIME_WINDOW($start–$end [${weekdays.join(",")}] $timezone)',
        );
    }
  }
  return '${group.op.wireValue}(${parts.join(", ")})';
}

/// Tạo chuỗi mô tả ngắn gọn cho một `RuleAction` trong danh sách hoặc diff 412.
/// Input
/// Param: action — hành động cần tóm tắt.
/// Output: mô tả plain text kèm thông số.
String formatRuleActionSummary(RuleAction action) => switch (action) {
  SetValueAction(:final deviceId, :final stream, :final value) =>
    'SET_VALUE ${deviceId.substring(0, 8)}.$stream = $value',
  WaitAction(:final seconds) => 'WAIT ${seconds}s',
  NotifyAction(:final message) =>
    'NOTIFY "${message.length > 40 ? '${message.substring(0, 40)}…' : message}"',
};

/// Chuyển `RuleActionDiffStatus` sang nhãn và sắc thái badge.
/// Input
/// Param: status — trạng thái diff theo UUID và thứ tự.
/// Output: cặp `(label, tone)`.
({String label, NexaStatusTone tone}) getActionDiffBadge(
  RuleActionDiffStatus status,
) => switch (status) {
  RuleActionDiffStatus.unchanged => (
    label: 'UNCHANGED',
    tone: NexaStatusTone.success,
  ),
  RuleActionDiffStatus.modified => (
    label: 'MODIFIED',
    tone: NexaStatusTone.warning,
  ),
  RuleActionDiffStatus.reordered => (
    label: 'REORDERED',
    tone: NexaStatusTone.info,
  ),
  RuleActionDiffStatus.localOnly => (
    label: 'LOCAL_ONLY',
    tone: NexaStatusTone.warning,
  ),
  RuleActionDiffStatus.serverOnly => (
    label: 'SERVER_ONLY',
    tone: NexaStatusTone.danger,
  ),
};

/// Chuyển chuỗi nhập của người dùng sang giá trị scalar đúng kiểu stream khi có thể.
/// Input
/// Param: raw — chuỗi người dùng nhập.
/// Param: preferNumeric — true khi kiểu mong đợi là `NUMBER`.
/// Output: `num`, `bool` hoặc `String` giữ nguyên nghĩa.
Object parseRuleScalarInput(String raw, {bool preferNumeric = false}) {
  final trimmed = raw.trim();
  if (trimmed == 'true') return true;
  if (trimmed == 'false') return false;
  if (preferNumeric ||
      RegExp(r'^-?\d+(?:\.\d+)?$').hasMatch(trimmed)) {
    final intVal = int.tryParse(trimmed);
    if (intVal != null && intVal.abs() <= maxRuleRevision) return intVal;
    final doubleVal = double.tryParse(trimmed);
    if (doubleVal != null && doubleVal.isFinite) return doubleVal;
  }
  return raw;
}

/// Kiểm tra nhanh `RuleDraftContent` có đủ điều kiện tổng quát hay còn lỗi (tiện ích cho UI).
/// Input
/// Param: content — nội dung draft hiện tại.
/// Param: deviceSources — catalog thiết bị đã nạp.
/// Output: số lượng lỗi validation hiện tại.
int countRuleValidationErrors(
  RuleDraftContent content, {
  Map<String, PinnedRuleDeviceSource>? deviceSources,
}) => validateRuleDraftCandidate(content, deviceSources: deviceSources).length;
