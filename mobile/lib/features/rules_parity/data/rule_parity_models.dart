import 'dart:convert';

import '../../batch3/data/batch3_http_transport.dart';
import '../../rules/data/rule_draft_models.dart';

/// Kết quả mô phỏng từng bước trong `DryRunResult` (`FEAT-TN-029` / `044` §8.3, không phải hardware SUCCEEDED).
enum DryRunActionOutcome {
  wouldAdmit('WOULD_ADMIT'),
  wouldSkip('WOULD_SKIP'),
  wouldWait('WOULD_WAIT'),
  wouldFail('WOULD_FAIL');

  const DryRunActionOutcome(this.wireValue);

  final String wireValue;

  /// Giải mã trạng thái bước mô phỏng từ server.
  static DryRunActionOutcome fromWire(Object? value) {
    for (final item in DryRunActionOutcome.values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_DRY_RUN_OUTCOME');
  }
}

/// Kết quả tiếp nhận `RunNow` (`POST /api/v1/rules/{id}/run`, `FEAT-TN-030` / `044` §8.3).
enum RuleRunNowStatus {
  admitted('ADMITTED'),
  skipped('SKIPPED');

  const RuleRunNowStatus(this.wireValue);

  final String wireValue;

  /// Giải mã trạng thái `ADMITTED|SKIPPED` từ 202 response.
  static RuleRunNowStatus fromWire(Object? value) {
    for (final item in RuleRunNowStatus.values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_RUN_NOW_STATUS');
  }
}

/// Trạng thái tổng thể của một lượt thực thi Rule (`FEAT-TN-035` / `044` §8.4).
enum RuleExecutionStatus {
  evaluating('EVALUATING'),
  noMatch('NO_MATCH'),
  partial('PARTIAL'),
  cancelled('CANCELLED'),
  running('RUNNING'),
  waiting('WAITING'),
  succeeded('SUCCEEDED'),
  failed('FAILED'),
  skipped('SKIPPED'),
  needsAttention('NEEDS_ATTENTION'),
  cancelledManualOverride('CANCELLED_MANUAL_OVERRIDE'),
  timedOutUnknown('TIMED_OUT_UNKNOWN');

  const RuleExecutionStatus(this.wireValue);

  final String wireValue;

  /// Giải mã trạng thái thực thi từ server.
  static RuleExecutionStatus fromWire(Object? value) {
    for (final item in RuleExecutionStatus.values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_EXECUTION_STATUS');
  }
}

final _dryRunTokenPattern = RegExp(r'^[A-Z][A-Z0-9_]{0,63}$');
final _dryRunInputHashPattern = RegExp(r'^[a-f0-9]{64}$');
final _dryRunConditionPathPattern = RegExp(
  r'^/conditions(?:/children/[0-7]){0,2}$',
);
final _dryRunStreamPattern = RegExp(r'^[a-z][a-z0-9_]{0,63}$');

/// Chất lượng mẫu đầu vào cho chế độ mô phỏng tổng hợp (`dry-run.v1.json`).
enum DryRunSampleQuality {
  good('GOOD'),
  serverTime('SERVER_TIME'),
  nullQuality('NULL');

  const DryRunSampleQuality(this.wireValue);
  final String wireValue;

  /// Giải mã chuỗi quality hợp đồng `GOOD|SERVER_TIME|NULL`.
  static DryRunSampleQuality fromWire(Object? value) {
    for (final item in values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_DRY_RUN_SAMPLE_QUALITY');
  }
}

/// Mốc thời gian tham chiếu của mẫu đầu vào (`DEVICE` hoặc `SERVER`).
enum DryRunSampleTimeBasis {
  device('DEVICE'),
  server('SERVER');

  const DryRunSampleTimeBasis(this.wireValue);
  final String wireValue;

  /// Giải mã chuỗi timeBasis `DEVICE|SERVER`.
  static DryRunSampleTimeBasis fromWire(Object? value) {
    for (final item in values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_DRY_RUN_SAMPLE_TIME_BASIS');
  }
}

/// Một mẫu telemetry tổng hợp dùng cho Dry-run (`SAMPLES`), tuân thủ `oneOf` của `dry-run.v1.json`.
final class DryRunSampleInput {
  /// Tạo mẫu kiểm thử tổng hợp cho một stream thiết bị cụ thể.
  /// Input
  /// Param: deviceId — UUID thiết bị nguồn.
  /// Param: stream — khóa stream chữ thường hợp lệ.
  /// Param: receivedAtUtc — UTC ISO-8601 khi server nhận mẫu (không được giảm giữa các mẫu).
  /// Param: observedAtUtc — UTC ISO-8601 từ thiết bị (bắt buộc non-null khi `quality == GOOD`).
  /// Param: quality — `GOOD`, `SERVER_TIME`, hoặc `NULL`.
  /// Param: timeBasis — `DEVICE` hoặc `SERVER`.
  /// Param: value — scalar (`num`, `bool`, `String`) hoặc `null` khi `quality == NULL`.
  const DryRunSampleInput({
    required this.deviceId,
    required this.stream,
    required this.receivedAtUtc,
    this.observedAtUtc,
    required this.quality,
    required this.timeBasis,
    this.value,
  });

  final String deviceId;
  final String stream;
  final String receivedAtUtc;
  final String? observedAtUtc;
  final DryRunSampleQuality quality;
  final DryRunSampleTimeBasis timeBasis;
  final Object? value;

