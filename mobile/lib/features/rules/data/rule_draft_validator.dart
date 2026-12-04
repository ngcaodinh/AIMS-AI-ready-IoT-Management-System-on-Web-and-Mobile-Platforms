import 'dart:convert';

import '../../../core/validation/batch_wire.dart';
import '../../auth/data/workspace_transport.dart';
import '../../devices/data/device_detail_snapshot.dart';
import 'rule_draft_models.dart';

final RegExp _streamKeyRegex = RegExp(r'^[a-z][a-z0-9_]{0,63}$');
final RegExp _hhMmRegex = RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$');
final RegExp _isoDateRegex = RegExp(r'^\d{4}-\d{2}-\d{2}$');
final RegExp _etagRegex = RegExp(r'^"([1-9][0-9]*)"$');
final RegExp _controlCharRegex = RegExp(r'[\u0000-\u001F\u007F-\u009F]');
final RegExp _ianaTimezoneRegex = RegExp(
  r'^(?:UTC|[A-Za-z_]+(?:/[A-Za-z0-9_+\-]+)+)$',
);
final RegExp _contractUuidRegex = RegExp(
  r'^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$',
);

/// Kiểm tra chuỗi UUID hợp lệ theo pattern JSON Schema `draft.v1.json`.
/// Input
/// Param: value — chuỗi định danh cần kiểm.
/// Output: true nếu đúng định dạng UUID 36 ký tự hex chuẩn.
bool isRuleContractUuid(String value) => _contractUuidRegex.hasMatch(value);

/// Chuẩn hóa tên rule (trim đầu/cuối và kiểm tra độ dài 1..100 code points, không control chars).
/// Input
/// Param: raw — tên người dùng nhập.
/// Output: chuỗi đã trim hợp lệ hoặc `null` nếu rỗng/vượt giới hạn/chứa ký tự điều khiển.
String? normalizeRuleName(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.runes.length > maxRuleNameCodePoints) {
    return null;
  }
  if (_controlCharRegex.hasMatch(trimmed)) {
    return null;
  }
  return trimmed;
}

/// Phân tích header `ETag` mạnh dạng `"7"` thành revision aggregate dương trong phạm vi an toàn.
/// Input
/// Param: rawHeader — giá trị header `ETag` từ HTTP response.
/// Output: số nguyên dương `1..9007199254740991` hoặc `null` nếu weak (`W/`), `*`, unquoted, dẫn số 0 hoặc overflow.
int? parseRuleEtagRevision(String? rawHeader) {
  if (rawHeader == null) return null;
  final trimmed = rawHeader.trim();
  final match = _etagRegex.firstMatch(trimmed);
  if (match == null) return null;
  final parsed = int.tryParse(match.group(1)!);
  if (parsed == null || parsed < 1 || parsed > maxRuleRevision) {
    return null;
  }
  return parsed;
}

/// Kiểm tra giờ `HH:mm` đúng định dạng 24h (`00:00`..`23:59`).
/// Input
/// Param: value — chuỗi thời gian cần kiểm.
/// Output: true nếu khớp `HH:mm`.
bool isValidRuleHhMm(String value) => _hhMmRegex.hasMatch(value);

/// Kiểm tra ngày lịch `YYYY-MM-DD` có tồn tại thực tế trên lịch Gregorian hay không.
/// Input
/// Param: value — chuỗi ngày ISO.
/// Output: true nếu là ngày lịch hợp lệ.
bool isValidRuleIsoDate(String value) {
  if (!_isoDateRegex.hasMatch(value)) return false;
  final parts = value.split('-');
  final year = int.tryParse(parts[0]);
  final month = int.tryParse(parts[1]);
  final day = int.tryParse(parts[2]);
  if (year == null || month == null || day == null) return false;
  final dt = DateTime.utc(year, month, day);
  return dt.year == year && dt.month == month && dt.day == day;
}

/// Kiểm tra tên múi giờ IANA cơ bản (hỗ trợ `UTC` và các zone dạng `Area/Location`, từ chối `UTC+7`/khoảng trắng).
/// Input
/// Param: value — chuỗi timezone người dùng nhập.
/// Output: true nếu đúng cú pháp IANA zone hợp lệ.
bool isValidRuleTimezone(String value) {
  if (value.isEmpty || value.length > 100 || RegExp(r'\s').hasMatch(value)) {
    return false;
  }
  return _ianaTimezoneRegex.hasMatch(value);
}

/// Kiểm tra danh sách thứ trong tuần `0..6` (Chủ nhật = 0), từ 1..7 giá trị phân biệt.
/// Input
/// Param: weekdays — danh sách số nguyên ngày trong tuần.
/// Output: true nếu không rỗng và không trùng lặp.
bool isValidRuleWeekdays(List<int> weekdays) {
  if (weekdays.isEmpty || weekdays.length > 7) return false;
  final seen = <int>{};
  for (final day in weekdays) {
    if (day < 0 || day > 6 || !seen.add(day)) return false;
  }
  return true;
}

