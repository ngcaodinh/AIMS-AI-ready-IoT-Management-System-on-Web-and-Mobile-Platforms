import '../../batch3/data/batch3_capability_gates.dart';
import '../../batch3/data/batch3_http_transport.dart';
import 'rule_parity_models.dart';

/// Ranh giới repository cho phần mở rộng `FEAT-TN-044` (dry-run 029, lifecycle/RunNow 030, history 035).
/// Tách khỏi `HttpRuleRepository` của `dcb36b72` để ghép tích hợp không xung đột và tôn trọng cổng gate.
abstract interface class RuleParityRepository {
  /// Bảng cổng năng lực backend hiện hành.
  Batch3CapabilityRegistry get capabilities;

  /// Chạy thử mô phỏng (`POST /api/v1/rules/{id}/dry-run`, `FEAT-TN-029`).
  Future<DryRunResultDto> dryRunRule(
    String workspaceId,
    String ruleId, {
    required Map<String, Object?> body,
    int? ifMatchRevision,
    bool Function()? isCurrent,
  });

  /// Bật hoặc tắt rule (`POST /api/v1/rules/{id}/enable|disable`, `FEAT-TN-030`).
  Future<void> setRuleEnabled(
    String workspaceId,
    String ruleId, {
    required bool enable,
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
  @override
  Future<DryRunResultDto> dryRunRule(
    String workspaceId,
    String ruleId, {
    required Map<String, Object?> body,
    int? ifMatchRevision,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.ruleDryRun);
    final res = await _transport(
      Batch3HttpRequest(
        method: 'POST',
        pathSegments: ['rules', ruleId, 'dry-run'],
        body: body,
        workspaceId: workspaceId,
        ifMatchRevision: ifMatchRevision,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    return DryRunResultDto.fromJson(res.json);
  }

  /// Gọi `POST /api/v1/rules/{id}/enable` hoặc `/disable` với `If-Match`.
  @override
  Future<void> setRuleEnabled(
    String workspaceId,
    String ruleId, {
    required bool enable,
    required int ifMatchRevision,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.ruleLifecycle);
    await _transport(
      Batch3HttpRequest(
        method: 'POST',
        pathSegments: ['rules', ruleId, enable ? 'enable' : 'disable'],
        body: null,
        workspaceId: workspaceId,
        ifMatchRevision: ifMatchRevision,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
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
    return RuleRunNowAdmissionDto.fromJson(res.json);
  }

  /// Đọc danh sách lịch sử thực thi (`GET /api/v1/rules/{id}/executions`).
  @override
  Future<RuleExecutionsPageDto> listRuleExecutions(
    String workspaceId,
    String ruleId, {
    String? cursor,
    int limit = 20,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.ruleExecutions);
    final query = <String, String>{'limit': '$limit'};
    if (cursor != null) query['cursor'] = cursor;
    final res = await _transport(
      Batch3HttpRequest(
        method: 'GET',
        pathSegments: ['rules', ruleId, 'executions'],
        queryParameters: query,
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    return RuleExecutionsPageDto.fromJson(res.json);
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
        pathSegments: ['executions', executionId],
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final dto = ExecutionDetailDto.fromJson(res.json);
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