  /// Chuyển mẫu thành object JSON chuẩn `dry-run.v1.json` sau khi kiểm ràng buộc `oneOf`.
  /// Output: map JSON sẵn sàng gửi lên `POST /api/v1/rules/{id}/dry-run`.
  /// Errors: `FormatException` nếu mẫu sai `oneOf` (ví dụ `NULL` nhưng khác null value hoặc `GOOD` thiếu `observedAt`).
  Map<String, Object?> toJson() {
    requireWireUuid(deviceId);
    if (stream.isEmpty || stream.length > 64) {
      throw const FormatException('INVALID_DRY_RUN_SAMPLE_STREAM');
    }
    requireWireUtc(receivedAtUtc);
    final obs = observedAtUtc;
    if (obs != null) {
      requireWireUtc(obs);
    }
    switch (quality) {
      case DryRunSampleQuality.good:
        if (timeBasis != DryRunSampleTimeBasis.device ||
            obs == null ||
            value == null) {
          throw const FormatException('INVALID_DRY_RUN_GOOD_SAMPLE');
        }
      case DryRunSampleQuality.serverTime:
        if (timeBasis != DryRunSampleTimeBasis.server || value == null) {
          throw const FormatException('INVALID_DRY_RUN_SERVER_TIME_SAMPLE');
        }
      case DryRunSampleQuality.nullQuality:
        if (value != null) {
          throw const FormatException('INVALID_DRY_RUN_NULL_SAMPLE');
        }
    }
    final val = value;
    if (val != null &&
        val is! bool &&
        val is! String &&
        !(val is num && val.isFinite)) {
      throw const FormatException('INVALID_DRY_RUN_SAMPLE_VALUE');
    }
    return {
      'deviceId': deviceId,
      'stream': stream,
      'receivedAt': receivedAtUtc,
      'observedAt': obs,
      'quality': quality.wireValue,
      'timeBasis': timeBasis.wireValue,
      'value': val,
    };
  }
}

/// Bộ kiểm biên cục bộ trước khi phát `POST /api/v1/rules/{id}/dry-run` (`FEAT-TN-029` §8.5).
/// Input
/// Param: samples — danh sách mẫu tổng hợp.
/// Output: chuỗi thông báo lỗi tiếng Việt hoặc null nếu hợp lệ (tối đa 1000 mẫu, `receivedAt` không giảm).
String? validateDryRunSamplesClient(List<DryRunSampleInput> samples) {
  if (samples.length > 1000) {
    return 'Tối đa 1000 mẫu đầu vào cho một lần chạy Dry-run.';
  }
  DateTime? prev;
  for (var i = 0; i < samples.length; i++) {
    final s = samples[i];
    try {
      s.toJson();
    } on FormatException catch (e) {
      return 'Mẫu #${i + 1} không hợp lệ (${e.message}).';
    }
    final current = DateTime.tryParse(s.receivedAtUtc);
    if (current == null) {
      return 'Mẫu #${i + 1} có timestamp receivedAt không hợp lệ.';
    }
    if (prev != null && current.isBefore(prev)) {
      return 'Thứ tự receivedAt tại mẫu #${i + 1} bị lùi thời gian (phải không giảm).';
    }
    prev = current;
  }
  return null;
}

/// Dựng body request hợp chuẩn `contracts/schemas/rule/dry-run.v1.json` (`draft` XOR `versionId`, `samples` XOR `liveSnapshot`).
/// Input
/// Param: draftBody — payload Create của draft (đã bao gồm thay đổi chưa lưu); null nếu test `versionId`.
/// Param: versionId — UUID phiên bản đã publish; null nếu test `draft`.
/// Param: liveSnapshot — true để dùng snapshot telemetry thực trên server.
/// Param: samples — danh sách mẫu tổng hợp; null khi `liveSnapshot == true`.
/// Param: simulatedClockUtc — đồng hồ mô phỏng tùy chọn theo chuẩn UTC `Z`.
/// Output: map JSON hợp lệ <= 64 KiB gửi tới endpoint dry-run.
/// Errors: `FormatException` nếu vi phạm XOR hoặc vượt quá 64 KiB.
Map<String, Object?> buildDryRunRequestBody({
  Map<String, Object?>? draftBody,
  String? versionId,
  bool liveSnapshot = false,
  List<DryRunSampleInput>? samples,
  String? simulatedClockUtc,
}) {
  if ((draftBody == null) == (versionId == null)) {
    throw const FormatException('DRY_RUN_REQUIRES_DRAFT_XOR_VERSION');
  }
  if (liveSnapshot == (samples != null)) {
    throw const FormatException('DRY_RUN_REQUIRES_LIVE_XOR_SAMPLES');
  }
  final map = <String, Object?>{};
  if (draftBody != null) {
    map['draft'] = draftBody;
  } else {
    map['versionId'] = requireWireUuid(versionId);
  }
  if (liveSnapshot) {
    map['liveSnapshot'] = true;
  } else {
    final err = validateDryRunSamplesClient(samples!);
    if (err != null) {
      throw FormatException(err);
    }
    map['samples'] = [for (final sample in samples) sample.toJson()];
  }
  if (simulatedClockUtc != null && simulatedClockUtc.isNotEmpty) {
    map['simulatedClock'] = requireWireUtc(simulatedClockUtc);
  }
  final encodedBytes = utf8.encode(jsonEncode(map)).length;
  if (encodedBytes > maxRuleBodyBytes) {
    throw const FormatException('DRY_RUN_BODY_TOO_LARGE');
  }
  return map;
}

/// Nguồn dữ liệu đã đánh giá trong phản hồi Dry-run (`DRAFT` hoặc `PUBLISHED`).
sealed class DryRunSourceDto {
  const DryRunSourceDto({required this.kind, required this.ruleId});

  final String kind;
  final String ruleId;

  /// Giải mã khối `source` trong `dry-run.v1.json`.
  factory DryRunSourceDto.fromJson(Object? value) {
    final raw = requireClosedJsonObject(
      value,
      requiredKeys: const {'kind', 'ruleId'},
      optionalKeys: const {'revision', 'versionId'},
    );
    final kind = raw['kind'];
    final ruleId = requireWireUuid(raw['ruleId']);
    if (kind == 'DRAFT' &&
        raw.containsKey('revision') &&
        !raw.containsKey('versionId')) {
      return DryRunDraftSourceDto(
        ruleId: ruleId,
        revision: requireWireInt(raw['revision'], min: 1),
      );
    }
    if (kind == 'PUBLISHED' &&
        raw.containsKey('versionId') &&
        !raw.containsKey('revision')) {
      return DryRunPublishedSourceDto(
        ruleId: ruleId,
        versionId: requireWireUuid(raw['versionId']),
      );
    }
    throw const FormatException('INVALID_DRY_RUN_SOURCE');
  }
}

/// Nguồn mô phỏng từ bản nháp `DRAFT` gắn đúng `revision` CAS.
final class DryRunDraftSourceDto extends DryRunSourceDto {
  const DryRunDraftSourceDto({required super.ruleId, required this.revision})
    : super(kind: 'DRAFT');

  final int revision;
}

/// Nguồn mô phỏng từ phiên bản `PUBLISHED` bất biến (`versionId`).
final class DryRunPublishedSourceDto extends DryRunSourceDto {
  const DryRunPublishedSourceDto({
    required super.ruleId,
    required this.versionId,
  }) : super(kind: 'PUBLISHED');

  final String versionId;
}

/// Điểm dữ liệu nguồn thực tế được giữ tham chiếu trong `input.pointRefs` khi chạy `LIVE_SNAPSHOT`.
final class DryRunPointRefDto {
  const DryRunPointRefDto({
    required this.deviceId,
    required this.stream,
    required this.envelopeId,
    required this.pointIndex,
    required this.receivedAtUtc,
  });

  final String deviceId;
  final String stream;
  final String envelopeId;
  final int pointIndex;
  final String receivedAtUtc;

  /// Giải mã một phần tử trong `input.pointRefs`.
  factory DryRunPointRefDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'deviceId',
        'stream',
        'envelopeId',
        'pointIndex',
        'receivedAt',
      },
    );
    final stream = map['stream'];
    if (stream is! String || stream.isEmpty) {
      throw const FormatException('INVALID_POINT_REF_STREAM');
    }
    return DryRunPointRefDto(
      deviceId: requireWireUuid(map['deviceId']),
      stream: stream,
      envelopeId: requireWireUuid(map['envelopeId']),
      pointIndex: requireWireInt(map['pointIndex'], min: 0, max: 9),
      receivedAtUtc: requireWireUtc(map['receivedAt']),
    );
  }
}

/// Tóm tắt đầu vào của lần chạy Dry-run (`SAMPLES` hoặc `LIVE_SNAPSHOT`) kèm `inputHash` tái lập.
final class DryRunInputDto {
  const DryRunInputDto({
    required this.mode,
    required this.snapshotAtUtc,
    required this.inputHash,
    required this.sampleCount,
    required this.pointRefs,
  });