/// Kiểm tra nội dung `NOTIFY.message` (1..500 code points, không toàn khoảng trắng, không NUL,
/// chỉ chấp nhận placeholder `{{rule.name}}` và `{{execution.id}}`).
/// Input
/// Param: message — chuỗi nội dung thông báo.
/// Output: true nếu hợp lệ độ dài và allowlist token.
bool validateRuleNotifyMessage(String message) {
  if (message.trim().isEmpty ||
      message.runes.length > maxRuleNotifyMessageCodePoints ||
      message.contains('\u0000')) {
    return false;
  }
  var remaining = message;
  while (true) {
    final openIdx = remaining.indexOf('{{');
    if (openIdx == -1) {
      return !remaining.contains('}}');
    }
    final prefix = remaining.substring(0, openIdx);
    if (prefix.contains('}}')) {
      return false;
    }
    final afterOpen = remaining.substring(openIdx + 2);
    final closeIdx = afterOpen.indexOf('}}');
    if (closeIdx == -1) {
      return false;
    }
    final token = afterOpen.substring(0, closeIdx);
    if (token != 'rule.name' && token != 'execution.id') {
      return false;
    }
    remaining = afterOpen.substring(closeIdx + 2);
  }
}

/// Kiểm tra literal scalar v1 (số hữu hạn, boolean hoặc string).
/// Input
/// Param: value — giá trị cần kiểm.
/// Output: true nếu hợp lệ.
bool isValidRuleScalar(Object? value) {
  if (value is bool || value is String) return true;
  if (value is num) {
    if (!value.isFinite) return false;
    if (value is int && value.abs() > maxRuleRevision) return false;
    return true;
  }
  return false;
}

/// Chuẩn hóa chuỗi số thập phân về dạng canonical (`[-]digits[eExp]`) khớp `DecimalLiteral` của Rust backend.
/// Input
/// Param: raw — số hoặc chuỗi số cần chuẩn hóa.
/// Output: chuỗi canonical hoặc `null` nếu không phải số decimal hợp lệ.
String? canonicalDecimalIdentity(Object raw) {
  String text;
  if (raw is num) {
    if (!raw.isFinite) return null;
    if (raw == 0) return '0';
    text = raw.toString();
  } else if (raw is String) {
    text = raw.trim();
  } else {
    return null;
  }
  if (text.isEmpty) return null;

  var sign = '';
  if (text.startsWith('-')) {
    sign = '-';
    text = text.substring(1);
  } else if (text.startsWith('+')) {
    text = text.substring(1);
  }
  if (text.isEmpty) return null;

  final expParts = text.toLowerCase().split('e');
  if (expParts.length > 2) return null;
  final mantissa = expParts[0];
  final exp = expParts.length == 2 ? int.tryParse(expParts[1]) : 0;
  if (exp == null) return null;

  final dotParts = mantissa.split('.');
  if (dotParts.length > 2) return null;
  final intPart = dotParts[0];
  final fracPart = dotParts.length == 2 ? dotParts[1] : '';
  if (intPart.isEmpty && fracPart.isEmpty) return null;
  if (!RegExp(r'^\d*$').hasMatch(intPart) ||
      !RegExp(r'^\d*$').hasMatch(fracPart)) {
    return null;
  }

  var digits = '$intPart$fracPart';
  var exponent = exp - fracPart.length;

  // Bỏ các số 0 đầu để chuẩn hóa phần định trị về chữ số có nghĩa.
  var firstNonZero = 0;
  while (firstNonZero < digits.length && digits.codeUnitAt(firstNonZero) == 48) {
    firstNonZero++;
  }
  if (firstNonZero == digits.length) {
    return '0';
  }
  digits = digits.substring(firstNonZero);

  // Bỏ các số 0 cuối và cộng bù vào số mũ thập phân.
  var lastNonZero = digits.length;
  while (lastNonZero > 0 && digits.codeUnitAt(lastNonZero - 1) == 48) {
    lastNonZero--;
    exponent++;
  }
  digits = digits.substring(0, lastNonZero);

  return exponent == 0 ? '$sign$digits' : '$sign${digits}e$exponent';
}

/// Phân tách chuỗi canonical thành dấu, chữ số và số mũ để so sánh độ lớn chính xác.
({bool negative, String digits, int exponent}) _decomposeCanonical(
  String canon,
) {
  final negative = canon.startsWith('-');
  final unsigned = negative ? canon.substring(1) : canon;
  final eIdx = unsigned.indexOf('e');
  final digits = eIdx == -1 ? unsigned : unsigned.substring(0, eIdx);
  final exponent = eIdx == -1 ? 0 : int.parse(unsigned.substring(eIdx + 1));
  return (negative: negative, digits: digits, exponent: exponent);
}

/// So sánh hai giá trị số theo decimal canonical (khớp `DecimalLiteral::numeric_cmp` phía backend).
/// Input
/// Param: left — số hoặc chuỗi số bên trái.
/// Param: right — số hoặc chuỗi số bên phải.
/// Output: `-1`, `0`, `1` hoặc `null` nếu không hợp lệ.
int? compareCanonicalDecimals(Object left, Object right) {
  final leftCanon = canonicalDecimalIdentity(left);
  final rightCanon = canonicalDecimalIdentity(right);
  if (leftCanon == null || rightCanon == null) return null;
  if (leftCanon == rightCanon) return 0;

  final a = _decomposeCanonical(leftCanon);
  final b = _decomposeCanonical(rightCanon);
  if (a.digits == '0' && b.digits == '0') return 0;
  if (a.negative != b.negative) {
    return a.negative ? -1 : 1;
  }

  final aMagnitude = a.digits.length + a.exponent;
  final bMagnitude = b.digits.length + b.exponent;
  int absCmp;
  if (aMagnitude != bMagnitude) {
    absCmp = aMagnitude < bMagnitude ? -1 : 1;
  } else {
    final maxLen =
        a.digits.length > b.digits.length ? a.digits.length : b.digits.length;
    final aPad = a.digits.padRight(maxLen, '0');
    final bPad = b.digits.padRight(maxLen, '0');
    absCmp = aPad.compareTo(bPad).sign;
  }
  if (absCmp == 0) return 0;
  return a.negative ? -absCmp : absCmp;
}

