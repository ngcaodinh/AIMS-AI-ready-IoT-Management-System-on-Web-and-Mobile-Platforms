import '../../batch3/data/batch3_http_transport.dart';

/// Các giá trị header `X-Audit-Coverage` hợp lệ mà backend công bố theo hợp đồng FEAT-TN-040.
const Set<String> allowedAuditCoverageHeaders = {
  'verified-batch3-http-v1',
  'verified-batch3-rule-http-v1',
};

final _auditTokenPattern = RegExp(r'^[A-Z][A-Z0-9_]{0,63}$');
final _auditFieldPattern = RegExp(r'^[a-zA-Z][a-zA-Z0-9_]{0,63}$');

/// Một mục tên trường đã thay đổi (được ẩn toàn bộ giá trị) trong `AuditEvent.changes`.
final class AuditChangeFieldDto {
  /// Khởi tạo mục tên trường thay đổi chỉ đọc từ audit redacted.
  /// Input
  /// Param: field — tên trường hợp lệ (ví dụ `name`, `trigger`, `pushEnabled`, `publishedVersionId`).
  const AuditChangeFieldDto({required this.field});

  final String field;

  /// Giải mã phần tử `changes[i]` theo object đóng `{ "field": ... }` (tuyệt đối không có giá trị/secret).
  factory AuditChangeFieldDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(value, requiredKeys: const {'field'});
    final field = map['field'];
    if (field is! String || !_auditFieldPattern.hasMatch(field)) {
      throw const FormatException('INVALID_AUDIT_CHANGE_FIELD');
    }
    return AuditChangeFieldDto(field: field);
  }
}

/// Bản ghi kiểm toán đã ẩn dữ liệu nhạy cảm từ `GET /api/v1/audit-logs` (`FEAT-TN-040`).
final class AuditEventDto {
  /// Khởi tạo DTO kiểm toán bất biến gắn chặt `workspaceId` và `correlationId`.
  const AuditEventDto({
    required this.schemaVersion,
    required this.id,
    required this.workspaceId,
    required this.actorType,
    required this.actorId,
    required this.action,
    required this.resourceType,
    required this.resourceId,
    required this.phase,
    required this.result,
    required this.reasonCode,
    required this.revisionBefore,
    this.revisionAfter,
    required this.changes,
    required this.occurredAtUtc,
    required this.createdAtUtc,
    required this.correlationId,
    required this.entryPoint,
  });

  final int schemaVersion;
  final String id;
  final String workspaceId;
  final String actorType;
  final String actorId;
  final String action;
  final String resourceType;
  final String resourceId;
  final String phase;
  final String result;
  final String reasonCode;
  final int? revisionBefore;
  final int? revisionAfter;
  final List<AuditChangeFieldDto> changes;
  final String occurredAtUtc;
  final String createdAtUtc;
  final String correlationId;
  final String entryPoint;

  /// Giải mã `AuditEvent` đóng cấu trúc theo `contracts/openapi/batch3-workspace-reads.v1.json`.
  /// Input
  /// Param: value — payload JSON của một sự kiện audit.
  /// Output: `AuditEventDto` đã kiểm định schema và `links.isEmpty`.
  /// Errors: `FormatException` nếu sai schema, thiếu trường, chứa giá trị lạ hoặc `links` không rỗng.
  factory AuditEventDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'schemaVersion',
        'id',
        'workspaceId',
        'actorType',
        'actorId',
        'action',
        'resourceType',
        'resourceId',
        'phase',
        'result',
        'reasonCode',
        'changes',
        'links',
        'occurredAt',
        'createdAt',
        'correlationId',
        'entryPoint',
      },
      optionalKeys: const {'revisionBefore', 'revisionAfter'},
    );
    if (map['schemaVersion'] != 1) {
      throw const FormatException('INVALID_AUDIT_SCHEMA_VERSION');
    }
    if (map['actorType'] != 'USER' ||
        map['phase'] != 'MUTATION' ||
        map['result'] != 'COMMITTED') {
      throw const FormatException('INVALID_AUDIT_PROVENANCE');
    }
    final action = map['action'];
    final resourceType = map['resourceType'];
    final reasonCode = map['reasonCode'];
    final entryPoint = map['entryPoint'];
    if (action is! String ||
        !_auditTokenPattern.hasMatch(action) ||
        resourceType is! String ||
        !_auditTokenPattern.hasMatch(resourceType) ||
        reasonCode is! String ||
        reasonCode.isEmpty ||
        entryPoint is! String ||
        entryPoint.isEmpty ||
        entryPoint.length > 128) {
      throw const FormatException('INVALID_AUDIT_METADATA');
    }
    final rawLinks = map['links'];
    if (rawLinks is! List<Object?> || rawLinks.isNotEmpty) {
      throw const FormatException('INVALID_AUDIT_LINKS');
    }
    final rawChanges = map['changes'];
    if (rawChanges is! List<Object?>) {
      throw const FormatException('INVALID_AUDIT_CHANGES');
    }
    final rawRevBefore = map['revisionBefore'];
    final rawRevAfter = map['revisionAfter'];
    return AuditEventDto(
      schemaVersion: 1,
      id: requireWireUuid(map['id']),
      workspaceId: requireWireUuid(map['workspaceId']),
      actorType: 'USER',
      actorId: requireWireUuid(map['actorId']),
      action: action,
      resourceType: resourceType,
      resourceId: requireWireUuid(map['resourceId']),
      phase: 'MUTATION',
      result: 'COMMITTED',
      reasonCode: reasonCode,
      revisionBefore: rawRevBefore == null
          ? null
          : requireWireInt(rawRevBefore, min: 0),
      revisionAfter: rawRevAfter == null
          ? null
          : requireWireInt(rawRevAfter, min: 1),
      changes: List<AuditChangeFieldDto>.unmodifiable(
        rawChanges.map(AuditChangeFieldDto.fromJson),
      ),
      occurredAtUtc: requireWireUtc(map['occurredAt']),
      createdAtUtc: requireWireUtc(map['createdAt']),
      correlationId: requireWireUuid(map['correlationId']),
      entryPoint: entryPoint,
    );
  }
}