  final String mode;
  final String snapshotAtUtc;
  final String inputHash;
  final int sampleCount;
  final List<DryRunPointRefDto> pointRefs;

  /// Giải mã khối `input` trong `dry-run.v1.json`.
  factory DryRunInputDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'mode',
        'snapshotAt',
        'inputHash',
        'sampleCount',
        'pointRefs',
      },
    );
    final mode = map['mode'];
    if (mode != 'SAMPLES' && mode != 'LIVE_SNAPSHOT') {
      throw const FormatException('INVALID_DRY_RUN_INPUT_MODE');
    }
    final hash = map['inputHash'];
    if (hash is! String || !_dryRunInputHashPattern.hasMatch(hash)) {
      throw const FormatException('INVALID_DRY_RUN_INPUT_HASH');
    }
    final rawRefs = map['pointRefs'];
    if (rawRefs is! List<Object?> || rawRefs.length > 1000) {
      throw const FormatException('INVALID_DRY_RUN_POINT_REFS');
    }
    return DryRunInputDto(
      mode: mode as String,
      snapshotAtUtc: requireWireUtc(map['snapshotAt']),
      inputHash: hash,
      sampleCount: requireWireInt(map['sampleCount'], min: 0, max: 1000),
      pointRefs: List<DryRunPointRefDto>.unmodifiable(
        rawRefs.map(DryRunPointRefDto.fromJson),
      ),
    );
  }
}

/// Giá trị chân lý 3 trạng thái của điều kiện (`TRUE|FALSE|UNKNOWN`).
enum ConditionTruth {
  trueTruth('TRUE'),
  falseTruth('FALSE'),
  unknown('UNKNOWN');

  const ConditionTruth(this.wireValue);
  final String wireValue;

  /// Giải mã chuỗi `TRUE|FALSE|UNKNOWN`.
  static ConditionTruth fromWire(Object? value) {
    for (final item in values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_CONDITION_TRUTH');
  }
}

/// Loại nút trong cây `conditionTrace` theo `condition-trace.v1.json`.
enum ConditionTraceNodeKind {
  and('AND'),
  or('OR'),
  value('VALUE'),
  deviceState('DEVICE_STATE'),
  timeWindow('TIME_WINDOW');

  const ConditionTraceNodeKind(this.wireValue);
  final String wireValue;

  /// Giải mã loại nút `conditionTrace`.
  static ConditionTraceNodeKind fromWire(Object? value) {
    for (final item in values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_CONDITION_NODE_KIND');
  }
}

/// Khóa tham chiếu đầu vào của một nút lá `conditionTrace` (không chứa giá trị mẫu thô).
final class ConditionTraceInputRefDto {
  const ConditionTraceInputRefDto({
    required this.kind,
    this.deviceId,
    this.stream,
    this.timezone,
  });

  final String kind;
  final String? deviceId;
  final String? stream;
  final String? timezone;

  /// Giải mã `inputRef` theo `condition-trace.v1.json`.
  factory ConditionTraceInputRefDto.fromJson(
    Object? value,
    ConditionTraceNodeKind nodeKind,
  ) {
    if (nodeKind == ConditionTraceNodeKind.value) {
      final map = requireClosedJsonObject(
        value,
        requiredKeys: const {'kind', 'deviceId', 'stream'},
      );
      final stream = map['stream'];
      if (map['kind'] != 'STREAM' ||
          stream is! String ||
          !_dryRunStreamPattern.hasMatch(stream)) {
        throw const FormatException('INVALID_TRACE_STREAM_REF');
      }
      return ConditionTraceInputRefDto(
        kind: 'STREAM',
        deviceId: requireWireUuid(map['deviceId']),
        stream: stream,
      );
    }
    if (nodeKind == ConditionTraceNodeKind.deviceState) {
      final map = requireClosedJsonObject(
        value,
        requiredKeys: const {'kind', 'deviceId'},
      );
      if (map['kind'] != 'DEVICE') {
        throw const FormatException('INVALID_TRACE_DEVICE_REF');
      }
      return ConditionTraceInputRefDto(
        kind: 'DEVICE',
        deviceId: requireWireUuid(map['deviceId']),
      );
    }
    if (nodeKind == ConditionTraceNodeKind.timeWindow) {
      final map = requireClosedJsonObject(
        value,
        requiredKeys: const {'kind', 'timezone'},
      );
      final tz = map['timezone'];
      if (map['kind'] != 'TIMEZONE' || tz is! String || tz.isEmpty) {
        throw const FormatException('INVALID_TRACE_TIMEZONE_REF');
      }
      return ConditionTraceInputRefDto(kind: 'TIMEZONE', timezone: tz);
    }
    throw const FormatException('UNEXPECTED_INPUT_REF');
  }
}

/// Một nút DFS pre-order trong `ConditionTrace` (`condition-trace.v1.json`).
final class ConditionTraceNodeDto {
  const ConditionTraceNodeDto({
    required this.path,
    required this.kind,
    required this.truth,
    required this.reasonCode,
    this.inputRef,
  });

  final String path;
  final ConditionTraceNodeKind kind;
  final ConditionTruth truth;
  final String reasonCode;
  final ConditionTraceInputRefDto? inputRef;

  static const _allowedAndReasons = {
    'AND_FALSE',
    'AND_TRUE',
    'AND_UNKNOWN',
    'EMPTY_CONDITIONS_TRUE',
  };
  static const _allowedOrReasons = {'OR_FALSE', 'OR_TRUE', 'OR_UNKNOWN'};
  static const _allowedValueReasons = {
    'COMPARISON_TRUE',
    'COMPARISON_FALSE',
    'MISSING',
    'NULL_VALUE',
    'CLOCK_UNSYNCED',
    'NOT_RULE_ELIGIBLE',
    'FUTURE_TIMESTAMP',
    'STALE',
  };
  static const _allowedDeviceStateReasons = {
    'COMPARISON_TRUE',
    'COMPARISON_FALSE',
    'PRESENCE_UNKNOWN',
  };
  static const _allowedTimeWindowReasons = {'WINDOW_INSIDE', 'WINDOW_OUTSIDE'};

  /// Giải mã nút DFS và kiểm chặt allowlist `reasonCode` theo loại nút.
  factory ConditionTraceNodeDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'path', 'kind', 'truth', 'reasonCode'},
      optionalKeys: const {'inputRef'},
    );
    final path = map['path'];
    if (path is! String || !_dryRunConditionPathPattern.hasMatch(path)) {
      throw const FormatException('INVALID_CONDITION_TRACE_PATH');
    }
    final kind = ConditionTraceNodeKind.fromWire(map['kind']);
    final truth = ConditionTruth.fromWire(map['truth']);
    final reasonCode = map['reasonCode'];
    if (reasonCode is! String) {
      throw const FormatException('INVALID_CONDITION_REASON_CODE');
    }
    final allowed = switch (kind) {
      ConditionTraceNodeKind.and => _allowedAndReasons.contains(reasonCode),
      ConditionTraceNodeKind.or => _allowedOrReasons.contains(reasonCode),
      ConditionTraceNodeKind.value => _allowedValueReasons.contains(reasonCode),
      ConditionTraceNodeKind.deviceState => _allowedDeviceStateReasons.contains(
        reasonCode,
      ),
      ConditionTraceNodeKind.timeWindow => _allowedTimeWindowReasons.contains(
        reasonCode,
      ),
    };
    if (!allowed) {
      throw const FormatException('INVALID_CONDITION_REASON_FOR_KIND');
    }
    final hasRef = map.containsKey('inputRef');
    final needsRef =
        kind == ConditionTraceNodeKind.value ||
        kind == ConditionTraceNodeKind.deviceState ||
        kind == ConditionTraceNodeKind.timeWindow;
    if (hasRef != needsRef) {
      throw const FormatException('INVALID_CONDITION_INPUT_REF_PRESENCE');
    }
    return ConditionTraceNodeDto(
      path: path,
      kind: kind,
      truth: truth,
      reasonCode: reasonCode,
      inputRef: needsRef
          ? ConditionTraceInputRefDto.fromJson(map['inputRef'], kind)
          : null,
    );
  }
}