/// So sánh hai literal JSON theo kiểu và danh tính decimal canonical cho kiểu số.
bool _sameRuleLiteral(Object? left, Object? right) {
  if (left is num && right is num) {
    return compareCanonicalDecimals(left, right) == 0;
  }
  return left == right;
}

/// So sánh sâu hai cây JSON theo quy tắc canonical của `backend/src/http/rules.rs:canonical_equal`.
/// Input
/// Param: left — giá trị JSON thứ nhất.
/// Param: right — giá trị JSON thứ hai.
/// Output: true nếu hai giá trị tương đương về mặt lưu trữ trên server.
bool canonicalRuleJsonEqual(Object? left, Object? right) {
  if (left is num && right is num) {
    return compareCanonicalDecimals(left, right) == 0;
  }
  if (left is List<Object?> && right is List<Object?>) {
    if (left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      if (!canonicalRuleJsonEqual(left[i], right[i])) return false;
    }
    return true;
  }
  if (left is Map<String, Object?> && right is Map<String, Object?>) {
    if (left.length != right.length) return false;
    for (final entry in left.entries) {
      if (!right.containsKey(entry.key)) return false;
      if (!canonicalRuleJsonEqual(entry.value, right[entry.key])) return false;
    }
    return true;
  }
  return left == right;
}

/// Đếm tổng số lá điều kiện trong cây `conditions` phục vụ badge `X / 8` trên UI.
/// Input
/// Param: group — nhóm điều kiện gốc.
/// Output: tổng số lá `VALUE` + `DEVICE_STATE` + `TIME_WINDOW`.
int countConditionLeaves(RuleConditionGroup group) {
  var count = 0;
  for (final child in group.children) {
    switch (child) {
      case RuleConditionGroup():
        count += countConditionLeaves(child);
      case RuleConditionLeaf():
        count += 1;
    }
  }
  return count;
}

/// Thu thập danh sách UUID thiết bị duy nhất trên toàn bộ trigger, conditions và actions (`OQ-RULE-004`).
/// Input
/// Param: trigger — trigger hiện hành.
/// Param: conditions — cây điều kiện hiện hành.
/// Param: actions — danh sách hành động hiện hành.
/// Output: danh sách UUID chữ thường không trùng lặp theo thứ tự xuất hiện.
List<String> collectDistinctRuleDeviceIds({
  required RuleTrigger trigger,
  required RuleConditionGroup conditions,
  required List<RuleAction> actions,
}) {
  final seen = <String>{};
  final ordered = <String>[];

  /// Ghi nhận một UUID hợp lệ vào danh sách union theo chữ thường.
  void pushDevice(String deviceId) {
    if (!isRuleContractUuid(deviceId)) return;
    final key = deviceId.toLowerCase();
    if (seen.add(key)) {
      ordered.add(key);
    }
  }

  switch (trigger) {
    case ThresholdTrigger(:final deviceId):
      pushDevice(deviceId);
    case ConnectivityTrigger(:final deviceId):
      pushDevice(deviceId);
    case ManualTrigger() ||
        ScheduleDailyTrigger() ||
        ScheduleWeeklyTrigger() ||
        ScheduleOnceTrigger():
      break;
  }

  /// Duyệt DFS cây điều kiện để thu thập thiết bị từ lá `VALUE` và `DEVICE_STATE`.
  void walkGroup(RuleConditionGroup group) {
    for (final child in group.children) {
      switch (child) {
        case RuleConditionGroup():
          walkGroup(child);
        case ValueConditionLeaf(:final deviceId):
          pushDevice(deviceId);
        case DeviceStateConditionLeaf(:final deviceId):
          pushDevice(deviceId);
        case TimeWindowConditionLeaf():
          break;
      }
    }
  }

  walkGroup(conditions);

  for (final action in actions) {
    if (action is SetValueAction) {
      pushDevice(action.deviceId);
    }
  }
  return ordered;
}

/// Tính tổng thời gian `WAIT` (giây) trên toàn bộ danh sách `actions`.
/// Input
/// Param: actions — danh sách hành động hiện hành.
/// Output: tổng số giây WAIT.
int computeTotalWaitSeconds(List<RuleAction> actions) {
  var total = 0;
  for (final action in actions) {
    if (action is WaitAction) {
      total += action.seconds;
    }
  }
  return total;
}

