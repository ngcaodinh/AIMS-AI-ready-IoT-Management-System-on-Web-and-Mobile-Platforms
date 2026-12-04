import 'dart:math';

import '../../../core/validation/batch_wire.dart';
import '../../devices/data/device_detail_snapshot.dart';

/// Giới hạn số nguyên dương tối đa an toàn trên cả Web JS, Android Dart và backend Rust.
const int maxRuleRevision = 9007199254740991;
const int maxRuleNameCodePoints = 100;
const int maxRuleConditionDepth = 2;
const int maxRuleConditionLeaves = 8;
const int maxRuleDevices = 5;
const int maxRuleActions = 5;
const int maxRuleNotifyActions = 1;
const int minRuleWaitSeconds = 5;
const int maxRuleWaitSeconds = 600;
const int maxRuleWaitTotalSeconds = 600;
const int maxRuleHoldSeconds = 300;
const int minRuleCooldownSeconds = 10;
const int maxRuleCooldownSeconds = 3600;
const int ruleExecutionDeadlineSeconds = 900;
const int maxRuleNotifyMessageCodePoints = 500;
const int maxRuleJsonDepth = 32;
const int maxRuleBodyBytes = 64 * 1024;
const List<String> ruleNotifyAllowedTokens = ['{{rule.name}}', '{{execution.id}}'];

final Random _secureRandom = Random.secure();