/// Cây đánh giá điều kiện `FEAT-TN-024` (`contracts/schemas/rule/condition-trace.v1.json`).
final class ConditionTraceDto {
  const ConditionTraceDto({
    required this.traceVersion,
    required this.evaluationAtUtc,
    required this.rootTruth,
    required this.nodes,
  });

  final int traceVersion;
  final String evaluationAtUtc;
  final ConditionTruth rootTruth;
  final List<ConditionTraceNodeDto> nodes;

  /// Giải mã object `conditionTrace` gồm tối thiểu 1 nút gốc và tối đa 17 nút DFS.
  factory ConditionTraceDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'traceVersion',
        'evaluationAt',
        'rootTruth',
        'nodes',
      },
    );
    if (map['traceVersion'] != 1) {
      throw const FormatException('INVALID_TRACE_VERSION');
    }
    final rawNodes = map['nodes'];
    if (rawNodes is! List<Object?> ||
        rawNodes.isEmpty ||
        rawNodes.length > 17) {
      throw const FormatException('INVALID_CONDITION_TRACE_NODES');
    }
    return ConditionTraceDto(
      traceVersion: 1,
      evaluationAtUtc: requireWireUtc(map['evaluationAt']),
      rootTruth: ConditionTruth.fromWire(map['rootTruth']),
      nodes: List<ConditionTraceNodeDto>.unmodifiable(
        rawNodes.map(ConditionTraceNodeDto.fromJson),
      ),
    );
  }
}

/// Kết quả đánh giá điều kiện kích hoạt trigger khi chạy Dry-run.
enum DryRunTriggerOutcome {
  eligible('ELIGIBLE'),
  ineligible('INELIGIBLE'),
  unknown('UNKNOWN');

  const DryRunTriggerOutcome(this.wireValue);
  final String wireValue;

  /// Giải mã trạng thái trigger `ELIGIBLE|INELIGIBLE|UNKNOWN`.
  static DryRunTriggerOutcome fromWire(Object? value) {
    for (final item in values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_DRY_RUN_TRIGGER_OUTCOME');
  }
}

/// Vết đánh giá trigger của Dry-run (`triggerTrace`).
final class DryRunTriggerTraceDto {
  const DryRunTriggerTraceDto({
    required this.type,
    required this.outcome,
    required this.reasonCode,
  });

  final String type;
  final DryRunTriggerOutcome outcome;
  final String reasonCode;

  /// Giải mã `triggerTrace` trong `dry-run.v1.json`.
  factory DryRunTriggerTraceDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'type', 'outcome', 'reasonCode'},
    );
    final type = map['type'];
    if (type != 'MANUAL' &&
        type != 'THRESHOLD' &&
        type != 'SCHEDULE' &&
        type != 'CONNECTIVITY') {
      throw const FormatException('INVALID_DRY_RUN_TRIGGER_TYPE');
    }
    final reasonCode = map['reasonCode'];
    if (reasonCode is! String || !_dryRunTokenPattern.hasMatch(reasonCode)) {
      throw const FormatException('INVALID_DRY_RUN_TRIGGER_REASON');
    }
    return DryRunTriggerTraceDto(
      type: type as String,
      outcome: DryRunTriggerOutcome.fromWire(map['outcome']),
      reasonCode: reasonCode,
    );
  }
}

/// Mức độ cảnh báo trả về trong Dry-run (`INFO` hoặc `WARNING`).
enum DryRunWarningSeverity {
  info('INFO'),
  warning('WARNING');

  const DryRunWarningSeverity(this.wireValue);
  final String wireValue;

  /// Giải mã `INFO|WARNING`.
  static DryRunWarningSeverity fromWire(Object? value) {
    for (final item in values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_DRY_RUN_WARNING_SEVERITY');
  }
}

/// Một cảnh báo mô phỏng có cấu trúc trong `warnings` của Dry-run.
final class DryRunWarningDto {
  const DryRunWarningDto({
    required this.code,
    required this.severity,
    required this.messageKey,
  });

  final String code;
  final DryRunWarningSeverity severity;
  final String messageKey;

  /// Giải mã phần tử `warnings[i]` từ `dry-run.v1.json`.
  factory DryRunWarningDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'code', 'severity', 'messageKey'},
    );
    final code = map['code'];
    final messageKey = map['messageKey'];
    if (code is! String || !_dryRunTokenPattern.hasMatch(code)) {
      throw const FormatException('INVALID_DRY_RUN_WARNING_CODE');
    }
    if (messageKey is! String ||
        messageKey.isEmpty ||
        messageKey.length > 128) {
      throw const FormatException('INVALID_DRY_RUN_WARNING_MESSAGE_KEY');
    }
    return DryRunWarningDto(
      code: code,
      severity: DryRunWarningSeverity.fromWire(map['severity']),
      messageKey: messageKey,
    );
  }
}

/// Một bước trong dòng thời gian mô phỏng Dry-run (`dry-run.v1.json` `ActionStep`, zero side effects).
final class DryRunActionStepDto {
  /// Giữ thông tin bước mô phỏng kèm thời điểm dự kiến `plannedAt` và `waitUntil` nếu là `WOULD_WAIT`.
  const DryRunActionStepDto({
    required this.index,
    required this.type,
    required this.plannedAtUtc,
    required this.predictedOutcome,
    required this.reasonCode,
    this.waitUntilUtc,
  });

  final int index;
  final String type;
  final String plannedAtUtc;
  final DryRunActionOutcome predictedOutcome;
  final String reasonCode;
  final String? waitUntilUtc;