/// Kiểm tra toán tử có hợp lệ cho kiểu datastream đã pin (`STRING` luôn bị từ chối trong rule v1).
/// Input
/// Param: type — kiểu dữ liệu datastream (`NUMBER`, `BOOLEAN`, `ENUM`, `STRING`).
/// Param: op — toán tử so sánh.
/// Output: true nếu toán tử được phép dùng với kiểu dữ liệu đó.
bool isOperatorAllowedForStreamType(TemplateStreamType type, RuleOperator op) {
  if (type == TemplateStreamType.string) return false;
  if (op == RuleOperator.eq || op == RuleOperator.ne) return true;
  return type == TemplateStreamType.number;
}

/// Kiểm tra giá trị literal có khớp kiểu và miền (`min`/`max`/`enumValues`) của stream đã pin hay không.
/// Input
/// Param: stream — định nghĩa stream bất biến.
/// Param: value — literal cần kiểm.
/// Output: true nếu thuộc miền hợp lệ.
bool isValueValidForStream(PinnedTemplateStream stream, Object value) {
  if (!isValidRuleScalar(value)) return false;
  switch (stream.type) {
    case TemplateStreamType.number:
      if (value is! num) return false;
      if (stream.min != null &&
          compareCanonicalDecimals(value, stream.min!) == -1) {
        return false;
      }
      if (stream.max != null &&
          compareCanonicalDecimals(value, stream.max!) == 1) {
        return false;
      }
      return true;
    case TemplateStreamType.boolean:
      return value is bool;
    case TemplateStreamType.enumType:
      final members = stream.enumValues;
      if (members == null || members.isEmpty) return false;
      return members.any((member) => _sameRuleLiteral(member, value));
    case TemplateStreamType.string:
      return false;
  }
}

/// Ánh xạ quan hệ thứ tự `order` với toán tử `op`.
bool _evaluateOrderPredicate(int order, RuleOperator op) => switch (op) {
  RuleOperator.eq => order == 0,
  RuleOperator.ne => order != 0,
  RuleOperator.gt => order > 0,
  RuleOperator.gte => order >= 0,
  RuleOperator.lt => order < 0,
  RuleOperator.lte => order <= 0,
};

/// Kiểm tra hai điều kiện trigger và clear của `THRESHOLD` có tập giá trị thỏa không rỗng và rời nhau
/// trên miền stream đã pin (`FEAT-TN-023` §8.3, khớp 1-1 với `validation.rs:disjoint`).
/// Input
/// Param: stream — thông số datastream nếu đã nạp từ device catalog, hoặc null khi chưa hydrate.
/// Param: triggerOp — toán tử kích hoạt.
/// Param: triggerValue — ngưỡng kích hoạt.
/// Param: clearOp — toán tử re-arm (clear).
/// Param: clearValue — ngưỡng re-arm.
/// Output: true khi cả hai tập đều khả thi và không giao nhau.
bool validateThresholdDisjoint({
  required PinnedTemplateStream? stream,
  required RuleOperator triggerOp,
  required Object triggerValue,
  required RuleOperator clearOp,
  required Object clearValue,
}) {
  if (stream != null) {
    if (!isOperatorAllowedForStreamType(stream.type, triggerOp) ||
        !isOperatorAllowedForStreamType(stream.type, clearOp) ||
        !isValueValidForStream(stream, triggerValue) ||
        !isValueValidForStream(stream, clearValue)) {
      return false;
    }
  } else if (triggerValue.runtimeType != clearValue.runtimeType &&
      !(triggerValue is num && clearValue is num)) {
    return false;
  }

  final TemplateStreamType kind;
  if (stream != null) {
    kind = stream.type;
  } else if (triggerValue is num) {
    kind = TemplateStreamType.number;
  } else if (triggerValue is bool) {
    kind = TemplateStreamType.boolean;
  } else {
    kind = TemplateStreamType.enumType;
  }

  var anyLeft = false;
  var anyRight = false;
  var overlap = false;

  /// Ghi nhận điểm thử trên miền vào tập kiểm chứng rời nhau.
  void record(bool left, bool right) {
    if (left) anyLeft = true;
    if (right) anyRight = true;
    if (left && right) overlap = true;
  }

  if (kind == TemplateStreamType.number) {
    if (triggerValue is! num || clearValue is! num) return false;
    final order = compareCanonicalDecimals(triggerValue, clearValue);
    if (order == null) return false;
    final revOrder = -order;

    /// Kiểm tra từng phân vùng trục số theo quan hệ với hai mốc `triggerValue` và `clearValue`.
    void partition(int orderToLeft, int orderToRight) {
      record(
        _evaluateOrderPredicate(orderToLeft, triggerOp),
        _evaluateOrderPredicate(orderToRight, clearOp),
      );
    }

    // Thử tại đúng hai mốc và khoảng giữa (nếu khác nhau), rồi hai đầu mở nếu `min`/`max` cho phép.
    partition(0, order);
    partition(revOrder, 0);
    if (order != 0) {
      partition(revOrder, order);
    }
    final minBound = stream?.min;
    if (minBound == null ||
        (compareCanonicalDecimals(minBound, triggerValue) == -1 &&
            compareCanonicalDecimals(minBound, clearValue) == -1)) {
      partition(-1, -1);
    }
    final maxBound = stream?.max;
    if (maxBound == null ||
        (compareCanonicalDecimals(maxBound, triggerValue) == 1 &&
            compareCanonicalDecimals(maxBound, clearValue) == 1)) {
      partition(1, 1);
    }
  } else if (kind == TemplateStreamType.boolean) {
    for (final candidate in const [false, true]) {
      final leftMatch = (triggerOp == RuleOperator.eq) ==
          _sameRuleLiteral(candidate, triggerValue);
      final rightMatch = (clearOp == RuleOperator.eq) ==
          _sameRuleLiteral(candidate, clearValue);
      record(leftMatch, rightMatch);
    }
  } else if (kind == TemplateStreamType.enumType) {
    final members = stream?.enumValues;
    if (members != null && members.isNotEmpty) {
      for (final candidate in members) {
        final leftMatch = (triggerOp == RuleOperator.eq) ==
            _sameRuleLiteral(candidate, triggerValue);
        final rightMatch = (clearOp == RuleOperator.eq) ==
            _sameRuleLiteral(candidate, clearValue);
        record(leftMatch, rightMatch);
      }
    } else {
      // Khi chưa nạp enumValues, chỉ đảm bảo không cùng EQ cùng literal hoặc mâu thuẫn hiển nhiên.
      return !((triggerOp == RuleOperator.eq &&
          clearOp == RuleOperator.eq &&
          _sameRuleLiteral(triggerValue, clearValue)));
    }
  } else {
    return false;
  }

  return anyLeft && anyRight && !overlap;
}

