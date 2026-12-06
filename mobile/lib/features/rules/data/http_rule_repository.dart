import '../../../core/validation/batch_wire.dart';
import '../../auth/data/workspace_transport.dart';
import '../../devices/data/device_detail_snapshot.dart';
import 'rule_draft_models.dart';
import 'rule_draft_validator.dart';

/// Ranh giới repository cho các thao tác owner-only của `RuleDraft` (`FEAT-TN-023` & `022` CAS).
abstract interface class RuleRepository {
  /// Liệt kê danh sách Rule thuộc quyền sở hữu của người dùng hiện tại (`GET /api/v1/rules`).
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: limit — số bản ghi mỗi trang (1..100, mặc định 20).
  /// Param: cursor — con trỏ opaque trang tiếp theo hoặc null cho trang đầu.
  /// Output: `RulePage` đã kiểm owner/workspace và không trùng định danh.
  Future<RulePage> listRules(
    String workspaceId, {
    int limit = 20,
    String? cursor,
  });

  /// Đọc chi tiết bản nháp Rule kèm kiểm tra ETag aggregate (`GET /api/v1/rules/{id}/draft`).
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: ruleId — UUID rule thuộc owner hiện tại.
  /// Output: `RuleDraft` phẳng hợp chuẩn v1.
  Future<RuleDraft> getRuleDraft(String workspaceId, String ruleId);

  /// Tạo mới Rule ở trạng thái `DRAFT` (`POST /api/v1/rules`); tuyệt đối không tự gửi lại khi mất phản hồi.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: content — 6 trường nội dung schema v1.
  /// Param: deviceSources — metadata thiết bị đã nạp để kiểm binding trước khi gửi.
  /// Output: `RuleDraft` vừa tạo (`status == DRAFT`, `revision == 1`, `draftRevision == 1`).
  Future<RuleDraft> createRuleDraft(
    String workspaceId,
    RuleDraftContent content, {
    Map<String, PinnedRuleDeviceSource>? deviceSources,
  });

  /// Cập nhật bản nháp Rule qua `PATCH /api/v1/rules/{id}/draft` với header `If-Match` aggregate revision.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: ruleId — UUID rule cần cập nhật.
  /// Param: expectedRevision — giá trị `revision` aggregate hiện tại dùng cho `If-Match`.
  /// Param: base — bản gốc dùng xác định các top-level field thay đổi.
  /// Param: working — bản nháp người dùng muốn lưu.
  /// Param: deviceSources — metadata thiết bị đã nạp trong catalog.
  /// Param: allowNoOp — cho phép gửi PATCH hợp lệ khi nội dung không đổi (`noOp: true`).
  /// Output: `RuleDraft` canonical mới với `revision` và `draftRevision` tăng thêm 1.
  Future<RuleDraft> patchRuleDraft(
    String workspaceId,
    String ruleId, {
    required int expectedRevision,
    required RuleDraftContent base,
    required RuleDraftContent working,
    Map<String, PinnedRuleDeviceSource>? deviceSources,
    bool allowNoOp = true,
  });

  /// Đọc metadata chi tiết thiết bị đã pin (`GET /api/v1/devices/{id}`) để kiểm capability binding.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: deviceId — UUID thiết bị cần đọc.
  /// Output: `PinnedRuleDeviceSource` đã kiểm phạm vi workspace.
  Future<PinnedRuleDeviceSource> getDeviceSource(
    String workspaceId,
    String deviceId,
  );
}

/// Triển khai HTTP thực tế cho `RuleRepository` qua `WorkspaceTransport` đã gắn bearer + `X-Workspace-Id`.
final class HttpRuleRepository implements RuleRepository {
  /// Khởi tạo repository gắn chặt `accountId` hiện tại để chống lộ/hiển thị dữ liệu khác owner.
  /// Input
  /// Param: _transport — transport workspace giữ bearer trong data layer.
  /// Param: accountId — UUID tài khoản đang đăng nhập dùng đối chiếu `ownerId`.
  const HttpRuleRepository(this._transport, this.accountId);

  final WorkspaceTransport _transport;
  final String accountId;

  /// Đọc trang danh sách Rule owner-only và giữ nguyên cursor opaque.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: limit — kích thước trang từ 1 đến 100.
  /// Param: cursor — con trỏ trang trước nếu phân trang.
  /// Output: `RulePage` đã kiểm đóng cấu trúc.
  /// Errors: `FormatException` khi wire sai cấu trúc/scope, `WorkspaceFailure` khi HTTP lỗi.
  @override
  Future<RulePage> listRules(
    String workspaceId, {
    int limit = 20,
    String? cursor,
  }) async {
    final safeLimit = limit.clamp(1, 100);
    final response = await _transport(
      workspaceId,
      WorkspaceRequest(
        const ['rules'],
        method: 'GET',
        query: {
          'limit': '$safeLimit',
          if (wireCursor(cursor) case final value?) 'cursor': value,
        },
      ),
    );
    return parseRulePage(
      response.json,
      workspaceId: workspaceId,
      accountId: accountId,
    );
  }

