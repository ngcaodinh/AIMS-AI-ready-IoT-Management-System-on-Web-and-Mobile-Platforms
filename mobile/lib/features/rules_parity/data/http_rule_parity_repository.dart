import '../../../core/validation/batch_wire.dart';
import '../../batch3/data/batch3_capability_gates.dart';
import '../../batch3/data/batch3_http_transport.dart';
import 'rule_parity_models.dart';

/// Ranh giới repository cho phần mở rộng `FEAT-TN-044` (dry-run 029, publish/lifecycle/RunNow 030, history 035).
/// Tách khỏi `HttpRuleRepository` để giữ nguyên baseline RuleDraft/CAS và tôn trọng cổng năng lực runtime.
abstract interface class RuleParityRepository {
  /// Bảng cổng năng lực backend hiện hành.
  Batch3CapabilityRegistry get capabilities;

  /// Chạy thử mô phỏng (`POST /api/v1/rules/{id}/dry-run`, `FEAT-TN-029` candidate).
  Future<DryRunResultDto> dryRunRule(
    String workspaceId,
    String ruleId, {
    required Map<String, Object?> body,
    int? ifMatchRevision,
    bool Function()? isCurrent,
  });

  /// Xuất bản bản nháp thành phiên bản bất biến (`POST /api/v1/rules/{id}/publish`, `If-Match`, `{ "activate": bool }`).
  /// Lưu ý: `{ "activate": false }` dùng cổng `rulePublish`; `{ "activate": true }` yêu cầu thêm `ruleLifecycle`.
  Future<RuleLifecycleSummaryDto> publishRule(
    String workspaceId,
    String ruleId, {
    bool activate = false,
    required int ifMatchRevision,
    bool Function()? isCurrent,
  });

  /// Bật hoặc tắt rule (`POST /api/v1/rules/{id}/enable|disable`, `FEAT-TN-030`).
  Future<RuleLifecycleSummaryDto?> setRuleEnabled(
    String workspaceId,
    String ruleId, {
    required bool enable,
    required int ifMatchRevision,
    bool Function()? isCurrent,
  });

  /// Lưu trữ vĩnh viễn rule ở chế độ chỉ đọc (`POST /api/v1/rules/{id}/archive`, `If-Match`).
  Future<RuleLifecycleSummaryDto?> archiveRule(
    String workspaceId,
    String ruleId, {
    required int ifMatchRevision,
    bool Function()? isCurrent,
  });

  /// Thực thi thủ công tức thì (`POST /api/v1/rules/{id}/run`, `FEAT-TN-030`).
  Future<RuleRunNowAdmissionDto> runRuleNow(
    String workspaceId,
    String ruleId, {
    required String versionId,
    required String idempotencyKey,
    bool Function()? isCurrent,
  });

  /// Đọc danh sách lịch sử thực thi theo rule (`GET /api/v1/rules/{id}/executions`, `FEAT-TN-035`).
  Future<RuleExecutionsPageDto> listRuleExecutions(
    String workspaceId,
    String ruleId, {
    String? cursor,
    RuleExecutionStatus? status,
    DateTime? from,
    DateTime? to,
    int limit = 20,
    bool Function()? isCurrent,
  });

  /// Đọc chi tiết một lượt thực thi bất biến (`GET /api/v1/executions/{id}`, `FEAT-TN-035`).
  Future<ExecutionDetailDto> getExecutionDetail(
    String workspaceId,
    String executionId, {
    bool Function()? isCurrent,
  });
}

/// Triển khai HTTP thật cho `RuleParityRepository`, giữ `BLOCKED_DEPENDENCY` tới khi backend 483 mount route.
final class HttpRuleParityRepository implements RuleParityRepository {
  /// Khởi tạo repository với `Batch3Transport` và `Batch3CapabilityRegistry`.
  const HttpRuleParityRepository({
    required Batch3Transport transport,
    this.capabilities = const Batch3CapabilityRegistry(),
  }) : _transport = transport;

  final Batch3Transport _transport;

  @override
  final Batch3CapabilityRegistry capabilities;