/// Kiểm tra toàn bộ `RuleDraftContent` phía client trước khi gửi POST/PATCH (`FEAT-TN-023` §8.1–8.4).
/// Input
/// Param: candidate — cấu trúc bản nháp người dùng đang soạn.
/// Param: deviceSources — map metadata thiết bị đã tải vào catalog (chỉ kiểm binding khi có sẵn).
/// Output: danh sách lỗi `WorkspaceFieldError` theo thứ tự xác định (tối đa 50 lỗi).
List<WorkspaceFieldError> validateRuleDraftCandidate(
  RuleDraftContent candidate, {
  Map<String, PinnedRuleDeviceSource>? deviceSources,
}) {
  final errors = <WorkspaceFieldError>[];

  /// Thêm lỗi vào danh sách theo đúng giới hạn 50 lỗi của hợp đồng backend.
  void pushError(String path, String code) {
    if (errors.length < 50) {
      errors.add(WorkspaceFieldError(path: path, code: code));
    }
  }

  if (normalizeRuleName(candidate.name) == null) {
    pushError('/name', 'FORMAT');
  }
  if (candidate.schemaVersion != 1) {
    pushError('/schemaVersion', 'UNSUPPORTED_SCHEMA');
  }

  // Kiểm tra trigger theo từng biến thể v1.
  switch (candidate.trigger) {
    case ManualTrigger():
      break;
    case ConnectivityTrigger(:final deviceId):
      if (!isRuleContractUuid(deviceId)) {
        pushError('/trigger/deviceId', 'FORMAT');
      }
    case ThresholdTrigger(
      :final deviceId,
      :final stream,
      :final operator,
      :final value,
      :final clearOperator,
      :final clearValue,
      :final holdSeconds,
    ):
      if (!isRuleContractUuid(deviceId)) {
        pushError('/trigger/deviceId', 'FORMAT');
      }
      if (!_streamKeyRegex.hasMatch(stream)) {
        pushError('/trigger/stream', 'FORMAT');
      }
      if (holdSeconds < 0 || holdSeconds > maxRuleHoldSeconds) {
        pushError('/trigger/holdSeconds', 'RANGE');
      }
      if (!isValidRuleScalar(value) || !isValidRuleScalar(clearValue)) {
        pushError('/trigger/value', 'TYPED_VALUE');
      } else if (!_isOperatorAllowedForScalar(operator, value) ||
          !_isOperatorAllowedForScalar(clearOperator, clearValue)) {
        pushError('/trigger/value', 'TYPED_VALUE');
      }
    case ScheduleDailyTrigger(:final timezone, :final localTime):
      if (!isValidRuleTimezone(timezone)) {
        pushError('/trigger/timezone', 'TIMEZONE');
      }
      if (!isValidRuleHhMm(localTime)) {
        pushError('/trigger/localTime', 'INVALID_SCHEDULE');
      }
    case ScheduleWeeklyTrigger(
      :final timezone,
      :final localTime,
      :final weekdays,
    ):
      if (!isValidRuleTimezone(timezone)) {
        pushError('/trigger/timezone', 'TIMEZONE');
      }
      if (!isValidRuleHhMm(localTime)) {
        pushError('/trigger/localTime', 'INVALID_SCHEDULE');
      }
      if (!isValidRuleWeekdays(weekdays)) {
        pushError('/trigger/weekdays', 'INVALID_SCHEDULE');
      }
    case ScheduleOnceTrigger(:final timezone, :final localTime, :final date):
      if (!isValidRuleTimezone(timezone)) {
        pushError('/trigger/timezone', 'TIMEZONE');
      }
      if (!isValidRuleHhMm(localTime)) {
        pushError('/trigger/localTime', 'INVALID_SCHEDULE');
      }
      if (!isValidRuleIsoDate(date)) {
        pushError('/trigger/date', 'INVALID_SCHEDULE');
      }
  }

  // Duyệt cây điều kiện AND/OR (tối đa 2 tầng nhóm, tối đa 8 lá).
  var leafCount = 0;

  /// Duyệt DFS và kiểm hình dạng nhóm cùng từng lá điều kiện.
  void walkConditions(RuleConditionGroup group, String path, int depth) {
    if (depth > maxRuleConditionDepth) {
      pushError(path, 'GROUP_SHAPE');
      return;
    }
    if (group.children.isEmpty &&
        !(depth == 1 && group.op == RuleLogicalOp.and)) {
      pushError(path, 'GROUP_SHAPE');
      return;
    }
    for (var i = 0; i < group.children.length; i++) {
      final child = group.children[i];
      final childPath = '$path/children/$i';
      switch (child) {
        case RuleConditionGroup():
          walkConditions(child, childPath, depth + 1);
        case ValueConditionLeaf(
          :final deviceId,
          :final stream,
          :final operator,
          :final value,
        ):
          leafCount++;
          if (leafCount > maxRuleConditionLeaves) {
            pushError(childPath, 'LEAF_LIMIT');
            continue;
          }
          if (!isRuleContractUuid(deviceId)) {
            pushError('$childPath/deviceId', 'FORMAT');
          }
          if (!_streamKeyRegex.hasMatch(stream)) {
            pushError('$childPath/stream', 'FORMAT');
          }
          if (!isValidRuleScalar(value) ||
              !_isOperatorAllowedForScalar(operator, value)) {
            pushError('$childPath/value', 'TYPED_VALUE');
          }
        case DeviceStateConditionLeaf(:final deviceId):
          leafCount++;
          if (leafCount > maxRuleConditionLeaves) {
            pushError(childPath, 'LEAF_LIMIT');
            continue;
          }
          if (!isRuleContractUuid(deviceId)) {
            pushError('$childPath/deviceId', 'FORMAT');
          }
        case TimeWindowConditionLeaf(
          :final timezone,
          :final start,
          :final end,
          :final weekdays,
        ):
          leafCount++;
          if (leafCount > maxRuleConditionLeaves) {
            pushError(childPath, 'LEAF_LIMIT');
            continue;
          }
          if (!isValidRuleTimezone(timezone)) {
            pushError('$childPath/timezone', 'TIMEZONE');
          }
          if (!isValidRuleHhMm(start) ||
              !isValidRuleHhMm(end) ||
              start == end) {
            pushError(childPath, 'TIME_WINDOW');
          }
          if (!isValidRuleWeekdays(weekdays)) {
            pushError('$childPath/weekdays', 'TIME_WINDOW');
          }
      }
    }
  }

  walkConditions(candidate.conditions, '/conditions', 1);

  // Kiểm tra actions (1..5, UUID không trùng, tối đa 1 NOTIFY, WAIT 5..600s và tổng <= 600s).
  if (candidate.actions.isEmpty ||
      candidate.actions.length > maxRuleActions) {
    pushError('/actions', 'ACTION_COUNT');
  }
  final seenActionIds = <String>{};
  var totalWait = 0;
  var notifyCount = 0;
  for (var i = 0; i < candidate.actions.length; i++) {
    final action = candidate.actions[i];
    final actionPath = '/actions/$i';
    if (!isRuleContractUuid(action.id)) {
      pushError('$actionPath/id', 'FORMAT');
    } else if (!seenActionIds.add(action.id.toLowerCase())) {
      pushError('$actionPath/id', 'DUPLICATE_ID');
    }
    switch (action) {
      case SetValueAction(:final deviceId, :final stream, :final value):
        if (!isRuleContractUuid(deviceId)) {
          pushError('$actionPath/deviceId', 'FORMAT');
        }
        if (!_streamKeyRegex.hasMatch(stream)) {
          pushError('$actionPath/stream', 'FORMAT');
        }
        if (!isValidRuleScalar(value)) {
          pushError('$actionPath/value', 'TYPED_VALUE');
        }
      case WaitAction(:final seconds):
        if (seconds < minRuleWaitSeconds || seconds > maxRuleWaitSeconds) {
          pushError(actionPath, 'WAIT_RANGE');
        } else {
          totalWait += seconds;
          if (totalWait > maxRuleWaitTotalSeconds) {
            pushError(actionPath, 'WAIT_RANGE');
          }
        }
      case NotifyAction(:final message):
        notifyCount++;
        if (notifyCount > maxRuleNotifyActions) {
          pushError(actionPath, 'NOTIFY_COUNT');
        }
        if (!validateRuleNotifyMessage(message)) {
          pushError('$actionPath/message', 'MESSAGE_INVALID');
        }
    }
  }

  // Kiểm tra policy đủ 4 trường theo FEAT-TN-023 §8.3.
  if (candidate.policy.cooldownSeconds < minRuleCooldownSeconds ||
      candidate.policy.cooldownSeconds > maxRuleCooldownSeconds ||
      candidate.policy.executionDeadlineSeconds !=
          ruleExecutionDeadlineSeconds) {
    pushError('/policy', 'INVALID_POLICY');
  }

  // Kiểm tra giới hạn union tối đa 5 thiết bị duy nhất.
  final distinctDevices = collectDistinctRuleDeviceIds(
    trigger: candidate.trigger,
    conditions: candidate.conditions,
    actions: candidate.actions,
  );
  if (distinctDevices.length > maxRuleDevices) {
    pushError('/conditions', 'DEVICE_LIMIT');
  }

  // Kiểm tra capability/domain đối với thiết bị đã được nạp vào catalog.
  if (deviceSources != null && deviceSources.isNotEmpty) {
    /// Kiểm tra quyền và capability của một stream binding trên thiết bị đã nạp.
    PinnedTemplateStream? checkBinding(
      String path,
      String deviceId,
      String? streamKey, {
      required bool command,
      required bool deviceOnly,
    }) {
      final source =
          deviceSources[deviceId.toLowerCase()] ?? deviceSources[deviceId];
      if (source == null) return null;
      if (source.lifecycle == DeviceLifecycle.archived) {
        pushError(path, 'BINDING_UNAVAILABLE');
        return null;
      }
      if (deviceOnly || streamKey == null) return null;
      PinnedTemplateStream? stream;
      for (final item in source.streams) {
        if (item.key == streamKey) {
          stream = item;
          break;
        }
      }
      if (stream == null || stream.type == TemplateStreamType.string) {
        pushError(path, 'BINDING_UNAVAILABLE');
        return null;
      }
      if (!command && stream.direction == TemplateStreamDirection.write) {
        pushError(path, 'BINDING_UNAVAILABLE');
        return null;
      }
      if (command) {
        final hasSetValue = source.commands.any(
          (cmd) => cmd.type == 'SET_VALUE' && cmd.stream == streamKey,
        );
        if (stream.direction == TemplateStreamDirection.read || !hasSetValue) {
          pushError(path, 'BINDING_UNAVAILABLE');
          return null;
        }
      }
      return stream;
    }

    switch (candidate.trigger) {
      case ConnectivityTrigger(:final deviceId):
        checkBinding('/trigger', deviceId, null, command: false, deviceOnly: true);
      case ThresholdTrigger(
        :final deviceId,
        :final stream,
        :final operator,
        :final value,
        :final clearOperator,
        :final clearValue,
      ):
        final profile = checkBinding(
          '/trigger',
          deviceId,
          stream,
          command: false,
          deviceOnly: false,
        );
        if (profile != null &&
            !validateThresholdDisjoint(
              stream: profile,
              triggerOp: operator,
              triggerValue: value,
              clearOp: clearOperator,
              clearValue: clearValue,
            )) {
          pushError('/trigger/value', 'TYPED_VALUE');
        }
      case ManualTrigger() ||
          ScheduleDailyTrigger() ||
          ScheduleWeeklyTrigger() ||
          ScheduleOnceTrigger():
        break;
    }

    /// Duyệt lại cây điều kiện để kiểm capability/operator/value của từng lá binding.
    void checkConditionBindings(RuleConditionGroup group, String path) {
      for (var i = 0; i < group.children.length; i++) {
        final child = group.children[i];
        final childPath = '$path/children/$i';
        switch (child) {
          case RuleConditionGroup():
            checkConditionBindings(child, childPath);
          case DeviceStateConditionLeaf(:final deviceId):
            checkBinding(
              childPath,
              deviceId,
              null,
              command: false,
              deviceOnly: true,
            );
          case ValueConditionLeaf(
            :final deviceId,
            :final stream,
            :final operator,
            :final value,
          ):
            final profile = checkBinding(
              childPath,
              deviceId,
              stream,
              command: false,
              deviceOnly: false,
            );
            if (profile != null &&
                (!isOperatorAllowedForStreamType(profile.type, operator) ||
                    !isValueValidForStream(profile, value))) {
              pushError('$childPath/value', 'TYPED_VALUE');
            }
          case TimeWindowConditionLeaf():
            break;
        }
      }
    }

    checkConditionBindings(candidate.conditions, '/conditions');

    for (var i = 0; i < candidate.actions.length; i++) {
      final action = candidate.actions[i];
      if (action is SetValueAction) {
        final profile = checkBinding(
          '/actions/$i',
          action.deviceId,
          action.stream,
          command: true,
          deviceOnly: false,
        );
        if (profile != null && !isValueValidForStream(profile, action.value)) {
          pushError('/actions/$i/value', 'TYPED_VALUE');
        }
      }
    }
  }

  return List<WorkspaceFieldError>.unmodifiable(errors);
}