/// Trang kết quả từ `GET /api/v1/audit-logs` kèm phạm vi phủ đã xác nhận từ `X-Audit-Coverage`.
final class AuditLogPageDto {
  /// Giữ danh sách sự kiện thuộc đúng workspace, `nextCursor` và nhãn coverage header.
  const AuditLogPageDto({
    required this.items,
    required this.nextCursor,
    this.coverageHeader,
  });

  final List<AuditEventDto> items;
  final String? nextCursor;
  final String? coverageHeader;

  /// Giải mã `AuditPage` đóng cấu trúc và lọc/chặn mọi bản ghi ngoại lai khác workspace.
  /// Input
  /// Param: value — payload JSON trang audit.
  /// Param: expectedWorkspaceId — UUID workspace đang truy vấn để chặn rò rỉ chéo workspace.
  /// Param: coverageHeader — giá trị header `X-Audit-Coverage` nhận từ response (tùy chọn).
  /// Output: `AuditLogPageDto` đã xác thực scope.
  /// Errors: `FormatException` nếu payload sai cấu trúc hoặc chứa bản ghi khác workspace.
  factory AuditLogPageDto.fromJson(
    Object? value, {
    required String expectedWorkspaceId,
    String? coverageHeader,
  }) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'items', 'nextCursor'},
    );
    final rawItems = map['items'];
    if (rawItems is! List<Object?>) {
      throw const FormatException('INVALID_AUDIT_ITEMS');
    }
    final nextCursor = map['nextCursor'];
    if (nextCursor != null && (nextCursor is! String || nextCursor.isEmpty)) {
      throw const FormatException('INVALID_AUDIT_CURSOR');
    }
    if (coverageHeader != null &&
        !allowedAuditCoverageHeaders.contains(coverageHeader)) {
      throw const FormatException('UNSUPPORTED_AUDIT_COVERAGE_HEADER');
    }
    final parsed = <AuditEventDto>[];
    final normalizedExpected = expectedWorkspaceId.toLowerCase();
    for (final raw in rawItems) {
      final item = AuditEventDto.fromJson(raw);
      if (item.workspaceId.toLowerCase() != normalizedExpected) {
        throw const FormatException('CROSS_WORKSPACE_AUDIT_EVENT');
      }
      parsed.add(item);
    }
    return AuditLogPageDto(
      items: List<AuditEventDto>.unmodifiable(parsed),
      nextCursor: nextCursor as String?,
      coverageHeader: coverageHeader,
    );
  }
}

/// Bộ lọc truy vấn chỉ đọc cho `GET /api/v1/audit-logs` (`FEAT-TN-040`).
final class AuditLogQuery {
  /// Khởi tạo bộ lọc theo đặc tả `ProjectionFilters` của backend `workspace_reads`.
  const AuditLogQuery({
    this.fromUtc,
    this.toUtc,
    this.actorId,
    this.action,
    this.resourceType,
    this.resourceId,
    this.correlationId,
    this.cursor,
    this.limit = 20,
  });

  final String? fromUtc;
  final String? toUtc;
  final String? actorId;
  final String? action;
  final String? resourceType;
  final String? resourceId;
  final String? correlationId;
  final String? cursor;
  final int limit;

  /// Chuyển thành query parameters đã xác thực, không chứa khoảng trắng hay ký tự điều khiển.
  Map<String, String> toQueryParameters() {
    final params = <String, String>{'limit': '${limit.clamp(1, 100)}'};
    if (fromUtc != null && fromUtc!.isNotEmpty) {
      params['from'] = requireWireUtc(fromUtc);
    }
    if (toUtc != null && toUtc!.isNotEmpty) {
      params['to'] = requireWireUtc(toUtc);
    }
    if (actorId != null && actorId!.isNotEmpty) {
      params['actorId'] = requireWireUuid(actorId);
    }
    if (action != null && action!.isNotEmpty) {
      if (!_auditTokenPattern.hasMatch(action!)) {
        throw const FormatException('INVALID_AUDIT_QUERY_ACTION');
      }
      params['action'] = action!;
    }
    if (resourceType != null && resourceType!.isNotEmpty) {
      if (!_auditTokenPattern.hasMatch(resourceType!)) {
        throw const FormatException('INVALID_AUDIT_QUERY_RESOURCE_TYPE');
      }
      params['resourceType'] = resourceType!;
    }
    if (resourceId != null && resourceId!.isNotEmpty) {
      params['resourceId'] = requireWireUuid(resourceId);
    }
    if (correlationId != null && correlationId!.isNotEmpty) {
      params['correlationId'] = requireWireUuid(correlationId);
    }
    if (cursor != null && cursor!.isNotEmpty) {
      params['cursor'] = cursor!;
    }
    return params;
  }
}