  /// Gọi `POST /api/v1/rules/{id}/dry-run` (chặn nếu gate `ruleDryRun` chưa mở).
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: ruleId — UUID rule đang mô phỏng.
  /// Param: body — payload chuẩn `dry-run.v1.json` (`draft` XOR `versionId`, `liveSnapshot` XOR `samples`).
  /// Param: ifMatchRevision — revision CAS bắt buộc khi test `draft`.
  /// Param: isCurrent — predicate hủy áp dụng nếu context/account đổi.
  /// Output: `DryRunResultDto` có `simulation == true` và khớp scope `(workspaceId, ruleId)`.
  @override
  Future<DryRunResultDto> dryRunRule(
    String workspaceId,
    String ruleId, {
    required Map<String, Object?> body,
    int? ifMatchRevision,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.ruleDryRun);
    final normalizedRuleId = requireWireUuid(ruleId);
    final res = await _transport(
      Batch3HttpRequest(
        method: 'POST',
        pathSegments: ['rules', normalizedRuleId, 'dry-run'],
        body: body,
        workspaceId: workspaceId,
        ifMatchRevision: ifMatchRevision,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final cacheControl = res.headers['cache-control']?.toLowerCase();
    if (cacheControl != null && !cacheControl.contains('no-store')) {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Phản hồi dry-run thiếu Cache-Control: no-store.',
      );
    }
    final DryRunResultDto dto;
    try {
      dto = DryRunResultDto.fromJson(res.json);
    } on FormatException catch (e) {
      throw Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Phản hồi dry-run không khớp schema v1 (${e.message}).',
      );
    }
    if (!sameWireId(dto.workspaceId, workspaceId) ||
        !sameWireId(dto.ruleId, normalizedRuleId)) {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message:
            'Kết quả dry-run không khớp ruleId hoặc workspaceId hiện hành.',
      );
    }
    return dto;
  }

  /// Gọi `POST /api/v1/rules/{id}/publish` với `If-Match` và `{ "activate": activate }`.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: ruleId — UUID rule cần xuất bản.
  /// Param: activate — false để xuất bản bất hoạt (`rulePublish`), true yêu cầu thêm `ruleLifecycle`.
  /// Param: ifMatchRevision — aggregate revision hiện tại dùng cho header `If-Match`.
  /// Param: isCurrent — predicate kiểm tra thế hệ ngữ cảnh.
  /// Output: `RuleLifecycleSummaryDto` đã kiểm định scope và ETag (nếu header có mặt).
  @override
  Future<RuleLifecycleSummaryDto> publishRule(
    String workspaceId,
    String ruleId, {
    bool activate = false,
    required int ifMatchRevision,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.rulePublish);
    if (activate) {
      _ensureReady(Batch3CapabilityId.ruleLifecycle);
    }
    final normalizedRuleId = requireWireUuid(ruleId);
    final res = await _transport(
      Batch3HttpRequest(
        method: 'POST',
        pathSegments: ['rules', normalizedRuleId, 'publish'],
        body: {'activate': activate},
        workspaceId: workspaceId,
        ifMatchRevision: ifMatchRevision,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    return _decodeAndVerifyLifecycleSummary(
      res,
      workspaceId: workspaceId,
      ruleId: normalizedRuleId,
      requirePayload: true,
    )!;
  }

  /// Gọi `POST /api/v1/rules/{id}/enable` hoặc `/disable` với `If-Match`.
  @override
  Future<RuleLifecycleSummaryDto?> setRuleEnabled(
    String workspaceId,
    String ruleId, {
    required bool enable,
    required int ifMatchRevision,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.ruleLifecycle);
    final normalizedRuleId = requireWireUuid(ruleId);
    final res = await _transport(
      Batch3HttpRequest(
        method: 'POST',
        pathSegments: [
          'rules',
          normalizedRuleId,
          enable ? 'enable' : 'disable',
        ],
        body: null,
        workspaceId: workspaceId,
        ifMatchRevision: ifMatchRevision,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    return _decodeAndVerifyLifecycleSummary(
      res,
      workspaceId: workspaceId,
      ruleId: normalizedRuleId,
      requirePayload: false,
    );
  }

  /// Gọi `POST /api/v1/rules/{id}/archive` với `If-Match` để chuyển rule sang `ARCHIVED` chỉ đọc.
  @override
  Future<RuleLifecycleSummaryDto?> archiveRule(
    String workspaceId,
    String ruleId, {
    required int ifMatchRevision,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.ruleLifecycle);
    final normalizedRuleId = requireWireUuid(ruleId);
    final res = await _transport(
      Batch3HttpRequest(
        method: 'POST',
        pathSegments: ['rules', normalizedRuleId, 'archive'],
        body: null,
        workspaceId: workspaceId,
        ifMatchRevision: ifMatchRevision,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    return _decodeAndVerifyLifecycleSummary(
      res,
      workspaceId: workspaceId,
      ruleId: normalizedRuleId,
      requirePayload: false,
    );
  }

  /// Giải mã phản hồi `RuleLifecycleSummaryDto` và đối chiếu scope `(workspaceId, ruleId)` cùng header `ETag`.
  /// Input
  /// Param: res — phản hồi HTTP 200 từ server.
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: ruleId — UUID rule đang thao tác.
  /// Param: requirePayload — true khi endpoint bắt buộc trả body summary (ví dụ `publish`).
  /// Output: `RuleLifecycleSummaryDto` hợp lệ hoặc null nếu endpoint trả body rỗng khi không bắt buộc.
  RuleLifecycleSummaryDto? _decodeAndVerifyLifecycleSummary(
    Batch3HttpResponse res, {
    required String workspaceId,
    required String ruleId,
    required bool requirePayload,
  }) {
    final json = res.json;
    if (json == null) {
      if (requirePayload) {
        throw const Batch3ApiException(
          code: 'PROTOCOL_ERROR',
          message: 'Máy chủ thiếu payload tóm tắt Rule sau khi xuất bản.',
        );
      }
      return null;
    }
    final RuleLifecycleSummaryDto dto;
    try {
      dto = RuleLifecycleSummaryDto.fromJson(json);
    } on FormatException catch (e) {
      throw Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Tóm tắt Rule vòng đời không khớp hợp đồng (${e.message}).',
      );
    }
    if (!sameWireId(dto.workspaceId, workspaceId) ||
        !sameWireId(dto.id, ruleId)) {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Tóm tắt Rule trả về không khớp ruleId hoặc workspaceId.',
      );
    }
    final rawEtag = res.headers['etag'];
    if (rawEtag != null && rawEtag.trim() != '"${dto.revision}"') {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Header ETag trả về không khớp revision của Rule.',
      );
    }
    return dto;
  }

  /// Gọi `POST /api/v1/rules/{id}/run` với `versionId` đã xác nhận và `Idempotency-Key`.
  @override
  Future<RuleRunNowAdmissionDto> runRuleNow(
    String workspaceId,
    String ruleId, {
    required String versionId,
    required String idempotencyKey,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.ruleLifecycle);
    final res = await _transport(
      Batch3HttpRequest(
        method: 'POST',
        pathSegments: ['rules', ruleId, 'run'],
        body: {'versionId': versionId},
        workspaceId: workspaceId,
        idempotencyKey: idempotencyKey,
        expectedStatuses: const {202},
      ),
      isCurrent: isCurrent,
    );
    try {
      return RuleRunNowAdmissionDto.fromJson(
        res.json,
        requestedVersionId: versionId,
      );
    } on FormatException {
      // Server có thể đã ghi nhận intent dù client không đọc được receipt.
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Chưa xác minh được phản hồi tiếp nhận RunNow.',
        outcomeUnknown: true,
      );
    }
  }

  /// Đọc danh sách lịch sử thực thi (`GET /api/v1/rules/{id}/executions`).
  @override
  Future<RuleExecutionsPageDto> listRuleExecutions(
    String workspaceId,
    String ruleId, {
    String? cursor,
    RuleExecutionStatus? status,
    DateTime? from,
    DateTime? to,
    int limit = 20,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.ruleExecutions);
    final query = <String, String>{'limit': '$limit'};
    if (cursor != null) query['cursor'] = cursor;
    if (status != null) query['status'] = status.wireValue;
    if (from != null) query['from'] = from.toUtc().toIso8601String();
    if (to != null) query['to'] = to.toUtc().toIso8601String();
    final res = await _transport(
      Batch3HttpRequest(
        method: 'GET',
        pathSegments: ['rules', requireWireUuid(ruleId), 'executions'],
        queryParameters: query,
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final page = RuleExecutionsPageDto.fromJson(
      res.json,
      workspaceId: workspaceId,
      ruleId: ruleId,
    );
    if (page.items.any(
      (item) =>
          item.ruleId != ruleId.toLowerCase() ||
          item.workspaceId != workspaceId.toLowerCase(),
    )) {
      throw const FormatException('INVALID_EXECUTION_SCOPE');
    }
    return page;
  }

  /// Đọc chi tiết một lượt thực thi lịch sử (`GET /api/v1/executions/{id}`).
  @override
  Future<ExecutionDetailDto> getExecutionDetail(
    String workspaceId,
    String executionId, {
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.ruleExecutions);
    final res = await _transport(
      Batch3HttpRequest(
        method: 'GET',
        pathSegments: ['executions', requireWireUuid(executionId)],
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final json = res.json;
    final dto =
        json is Map<String, Object?> && json.containsKey('schemaVersion')
        ? ExecutionDetailDto.fromHistoryWire(json, workspaceId: workspaceId)
        : ExecutionDetailDto.fromJson(json);
    if (dto.id.toLowerCase() != executionId.toLowerCase() ||
        dto.workspaceId.toLowerCase() != workspaceId.toLowerCase()) {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Chi tiết thực thi không khớp định danh hoặc workspace.',
      );
    }
    return dto;
  }

  /// Kiểm tra cổng năng lực trước khi gọi route; ném `BLOCKED_DEPENDENCY` nếu chưa mount.
  void _ensureReady(Batch3CapabilityId capability) {
    if (!capabilities.isReady(capability)) {
      final desc = capabilities.describe(capability);
      throw Batch3ApiException(
        code: 'BLOCKED_DEPENDENCY',
        message: desc.reason,
      );
    }
  }
}