/// Kiểm tra sơ bộ toán tử khi chưa có schema stream đã pin (STRING luôn không hợp lệ).
bool _isOperatorAllowedForScalar(RuleOperator op, Object value) {
  if (value is String) return op == RuleOperator.eq || op == RuleOperator.ne;
  if (value is bool) return op == RuleOperator.eq || op == RuleOperator.ne;
  return true;
}

/// Chuẩn hóa và kiểm tra `RuleDraftContent` thành JSON body cho `POST /api/v1/rules`.
/// Input
/// Param: candidate — nội dung draft cần tạo mới.
/// Param: deviceSources — metadata thiết bị đã nạp trong catalog.
/// Output: JSON map sạch hợp lệ theo schema `Create`.
/// Errors: `WorkspaceFailure('VALIDATION_ERROR', status: 422 | 413)` nếu không hợp lệ hoặc vượt 64 KiB.
Map<String, Object?> buildRuleCreatePayload(
  RuleDraftContent candidate, {
  Map<String, PinnedRuleDeviceSource>? deviceSources,
}) {
  final fieldErrors = validateRuleDraftCandidate(
    candidate,
    deviceSources: deviceSources,
  );
  if (fieldErrors.isNotEmpty) {
    throw WorkspaceFailure(
      'VALIDATION_ERROR',
      status: 422,
      fieldErrors: fieldErrors,
    );
  }
  final normalizedName = normalizeRuleName(candidate.name)!;
  final payload = candidate.copyWith(name: normalizedName).toJson();
  if (utf8.encode(jsonEncode(payload)).length > maxRuleBodyBytes) {
    throw const WorkspaceFailure(
      'PAYLOAD_TOO_LARGE',
      status: 413,
      fieldErrors: [WorkspaceFieldError(path: '/', code: 'PAYLOAD_TOO_LARGE')],
    );
  }
  return payload;
}

