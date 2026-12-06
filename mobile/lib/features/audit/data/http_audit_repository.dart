import '../../batch3/data/batch3_capability_gates.dart';
import '../../batch3/data/batch3_http_transport.dart';
import 'audit_log_models.dart';

/// Ranh giới repository chỉ đọc nhật ký kiểm toán scoped theo workspace Admin (`FEAT-TN-040`).
abstract interface class AuditLogRepository {
  /// Bảng cổng năng lực hiện hành.
  Batch3CapabilityRegistry get capabilities;

  /// Đọc trang nhật ký kiểm toán (`GET /api/v1/audit-logs`), chỉ hợp lệ khi user hiện hành là ADMIN.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: query — bộ lọc `from`, `to`, `actorId`, `action`, `resourceType`, `resourceId`, `correlationId`, `cursor`, `limit`.
  /// Param: isCurrent — callback chặn áp dụng kết quả nếu context đổi khi request đang bay.
  /// Output: `AuditLogPageDto` đã kiểm định `workspaceId` và header `X-Audit-Coverage`.
  Future<AuditLogPageDto> listAuditLogs(
    String workspaceId, {
    AuditLogQuery query = const AuditLogQuery(),
    bool Function()? isCurrent,
  });
}

/// Triển khai HTTP thật cho `AuditLogRepository` qua `Batch3Transport`.
final class HttpAuditRepository implements AuditLogRepository {
  /// Khởi tạo repository gắn transport và bảng cổng năng lực Batch 3.
  const HttpAuditRepository({
    required Batch3Transport transport,
    this.capabilities = const Batch3CapabilityRegistry(),
  }) : _transport = transport;

  final Batch3Transport _transport;

  @override
  final Batch3CapabilityRegistry capabilities;

  /// Gọi `GET /api/v1/audit-logs` kèm `X-Workspace-Id`, kiểm `Cache-Control: no-store` và `X-Audit-Coverage`.
  /// Errors: `Batch3ApiException` khi chưa mở cổng, thiếu quyền ADMIN (403) hoặc sai scope/wire.
  @override
  Future<AuditLogPageDto> listAuditLogs(
    String workspaceId, {
    AuditLogQuery query = const AuditLogQuery(),
    bool Function()? isCurrent,
  }) async {
    if (!capabilities.isReady(Batch3CapabilityId.adminAuditLogs)) {
      final desc = capabilities.describe(Batch3CapabilityId.adminAuditLogs);
      throw Batch3ApiException(
        code: 'BLOCKED_DEPENDENCY',
        message: desc.reason,
      );
    }
    final res = await _transport(
      Batch3HttpRequest(
        method: 'GET',
        pathSegments: const ['audit-logs'],
        queryParameters: query.toQueryParameters(),
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final cacheControl = res.headers['cache-control']?.toLowerCase();
    if (cacheControl != null && !cacheControl.contains('no-store')) {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message:
            'Phản hồi audit-logs thiếu chính sách Cache-Control: no-store.',
      );
    }
    try {
      return AuditLogPageDto.fromJson(
        res.json,
        expectedWorkspaceId: workspaceId,
        coverageHeader: res.headers['x-audit-coverage'],
      );
    } on FormatException catch (e) {
      throw Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Dữ liệu audit-logs không khớp hợp đồng (${e.message}).',
      );
    }
  }
}