  /// Giải mã một bước `ActionStep` từ JSON `dry-run.v1.json`, kiểm chặt ràng buộc `WAIT + WOULD_WAIT` <-> `waitUntil`.
  factory DryRunActionStepDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'index',
        'type',
        'plannedAt',
        'predictedOutcome',
        'reasonCode',
      },
      optionalKeys: const {'waitUntil'},
    );
    final actionType = map['type'];
    if (actionType != 'SET_VALUE' &&
        actionType != 'WAIT' &&
        actionType != 'NOTIFY') {
      throw const FormatException('INVALID_DRY_RUN_ACTION_TYPE');
    }
    final outcome = DryRunActionOutcome.fromWire(map['predictedOutcome']);
    final reasonCode = map['reasonCode'];
    if (reasonCode is! String || !_dryRunTokenPattern.hasMatch(reasonCode)) {
      throw const FormatException('INVALID_DRY_RUN_REASON');
    }
    final rawWait = map['waitUntil'];
    final hasWait = map.containsKey('waitUntil');
    if (actionType == 'WAIT' && outcome == DryRunActionOutcome.wouldWait) {
      if (!hasWait || rawWait == null) {
        throw const FormatException('DRY_RUN_WOULD_WAIT_REQUIRES_WAIT_UNTIL');
      }
    } else if (hasWait) {
      throw const FormatException('DRY_RUN_UNEXPECTED_WAIT_UNTIL');
    }
    return DryRunActionStepDto(
      index: requireWireInt(map['index'], min: 0, max: 4),
      type: actionType as String,
      plannedAtUtc: requireWireUtc(map['plannedAt']),
      predictedOutcome: outcome,
      reasonCode: reasonCode,
      waitUntilUtc: rawWait == null ? null : requireWireUtc(rawWait),
    );
  }
}

/// Kết quả mô phỏng Dry-run (`FEAT-TN-029`, khớp `contracts/schemas/rule/dry-run.v1.json`), luôn có `simulation == true`.
final class DryRunResultDto {
  /// Khởi tạo kết quả mô phỏng đầy đủ gắn `source`, `input`, `conditionTrace`, `triggerTrace`, `actionTimeline`, `warnings`.
  const DryRunResultDto({
    required this.schemaVersion,
    required this.traceVersion,
    required this.simulation,
    required this.workspaceId,
    required this.source,
    required this.input,
    required this.conditionTrace,
    required this.triggerTrace,
    required this.actionTimeline,
    required this.warnings,
    required this.evaluatedAtUtc,
  });

  final int schemaVersion;
  final int traceVersion;
  final bool simulation;
  final String workspaceId;
  final DryRunSourceDto source;
  final DryRunInputDto input;
  final ConditionTraceDto conditionTrace;
  final DryRunTriggerTraceDto triggerTrace;
  final List<DryRunActionStepDto> actionTimeline;
  final List<DryRunWarningDto> warnings;
  final String evaluatedAtUtc;

  /// Output: UUID rule mục tiêu từ `source.ruleId`.
  String get ruleId => source.ruleId;

  /// Giải mã phản hồi dry-run hợp chuẩn `dry-run.v1.json`; bắt buộc `simulation == true` và `schemaVersion == 1`.
  factory DryRunResultDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'schemaVersion',
        'traceVersion',
        'simulation',
        'workspaceId',
        'source',
        'input',
        'conditionTrace',
        'triggerTrace',
        'actionTimeline',
        'warnings',
        'evaluatedAt',
      },
    );
    if (map['schemaVersion'] != 1 || map['traceVersion'] != 1) {
      throw const FormatException('INVALID_DRY_RUN_SCHEMA_VERSION');
    }
    if (map['simulation'] != true) {
      throw const FormatException('DRY_RUN_MUST_BE_SIMULATION');
    }
    final rawTimeline = map['actionTimeline'];
    final rawWarnings = map['warnings'];
    if (rawTimeline is! List<Object?> ||
        rawTimeline.length > 5 ||
        rawWarnings is! List<Object?> ||
        rawWarnings.length > 32) {
      throw const FormatException('INVALID_DRY_RUN_COLLECTIONS');
    }
    return DryRunResultDto(
      schemaVersion: 1,
      traceVersion: 1,
      simulation: true,
      workspaceId: requireWireUuid(map['workspaceId']),
      source: DryRunSourceDto.fromJson(map['source']),
      input: DryRunInputDto.fromJson(map['input']),
      conditionTrace: ConditionTraceDto.fromJson(map['conditionTrace']),
      triggerTrace: DryRunTriggerTraceDto.fromJson(map['triggerTrace']),
      actionTimeline: List<DryRunActionStepDto>.unmodifiable(
        rawTimeline.map(DryRunActionStepDto.fromJson),
      ),
      warnings: List<DryRunWarningDto>.unmodifiable(
        rawWarnings.map(DryRunWarningDto.fromJson),
      ),
      evaluatedAtUtc: requireWireUtc(map['evaluatedAt']),
    );
  }
}

/// Tóm tắt trạng thái và con trỏ version của Rule sau các thao tác vòng đời (`publish`, `enable`, `disable`, `archive`).
final class RuleLifecycleSummaryDto {
  /// Khởi tạo snapshot metadata vòng đời gắn chặt `status`, `publishedVersionId`, `activeVersionId`, `revision`, `draftRevision`.
  const RuleLifecycleSummaryDto({
    required this.id,
    required this.workspaceId,
    required this.ownerId,
    required this.name,
    required this.status,
    required this.publishedVersionId,
    required this.activeVersionId,
    required this.nextRunAtUtc,
    required this.revision,
    required this.draftRevision,
    required this.createdAtUtc,
    required this.updatedAtUtc,
  });

  final String id;
  final String workspaceId;
  final String ownerId;
  final String name;
  final RuleStatus status;
  final String? publishedVersionId;
  final String? activeVersionId;
  final String? nextRunAtUtc;
  final int revision;
  final int draftRevision;
  final String createdAtUtc;
  final String updatedAtUtc;

  /// Giải mã phản hồi Rule summary (`POST /rules/{id}/publish`, `enable`, `disable`, `archive`).
  factory RuleLifecycleSummaryDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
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
      },
    );
    final name = map['name'];
    if (name is! String || name.isEmpty || name.runes.length > 100) {
      throw const FormatException('INVALID_RULE_LIFECYCLE_NAME');
    }
    final pub = map['publishedVersionId'];
    final active = map['activeVersionId'];
    final nextRun = map['nextRunAt'];
    return RuleLifecycleSummaryDto(
      id: requireWireUuid(map['id']),
      workspaceId: requireWireUuid(map['workspaceId']),
      ownerId: requireWireUuid(map['ownerId']),
      name: name,
      status: RuleStatus.fromWire(map['status']),
      publishedVersionId: pub == null ? null : requireWireUuid(pub),
      activeVersionId: active == null ? null : requireWireUuid(active),
      nextRunAtUtc: nextRun == null ? null : requireWireUtc(nextRun),
      revision: requireWireInt(map['revision'], min: 1),
      draftRevision: requireWireInt(map['draftRevision'], min: 1),
      createdAtUtc: requireWireUtc(map['createdAt']),
      updatedAtUtc: requireWireUtc(map['updatedAt']),
    );
  }
}

/// Khung invalidation WebSocket `config.updated` cho `resourceType == RULE` (v1/v2 đều chỉ giữ refetch shape, không lộ lifecycle/correlation).
final class RuleRealtimeInvalidationFrame {
  /// Khởi tạo sự kiện invalidation để kích hoạt refetch HTTP theo đúng owner/workspace.
  const RuleRealtimeInvalidationFrame({
    required this.eventId,
    required this.workspaceId,
    required this.resourceId,
    required this.revision,
    required this.occurredAtUtc,
  });

  final String eventId;
  final String workspaceId;
  final String resourceId;
  final int revision;
  final String occurredAtUtc;