/// Tính danh sách các top-level field thay đổi giữa `before` và `after` theo đúng thứ tự chuẩn
/// (`name`, `trigger`, `conditions`, `actions`, `policy`).
/// Input
/// Param: before — bản gốc trên server (`base`).
/// Param: after — bản làm việc hiện tại (`working`).
/// Output: danh sách `RuleDiffField` thay đổi theo thứ tự quy chuẩn.
List<RuleDiffField> computeChangedRuleFields(
  RuleDraftContent before,
  RuleDraftContent after,
) {
  final changed = <RuleDiffField>[];
  final beforeName = normalizeRuleName(before.name) ?? before.name;
  final afterName = normalizeRuleName(after.name) ?? after.name;
  if (beforeName != afterName) {
    changed.add(RuleDiffField.name);
  }
  if (!canonicalRuleJsonEqual(before.trigger.toJson(), after.trigger.toJson())) {
    changed.add(RuleDiffField.trigger);
  }
  if (!canonicalRuleJsonEqual(
    before.conditions.toJson(),
    after.conditions.toJson(),
  )) {
    changed.add(RuleDiffField.conditions);
  }
  if (!canonicalRuleJsonEqual(
    [for (final item in before.actions) item.toJson()],
    [for (final item in after.actions) item.toJson()],
  )) {
    changed.add(RuleDiffField.actions);
  }
  if (!canonicalRuleJsonEqual(before.policy.toJson(), after.policy.toJson())) {
    changed.add(RuleDiffField.policy);
  }
  return changed;
}