  /// Đọc chi tiết bản nháp Rule, đối chiếu `ownerId`/`workspaceId` và header `ETag` aggregate.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: ruleId — UUID rule cần đọc.
  /// Output: `RuleDraft` hợp chuẩn v1.
  /// Errors: `UnsupportedRuleSchemaException`, `FormatException` hoặc `WorkspaceFailure`.
  @override
  Future<RuleDraft> getRuleDraft(String workspaceId, String ruleId) async {
    final normalizedRuleId = _requireRuleUuid(ruleId);
    final response = await _transport(
      workspaceId,
      WorkspaceRequest(['rules', normalizedRuleId, 'draft'], method: 'GET'),
    );
    return _parseAndVerifyRuleDraftResponse(
      response,
      workspaceId: workspaceId,
      expectedRuleId: normalizedRuleId,
    );
  }

  /// Tạo Rule `DRAFT` mới qua `POST /api/v1/rules`; không tự retry khi lỗi mạng/5xx.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: content — nội dung bản nháp hợp lệ schema v1.
  /// Param: deviceSources — map thiết bị đã nạp.
  /// Output: `RuleDraft` mới với `status == DRAFT`, `revision == 1`.
  /// Errors: `WorkspaceFailure` (422 validation, 413 payload, 403/503...) hoặc `FormatException`.
  @override
  Future<RuleDraft> createRuleDraft(
    String workspaceId,
    RuleDraftContent content, {
    Map<String, PinnedRuleDeviceSource>? deviceSources,
  }) async {
    final payload = buildRuleCreatePayload(
      content,
      deviceSources: deviceSources,
    );
    final response = await _transport(
      workspaceId,
      WorkspaceRequest(
        const ['rules'],
        method: 'POST',
        body: payload,
        successStatus: 201,
      ),
    );
    final draft = _parseAndVerifyRuleDraftResponse(
      response,
      workspaceId: workspaceId,
    );
    if (draft.status != RuleStatus.draft ||
        draft.revision != 1 ||
        draft.draftRevision != 1) {
      throw const FormatException('INVALID_CREATED_RULE_STATE');
    }
    return draft;
  }

  /// Cập nhật bản nháp Rule bằng `PATCH` kèm `If-Match` aggregate revision và kiểm ETag trả về.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: ruleId — UUID rule cần cập nhật.
  /// Param: expectedRevision — `revision` aggregate hiện hành.
  /// Param: base — bản gốc trên server dùng tính diff top-level.
  /// Param: working — bản nháp mới muốn lưu.
  /// Param: deviceSources — map thiết bị đã nạp.
  /// Param: allowNoOp — cho phép gửi PATCH no-op hợp lệ.
  /// Output: `RuleDraft` canonical mới từ server.
  /// Errors: `WorkspaceFailure` (412/428/409/422/404/403/503) hoặc `FormatException`.
  @override
  Future<RuleDraft> patchRuleDraft(
    String workspaceId,
    String ruleId, {
    required int expectedRevision,
    required RuleDraftContent base,
    required RuleDraftContent working,
    Map<String, PinnedRuleDeviceSource>? deviceSources,
    bool allowNoOp = true,
  }) async {
    if (expectedRevision < 1 || expectedRevision > maxRuleRevision) {
      throw const WorkspaceFailure('INVALID_IF_MATCH', status: 400);
    }
    final normalizedRuleId = _requireRuleUuid(ruleId);
    final payload = buildRulePatchPayload(
      base,
      working,
      deviceSources: deviceSources,
      allowNoOp: allowNoOp,
    );
    final response = await _transport(
      workspaceId,
      WorkspaceRequest(
        ['rules', normalizedRuleId, 'draft'],
        method: 'PATCH',
        body: payload,
        expectedRevision: expectedRevision,
        successStatus: 200,
      ),
    );
    return _parseAndVerifyRuleDraftResponse(
      response,
      workspaceId: workspaceId,
      expectedRuleId: normalizedRuleId,
    );
  }