  /// Giải mã khung `config.updated` dành cho `RULE` theo `draft-write-effects.v1.json`; từ chối mọi trường rò rỉ.
  /// Input
  /// Param: value — payload JSON nhận từ kênh realtime đã xác thực.
  /// Output: `RuleRealtimeInvalidationFrame` hoặc throws `FormatException`.
  factory RuleRealtimeInvalidationFrame.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'eventId',
        'type',
        'workspaceId',
        'resourceId',
        'revision',
        'occurredAt',
        'data',
      },
    );
    if (map['type'] != 'config.updated') {
      throw const FormatException('INVALID_RULE_WS_EVENT_TYPE');
    }
    final data = requireClosedJsonObject(
      map['data'],
      requiredKeys: const {'resourceType', 'changeKind'},
    );
    if (data['resourceType'] != 'RULE' || data['changeKind'] != 'UPDATED') {
      throw const FormatException('INVALID_RULE_WS_EVENT_DATA');
    }
    return RuleRealtimeInvalidationFrame(
      eventId: requireWireUuid(map['eventId']),
      workspaceId: requireWireUuid(map['workspaceId']),
      resourceId: requireWireUuid(map['resourceId']),
      revision: requireWireInt(map['revision'], min: 1),
      occurredAtUtc: requireWireUtc(map['occurredAt']),
    );
  }
}

/// Phản hồi `202` khi thực thi thật `RunNow` (`POST /api/v1/rules/{id}/run`).
/// Lưu ý: `SKIPPED` có thể không có `executionId` (`FEAT-TN-044` §8.3, `RC-WIZARD-008`).
final class RuleRunNowAdmissionDto {
  /// Giữ trạng thái admission (`ADMITTED|SKIPPED`), `versionId` đã pin và `executionId` nếu có.
  const RuleRunNowAdmissionDto({
    required this.status,
    required this.versionId,
    this.executionId,
    this.triggerId,
    this.reasonCode,
  });

  final RuleRunNowStatus status;
  final String versionId;
  final String? executionId;
  final String? triggerId;
  final String? reasonCode;

  /// Giải mã phản hồi RunNow `202`.
  factory RuleRunNowAdmissionDto.fromJson(
    Object? value, {
    String? requestedVersionId,
  }) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'status'},
      optionalKeys: const {
        'executionId',
        'triggerId',
        'versionId',
        'reasonCode',
        'correlationId',
      },
    );
    final status = RuleRunNowStatus.fromWire(map['status']);
    final rawExecId = map['executionId'];
    final executionId = rawExecId == null ? null : requireWireUuid(rawExecId);
    if (status == RuleRunNowStatus.admitted && executionId == null) {
      throw const FormatException('ADMITTED_RUN_REQUIRES_EXECUTION_ID');
    }
    final rawTrigger = map['triggerId'];
    final rawReason = map['reasonCode'];
    if (rawReason != null && rawReason is! String) {
      throw const FormatException('INVALID_RUN_NOW_REASON');
    }
    if (map['correlationId'] != null) requireWireUuid(map['correlationId']);
    final version = requireWireUuid(
      map['versionId'] ??
          (status == RuleRunNowStatus.skipped ? requestedVersionId : null),
    );
    if (requestedVersionId != null &&
        version != requestedVersionId.toLowerCase()) {
      throw const FormatException('INVALID_RUN_NOW_VERSION');
    }
    return RuleRunNowAdmissionDto(
      status: status,
      versionId: version,
      executionId: executionId,
      triggerId: rawTrigger == null ? null : _executionText(rawTrigger),
      reasonCode: rawReason as String?,
    );
  }
}

/// Một bước hành động trong `ExecutionDetailDTO` (`FEAT-TN-035` / `044` §8.4).
final class ExecutionActionStepDto {
  /// Khởi tạo thông tin bước thực thi, bao gồm `WAIT dueAt`, `CANCELLED_MANUAL_OVERRIDE` và late evidence.
  const ExecutionActionStepDto({
    required this.stepIndex,
    required this.actionType,
    required this.status,
    this.targetDeviceId,
    this.dueAtUtc,
    this.terminalReason,
    this.lateEvidence,
    this.commandId,
    this.resultCode,
    this.startedAtUtc,
    this.completedAtUtc,
  });

  final int stepIndex;
  final String actionType;
  final String status;
  final String? targetDeviceId;
  final String? dueAtUtc;
  final String? terminalReason;
  final String? lateEvidence;
  final String? commandId;
  final String? resultCode;
  final String? startedAtUtc;
  final String? completedAtUtc;

  /// Output: true khi bước bị hủy do điều khiển thủ công ưu tiên (`FEAT-TN-033` / `044` §8.4).
  bool get isCancelledByManualOverride =>
      status == 'CANCELLED_MANUAL_OVERRIDE' ||
      terminalReason == 'CANCELLED_MANUAL_OVERRIDE';

  /// Giải mã một bước thực thi từ JSON.
  factory ExecutionActionStepDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'stepIndex', 'actionType', 'status'},
      optionalKeys: const {
        'targetDeviceId',
        'dueAt',
        'terminalReason',
        'lateEvidence',
      },
    );
    final actionType = map['actionType'];
    final status = map['status'];
    if (actionType is! String ||
        actionType.isEmpty ||
        status is! String ||
        status.isEmpty) {
      throw const FormatException('INVALID_EXECUTION_STEP');
    }
    final rawDevice = map['targetDeviceId'];
    final rawDue = map['dueAt'];
    final rawReason = map['terminalReason'];
    final rawLate = map['lateEvidence'];
    if ((rawReason != null && rawReason is! String) ||
        (rawLate != null && rawLate is! String)) {
      throw const FormatException('INVALID_EXECUTION_STEP_TEXT');
    }
    return ExecutionActionStepDto(
      stepIndex: requireWireInt(map['stepIndex'], min: 0, max: 4),
      actionType: actionType,
      status: status,
      targetDeviceId: rawDevice == null ? null : requireWireUuid(rawDevice),
      dueAtUtc: rawDue == null ? null : requireWireUtc(rawDue),
      terminalReason: rawReason as String?,
      lateEvidence: rawLate as String?,
    );
  }

  /// Giải mã bước đã commit, giữ tách biệt trạng thái, nguyên nhân và kết quả lệnh.
  factory ExecutionActionStepDto.fromHistoryWire(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'index',
        'stableActionId',
        'type',
        'status',
        'startedAt',
        'completedAt',
        'dueAt',
        'commandId',
        'resultCode',
        'reason',
        'lateEvidence',
      },
    );
    final rawEvidence = map['lateEvidence'];
    if (rawEvidence is! List<Object?>) {
      throw const FormatException('INVALID_EXECUTION_EVIDENCE');
    }
    final evidence = <String>[];
    for (final item in rawEvidence) {
      final row = requireClosedJsonObject(
        item,
        requiredKeys: const {'evidenceId', 'receivedAt'},
      );
      evidence.add(
        '${requireWireUuid(row['evidenceId'])} · ${_executionInstant(row['receivedAt'])}',
      );
    }
    return ExecutionActionStepDto(
      stepIndex: requireWireInt(map['index'], min: 0, max: 4),
      actionType: _executionToken(map['type'], const {
        'SET_VALUE',
        'WAIT',
        'NOTIFY',
      }),
      status: _executionToken(map['status'], const {
        'BLOCKED',
        'READY',
        'WAITING',
        'DISPATCHING',
        'AWAITING_RESULT',
        'SUCCEEDED',
        'FAILED',
        'CANCELLED',
        'NEEDS_ATTENTION',
      }),
      dueAtUtc: _optionalExecutionInstant(map['dueAt']),
      startedAtUtc: _optionalExecutionInstant(map['startedAt']),
      completedAtUtc: _optionalExecutionInstant(map['completedAt']),
      commandId: map['commandId'] == null
          ? null
          : requireWireUuid(map['commandId']),
      terminalReason: _optionalExecutionText(map['reason']),
      resultCode: map['resultCode'] == null
          ? null
          : _executionToken(map['resultCode'], const {
              'SUCCEEDED',
              'FAILED_KNOWN',
              'CANCELLED_GUARD',
              'CANCELLED_DEADLINE',
              'UNKNOWN',
            }),
      lateEvidence: evidence.isEmpty ? null : evidence.join('\n'),
    );
  }
}