/// Tạo JSON body cho `PATCH /api/v1/rules/{id}/draft` chỉ gồm các top-level field thay đổi;
/// với lưu no-op hợp lệ khi nội dung không đổi, gửi `{ name }` không rỗng để giữ audit `noOp: true`.
/// Input
/// Param: base — bản server đang làm chuẩn so sánh.
/// Param: working — bản nháp người dùng muốn lưu.
/// Param: deviceSources — metadata thiết bị đã nạp.
/// Param: allowNoOp — cho phép gửi PATCH hợp lệ khi nội dung tương đương (mặc định true).
/// Output: JSON map hợp lệ cho `Patch`.
/// Errors: `WorkspaceFailure` mã 422/413 nếu candidate sai hoặc vượt 64 KiB.
Map<String, Object?> buildRulePatchPayload(
  RuleDraftContent base,
  RuleDraftContent working, {
  Map<String, PinnedRuleDeviceSource>? deviceSources,
  bool allowNoOp = true,
}) {
  final normalizedFull = buildRuleCreatePayload(
    working,
    deviceSources: deviceSources,
  );
  final normalizedName = wireType<String>(normalizedFull['name']);
  final normalizedWorking = working.copyWith(name: normalizedName);
  final changed = computeChangedRuleFields(base, normalizedWorking);
  if (changed.isEmpty) {
    if (!allowNoOp) {
      throw const WorkspaceFailure(
        'VALIDATION_ERROR',
        status: 422,
        fieldErrors: [WorkspaceFieldError(path: '/', code: 'EMPTY_PATCH')],
      );
    }
    return {'name': normalizedName};
  }
  final patch = <String, Object?>{};
  for (final field in changed) {
    switch (field) {
      case RuleDiffField.name:
        patch['name'] = normalizedFull['name'];
      case RuleDiffField.trigger:
        patch['trigger'] = normalizedFull['trigger'];
      case RuleDiffField.conditions:
        patch['conditions'] = normalizedFull['conditions'];
      case RuleDiffField.actions:
        patch['actions'] = normalizedFull['actions'];
      case RuleDiffField.policy:
        patch['policy'] = normalizedFull['policy'];
    }
  }
  if (utf8.encode(jsonEncode(patch)).length > maxRuleBodyBytes) {
    throw const WorkspaceFailure(
      'PAYLOAD_TOO_LARGE',
      status: 413,
      fieldErrors: [WorkspaceFieldError(path: '/', code: 'PAYLOAD_TOO_LARGE')],
    );
  }
  return patch;
}

const Set<String> _allowedRuleTopLevelKeys = {
  'name',
  'schemaVersion',
  'trigger',
  'conditions',
  'actions',
  'policy',
};

/// Kiểm tra payload Create/Patch chỉ chứa các top-level field trong allowlist schema v1 (cấm `revision`/`ownerId`).
/// Input
/// Param: payload — map JSON dự kiến gửi lên server.
/// Output: true khi không có field server-owned hoặc trường lạ.
bool hasOnlyAllowedRuleTopLevelKeys(Map<String, Object?> payload) =>
    payload.keys.every(_allowedRuleTopLevelKeys.contains);