  /// Tải chi tiết thiết bị đã pin (`GET /api/v1/devices/{id}`) cho picker/validator của rule editor.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: deviceId — UUID thiết bị cần nạp.
  /// Output: `PinnedRuleDeviceSource` hợp lệ trong đúng workspace.
  @override
  Future<PinnedRuleDeviceSource> getDeviceSource(
    String workspaceId,
    String deviceId,
  ) async {
    final normalizedDeviceId = _requireRuleUuid(deviceId);
    final response = await _transport(
      workspaceId,
      WorkspaceRequest(['devices', normalizedDeviceId], method: 'GET'),
    );
    final snapshot = DeviceDetailSnapshot.fromJson(response.json);
    if (!sameWireId(snapshot.id, normalizedDeviceId) ||
        !sameWireId(snapshot.workspaceId, workspaceId)) {
      throw const FormatException('DEVICE_SCOPE_MISMATCH');
    }
    return PinnedRuleDeviceSource.fromDeviceSnapshot(snapshot);
  }

  /// Kiểm tra định danh rule hợp lệ trước khi tạo URL segment; lỗi định dạng quy về 404 kín.
  String _requireRuleUuid(String id) {
    final trimmed = id.trim();
    if (!isRuleContractUuid(trimmed)) {
      throw const WorkspaceFailure('RULE_NOT_FOUND', status: 404);
    }
    return trimmed;
  }

  /// Giải mã `RuleDraft`, đối chiếu owner/workspace và bắt buộc ETag khớp đúng aggregate `revision`.
  RuleDraft _parseAndVerifyRuleDraftResponse(
    WorkspaceResponse response, {
    required String workspaceId,
    String? expectedRuleId,
  }) {
    final draft = RuleDraft.fromJson(response.json);
    if (!sameWireId(draft.workspaceId, workspaceId) ||
        !sameWireId(draft.ownerId, accountId) ||
        (expectedRuleId != null && !sameWireId(draft.id, expectedRuleId))) {
      throw const FormatException('RULE_SCOPE_MISMATCH');
    }
    // Bắt buộc header ETag strong phải bằng đúng aggregate `revision`, không phải `draftRevision`.
    final etagRevision = parseRuleEtagRevision(response.headers['etag']);
    if (etagRevision == null || etagRevision != draft.revision) {
      throw const FormatException('RULE_ETAG_MISMATCH');
    }
    return draft;
  }

  /// Tra cứu thiết bị thuộc workspace theo exact `serial` (`GET /api/v1/devices?serial=...`, chỉ dùng cho ADMIN).
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: serial — chuỗi serial cần tìm.
  /// Output: danh sách UUID thiết bị khớp scope workspace (tối đa 100).
  Future<List<String>> lookupDeviceIdsBySerial(
    String workspaceId,
    String serial,
  ) async {
    final trimmed = serial.trim();
    if (trimmed.isEmpty) return const [];
    final response = await _transport(
      workspaceId,
      WorkspaceRequest(
        const ['devices'],
        method: 'GET',
        query: {'serial': trimmed},
      ),
    );
    final body = wireObject(response.json, const {'items', 'nextCursor'});
    final rawItems = wireType<List<Object?>>(body['items']);
    final ids = <String>[];
    for (final raw in rawItems) {
      if (raw is! Map<String, Object?>) {
        throw const FormatException('INVALID_DEVICE_RECOVERY_ITEM');
      }
      final id = wireUuid(raw['id']);
      final itemWorkspaceId = wireUuid(raw['workspaceId']);
      if (!sameWireId(itemWorkspaceId, workspaceId)) {
        throw const FormatException('CROSS_WORKSPACE_DEVICE_RECOVERY');
      }
      ids.add(id);
    }
    return List<String>.unmodifiable(ids);
  }
}

/// Phân tích `RulePage` từ `GET /api/v1/rules`, kiểm chặt quyền owner/workspace và chống trùng ID.
/// Input
/// Param: value — payload JSON đã decode.
/// Param: workspaceId — UUID workspace mong đợi.
/// Param: accountId — UUID owner mong đợi.
/// Output: `RulePage` bất biến.
/// Errors: `FormatException` nếu sai cấu trúc, dư trường hoặc sai owner/workspace.
RulePage parseRulePage(
  Object? value, {
  required String workspaceId,
  required String accountId,
}) {
  final body = wireObject(value, const {'items', 'nextCursor'});
  final rawItems = wireType<List<Object?>>(body['items']);
  if (rawItems.length > 100) {
    throw const FormatException('INVALID_RULE_PAGE');
  }
  final seenIds = <String>{};
  final items = <RuleSummary>[];
  for (final item in rawItems) {
    final summary = RuleSummary.fromJson(item);
    if (!sameWireId(summary.workspaceId, workspaceId) ||
        !sameWireId(summary.ownerId, accountId) ||
        !seenIds.add(summary.id.toLowerCase())) {
      throw const FormatException('INVALID_RULE_PAGE_SCOPE');
    }
    items.add(summary);
  }
  return RulePage(items: items, nextCursor: wireCursor(body['nextCursor']));
}