/// Chi tiết một lượt thực thi bất biến gắn đúng `ruleVersionId` lịch sử (`FEAT-TN-035` / `044` `MB-08`).
final class ExecutionDetailDto {
  /// Khởi tạo snapshot lịch sử thực thi; không suy diễn từ bản nháp Rule hiện hành.
  const ExecutionDetailDto({
    required this.id,
    required this.workspaceId,
    required this.ruleId,
    required this.ruleVersionId,
    required this.triggerType,
    required this.status,
    required this.deadlineUtc,
    required this.conditionTrace,
    required this.actionTimeline,
    required this.createdAtUtc,
    required this.updatedAtUtc,
    this.inputSnapshotSummary,
    this.reason,
    this.revision,
    this.failurePolicy,
    this.startedAtUtc,
    this.completedAtUtc,
    this.terminalActionIndex,
  });

  final String id;
  final String workspaceId;
  final String ruleId;
  final String ruleVersionId;
  final String triggerType;
  final RuleExecutionStatus status;
  final String? deadlineUtc;
  final List<String> conditionTrace;
  final List<ExecutionActionStepDto> actionTimeline;
  final String createdAtUtc;
  final String updatedAtUtc;
  final Map<String, Object?>? inputSnapshotSummary;
  final String? reason;
  final int? revision;
  final String? failurePolicy;
  final String? startedAtUtc;
  final String? completedAtUtc;
  final int? terminalActionIndex;

  /// Giải mã `ExecutionDetailDTO` từ API lịch sử.
  factory ExecutionDetailDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'id',
        'workspaceId',
        'ruleId',
        'ruleVersionId',
        'trigger',
        'status',
        'deadline',
        'conditionTrace',
        'actionTimeline',
        'createdAt',
        'updatedAt',
      },
      optionalKeys: const {'inputSnapshot', 'reason'},
    );
    final triggerType = map['trigger'];
    if (triggerType is! String || triggerType.isEmpty) {
      throw const FormatException('INVALID_EXECUTION_TRIGGER');
    }
    final rawTrace = map['conditionTrace'];
    final rawTimeline = map['actionTimeline'];
    if (rawTrace is! List<Object?> || rawTimeline is! List<Object?>) {
      throw const FormatException('INVALID_EXECUTION_COLLECTIONS');
    }
    final rawSnapshot = map['inputSnapshot'];
    if (rawSnapshot != null && rawSnapshot is! Map<String, Object?>) {
      throw const FormatException('INVALID_EXECUTION_INPUT_SNAPSHOT');
    }
    final rawReason = map['reason'];
    if (rawReason != null && rawReason is! String) {
      throw const FormatException('INVALID_EXECUTION_REASON');
    }
    return ExecutionDetailDto(
      id: requireWireUuid(map['id']),
      workspaceId: requireWireUuid(map['workspaceId']),
      ruleId: requireWireUuid(map['ruleId']),
      ruleVersionId: requireWireUuid(map['ruleVersionId']),
      triggerType: triggerType,
      status: RuleExecutionStatus.fromWire(map['status']),
      deadlineUtc: requireWireUtc(map['deadline']),
      conditionTrace: List<String>.unmodifiable(rawTrace.cast<String>()),
      actionTimeline: List<ExecutionActionStepDto>.unmodifiable(
        rawTimeline.map(ExecutionActionStepDto.fromJson),
      ),
      createdAtUtc: _executionInstant(map['createdAt']),
      updatedAtUtc: _executionInstant(map['updatedAt']),
      inputSnapshotSummary: rawSnapshot as Map<String, Object?>?,
      reason: rawReason as String?,
    );
  }

  /// Giải mã bằng chứng v1 trong scope mà HTTP đã xác thực; chỉ trang tóm tắt có ruleId từ URL.
  factory ExecutionDetailDto.fromHistoryWire(
    Object? value, {
    required String workspaceId,
    String? ruleId,
  }) {
    final isDetail = ruleId == null;
    final map = requireClosedJsonObject(
      value,
      requiredKeys: {
        'schemaVersion',
        'executionId',
        'ruleVersionId',
        'triggerId',
        'createdAt',
        'startedAt',
        'completedAt',
        'status',
        'terminalReason',
        'summary',
        'revision',
        'updatedAt',
        if (isDetail) ...{
          'ruleVersion',
          'trigger',
          'inputSnapshot',
          'conditionTrace',
          'actionTimeline',
          'deadline',
        },
      },
    );
    if (map['schemaVersion'] != 1) {
      throw const FormatException('INVALID_EXECUTION_SCHEMA');
    }
    final version = isDetail ? _executionObject(map['ruleVersion']) : null;
    final trace = isDetail ? _executionObject(map['conditionTrace']) : null;
    final trigger = isDetail ? _executionObject(map['trigger']) : null;
    final timeline = isDetail ? map['actionTimeline'] : const <Object?>[];
    if (timeline is! List<Object?> || timeline.length > 5) {
      throw const FormatException('INVALID_EXECUTION_TIMELINE');
    }
    final summary = requireClosedJsonObject(
      map['summary'],
      requiredKeys: const {'terminalActionIndex'},
    );
    final terminal = summary['terminalActionIndex'];
    final versionId = requireWireUuid(map['ruleVersionId']);
    final versionRuleId = version?['ruleId'];
    final policy = version?['policy'];
    if (version != null &&
        requireWireUuid(version['ruleVersionId']) != versionId) {
      throw const FormatException('INVALID_EXECUTION_VERSION');
    }
    return ExecutionDetailDto(
      id: requireWireUuid(map['executionId']),
      workspaceId: requireWireUuid(workspaceId),
      ruleId:
          ruleId ??
          (versionRuleId == null ? '' : requireWireUuid(versionRuleId)),
      ruleVersionId: versionId,
      triggerType: trigger == null
          ? _executionText(map['triggerId'])
          : jsonEncode(trigger),
      status: RuleExecutionStatus.fromWire(map['status']),
      deadlineUtc: _optionalExecutionInstant(map['deadline']),
      conditionTrace: trace == null ? const [] : [jsonEncode(trace)],
      actionTimeline: List.unmodifiable(
        timeline.map(ExecutionActionStepDto.fromHistoryWire),
      ),
      createdAtUtc: _executionInstant(map['createdAt']),
      updatedAtUtc: _executionInstant(map['updatedAt']),
      startedAtUtc: _optionalExecutionInstant(map['startedAt']),
      completedAtUtc: _optionalExecutionInstant(map['completedAt']),
      inputSnapshotSummary: isDetail
          ? _executionObject(map['inputSnapshot'])
          : null,
      reason: _optionalExecutionText(map['terminalReason']),
      revision: requireWireInt(map['revision'], min: 1),
      failurePolicy: policy == null
          ? null
          : _executionText(_executionObject(policy)['onFailure']),
      terminalActionIndex: terminal == null
          ? null
          : requireWireInt(terminal, min: 0, max: 4),
    );
  }
}