/// Tạo UUID v4 phía client cho mỗi action trong draft để giữ danh tính ổn định khi đổi thứ tự.
/// Output: chuỗi UUID v4 viết thường hợp lệ theo schema v1.
String createRuleActionUuid() {
  final bytes = List<int>.generate(16, (_) => _secureRandom.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  String hex(int value) => value.toRadixString(16).padLeft(2, '0');
  final buffer = StringBuffer();
  for (var i = 0; i < 16; i++) {
    if (i == 4 || i == 6 || i == 8 || i == 10) buffer.write('-');
    buffer.write(hex(bytes[i]));
  }
  return buffer.toString();
}

/// Ngoại lệ phát sinh khi backend trả `schemaVersion` khác 1 để UI bật chế độ chỉ đọc an toàn.
final class UnsupportedRuleSchemaException implements Exception {
  /// Lưu phiên bản schema quan sát được từ server để thông báo nâng cấp ứng dụng.
  /// Input
  /// Param: observedSchemaVersion — giá trị `schemaVersion` thô nhận từ DTO.
  const UnsupportedRuleSchemaException(this.observedSchemaVersion);

  final Object? observedSchemaVersion;
}

/// Trạng thái vòng đời của một Rule trên server (`FEAT-TN-023` §8.4, `FEAT-TN-030` §8.3).
enum RuleStatus {
  draft('DRAFT', 'Bản nháp'),
  disabled('DISABLED', 'Đang tắt'),
  enabled('ENABLED', 'Đang bật'),
  errorDisabled('ERROR_DISABLED', 'Tắt do lỗi'),
  archived('ARCHIVED', 'Đã lưu trữ');

  /// Gán mã wire và nhãn hiển thị tiếng Việt cố định.
  const RuleStatus(this.wireValue, this.label);
  final String wireValue;
  final String label;

  /// Chuyển chuỗi enum wire thành `RuleStatus`; từ chối literal lạ.
  /// Input
  /// Param: value — chuỗi trạng thái từ payload JSON.
  /// Output: `RuleStatus` tương ứng.
  /// Errors: FormatException nếu không khớp tập enum v1.
  static RuleStatus fromWire(Object? value) => wireEnum({
    for (final item in values) item.wireValue: item,
  }, value);
}

/// Toán tử so sánh điều kiện số và giá trị stream v1.
enum RuleOperator {
  eq('EQ', '='),
  ne('NE', '≠'),
  gt('GT', '>'),
  gte('GTE', '≥'),
  lt('LT', '<'),
  lte('LTE', '≤');

  /// Gán mã wire và ký hiệu hiển thị ngắn gọn.
  const RuleOperator(this.wireValue, this.symbol);
  final String wireValue;
  final String symbol;

  /// Chuyển chuỗi wire thành `RuleOperator`.
  /// Input
  /// Param: value — mã toán tử JSON.
  /// Output: `RuleOperator` tương ứng.
  static RuleOperator fromWire(Object? value) => wireEnum({
    for (final item in values) item.wireValue: item,
  }, value);
}

/// Toán tử ngang bằng cho `DEVICE_STATE` (`EQ` hoặc `NE`).
enum RuleEqualityOperator {
  eq('EQ', '='),
  ne('NE', '≠');

  /// Gán mã wire và ký hiệu hiển thị.
  const RuleEqualityOperator(this.wireValue, this.symbol);
  final String wireValue;
  final String symbol;

  /// Chuyển chuỗi wire thành `RuleEqualityOperator`.
  /// Input
  /// Param: value — mã toán tử JSON (`EQ` hoặc `NE`).
  /// Output: `RuleEqualityOperator` tương ứng.
  static RuleEqualityOperator fromWire(Object? value) => wireEnum({
    for (final item in values) item.wireValue: item,
  }, value);
}

/// Chiều chuyển trạng thái kết nối cho `CONNECTIVITY` trigger.
enum RuleConnectivityTransition {
  onlineToOffline('ONLINE_TO_OFFLINE', 'Online → Offline'),
  offlineToOnline('OFFLINE_TO_ONLINE', 'Offline → Online');

  /// Gán mã wire và nhãn mô tả chiều chuyển.
  const RuleConnectivityTransition(this.wireValue, this.label);
  final String wireValue;
  final String label;

  /// Chuyển chuỗi wire thành `RuleConnectivityTransition`.
  /// Input
  /// Param: value — mã chiều chuyển JSON.
  /// Output: `RuleConnectivityTransition` tương ứng.
  static RuleConnectivityTransition fromWire(Object? value) => wireEnum({
    for (final item in values) item.wireValue: item,
  }, value);
}

/// Giá trị trạng thái thiết bị trong lá điều kiện `DEVICE_STATE`.
enum RuleDeviceStateValue {
  online('ONLINE', 'ONLINE'),
  offline('OFFLINE', 'OFFLINE');

  /// Gán mã wire và nhãn hiển thị.
  const RuleDeviceStateValue(this.wireValue, this.label);
  final String wireValue;
  final String label;

  /// Chuyển chuỗi wire thành `RuleDeviceStateValue`.
  /// Input
  /// Param: value — chuỗi `ONLINE` hoặc `OFFLINE`.
  /// Output: `RuleDeviceStateValue` tương ứng.
  static RuleDeviceStateValue fromWire(Object? value) => wireEnum({
    for (final item in values) item.wireValue: item,
  }, value);
}

/// Chế độ lịch chạy cho `SCHEDULE` trigger.
enum RuleScheduleMode {
  once('ONCE', 'Một lần'),
  daily('DAILY', 'Hàng ngày'),
  weekly('WEEKLY', 'Hàng tuần');

  /// Gán mã wire và nhãn hiển thị tiếng Việt.
  const RuleScheduleMode(this.wireValue, this.label);
  final String wireValue;
  final String label;
}

/// Mức ưu tiên thực thi trong `RulePolicy`.
enum RulePriority {
  high('HIGH', 'Cao (HIGH)'),
  normal('NORMAL', 'Bình thường (NORMAL)'),
  low('LOW', 'Thấp (LOW)');

  /// Gán mã wire và nhãn tiếng Việt.
  const RulePriority(this.wireValue, this.label);
  final String wireValue;
  final String label;

  /// Chuyển chuỗi wire thành `RulePriority`.
  /// Input
  /// Param: value — chuỗi `HIGH`, `NORMAL` hoặc `LOW`.
  /// Output: `RulePriority` tương ứng.
  static RulePriority fromWire(Object? value) => wireEnum({
    for (final item in values) item.wireValue: item,
  }, value);
}

/// Hành vi khi một action trong chuỗi thất bại (`RulePolicy.onFailure`).
enum RuleOnFailure {
  stop('STOP', 'Dừng chuỗi còn lại (STOP)'),
  continueExecution('CONTINUE', 'Chạy tiếp bước sau (CONTINUE)');

  /// Gán mã wire và nhãn mô tả.
  const RuleOnFailure(this.wireValue, this.label);
  final String wireValue;
  final String label;

  /// Chuyển chuỗi wire thành `RuleOnFailure`.
  /// Input
  /// Param: value — chuỗi `STOP` hoặc `CONTINUE`.
  /// Output: `RuleOnFailure` tương ứng.
  static RuleOnFailure fromWire(Object? value) => wireEnum({
    for (final item in values) item.wireValue: item,
  }, value);
}

/// Toán tử kết hợp của một nhóm điều kiện (`AND` hoặc `OR`).
enum RuleLogicalOp {
  and('AND'),
  or('OR');

  /// Gán mã wire JSON.
  const RuleLogicalOp(this.wireValue);
  final String wireValue;

  /// Chuyển chuỗi wire thành `RuleLogicalOp`.
  /// Input
  /// Param: value — chuỗi `AND` hoặc `OR`.
  /// Output: `RuleLogicalOp` tương ứng.
  static RuleLogicalOp fromWire(Object? value) => wireEnum({
    for (final item in values) item.wireValue: item,
  }, value);
}

/// Các top-level field có thể thay đổi và đối chiếu khi PATCH hoặc xử lý 412.
enum RuleDiffField { name, trigger, conditions, actions, policy }

/// Biến thể trigger của `RuleDraftDTO` v1 (`MANUAL`, `THRESHOLD`, `SCHEDULE`, `CONNECTIVITY`).
sealed class RuleTrigger {
  /// Constructor gốc cho tất cả các biến thể trigger bất biến.
  const RuleTrigger();

  /// Mã loại trigger trên wire (`MANUAL` | `THRESHOLD` | `SCHEDULE` | `CONNECTIVITY`).
  String get type;

  /// Chuyển trigger thành map JSON sạch chỉ chứa field thuộc đúng biến thể.
  Map<String, Object?> toJson();

  /// Giải mã một `Trigger` theo đóng schema `draft.v1.json` (`additionalProperties: false`).
  /// Input
  /// Param: value — object JSON của field `trigger`.
  /// Output: biến thể `RuleTrigger` cụ thể.
  /// Errors: FormatException nếu biến thể thiếu/dư field hoặc sai kiểu.
  factory RuleTrigger.fromJson(Object? value) {
    final map = wireObject(value);
    return switch (map['type']) {
      'MANUAL' => ManualTrigger.fromMap(map),
      'CONNECTIVITY' => ConnectivityTrigger.fromMap(map),
      'THRESHOLD' => ThresholdTrigger.fromMap(map),
      'SCHEDULE' => _parseScheduleTrigger(map),
      _ => throw const FormatException('INVALID_RULE_TRIGGER'),
    };
  }
}

/// Giải mã biến thể `SCHEDULE` (`DAILY`, `WEEKLY`, `ONCE`) theo đúng trường bắt buộc từng mode.
/// Input
/// Param: map — object JSON của trigger `SCHEDULE`.
/// Output: biến thể `ScheduleDailyTrigger`, `ScheduleWeeklyTrigger` hoặc `ScheduleOnceTrigger`.
/// Errors: FormatException nếu mode lạ hoặc sai danh sách field.
RuleTrigger _parseScheduleTrigger(Map<String, Object?> map) {
  return switch (map['mode']) {
    'DAILY' => ScheduleDailyTrigger.fromMap(map),
    'WEEKLY' => ScheduleWeeklyTrigger.fromMap(map),
    'ONCE' => ScheduleOnceTrigger.fromMap(map),
    _ => throw const FormatException('INVALID_RULE_SCHEDULE_MODE'),
  };
}

/// Trigger chạy tay (`MANUAL`), không chứa `deviceId`.
final class ManualTrigger extends RuleTrigger {
  /// Khởi tạo `ManualTrigger` bất biến.
  const ManualTrigger();

  @override
  String get type => 'MANUAL';

  /// Giải mã `Manual` từ JSON map đóng chỉ gồm `type`.
  /// Input
  /// Param: map — object JSON đã kiểm.
  /// Output: `ManualTrigger`.
  factory ManualTrigger.fromMap(Map<String, Object?> map) {
    wireObject(map, const {'type'});
    return const ManualTrigger();
  }

  /// Serialize `ManualTrigger` thành JSON map v1.
  @override
  Map<String, Object?> toJson() => const {'type': 'MANUAL'};
}

/// Trigger chuyển trạng thái kết nối thiết bị (`ONLINE_TO_OFFLINE` hoặc `OFFLINE_TO_ONLINE`).
final class ConnectivityTrigger extends RuleTrigger {
  /// Khởi tạo `ConnectivityTrigger` bất biến.
  /// Input
  /// Param: deviceId — UUID thiết bị nguồn.
  /// Param: transition — chiều chuyển trạng thái kết nối.
  const ConnectivityTrigger({
    required this.deviceId,
    required this.transition,
  });

  final String deviceId;
  final RuleConnectivityTransition transition;

  @override
  String get type => 'CONNECTIVITY';

  /// Giải mã `Connectivity` từ JSON map đóng.
  /// Input
  /// Param: map — object JSON của trigger.
  /// Output: `ConnectivityTrigger`.
  factory ConnectivityTrigger.fromMap(Map<String, Object?> map) {
    wireObject(map, const {'type', 'deviceId', 'transition'});
    return ConnectivityTrigger(
      deviceId: wireUuid(map['deviceId']),
      transition: RuleConnectivityTransition.fromWire(map['transition']),
    );
  }

  /// Tạo bản sao cập nhật một phần thuộc tính của `ConnectivityTrigger`.
  /// Input
  /// Param: deviceId — UUID thiết bị mới nếu thay đổi.
  /// Param: transition — chiều chuyển mới nếu thay đổi.
  /// Output: `ConnectivityTrigger` mới.
  ConnectivityTrigger copyWith({
    String? deviceId,
    RuleConnectivityTransition? transition,
  }) => ConnectivityTrigger(
    deviceId: deviceId ?? this.deviceId,
    transition: transition ?? this.transition,
  );

  /// Serialize `ConnectivityTrigger` thành JSON map v1.
  @override
  Map<String, Object?> toJson() => {
    'type': 'CONNECTIVITY',
    'deviceId': deviceId,
    'transition': transition.wireValue,
  };
}

/// Trigger ngưỡng kèm điều kiện giải phóng (`clearOperator`/`clearValue`) và thời gian giữ (`holdSeconds`).
final class ThresholdTrigger extends RuleTrigger {
  /// Khởi tạo `ThresholdTrigger` bất biến.
  /// Input
  /// Param: deviceId — UUID thiết bị đo.
  /// Param: stream — khóa stream đọc được.
  /// Param: operator — toán tử kích hoạt.
  /// Param: value — ngưỡng kích hoạt (`num`, `bool`, hoặc `String`).
  /// Param: clearOperator — toán tử re-arm (rời nhau với trigger).
  /// Param: clearValue — ngưỡng re-arm.
  /// Param: holdSeconds — số giây giữ liên tục 0..300.
  const ThresholdTrigger({
    required this.deviceId,
    required this.stream,
    required this.operator,
    required this.value,
    required this.clearOperator,
    required this.clearValue,
    required this.holdSeconds,
  });

  final String deviceId;
  final String stream;
  final RuleOperator operator;
  final Object value;
  final RuleOperator clearOperator;
  final Object clearValue;
  final int holdSeconds;

  @override
  String get type => 'THRESHOLD';

  /// Giải mã `Threshold` từ JSON map đóng và kiểm sơ bộ kiểu toán tử/scalar.
  /// Input
  /// Param: map — object JSON của trigger.
  /// Output: `ThresholdTrigger`.
  factory ThresholdTrigger.fromMap(Map<String, Object?> map) {
    wireObject(map, const {
      'type',
      'deviceId',
      'stream',
      'operator',
      'value',
      'clearOperator',
      'clearValue',
      'holdSeconds',
    });
    final op = RuleOperator.fromWire(map['operator']);
    final clearOp = RuleOperator.fromWire(map['clearOperator']);
    final val = wireScalar(map['value']);
    final clearVal = wireScalar(map['clearValue']);
    if (!_isOperatorCompatibleWithLiteral(op, val) ||
        !_isOperatorCompatibleWithLiteral(clearOp, clearVal)) {
      throw const FormatException('INVALID_THRESHOLD_OPERATOR');
    }
    return ThresholdTrigger(
      deviceId: wireUuid(map['deviceId']),
      stream: _wireStreamKey(map['stream']),
      operator: op,
      value: val,
      clearOperator: clearOp,
      clearValue: clearVal,
      holdSeconds: wireInt(map['holdSeconds'], min: 0, max: maxRuleHoldSeconds),
    );
  }

  /// Tạo bản sao cập nhật một phần thuộc tính của `ThresholdTrigger`.
  /// Input
  /// Param: deviceId — UUID thiết bị mới nếu thay đổi.
  /// Param: stream — tên stream mới nếu thay đổi.
  /// Param: operator — toán tử kích hoạt mới nếu thay đổi.
  /// Param: value — ngưỡng kích hoạt mới nếu thay đổi.
  /// Param: clearOperator — toán tử clear mới nếu thay đổi.
  /// Param: clearValue — ngưỡng clear mới nếu thay đổi.
  /// Param: holdSeconds — số giây giữ mới nếu thay đổi.
  /// Output: `ThresholdTrigger` mới.
  ThresholdTrigger copyWith({
    String? deviceId,
    String? stream,
    RuleOperator? operator,
    Object? value,
    RuleOperator? clearOperator,
    Object? clearValue,
    int? holdSeconds,
  }) => ThresholdTrigger(
    deviceId: deviceId ?? this.deviceId,
    stream: stream ?? this.stream,
    operator: operator ?? this.operator,
    value: value ?? this.value,
    clearOperator: clearOperator ?? this.clearOperator,
    clearValue: clearValue ?? this.clearValue,
    holdSeconds: holdSeconds ?? this.holdSeconds,
  );

  /// Serialize `ThresholdTrigger` thành JSON map v1.
  @override
  Map<String, Object?> toJson() => {
    'type': 'THRESHOLD',
    'deviceId': deviceId,
    'stream': stream,
    'operator': operator.wireValue,
    'value': value,
    'clearOperator': clearOperator.wireValue,
    'clearValue': clearValue,
    'holdSeconds': holdSeconds,
  };
}

/// Trigger lịch chạy hàng ngày (`SCHEDULE` + `DAILY`).
final class ScheduleDailyTrigger extends RuleTrigger {
  /// Khởi tạo lịch hàng ngày theo IANA timezone và giờ `HH:mm`.
  /// Input
  /// Param: timezone — tên múi giờ IANA.
  /// Param: localTime — giờ phút định dạng `HH:mm`.
  const ScheduleDailyTrigger({
    required this.timezone,
    required this.localTime,
  });

  final String timezone;
  final String localTime;

  @override
  String get type => 'SCHEDULE';

  /// Giải mã `Daily` từ JSON map đóng.
  /// Input
  /// Param: map — object JSON của trigger.
  /// Output: `ScheduleDailyTrigger`.
  factory ScheduleDailyTrigger.fromMap(Map<String, Object?> map) {
    wireObject(map, const {'type', 'mode', 'timezone', 'localTime'});
    return ScheduleDailyTrigger(
      timezone: _wireNonEmptyString(map['timezone']),
      localTime: _wireTimeHhMm(map['localTime']),
    );
  }

  /// Tạo bản sao cập nhật một phần trường lịch hàng ngày.
  /// Input
  /// Param: timezone — múi giờ IANA mới.
  /// Param: localTime — giờ phút `HH:mm` mới.
  /// Output: `ScheduleDailyTrigger` mới.
  ScheduleDailyTrigger copyWith({String? timezone, String? localTime}) =>
      ScheduleDailyTrigger(
        timezone: timezone ?? this.timezone,
        localTime: localTime ?? this.localTime,
      );

  /// Serialize `ScheduleDailyTrigger` thành JSON map v1.
  @override
  Map<String, Object?> toJson() => {
    'type': 'SCHEDULE',
    'mode': 'DAILY',
    'timezone': timezone,
    'localTime': localTime,
  };
}

/// Trigger lịch chạy hàng tuần (`SCHEDULE` + `WEEKLY`), Sunday = 0 .. Saturday = 6.
final class ScheduleWeeklyTrigger extends RuleTrigger {
  /// Khởi tạo lịch hàng tuần bất biến.
  /// Input
  /// Param: timezone — tên múi giờ IANA.
  /// Param: localTime — giờ phút `HH:mm`.
  /// Param: weekdays — danh sách thứ 0..6 không trùng, tối thiểu 1 phần tử.
  ScheduleWeeklyTrigger({
    required this.timezone,
    required this.localTime,
    required List<int> weekdays,
  }) : weekdays = List.unmodifiable(weekdays);

  final String timezone;
  final String localTime;
  final List<int> weekdays;

  @override
  String get type => 'SCHEDULE';

  /// Giải mã `Weekly` từ JSON map đóng.
  /// Input
  /// Param: map — object JSON của trigger.
  /// Output: `ScheduleWeeklyTrigger`.
  factory ScheduleWeeklyTrigger.fromMap(Map<String, Object?> map) {
    wireObject(map, const {'type', 'mode', 'timezone', 'localTime', 'weekdays'});
    return ScheduleWeeklyTrigger(
      timezone: _wireNonEmptyString(map['timezone']),
      localTime: _wireTimeHhMm(map['localTime']),
      weekdays: _wireWeekdays(map['weekdays']),
    );
  }

  /// Tạo bản sao cập nhật một phần trường lịch hàng tuần.
  /// Input
  /// Param: timezone — múi giờ IANA mới.
  /// Param: localTime — giờ phút `HH:mm` mới.
  /// Param: weekdays — danh sách thứ mới.
  /// Output: `ScheduleWeeklyTrigger` mới.
  ScheduleWeeklyTrigger copyWith({
    String? timezone,
    String? localTime,
    List<int>? weekdays,
  }) => ScheduleWeeklyTrigger(
    timezone: timezone ?? this.timezone,
    localTime: localTime ?? this.localTime,
    weekdays: weekdays ?? this.weekdays,
  );

  /// Serialize `ScheduleWeeklyTrigger` thành JSON map v1.
  @override
  Map<String, Object?> toJson() => {
    'type': 'SCHEDULE',
    'mode': 'WEEKLY',
    'timezone': timezone,
    'localTime': localTime,
    'weekdays': weekdays,
  };
}

/// Trigger lịch chạy một lần (`SCHEDULE` + `ONCE`) với ngày `YYYY-MM-DD`.
final class ScheduleOnceTrigger extends RuleTrigger {
  /// Khởi tạo lịch chạy một lần bất biến.
  /// Input
  /// Param: timezone — tên múi giờ IANA.
  /// Param: localTime — giờ phút `HH:mm`.
  /// Param: date — ngày lịch chuẩn `YYYY-MM-DD`.
  const ScheduleOnceTrigger({
    required this.timezone,
    required this.localTime,
    required this.date,
  });

  final String timezone;
  final String localTime;
  final String date;

  @override
  String get type => 'SCHEDULE';

  /// Giải mã `Once` từ JSON map đóng.
  /// Input
  /// Param: map — object JSON của trigger.
  /// Output: `ScheduleOnceTrigger`.
  factory ScheduleOnceTrigger.fromMap(Map<String, Object?> map) {
    wireObject(map, const {'type', 'mode', 'timezone', 'localTime', 'date'});
    return ScheduleOnceTrigger(
      timezone: _wireNonEmptyString(map['timezone']),
      localTime: _wireTimeHhMm(map['localTime']),
      date: _wireIsoDate(map['date']),
    );
  }

  /// Tạo bản sao cập nhật một phần trường lịch một lần.
  /// Input
  /// Param: timezone — múi giờ IANA mới.
  /// Param: localTime — giờ phút `HH:mm` mới.
  /// Param: date — ngày `YYYY-MM-DD` mới.
  /// Output: `ScheduleOnceTrigger` mới.
  ScheduleOnceTrigger copyWith({
    String? timezone,
    String? localTime,
    String? date,
  }) => ScheduleOnceTrigger(
    timezone: timezone ?? this.timezone,
    localTime: localTime ?? this.localTime,
    date: date ?? this.date,
  );

  /// Serialize `ScheduleOnceTrigger` thành JSON map v1.
  @override
  Map<String, Object?> toJson() => {
    'type': 'SCHEDULE',
    'mode': 'ONCE',
    'timezone': timezone,
    'localTime': localTime,
    'date': date,
  };
}

/// Nút trong cây điều kiện AST (`RuleConditionGroup` hoặc `RuleConditionLeaf`).
sealed class RuleConditionNode {
  /// Constructor gốc cho cây điều kiện.
  const RuleConditionNode();

  /// Serialize nút điều kiện thành JSON v1.
  Map<String, Object?> toJson();
}

/// Nhóm điều kiện `AND`/`OR` với tối đa 2 tầng nhóm (`depth = 1` ở root, `depth = 2` ở nhóm con).
final class RuleConditionGroup extends RuleConditionNode {
  /// Khởi tạo nhóm điều kiện bất biến.
  /// Input
  /// Param: op — toán tử logic `AND` hoặc `OR`.
  /// Param: children — danh sách con (nhóm lồng hoặc lá).
  RuleConditionGroup({
    required this.op,
    required List<RuleConditionNode> children,
  }) : children = List.unmodifiable(children);

  final RuleLogicalOp op;
  final List<RuleConditionNode> children;

  /// Giải mã cây nhóm điều kiện có kiểm tra giới hạn độ sâu tối đa 2 tầng.
  /// Input
  /// Param: value — JSON object của nhóm điều kiện.
  /// Param: depth — tầng hiện tại (1 cho root).
  /// Output: `RuleConditionGroup`.
  /// Errors: FormatException nếu vượt độ sâu 2 hoặc sai hình dạng nhóm rỗng.
  factory RuleConditionGroup.fromJson(Object? value, {int depth = 1}) {
    if (depth > maxRuleConditionDepth) {
      throw const FormatException('RULE_CONDITION_DEPTH_EXCEEDED');
    }
    final map = wireObject(value, const {'op', 'children'});
    final op = RuleLogicalOp.fromWire(map['op']);
    final rawChildren = wireType<List<Object?>>(map['children']);
    if (rawChildren.isEmpty && !(depth == 1 && op == RuleLogicalOp.and)) {
      throw const FormatException('INVALID_EMPTY_CONDITION_GROUP');
    }
    final children = <RuleConditionNode>[];
    for (final item in rawChildren) {
      final childMap = wireObject(item);
      if (childMap.containsKey('op')) {
        children.add(RuleConditionGroup.fromJson(childMap, depth: depth + 1));
      } else {
        children.add(RuleConditionLeaf.fromMap(childMap));
      }
    }
    return RuleConditionGroup(op: op, children: children);
  }

  /// Tạo bản sao thay đổi toán tử hoặc danh sách con của nhóm.
  /// Input
  /// Param: op — toán tử logic mới.
  /// Param: children — danh sách con mới.
  /// Output: `RuleConditionGroup` mới.
  RuleConditionGroup copyWith({
    RuleLogicalOp? op,
    List<RuleConditionNode>? children,
  }) => RuleConditionGroup(
    op: op ?? this.op,
    children: children ?? this.children,
  );

  /// Serialize nhóm điều kiện thành JSON v1.
  @override
  Map<String, Object?> toJson() => {
    'op': op.wireValue,
    'children': [for (final child in children) child.toJson()],
  };
}

/// Lá điều kiện (`VALUE`, `DEVICE_STATE`, `TIME_WINDOW`).
sealed class RuleConditionLeaf extends RuleConditionNode {
  /// Constructor gốc cho ba loại lá điều kiện v1.
  const RuleConditionLeaf();

  /// Mã loại lá trên wire.
  String get type;

  /// Giải mã một lá điều kiện theo loại `type`.
  /// Input
  /// Param: map — JSON object của lá điều kiện.
  /// Output: `ValueConditionLeaf`, `DeviceStateConditionLeaf` hoặc `TimeWindowConditionLeaf`.
  /// Errors: FormatException nếu `type` lạ hoặc sai field.
  factory RuleConditionLeaf.fromMap(Map<String, Object?> map) {
    return switch (map['type']) {
      'VALUE' => ValueConditionLeaf.fromMap(map),
      'DEVICE_STATE' => DeviceStateConditionLeaf.fromMap(map),
      'TIME_WINDOW' => TimeWindowConditionLeaf.fromMap(map),
      _ => throw const FormatException('INVALID_RULE_CONDITION_LEAF'),
    };
  }
}

/// Lá so sánh giá trị stream của thiết bị (`VALUE`).
final class ValueConditionLeaf extends RuleConditionLeaf {
  /// Khởi tạo lá `VALUE` bất biến.
  /// Input
  /// Param: deviceId — UUID thiết bị.
  /// Param: stream — khóa stream đọc được.
  /// Param: operator — toán tử so sánh.
  /// Param: value — literal scalar (`num`, `bool`, `String`).
  const ValueConditionLeaf({
    required this.deviceId,
    required this.stream,
    required this.operator,
    required this.value,
  });

  final String deviceId;
  final String stream;
  final RuleOperator operator;
  final Object value;

  @override
  String get type => 'VALUE';

  /// Giải mã `VALUE` leaf từ JSON map đóng.
  /// Input
  /// Param: map — JSON object lá `VALUE`.
  /// Output: `ValueConditionLeaf`.
  factory ValueConditionLeaf.fromMap(Map<String, Object?> map) {
    wireObject(map, const {'type', 'deviceId', 'stream', 'operator', 'value'});
    final op = RuleOperator.fromWire(map['operator']);
    final val = wireScalar(map['value']);
    if (!_isOperatorCompatibleWithLiteral(op, val)) {
      throw const FormatException('INVALID_VALUE_OPERATOR');
    }
    return ValueConditionLeaf(
      deviceId: wireUuid(map['deviceId']),
      stream: _wireStreamKey(map['stream']),
      operator: op,
      value: val,
    );
  }

  /// Tạo bản sao cập nhật một phần thuộc tính lá `VALUE`.
  /// Input
  /// Param: deviceId — UUID thiết bị mới.
  /// Param: stream — tên stream mới.
  /// Param: operator — toán tử mới.
  /// Param: value — literal mới.
  /// Output: `ValueConditionLeaf` mới.
  ValueConditionLeaf copyWith({
    String? deviceId,
    String? stream,
    RuleOperator? operator,
    Object? value,
  }) => ValueConditionLeaf(
    deviceId: deviceId ?? this.deviceId,
    stream: stream ?? this.stream,
    operator: operator ?? this.operator,
    value: value ?? this.value,
  );

  /// Serialize lá `VALUE` thành JSON v1.
  @override
  Map<String, Object?> toJson() => {
    'type': 'VALUE',
    'deviceId': deviceId,
    'stream': stream,
    'operator': operator.wireValue,
    'value': value,
  };
}

/// Lá kiểm tra trạng thái kết nối hiện hành của thiết bị (`DEVICE_STATE`).
final class DeviceStateConditionLeaf extends RuleConditionLeaf {
  /// Khởi tạo lá `DEVICE_STATE` bất biến.
  /// Input
  /// Param: deviceId — UUID thiết bị.
  /// Param: operator — `EQ` hoặc `NE`.
  /// Param: value — `ONLINE` hoặc `OFFLINE`.
  const DeviceStateConditionLeaf({
    required this.deviceId,
    required this.operator,
    required this.value,
  });

  final String deviceId;
  final RuleEqualityOperator operator;
  final RuleDeviceStateValue value;

  @override
  String get type => 'DEVICE_STATE';

  /// Giải mã `DEVICE_STATE` leaf từ JSON map đóng.
  /// Input
  /// Param: map — JSON object lá `DEVICE_STATE`.
  /// Output: `DeviceStateConditionLeaf`.
  factory DeviceStateConditionLeaf.fromMap(Map<String, Object?> map) {
    wireObject(map, const {'type', 'deviceId', 'operator', 'value'});
    return DeviceStateConditionLeaf(
      deviceId: wireUuid(map['deviceId']),
      operator: RuleEqualityOperator.fromWire(map['operator']),
      value: RuleDeviceStateValue.fromWire(map['value']),
    );
  }

  /// Tạo bản sao cập nhật một phần thuộc tính lá `DEVICE_STATE`.
  /// Input
  /// Param: deviceId — UUID thiết bị mới.
  /// Param: operator — `EQ` hoặc `NE`.
  /// Param: value — `ONLINE` hoặc `OFFLINE`.
  /// Output: `DeviceStateConditionLeaf` mới.
  DeviceStateConditionLeaf copyWith({
    String? deviceId,
    RuleEqualityOperator? operator,
    RuleDeviceStateValue? value,
  }) => DeviceStateConditionLeaf(
    deviceId: deviceId ?? this.deviceId,
    operator: operator ?? this.operator,
    value: value ?? this.value,
  );

  /// Serialize lá `DEVICE_STATE` thành JSON v1.
  @override
  Map<String, Object?> toJson() => {
    'type': 'DEVICE_STATE',
    'deviceId': deviceId,
    'operator': operator.wireValue,
    'value': value.wireValue,
  };
}

/// Lá kiểm tra khung giờ nửa mở `[start, end)` theo IANA timezone và danh sách thứ (`TIME_WINDOW`).
final class TimeWindowConditionLeaf extends RuleConditionLeaf {
  /// Khởi tạo lá `TIME_WINDOW` bất biến.
  /// Input
  /// Param: timezone — múi giờ IANA.
  /// Param: start — giờ bắt đầu `HH:mm`.
  /// Param: end — giờ kết thúc `HH:mm` (khác `start`).
  /// Param: weekdays — danh sách thứ `0..6` không rỗng, không trùng.
  TimeWindowConditionLeaf({
    required this.timezone,
    required this.start,
    required this.end,
    required List<int> weekdays,
  }) : weekdays = List.unmodifiable(weekdays);

  final String timezone;
  final String start;
  final String end;
  final List<int> weekdays;

  @override
  String get type => 'TIME_WINDOW';

  /// Giải mã `TIME_WINDOW` leaf từ JSON map đóng.
  /// Input
  /// Param: map — JSON object lá `TIME_WINDOW`.
  /// Output: `TimeWindowConditionLeaf`.
  factory TimeWindowConditionLeaf.fromMap(Map<String, Object?> map) {
    wireObject(map, const {'type', 'timezone', 'start', 'end', 'weekdays'});
    final start = _wireTimeHhMm(map['start']);
    final end = _wireTimeHhMm(map['end']);
    if (start == end) {
      throw const FormatException('INVALID_TIME_WINDOW_RANGE');
    }
    return TimeWindowConditionLeaf(
      timezone: _wireNonEmptyString(map['timezone']),
      start: start,
      end: end,
      weekdays: _wireWeekdays(map['weekdays']),
    );
  }

  /// Tạo bản sao cập nhật một phần thuộc tính lá `TIME_WINDOW`.
  /// Input
  /// Param: timezone — múi giờ IANA mới.
  /// Param: start — giờ bắt đầu `HH:mm`.
  /// Param: end — giờ kết thúc `HH:mm`.
  /// Param: weekdays — danh sách thứ `0..6`.
  /// Output: `TimeWindowConditionLeaf` mới.
  TimeWindowConditionLeaf copyWith({
    String? timezone,
    String? start,
    String? end,
    List<int>? weekdays,
  }) => TimeWindowConditionLeaf(
    timezone: timezone ?? this.timezone,
    start: start ?? this.start,
    end: end ?? this.end,
    weekdays: weekdays ?? this.weekdays,
  );

  /// Serialize lá `TIME_WINDOW` thành JSON v1.
  @override
  Map<String, Object?> toJson() => {
    'type': 'TIME_WINDOW',
    'timezone': timezone,
    'start': start,
    'end': end,
    'weekdays': weekdays,
  };
}

/// Biến thể hành động có thứ tự và UUID ổn định trong `RuleDraftDTO.actions`.
sealed class RuleAction {
  /// Constructor gốc giữ `id` UUID ổn định của mỗi action.
  /// Input
  /// Param: id — UUID do client sinh, giữ nguyên khi sửa hoặc đổi vị trí.
  const RuleAction({required this.id});

  final String id;

  /// Mã loại hành động trên wire (`SET_VALUE` | `WAIT` | `NOTIFY`).
  String get type;

  /// Serialize hành động thành JSON v1.
  Map<String, Object?> toJson();

  /// Tạo bản sao mang UUID mới khi nhân bản action (`FEAT-TN-023` §8.5).
  RuleAction duplicateWithNewId(String newId);

  /// Giải mã một action từ JSON object theo schema `draft.v1.json`.
  /// Input
  /// Param: value — object JSON của một bước hành động.
  /// Output: `SetValueAction`, `WaitAction` hoặc `NotifyAction`.
  /// Errors: FormatException nếu thiếu UUID hoặc sai biến thể.
  factory RuleAction.fromJson(Object? value) {
    final map = wireObject(value);
    return switch (map['type']) {
      'SET_VALUE' => SetValueAction.fromMap(map),
      'WAIT' => WaitAction.fromMap(map),
      'NOTIFY' => NotifyAction.fromMap(map),
      _ => throw const FormatException('INVALID_RULE_ACTION'),
    };
  }
}

/// Hành động điều khiển giá trị stream ghi được trên thiết bị (`SET_VALUE`).
final class SetValueAction extends RuleAction {
  /// Khởi tạo action `SET_VALUE` bất biến.
  /// Input
  /// Param: id — UUID ổn định của action.
  /// Param: deviceId — UUID thiết bị đích.
  /// Param: stream — khóa stream đích có capability `SET_VALUE`.
  /// Param: value — literal scalar (`num`, `bool`, `String`).
  const SetValueAction({
    required super.id,
    required this.deviceId,
    required this.stream,
    required this.value,
  });

  final String deviceId;
  final String stream;
  final Object value;

  @override
  String get type => 'SET_VALUE';

  /// Giải mã `SetValue` từ JSON map đóng.
  /// Input
  /// Param: map — object JSON của action.
  /// Output: `SetValueAction`.
  factory SetValueAction.fromMap(Map<String, Object?> map) {
    wireObject(map, const {'id', 'type', 'deviceId', 'stream', 'value'});
    return SetValueAction(
      id: wireUuid(map['id']),
      deviceId: wireUuid(map['deviceId']),
      stream: _wireStreamKey(map['stream']),
      value: wireScalar(map['value']),
    );
  }

  /// Tạo bản sao cập nhật một phần thuộc tính mà vẫn giữ nguyên `id`.
  /// Input
  /// Param: deviceId — UUID thiết bị mới.
  /// Param: stream — tên stream mới.
  /// Param: value — literal giá trị mới.
  /// Output: `SetValueAction` giữ nguyên `id`.
  SetValueAction copyWith({
    String? deviceId,
    String? stream,
    Object? value,
  }) => SetValueAction(
    id: id,
    deviceId: deviceId ?? this.deviceId,
    stream: stream ?? this.stream,
    value: value ?? this.value,
  );

  /// Nhân bản action sang UUID mới.
  @override
  RuleAction duplicateWithNewId(String newId) => SetValueAction(
    id: newId,
    deviceId: deviceId,
    stream: stream,
    value: value,
  );

  /// Serialize action `SET_VALUE` thành JSON v1.
  @override
  Map<String, Object?> toJson() => {
    'id': id,
    'type': 'SET_VALUE',
    'deviceId': deviceId,
    'stream': stream,
    'value': value,
  };
}

/// Hành động chờ bền vững (`WAIT`) từ 5–600 giây (tổng chuỗi <= 600 giây).
final class WaitAction extends RuleAction {
  /// Khởi tạo action `WAIT` bất biến.
  /// Input
  /// Param: id — UUID ổn định của action.
  /// Param: seconds — thời gian chờ 5..600 giây.
  const WaitAction({required super.id, required this.seconds});

  final int seconds;

  @override
  String get type => 'WAIT';

  /// Giải mã `Wait` từ JSON map đóng.
  /// Input
  /// Param: map — object JSON của action.
  /// Output: `WaitAction`.
  factory WaitAction.fromMap(Map<String, Object?> map) {
    wireObject(map, const {'id', 'type', 'seconds'});
    return WaitAction(
      id: wireUuid(map['id']),
      seconds: wireInt(
        map['seconds'],
        min: minRuleWaitSeconds,
        max: maxRuleWaitSeconds,
      ),
    );
  }

  /// Tạo bản sao thay đổi số giây nhưng giữ nguyên `id`.
  /// Input
  /// Param: seconds — số giây chờ mới.
  /// Output: `WaitAction` mới.
  WaitAction copyWith({int? seconds}) =>
      WaitAction(id: id, seconds: seconds ?? this.seconds);

  /// Nhân bản action sang UUID mới.
  @override
  RuleAction duplicateWithNewId(String newId) =>
      WaitAction(id: newId, seconds: seconds);

  /// Serialize action `WAIT` thành JSON v1.
  @override
  Map<String, Object?> toJson() => {
    'id': id,
    'type': 'WAIT',
    'seconds': seconds,
  };
}

/// Hành động gửi thông báo nội bộ tới chính rule owner (`NOTIFY`).
final class NotifyAction extends RuleAction {
  /// Khởi tạo action `NOTIFY` bất biến.
  /// Input
  /// Param: id — UUID ổn định của action.
  /// Param: message — thông điệp 1..500 code points, chỉ dùng placeholder allowlist.
  const NotifyAction({required super.id, required this.message});

  final String message;

  @override
  String get type => 'NOTIFY';

  /// Giải mã `Notify` từ JSON map đóng.
  /// Input
  /// Param: map — object JSON của action.
  /// Output: `NotifyAction`.
  factory NotifyAction.fromMap(Map<String, Object?> map) {
    wireObject(map, const {'id', 'type', 'message'});
    return NotifyAction(
      id: wireUuid(map['id']),
      message: wireType<String>(map['message']),
    );
  }

  /// Tạo bản sao cập nhật nội dung thông báo và giữ nguyên `id`.
  /// Input
  /// Param: message — nội dung mới.
  /// Output: `NotifyAction` mới.
  NotifyAction copyWith({String? message}) =>
      NotifyAction(id: id, message: message ?? this.message);

  /// Nhân bản action sang UUID mới.
  @override
  RuleAction duplicateWithNewId(String newId) =>
      NotifyAction(id: newId, message: message);

  /// Serialize action `NOTIFY` thành JSON v1.
  @override
  Map<String, Object?> toJson() => {
    'id': id,
    'type': 'NOTIFY',
    'message': message,
  };
}

/// Chính sách thực thi bắt buộc đủ 4 trường theo `FEAT-TN-023` §8.3.
final class RulePolicy {
  /// Khởi tạo `RulePolicy` bất biến.
  /// Input
  /// Param: priority — `HIGH`, `NORMAL` hoặc `LOW`.
  /// Param: cooldownSeconds — thời gian nghỉ 10..3600 giây.
  /// Param: onFailure — `STOP` hoặc `CONTINUE`.
  /// Param: executionDeadlineSeconds — luôn cố định `900` theo BA.
  const RulePolicy({
    this.priority = RulePriority.normal,
    this.cooldownSeconds = 60,
    this.onFailure = RuleOnFailure.stop,
    this.executionDeadlineSeconds = ruleExecutionDeadlineSeconds,
  });

  final RulePriority priority;
  final int cooldownSeconds;
  final RuleOnFailure onFailure;
  final int executionDeadlineSeconds;

  /// Giải mã `Policy` từ JSON map đóng và bắt buộc `executionDeadlineSeconds == 900`.
  /// Input
  /// Param: value — object JSON policy.
  /// Output: `RulePolicy`.
  /// Errors: FormatException nếu thiếu/dư field hoặc sai miền.
  factory RulePolicy.fromJson(Object? value) {
    final map = wireObject(value, const {
      'priority',
      'cooldownSeconds',
      'onFailure',
      'executionDeadlineSeconds',
    });
    final deadline = wireInt(map['executionDeadlineSeconds']);
    if (deadline != ruleExecutionDeadlineSeconds) {
      throw const FormatException('INVALID_RULE_POLICY_DEADLINE');
    }
    return RulePolicy(
      priority: RulePriority.fromWire(map['priority']),
      cooldownSeconds: wireInt(
        map['cooldownSeconds'],
        min: minRuleCooldownSeconds,
        max: maxRuleCooldownSeconds,
      ),
      onFailure: RuleOnFailure.fromWire(map['onFailure']),
      executionDeadlineSeconds: deadline,
    );
  }

  /// Tạo bản sao cập nhật một phần thuộc tính policy (giữ nguyên deadline 900).
  /// Input
  /// Param: priority — độ ưu tiên mới.
  /// Param: cooldownSeconds — thời gian nghỉ mới.
  /// Param: onFailure — chính sách khi lỗi mới.
  /// Output: `RulePolicy` mới.
  RulePolicy copyWith({
    RulePriority? priority,
    int? cooldownSeconds,
    RuleOnFailure? onFailure,
  }) => RulePolicy(
    priority: priority ?? this.priority,
    cooldownSeconds: cooldownSeconds ?? this.cooldownSeconds,
    onFailure: onFailure ?? this.onFailure,
    executionDeadlineSeconds: executionDeadlineSeconds,
  );

  /// Serialize `RulePolicy` thành JSON v1.
  Map<String, Object?> toJson() => {
    'priority': priority.wireValue,
    'cooldownSeconds': cooldownSeconds,
    'onFailure': onFailure.wireValue,
    'executionDeadlineSeconds': executionDeadlineSeconds,
  };
}

/// Metadata tóm tắt của một Rule thuộc owner (`GET /api/v1/rules`), không chứa trigger/actions private.
final class RuleSummary {
  /// Khởi tạo `RuleSummary` bất biến giữ trọn con trỏ version và hai bộ đếm revision.
  /// Input
  /// Param: id — UUID rule.
  /// Param: workspaceId — UUID workspace sở hữu.
  /// Param: ownerId — UUID owner (khớp tài khoản hiện tại).
  /// Param: name — tên hiển thị đã chuẩn hóa.
  /// Param: status — trạng thái vòng đời hiện tại.
  /// Param: publishedVersionId — bản publish gần nhất (nullable).
  /// Param: activeVersionId — bản đang chạy thực tế khi ENABLED (nullable).
  /// Param: nextRunAt — lịch chạy kế tiếp UTC của active schedule (nullable).
  /// Param: revision — revision aggregate dùng làm `If-Match` cho CAS.
  /// Param: draftRevision — revision nội dung draft (chỉ là provenance hiển thị).
  /// Param: createdAt — thời điểm tạo UTC.
  /// Param: updatedAt — thời điểm cập nhật gần nhất UTC.
  const RuleSummary({
    required this.id,
    required this.workspaceId,
    required this.ownerId,
    required this.name,
    required this.status,
    required this.publishedVersionId,
    required this.activeVersionId,
    required this.nextRunAt,
    required this.revision,
    required this.draftRevision,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String workspaceId;
  final String ownerId;
  final String name;
  final RuleStatus status;
  final String? publishedVersionId;
  final String? activeVersionId;
  final String? nextRunAt;
  final int revision;
  final int draftRevision;
  final String createdAt;
  final String updatedAt;

  /// Giải mã `RuleSummary` từ JSON map đóng (12 trường metadata phẳng).
  /// Input
  /// Param: value — object JSON trong `GET /api/v1/rules`.
  /// Output: `RuleSummary`.
  /// Errors: FormatException nếu thiếu/dư trường hoặc sai kiểu dữ liệu.
  factory RuleSummary.fromJson(Object? value) {
    final map = wireObject(value, const {
      'id',
      'workspaceId',
      'ownerId',
      'name',
      'status',
      'publishedVersionId',
      'activeVersionId',
      'nextRunAt',
      'revision',
      'draftRevision',
      'createdAt',
      'updatedAt',
    });
    final name = wireType<String>(map['name']);
    if (name.trim().isEmpty || name.runes.length > maxRuleNameCodePoints) {
      throw const FormatException('INVALID_RULE_NAME');
    }
    final publishedId = map['publishedVersionId'];
    final activeId = map['activeVersionId'];
    return RuleSummary(
      id: wireUuid(map['id']),
      workspaceId: wireUuid(map['workspaceId']),
      ownerId: wireUuid(map['ownerId']),
      name: name,
      status: RuleStatus.fromWire(map['status']),
      publishedVersionId: publishedId == null ? null : wireUuid(publishedId),
      activeVersionId: activeId == null ? null : wireUuid(activeId),
      nextRunAt: wireOptionalUtc(map['nextRunAt']),
      revision: wireInt(map['revision'], min: 1, max: maxRuleRevision),
      draftRevision: wireInt(
        map['draftRevision'],
        min: 1,
        max: maxRuleRevision,
      ),
      createdAt: wireUtc(map['createdAt']),
      updatedAt: wireUtc(map['updatedAt']),
    );
  }
}

/// Nội dung 6 trường có thể soạn thảo của `RuleDraftDTO` (`schemaVersion == 1`).
final class RuleDraftContent {
  /// Khởi tạo nội dung bản nháp bất biến.
  /// Input
  /// Param: name — tên rule (1..100 code points).
  /// Param: schemaVersion — luôn bằng 1.
  /// Param: trigger — biến thể trigger đang cấu hình.
  /// Param: conditions — cây điều kiện AND/OR gốc.
  /// Param: actions — danh sách 1..5 hành động có thứ tự.
  /// Param: policy — cấu hình ưu tiên/cooldown/onFailure/deadline.
  RuleDraftContent({
    required this.name,
    this.schemaVersion = 1,
    required this.trigger,
    required this.conditions,
    required List<RuleAction> actions,
    required this.policy,
  }) : actions = List.unmodifiable(actions);

  final String name;
  final int schemaVersion;
  final RuleTrigger trigger;
  final RuleConditionGroup conditions;
  final List<RuleAction> actions;
  final RulePolicy policy;

  /// Tạo bản nháp khởi tạo mặc định (`MANUAL` + `AND[]` + `NOTIFY` + `NORMAL/60/STOP/900`).
  /// Input
  /// Param: defaultName — tên mặc định cho rule mới.
  /// Output: `RuleDraftContent` hợp lệ sẵn sàng chỉnh sửa.
  factory RuleDraftContent.initial({String defaultName = 'Rule mới'}) {
    return RuleDraftContent(
      name: defaultName,
      schemaVersion: 1,
      trigger: const ManualTrigger(),
      conditions: RuleConditionGroup(op: RuleLogicalOp.and, children: const []),
      actions: [
        NotifyAction(
          id: createRuleActionUuid(),
          message: 'Rule {{rule.name}} đã kích hoạt',
        ),
      ],
      policy: const RulePolicy(),
    );
  }

  /// Tạo bản sao cập nhật một phần nội dung draft.
  /// Input
  /// Param: name — tên mới nếu thay đổi.
  /// Param: trigger — trigger mới nếu thay đổi.
  /// Param: conditions — cây điều kiện mới nếu thay đổi.
  /// Param: actions — danh sách action mới nếu thay đổi.
  /// Param: policy — policy mới nếu thay đổi.
  /// Output: `RuleDraftContent` mới.
  RuleDraftContent copyWith({
    String? name,
    RuleTrigger? trigger,
    RuleConditionGroup? conditions,
    List<RuleAction>? actions,
    RulePolicy? policy,
  }) => RuleDraftContent(
    name: name ?? this.name,
    schemaVersion: schemaVersion,
    trigger: trigger ?? this.trigger,
    conditions: conditions ?? this.conditions,
    actions: actions ?? this.actions,
    policy: policy ?? this.policy,
  );

  /// Serialize 6 trường nội dung thành JSON body gửi cho `POST /api/v1/rules`.
  Map<String, Object?> toJson() => {
    'name': name,
    'schemaVersion': schemaVersion,
    'trigger': trigger.toJson(),
    'conditions': conditions.toJson(),
    'actions': [for (final action in actions) action.toJson()],
    'policy': policy.toJson(),
  };
}

/// DTO phẳng kết hợp đầy đủ 12 metadata server + 6 trường nội dung từ `POST /rules` hoặc `GET/PATCH /rules/{id}/draft`.
final class RuleDraft {
  /// Khởi tạo `RuleDraft` bất biến từ metadata và nội dung đã kiểm.
  /// Input
  /// Param: summary — 12 trường metadata phẳng sở hữu bởi server.
  /// Param: content — 6 trường nội dung schemaVersion 1.
  const RuleDraft({required this.summary, required this.content});

  final RuleSummary summary;
  final RuleDraftContent content;

  /// Định danh UUID của rule trên máy chủ.
  String get id => summary.id;

  /// Định danh workspace chứa rule.
  String get workspaceId => summary.workspaceId;

  /// Định danh người sở hữu rule trong workspace.
  String get ownerId => summary.ownerId;

  /// Tên hiển thị hiện tại của rule.
  String get name => summary.name;

  /// Trạng thái vòng đời của rule (`DRAFT`, `ACTIVE`, `DISABLED`, `ARCHIVED`).
  RuleStatus get status => summary.status;

  /// Phiên bản đã xuất bản gần nhất nếu có (chỉ đọc).
  String? get publishedVersionId => summary.publishedVersionId;

  /// Phiên bản đang chạy thực tế nếu có (chỉ đọc).
  String? get activeVersionId => summary.activeVersionId;

  /// Thời điểm dự kiến chạy kế tiếp với schedule rule nếu có (chỉ đọc).
  String? get nextRunAt => summary.nextRunAt;

  /// Revision tổng thể (aggregate CAS `revision`, tương ứng header `ETag`).
  int get revision => summary.revision;

  /// Revision riêng của bản nháp (metadata chỉ đọc, không dùng cho `If-Match`).
  int get draftRevision => summary.draftRevision;

  /// Thời điểm tạo rule theo định dạng RFC3339.
  String get createdAt => summary.createdAt;

  /// Thời điểm cập nhật rule gần nhất theo định dạng RFC3339.
  String get updatedAt => summary.updatedAt;

  /// Phiên bản schema của nội dung bản nháp rule (hiện tại là `1`).
  int get schemaVersion => content.schemaVersion;

  /// Cấu hình sự kiện kích hoạt (`trigger`) của bản nháp.
  RuleTrigger get trigger => content.trigger;

  /// Cây điều kiện logic (`conditions`) của bản nháp.
  RuleConditionGroup get conditions => content.conditions;

  /// Danh sách hành động tuần tự (`actions`) của bản nháp.
  List<RuleAction> get actions => content.actions;

  /// Chính sách thực thi (`policy`) gồm cooldown, burst và retry.
  RulePolicy get policy => content.policy;

  /// Giải mã `RuleDraftDTO` phẳng từ JSON response; ném `UnsupportedRuleSchemaException` nếu `schemaVersion != 1`.
  /// Input
  /// Param: value — JSON decoded từ response server.
  /// Output: `RuleDraft` hoàn chỉnh đã kiểm đóng toàn bộ key.
  /// Errors: `UnsupportedRuleSchemaException` hoặc `FormatException`.
  factory RuleDraft.fromJson(Object? value) {
    final map = wireObject(value);
    if (!map.containsKey('schemaVersion')) {
      throw const FormatException('MISSING_RULE_SCHEMA_VERSION');
    }
    final schemaVersion = map['schemaVersion'];
    if (schemaVersion != 1) {
      throw UnsupportedRuleSchemaException(schemaVersion);
    }
    wireObject(map, const {
      'id',
      'workspaceId',
      'ownerId',
      'name',
      'status',
      'publishedVersionId',
      'activeVersionId',
      'nextRunAt',
      'revision',
      'draftRevision',
      'createdAt',
      'updatedAt',
      'schemaVersion',
      'trigger',
      'conditions',
      'actions',
      'policy',
    });
    final summary = RuleSummary.fromJson({
      'id': map['id'],
      'workspaceId': map['workspaceId'],
      'ownerId': map['ownerId'],
      'name': map['name'],
      'status': map['status'],
      'publishedVersionId': map['publishedVersionId'],
      'activeVersionId': map['activeVersionId'],
      'nextRunAt': map['nextRunAt'],
      'revision': map['revision'],
      'draftRevision': map['draftRevision'],
      'createdAt': map['createdAt'],
      'updatedAt': map['updatedAt'],
    });
    final rawActions = wireType<List<Object?>>(map['actions']);
    if (rawActions.isEmpty || rawActions.length > maxRuleActions) {
      throw const FormatException('INVALID_RULE_ACTION_COUNT');
    }
    final content = RuleDraftContent(
      name: summary.name,
      schemaVersion: 1,
      trigger: RuleTrigger.fromJson(map['trigger']),
      conditions: RuleConditionGroup.fromJson(map['conditions']),
      actions: [for (final item in rawActions) RuleAction.fromJson(item)],
      policy: RulePolicy.fromJson(map['policy']),
    );
    return RuleDraft(summary: summary, content: content);
  }
}

/// Trang danh sách Rule owner-scoped kèm `nextCursor` opaque.
final class RulePage {
  /// Khởi tạo trang kết quả bất biến.
  /// Input
  /// Param: items — danh sách `RuleSummary` (tối đa 100 phần tử).
  /// Param: nextCursor — cursor trang kế tiếp hoặc null ở trang cuối.
  RulePage({required List<RuleSummary> items, required this.nextCursor})
    : items = List.unmodifiable(items);

  final List<RuleSummary> items;
  final String? nextCursor;
}

/// Thông tin thiết bị và template đã pin dùng để chọn stream và kiểm binding trước khi lưu draft.
final class PinnedRuleDeviceSource {
  /// Khởi tạo nguồn metadata thiết bị bất biến trong catalog cục bộ.
  /// Input
  /// Param: deviceId — UUID thiết bị.
  /// Param: workspaceId — UUID workspace sở hữu.
  /// Param: name — tên hiển thị thiết bị.
  /// Param: serial — mã serial thiết bị.
  /// Param: lifecycle — trạng thái vòng đời (`ARCHIVED` sẽ bị chặn binding).
  /// Param: connectivity — trạng thái kết nối tham khảo (không chặn sửa draft khi offline).
  /// Param: streams — danh sách stream bất biến trong `templateSnapshot`.
  /// Param: commands — danh sách capability lệnh (`SET_VALUE`) trong `templateSnapshot`.
  PinnedRuleDeviceSource({
    required this.deviceId,
    required this.workspaceId,
    required this.name,
    required this.serial,
    required this.lifecycle,
    required this.connectivity,
    required List<PinnedTemplateStream> streams,
    required List<DeviceCapabilityCommand> commands,
  }) : streams = List.unmodifiable(streams),
       commands = List.unmodifiable(commands);

  final String deviceId;
  final String workspaceId;
  final String name;
  final String serial;
  final DeviceLifecycle lifecycle;
  final DeviceConnectivity connectivity;
  final List<PinnedTemplateStream> streams;
  final List<DeviceCapabilityCommand> commands;

  /// Chiếu trực tiếp từ `DeviceDetailSnapshot` vừa nạp qua `GET /api/v1/devices/{id}`.
  /// Input
  /// Param: snapshot — chi tiết thiết bị đã kiểm hợp đồng.
  /// Output: `PinnedRuleDeviceSource`.
  factory PinnedRuleDeviceSource.fromDeviceSnapshot(
    DeviceDetailSnapshot snapshot,
  ) {
    return PinnedRuleDeviceSource(
      deviceId: snapshot.id,
      workspaceId: snapshot.workspaceId,
      name: snapshot.name,
      serial: snapshot.serial,
      lifecycle: snapshot.lifecycle,
      connectivity: snapshot.connectivity,
      streams: snapshot.templateSnapshot.streams,
      commands: snapshot.templateSnapshot.commands,
    );
  }
}

/// Kiểm tra sơ bộ toán tử ordering chỉ đi với giá trị số.
bool _isOperatorCompatibleWithLiteral(RuleOperator op, Object value) {
  if (op == RuleOperator.eq || op == RuleOperator.ne) return true;
  return value is num;
}

/// Kiểm tra định danh stream đúng pattern schema `^[a-z][a-z0-9_]{0,63}$`.
String _wireStreamKey(Object? value) {
  final key = wireType<String>(value);
  final match = RegExp(r'^[a-z][a-z0-9_]{0,63}$').firstMatch(key);
  if (match?.end != key.length) {
    throw const FormatException('INVALID_RULE_STREAM_KEY');
  }
  return key;
}

/// Kiểm tra chuỗi không rỗng theo schema wire.
String _wireNonEmptyString(Object? value) {
  final text = wireType<String>(value);
  if (text.isEmpty) {
    throw const FormatException('INVALID_RULE_STRING');
  }
  return text;
}

/// Kiểm tra giờ `HH:mm` đúng 5 ký tự 24h.
String _wireTimeHhMm(Object? value) {
  final text = wireType<String>(value);
  if (!RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$').hasMatch(text)) {
    throw const FormatException('INVALID_RULE_TIME');
  }
  return text;
}

/// Kiểm tra ngày lịch `YYYY-MM-DD` hợp lệ trên lịch Gregorian.
String _wireIsoDate(Object? value) {
  final text = wireType<String>(value);
  if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(text)) {
    throw const FormatException('INVALID_RULE_DATE');
  }
  final parts = text.split('-');
  final year = int.parse(parts[0]);
  final month = int.parse(parts[1]);
  final day = int.parse(parts[2]);
  final dt = DateTime.utc(year, month, day);
  if (dt.year != year || dt.month != month || dt.day != day) {
    throw const FormatException('INVALID_RULE_DATE');
  }
  return text;
}

/// Kiểm tra danh sách thứ trong tuần `0..6` (1..7 giá trị duy nhất).
List<int> _wireWeekdays(Object? value) {
  final raw = wireType<List<Object?>>(value);
  if (raw.isEmpty || raw.length > 7) {
    throw const FormatException('INVALID_RULE_WEEKDAYS');
  }
  final seen = <int>{};
  final result = <int>[];
  for (final item in raw) {
    final day = wireInt(item, min: 0, max: 6);
    if (!seen.add(day)) {
      throw const FormatException('INVALID_RULE_WEEKDAYS');
    }
    result.add(day);
  }
  return result;
}
