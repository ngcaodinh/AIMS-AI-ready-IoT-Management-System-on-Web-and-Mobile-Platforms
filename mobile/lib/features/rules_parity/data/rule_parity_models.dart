import '../../batch3/data/batch3_http_transport.dart';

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

/// Một bước trong dòng thời gian mô phỏng Dry-run (`simulation: true`, zero side effects).
final class DryRunActionStepDto {
  /// Giữ thông tin bước mô phỏng kèm thời điểm `waitUntil` giả lập nếu là `WOULD_WAIT`.
  const DryRunActionStepDto({
    required this.stepIndex,
    required this.actionType,
    required this.outcome,
    this.waitUntilUtc,
    this.reasonCode,
  });

  final int stepIndex;
  final String actionType;
  final DryRunActionOutcome outcome;
  final String? waitUntilUtc;
  final String? reasonCode;

  /// Giải mã một bước từ JSON dry-run.
  factory DryRunActionStepDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'stepIndex', 'actionType', 'outcome'},
      optionalKeys: const {'waitUntil', 'reasonCode'},
    );
    final actionType = map['actionType'];
    if (actionType is! String || actionType.isEmpty) {
      throw const FormatException('INVALID_DRY_RUN_ACTION_TYPE');
    }
    final rawWait = map['waitUntil'];
    final rawReason = map['reasonCode'];
    if (rawReason != null && rawReason is! String) {
      throw const FormatException('INVALID_DRY_RUN_REASON');
    }
    return DryRunActionStepDto(
      stepIndex: requireWireInt(map['stepIndex'], min: 0, max: 4),
      actionType: actionType,
      outcome: DryRunActionOutcome.fromWire(map['outcome']),
      waitUntilUtc: rawWait == null ? null : requireWireUtc(rawWait),
      reasonCode: rawReason as String?,
    );
  }
}

/// Kết quả mô phỏng Dry-run (`FEAT-TN-029` / `044` §8.0), luôn có `simulation == true`.
final class DryRunResultDto {
  /// Khởi tạo kết quả mô phỏng gắn nguồn và thế hệ để không nhầm khi draft bị sửa tiếp.
  const DryRunResultDto({
    required this.simulation,
    required this.workspaceId,
    required this.ruleId,
    required this.conditionTrace,
    required this.actionTimeline,
    required this.warnings,
    this.sourceRevision,
    this.sourceVersionId,
  });

  final bool simulation;
  final String workspaceId;
  final String ruleId;
  final List<String> conditionTrace;
  final List<DryRunActionStepDto> actionTimeline;
  final List<String> warnings;
  final int? sourceRevision;
  final String? sourceVersionId;

  /// Giải mã phản hồi dry-run; bắt buộc `simulation == true` để không nhầm thực thi thật.
  factory DryRunResultDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'simulation',
        'workspaceId',
        'ruleId',
        'conditionTrace',
        'actionTimeline',
        'warnings',
      },
      optionalKeys: const {'sourceRevision', 'sourceVersionId'},
    );
    if (map['simulation'] != true) {
      throw const FormatException('DRY_RUN_MUST_BE_SIMULATION');
    }
    final rawTrace = map['conditionTrace'];
    final rawTimeline = map['actionTimeline'];
    final rawWarnings = map['warnings'];
    if (rawTrace is! List<Object?> ||
        rawTimeline is! List<Object?> ||
        rawWarnings is! List<Object?>) {
      throw const FormatException('INVALID_DRY_RUN_COLLECTIONS');
    }
    final rawRev = map['sourceRevision'];
    final rawVer = map['sourceVersionId'];
    return DryRunResultDto(
      simulation: true,
      workspaceId: requireWireUuid(map['workspaceId']),
      ruleId: requireWireUuid(map['ruleId']),
      conditionTrace: List<String>.unmodifiable(rawTrace.cast<String>()),
      actionTimeline: List<DryRunActionStepDto>.unmodifiable(
        rawTimeline.map(DryRunActionStepDto.fromJson),
      ),
      warnings: List<String>.unmodifiable(rawWarnings.cast<String>()),
      sourceRevision: rawRev == null ? null : requireWireInt(rawRev, min: 1),
      sourceVersionId: rawVer == null ? null : requireWireUuid(rawVer),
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
  factory RuleRunNowAdmissionDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'status', 'versionId'},
      optionalKeys: const {'executionId', 'triggerId', 'reasonCode'},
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
    return RuleRunNowAdmissionDto(
      status: status,
      versionId: requireWireUuid(map['versionId']),
      executionId: executionId,
      triggerId: rawTrigger == null ? null : requireWireUuid(rawTrigger),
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
  });

  final int stepIndex;
  final String actionType;
  final String status;
  final String? targetDeviceId;
  final String? dueAtUtc;
  final String? terminalReason;
  final String? lateEvidence;

  /// Output: true khi bước bị hủy do điều khiển thủ công ưu tiên (`FEAT-TN-033` / `044` §8.4).
  bool get isCancelledByManualOverride => status == 'CANCELLED_MANUAL_OVERRIDE';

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
  });

  final String id;
  final String workspaceId;
  final String ruleId;
  final String ruleVersionId;
  final String triggerType;
  final RuleExecutionStatus status;
  final String deadlineUtc;
  final List<String> conditionTrace;
  final List<ExecutionActionStepDto> actionTimeline;
  final String createdAtUtc;
  final String updatedAtUtc;
  final Map<String, Object?>? inputSnapshotSummary;
  final String? reason;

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
      createdAtUtc: requireWireUtc(map['createdAt']),
      updatedAtUtc: requireWireUtc(map['updatedAt']),
      inputSnapshotSummary: rawSnapshot as Map<String, Object?>?,
      reason: rawReason as String?,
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
  factory RuleExecutionsPageDto.fromJson(Object? value) {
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
        rawItems.map(ExecutionDetailDto.fromJson),
      ),
      nextCursor: nextCursor as String?,
    );
  }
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