/// Trang kết quả lịch sử thực thi `GET /api/v1/rules/{id}/executions`.
final class RuleExecutionsPageDto {
  /// Giữ danh sách thực thi và con trỏ trang kế tiếp.
  const RuleExecutionsPageDto({required this.items, required this.nextCursor});

  final List<ExecutionDetailDto> items;
  final String? nextCursor;

  /// Giải mã JSON trang `RuleExecutionsPageDto`.
  factory RuleExecutionsPageDto.fromJson(
    Object? value, {
    String? workspaceId,
    String? ruleId,
  }) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'items', 'nextCursor'},
    );
    final rawItems = map['items'];
    if (rawItems is! List<Object?>) {
      throw const FormatException('INVALID_EXECUTION_ITEMS');
    }
    final nextCursor = map['nextCursor'];
    if (nextCursor != null && (nextCursor is! String || nextCursor.isEmpty)) {
      throw const FormatException('INVALID_EXECUTION_CURSOR');
    }
    return RuleExecutionsPageDto(
      items: List<ExecutionDetailDto>.unmodifiable(
        rawItems.map((item) {
          if (workspaceId != null &&
              ruleId != null &&
              item is Map<String, Object?> &&
              item.containsKey('schemaVersion')) {
            return ExecutionDetailDto.fromHistoryWire(
              item,
              workspaceId: workspaceId,
              ruleId: ruleId,
            );
          }
          return ExecutionDetailDto.fromJson(item);
        }),
      ),
      nextCursor: nextCursor as String?,
    );
  }
}

/// Kiểm tra object snapshot đã được server giới hạn theo quyền đọc.
Map<String, Object?> _executionObject(Object? value) {
  if (value is! Map<String, Object?>) {
    throw const FormatException('INVALID_EXECUTION_OBJECT');
  }
  return Map.unmodifiable(value);
}

/// Đọc chuỗi bằng chứng bắt buộc từ history v1.
String _executionText(Object? value) {
  if (value is! String || value.isEmpty) {
    throw const FormatException('INVALID_EXECUTION_TEXT');
  }
  return value;
}

/// Đọc chuỗi bằng chứng tùy chọn từ history v1.
String? _optionalExecutionText(Object? value) =>
    value == null ? null : _executionText(value);

/// Đọc thời điểm UTC khi server đã ghi mốc thời gian.
String? _optionalExecutionInstant(Object? value) =>
    value == null ? null : _executionInstant(value);

/// PostgreSQL chiếu timestamptz UTC với +00:00; chuẩn hóa trước khi kiểm tra lịch.
String _executionInstant(Object? value) {
  final utc = value is String && value.endsWith('+00:00')
      ? '${value.substring(0, value.length - 6)}Z'
      : value;
  return requireWireUtc(utc);
}

/// Chặn mã trạng thái hoặc loại hành động ngoài bảng v1.
String _executionToken(Object? value, Set<String> allowed) {
  if (!allowed.contains(value)) {
    throw const FormatException('INVALID_EXECUTION_TOKEN');
  }
  return value as String;
}

/// Kiểm tra tính tương thích schemaVersion=1 giữa Android `RuleDraft` (`dcb36b72`) và Web (`FEAT-TN-044` §8.2).
/// Không lặp lại editor của `dcb36b72`; chỉ cung cấp bộ kiểm parity biên & unknown-schema read-only guard.
abstract final class RuleDraftParityGuard {
  static const int supportedSchemaVersion = 1;
  static const int maxConditionLeaves = 8;
  static const int maxGroupDepth = 2;
  static const int maxUniqueDevices = 5;
  static const int maxActions = 5;
  static const int maxNotifyActions = 1;
  static const int minWaitSeconds = 5;
  static const int maxWaitSeconds = 600;
  static const int maxTotalWaitSeconds = 600;
  static const int minCooldownSeconds = 10;
  static const int maxCooldownSeconds = 3600;
  static const int maxNotifyTemplateCodePoints = 500;

  static const Set<String> allowedTriggers = {
    'THRESHOLD',
    'SCHEDULE',
    'CONNECTIVITY',
    'MANUAL',
  };
  static const Set<String> allowedConnectivityDirections = {
    'ONLINE_TO_OFFLINE',
    'OFFLINE_TO_ONLINE',
  };
  static const Set<String> allowedConditionLeaves = {
    'VALUE',
    'DEVICE_STATE',
    'TIME_WINDOW',
  };
  static const Set<String> allowedActionTypes = {'SET_VALUE', 'NOTIFY', 'WAIT'};

  /// Kiểm tra một payload `RuleDraftDTO` có phải schema/variant chưa được hỗ trợ để khóa chế độ read-only (`E1`).
  /// Tuyệt đối không xóa field lạ khi gặp schema mới (`FEAT-TN-044` §8.2).
  /// Input
  /// Param: rawDraft — map JSON nhận từ `GET /api/v1/rules/{id}/draft`.
  /// Output: `true` nếu an toàn để chỉnh sửa đầy đủ; `false` nếu phải giữ nguyên read-only.
  static bool isEditableSchemaV1(Map<String, Object?> rawDraft) {
    if (rawDraft['schemaVersion'] != supportedSchemaVersion) return false;
    final trigger = rawDraft['trigger'];
    if (trigger is! Map<String, Object?>) return false;
    final triggerType = trigger['type'];
    if (!allowedTriggers.contains(triggerType)) return false;
    if (triggerType == 'CONNECTIVITY' &&
        !allowedConnectivityDirections.contains(trigger['direction'])) {
      // Từ chối alias ONLINE/OFFLINE thô trong wire v1 (`FEAT-TN-044` §8.2, `RC-WIZARD-001`).
      return false;
    }
    final actions = rawDraft['actions'];
    if (actions is! List<Object?> || actions.length > maxActions) return false;
    var notifyCount = 0;
    var totalWait = 0;
    for (final rawAction in actions) {
      if (rawAction is! Map<String, Object?>) return false;
      final actionType = rawAction['type'];
      if (!allowedActionTypes.contains(actionType)) return false;
      if (actionType == 'NOTIFY') {
        notifyCount++;
        final msg = rawAction['message'];
        if (msg is! String ||
            countUnicodeCodePoints(msg) > maxNotifyTemplateCodePoints) {
          return false;
        }
      } else if (actionType == 'WAIT') {
        final sec = rawAction['durationSeconds'];
        if (sec is! int || sec < minWaitSeconds || sec > maxWaitSeconds) {
          return false;
        }
        totalWait += sec;
      }
    }
    if (notifyCount > maxNotifyActions || totalWait > maxTotalWaitSeconds) {
      return false;
    }
    return true;
  }
}
