import 'package:flutter/foundation.dart';

import '../../batch3/data/batch3_capability_gates.dart';
import '../../batch3/data/batch3_http_transport.dart';
import '../data/audit_log_models.dart';
import '../data/http_audit_repository.dart';

/// Controller chỉ đọc nhật ký kiểm toán workspace cho Admin (`FEAT-TN-040`).
/// Tự động dọn sạch dữ liệu khi đổi account, workspace hoặc mất quyền Admin.
final class AuditLogController extends ChangeNotifier {
  /// Khởi tạo controller gắn scope `(accountId, workspaceId, isWorkspaceAdmin)`.
  AuditLogController({
    required AuditLogRepository repository,
    required String accountId,
    required String workspaceId,
    required bool isWorkspaceAdmin,
    int sessionGeneration = 0,
    int contextGeneration = 0,
  }) : _repository = repository,
       _accountId = accountId,
       _workspaceId = workspaceId,
       _isWorkspaceAdmin = isWorkspaceAdmin,
       _sessionGeneration = sessionGeneration,
       _contextGeneration = contextGeneration;

  final AuditLogRepository _repository;

  String _accountId;
  String _workspaceId;
  bool _isWorkspaceAdmin;
  int _sessionGeneration;
  int _contextGeneration;
  bool _disposed = false;

  bool _loading = false;
  List<AuditEventDto> _items = const [];
  String? _nextCursor;
  String? _coverageHeader;
  String? _statusMessage;
  String? _correlationFilter;
  String? _resourceTypeFilter;

  /// Output: bảng cổng năng lực hiện hành.
  Batch3CapabilityRegistry get capabilities => _repository.capabilities;

  /// Output: true nếu thành viên hiện hành là ADMIN trong workspace.
  bool get isWorkspaceAdmin => _isWorkspaceAdmin;

  /// Output: đang tải nhật ký kiểm toán hay không.
  bool get loading => _loading;

  /// Output: danh sách sự kiện audit đã kiểm định phạm vi workspace và ẩn giá trị nhạy cảm.
  List<AuditEventDto> get items => _items;

  /// Output: còn trang kế tiếp hay không.
  bool get hasMore => _nextCursor != null;

  /// Output: giá trị `X-Audit-Coverage` từ phản hồi gần nhất (`verified-batch3-http-v1` / `verified-batch3-rule-http-v1`).
  String? get coverageHeader => _coverageHeader;

  /// Output: thông điệp trạng thái hoặc lỗi an toàn.
  String? get statusMessage => _statusMessage;

  /// Output: bộ lọc `correlationId` hiện hành nếu có.
  String? get correlationFilter => _correlationFilter;

  /// Output: bộ lọc `resourceType` hiện hành nếu có.
  String? get resourceTypeFilter => _resourceTypeFilter;

  /// Cập nhật phạm vi auth/workspace; xóa sạch nhật ký cũ ngay khi đổi ngữ cảnh.
  void updateScope({
    required String accountId,
    required String workspaceId,
    required bool isWorkspaceAdmin,
    required int sessionGeneration,
    required int contextGeneration,
  }) {
    if (_disposed) return;
    if (accountId == _accountId &&
        workspaceId == _workspaceId &&
        isWorkspaceAdmin == _isWorkspaceAdmin &&
        sessionGeneration == _sessionGeneration &&
        contextGeneration == _contextGeneration) {
      return;
    }
    _accountId = accountId;
    _workspaceId = workspaceId;
    _isWorkspaceAdmin = isWorkspaceAdmin;
    _sessionGeneration = sessionGeneration;
    _contextGeneration = contextGeneration;
    _loading = false;
    _items = const [];
    _nextCursor = null;
    _coverageHeader = null;
    _statusMessage = null;
    _correlationFilter = null;
    _resourceTypeFilter = null;
    notifyListeners();
  }

  /// Tải trang audit logs theo bộ lọc tùy chọn (`correlationId`, `resourceType`).
  /// Input
  /// Param: loadMore — true để nối thêm trang kế tiếp theo con trỏ opaque.
  /// Param: correlationId — UUID correlation cần tra cứu; bỏ qua nếu giữ nguyên bộ lọc khi `loadMore == true`.
  /// Param: resourceType — loại tài nguyên (`RULE`, `MEMBERSHIP`, `NOTIFICATION`, ...).
  Future<void> loadAuditLogs({
    bool loadMore = false,
    String? correlationId,
    String? resourceType,
  }) async {
    if (_disposed) return;
    if (!_isWorkspaceAdmin) {
      _items = const [];
      _nextCursor = null;
      _statusMessage = 'Chỉ Quản trị viên (ADMIN) mới có quyền đọc nhật ký kiểm toán workspace.';
      notifyListeners();
      return;
    }
    if (!capabilities.isReady(Batch3CapabilityId.adminAuditLogs)) {
      _statusMessage = capabilities
          .describe(Batch3CapabilityId.adminAuditLogs)
          .reason;
      notifyListeners();
      return;
    }
    if (!loadMore) {
      _correlationFilter = correlationId?.trim().isEmpty ?? true
          ? null
          : correlationId!.trim();
      _resourceTypeFilter = resourceType?.trim().isEmpty ?? true
          ? null
          : resourceType!.trim();
    }
    final cursor = loadMore ? _nextCursor : null;
    if (loadMore && cursor == null) return;

    final capturedAccount = _accountId;
    final capturedWorkspace = _workspaceId;
    final capturedContext = _contextGeneration;
    _loading = true;
    _statusMessage = 'Đang tải nhật ký kiểm toán...';
    notifyListeners();

    try {
      final page = await _repository.listAuditLogs(
        capturedWorkspace,
        query: AuditLogQuery(
          correlationId: _correlationFilter,
          resourceType: _resourceTypeFilter,
          cursor: cursor,
        ),
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _workspaceId == capturedWorkspace &&
            _contextGeneration == capturedContext,
      );
      if (_disposed || _contextGeneration != capturedContext) return;
      _items = loadMore
          ? List<AuditEventDto>.unmodifiable([..._items, ...page.items])
          : page.items;
      _nextCursor = page.nextCursor;
      _coverageHeader = page.coverageHeader ?? _coverageHeader;
      _statusMessage = _items.isEmpty
          ? 'Chưa có bản ghi kiểm toán phù hợp bộ lọc trong workspace này.'
          : null;
    } on FormatException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      _statusMessage = 'Bộ lọc audit không hợp lệ (${e.message}).';
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      if (e.status == 403 || e.status == 401) {
        _items = const [];
        _nextCursor = null;
      }
      _statusMessage = e.correlationId != null
          ? '${e.message} (correlationId=${e.correlationId})'
          : e.message;
    } finally {
      if (!_disposed) {
        _loading = false;
        notifyListeners();
      }
    }
  }

  /// Hủy controller an toàn.
  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
