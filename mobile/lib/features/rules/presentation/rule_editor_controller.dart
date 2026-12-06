import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../auth/data/workspace_transport.dart';
import '../../rules_parity/data/rule_parity_models.dart';
import '../data/http_rule_repository.dart';
import '../data/rule_draft_models.dart';
import '../data/rule_draft_validator.dart';
import 'rule_draft_state.dart';

/// Trạng thái tải danh sách Rule owner-only (`FEAT-TN-023` / `042` / `043`).
enum RuleListPhase {
  loading,
  ready,
  loadingMore,
  offline,
  staleCursor,
  permissionDenied,
  authRequired,
  error,
}

/// Trạng thái nạp một thiết bị vào catalog cục bộ phục vụ binding RuleDraft.
final class RuleDeviceCatalogEntry {
  /// Khởi tạo trạng thái của thiết bị theo UUID trong RAM.
  /// Input
  /// Param: status — `loading`, `loaded`, hoặc `unavailable`.
  /// Param: source — metadata thiết bị đã pin khi tải thành công.
  /// Param: errorCode — mã lỗi an toàn nếu tải thất bại/bị từ chối.
  const RuleDeviceCatalogEntry._({
    required this.status,
    this.source,
    this.errorCode,
  });

  /// Tạo entry đang tải.
  const RuleDeviceCatalogEntry.loading() : this._(status: 'loading');

  /// Tạo entry đã nạp thành công.
  const RuleDeviceCatalogEntry.loaded(PinnedRuleDeviceSource source)
    : this._(status: 'loaded', source: source);

  /// Tạo entry không khả dụng/bị từ chối quyền.
  const RuleDeviceCatalogEntry.unavailable(String errorCode)
    : this._(status: 'unavailable', errorCode: errorCode);

  final String status;
  final PinnedRuleDeviceSource? source;
  final String? errorCode;
}

/// Controller điều phối danh sách Rule, trình soạn thảo 023-G và CAS 022 gắn với `contextGeneration`.
final class RuleEditorController extends ChangeNotifier {
  /// Khởi tạo controller cho một scope `(accountId, workspaceId)` xác định.
  /// Input
  /// Param: repository — `RuleRepository` owner-scoped (không giữ token/credential).
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: accountId — UUID tài khoản đang đăng nhập.
  /// Param: onSessionExpired — callback khóa phạm vi khi nhận 401/phiên hết hạn.
  RuleEditorController({
    required RuleRepository repository,
    required this.workspaceId,
    required this.accountId,
    this.onSessionExpired,
    this.lookupDeviceIdsBySerial,
  }) : _repository = repository;

  final RuleRepository _repository;
  final String workspaceId;
  final String accountId;
  final VoidCallback? onSessionExpired;
  final Future<List<String>> Function(String serial)? lookupDeviceIdsBySerial;

  /// Đúng khi cấu hình cho phép tra cứu thiết bị theo exact `serial` (chỉ ADMIN).
  bool get canLookupBySerial => lookupDeviceIdsBySerial != null;

  int _contextGeneration = 0;
  bool _disposed = false;
  bool _inEditor = false;

  RuleListPhase _listPhase = RuleListPhase.loading;
  List<RuleSummary> _items = const [];
  String? _nextCursor;
  final _seenCursors = <String>{};
  String? _listError;
  String? _lastSyncedAt;

  String? _selectedRuleId;
  bool _loadingDetail = false;
  String? _detailError;
  bool _saving = false;
  String? _actionStatus;
  List<WorkspaceFieldError> _serverFieldErrors = const [];
  RuleEditorState _editor = RuleEditorState.initial();

  final Map<String, RuleDeviceCatalogEntry> _deviceCatalog = {};
  String? _catalogNotice;

  /// Thế hệ ngữ cảnh hiện tại dùng để loại bỏ callback lỗi thời khi đổi workspace/auth.
  int get contextGeneration => _contextGeneration;

  /// Đánh dấu giao diện đang mở màn hình trình soạn thảo rule hay danh sách.
  bool get inEditor => _inEditor;

  /// Pha trạng thái hiện tại của danh sách rule.
  RuleListPhase get listPhase => _listPhase;

  /// Danh sách các mục `RuleSummary` đã nạp cho workspace hiện tại.
  List<RuleSummary> get items => _items;

  /// Cho biết còn trang tiếp theo trong danh sách rule hay không.
  bool get hasMore => _nextCursor != null;

  /// Thông điệp lỗi khi tải hoặc phân trang danh sách rule (nếu có).
  String? get listError => _listError;

  /// Mốc thời gian đồng bộ danh sách gần nhất trả về từ server.
  String? get lastSyncedAt => _lastSyncedAt;

  /// Đúng khi danh sách rule đã tải xong và xác nhận hoàn toàn rỗng.
  bool get isConfirmedEmpty =>
      _listPhase == RuleListPhase.ready && _items.isEmpty;

  /// Định danh rule đang được mở trong trình soạn thảo (null khi tạo mới).
  String? get selectedRuleId => _selectedRuleId;

  /// Đang tải chi tiết bản nháp rule từ máy chủ.
  bool get loadingDetail => _loadingDetail;

  /// Lỗi khi tải chi tiết bản nháp rule (nếu có).
  String? get detailError => _detailError;

  /// Đang thực hiện gọi POST/PATCH lưu bản nháp rule.
  bool get saving => _saving;

  /// Thông báo trạng thái hành động mới nhất cho người dùng (lưu, nạp lại, xung đột...).
  String? get actionStatus => _actionStatus;

  /// Danh sách lỗi từng trường trả về từ server trong lần lưu gần nhất.
  List<WorkspaceFieldError> get serverFieldErrors => _serverFieldErrors;

  /// Trạng thái bất biến của trình soạn thảo bản nháp và giải quyết xung đột CAS.
  RuleEditorState get editor => _editor;

  /// Danh mục chỉ đọc các thiết bị đã nạp để hiển thị tên và ràng buộc stream.
  Map<String, RuleDeviceCatalogEntry> get deviceCatalog =>
      Map.unmodifiable(_deviceCatalog);

  /// Thông báo lỗi hoặc cảnh báo khi nạp thông tin thiết bị (nếu có).
  String? get catalogNotice => _catalogNotice;

  /// Tập thiết bị đã nạp hoàn chỉnh truyền cho `validateRuleDraftCandidate` và picker UI.
  Map<String, PinnedRuleDeviceSource> get loadedDeviceSources => {
    for (final entry in _deviceCatalog.entries)
      if (entry.value.source case final source?) entry.key: source,
  };

  /// Danh sách lỗi validation cục bộ được tính từ `working` và `loadedDeviceSources`.
  List<WorkspaceFieldError> get clientFieldErrors => validateRuleDraftCandidate(
    _editor.working,
    deviceSources: loadedDeviceSources,
  );

  /// Danh sách lỗi tổng hợp (ưu tiên hiển thị lỗi server nếu có cùng lỗi client).
  List<WorkspaceFieldError> get combinedFieldErrors => [
    ..._serverFieldErrors,
    ...clientFieldErrors,
  ];

  /// Kiểm tra còn gắn cây và đúng `contextGeneration` để loại bỏ phản hồi muộn.
  bool _isCurrent(int generation) =>
      !_disposed && generation == _contextGeneration;

  /// Tăng `contextGeneration`, xóa sạch dữ liệu nhạy cảm khi thoát hoặc đổi scope.
  void purgeForContextChange() {
    _contextGeneration++;
    _inEditor = false;
    _items = const [];
    _nextCursor = null;
    _seenCursors.clear();
    _listError = null;
    _lastSyncedAt = null;
    _selectedRuleId = null;
    _loadingDetail = false;
    _detailError = null;
    _saving = false;
    _actionStatus = null;
    _serverFieldErrors = const [];
    _editor = purgeRuleEditorState(_editor.editGeneration);
    _deviceCatalog.clear();
    _catalogNotice = null;
    if (!_disposed) notifyListeners();
  }

  /// Giải phóng controller và xóa draft khỏi RAM.
  @override
  void dispose() {
    _disposed = true;
    _contextGeneration++;
    _items = const [];
    _deviceCatalog.clear();
    _editor = purgeRuleEditorState(_editor.editGeneration);
    super.dispose();
  }

  /// Tải danh sách Rule owner-only trang đầu hoặc trang kế tiếp theo `cursor`.
  /// Input
  /// Param: more — true khi bấm Tải thêm theo `nextCursor` hiện hành.
  Future<void> loadRules({bool more = false}) async {
    final cursor = more ? _nextCursor : null;
    if (more &&
        (cursor == null ||
            _listPhase != RuleListPhase.ready ||
            !_seenCursors.add(cursor))) {
      return;
    }
    final generation = more ? _contextGeneration : ++_contextGeneration;
    if (!more) {
      _seenCursors.clear();
      _listPhase = RuleListPhase.loading;
      _listError = null;
    } else {
      _listPhase = RuleListPhase.loadingMore;
      _listError = null;
    }
    notifyListeners();

    try {
      final page = await _repository.listRules(
        workspaceId,
        limit: 20,
        cursor: cursor,
      );
      if (!_isCurrent(generation)) return;
      if (more) {
        final seenIds = {for (final item in _items) item.id.toLowerCase()};
        _items = List.unmodifiable([
          ..._items,
          for (final item in page.items)
            if (seenIds.add(item.id.toLowerCase())) item,
        ]);
      } else {
        _items = page.items;
      }
      _nextCursor = page.nextCursor;
      _listPhase = RuleListPhase.ready;
      _lastSyncedAt = DateTime.now().toUtc().toIso8601String();
      _listError = null;
    } on WorkspaceFailure catch (failure) {
      if (!_isCurrent(generation)) return;
      if (_handleAuthFailure(failure)) return;
      if (failure.code == 'CURSOR_INVALID') {
        _nextCursor = null;
        _seenCursors.clear();
        _listPhase = RuleListPhase.staleCursor;
        _listError = 'Con trỏ phân trang đã hết hiệu lực. Vui lòng tải lại.';
      } else if (failure.code == 'NETWORK_UNAVAILABLE') {
        _listPhase = RuleListPhase.offline;
        _listError = 'Không có kết nối mạng tới máy chủ.';
      } else if (failure.status == 403 || failure.code == 'FORBIDDEN') {
        _listPhase = RuleListPhase.permissionDenied;
        _listError = 'Không có quyền truy cập danh sách Rule trong workspace.';
      } else {
        _listPhase = RuleListPhase.error;
        _listError = formatRuleFailureMessage(failure);
      }
    } on Exception {
      if (!_isCurrent(generation)) return;
      _listPhase = RuleListPhase.error;
      _listError = 'Dữ liệu danh sách Rule không hợp lệ theo hợp đồng v1.';
    }
    if (_isCurrent(generation)) notifyListeners();
  }

  /// Mở màn soạn thảo tạo mới Rule (`base: null`, `MANUAL` + `NOTIFY` mặc định).
  void startNewRule() {
    _inEditor = true;
    _selectedRuleId = null;
    _loadingDetail = false;
    _detailError = null;
    _actionStatus = null;
    _serverFieldErrors = const [];
    _editor = RuleEditorState.initial(
      defaultName: 'Rule mới ${_items.length + 1}',
      editGeneration: _editor.editGeneration + 1,
    );
    notifyListeners();
  }

  /// Quay lại danh sách Rule từ trình soạn thảo (hủy request đang chờ bằng tăng generation nếu đang tải).
  void backToList() {
    if (!_inEditor) return;
    _inEditor = false;
    _loadingDetail = false;
    _detailError = null;
    _serverFieldErrors = const [];
    _actionStatus = null;
    notifyListeners();
  }

  /// Tải bản nháp Rule đầy đủ từ `GET /api/v1/rules/{id}/draft` và tự động nạp metadata thiết bị liên kết.
  /// Input
  /// Param: ruleId — UUID rule cần mở.
  /// Param: preserveWorking — true khi tải bản server mới nhất để đối chiếu xung đột 412.
  Future<void> openRuleDraft(
    String ruleId, {
    bool preserveWorking = false,
  }) async {
    final generation = _contextGeneration;
    _inEditor = true;
    _selectedRuleId = ruleId;
    if (!preserveWorking) {
      _loadingDetail = true;
      _detailError = null;
      _serverFieldErrors = const [];
      _actionStatus = null;
    } else if (_editor.conflict != null) {
      _editor = RuleEditorState(
        base: _editor.base,
        working: _editor.working,
        editGeneration: _editor.editGeneration,
        dirty: _editor.dirty,
        inFlightSave: _editor.inFlightSave,
        conflict: _editor.conflict!.copyWith(
          loadingServer: true,
          clearFetchError: true,
        ),
        unsupportedSchemaVersion: _editor.unsupportedSchemaVersion,
        lastCommitNotice: _editor.lastCommitNotice,
        uncertainSave: _editor.uncertainSave,
        stateConflictMessage: _editor.stateConflictMessage,
      );
    }
    notifyListeners();

    try {
      final dto = await _repository.getRuleDraft(workspaceId, ruleId);
      if (!_isCurrent(generation)) return;
      _editor = applyLoadedRuleDraft(
        _editor,
        dto,
        preserveWorking: preserveWorking,
      );
      _upsertSummary(dto.summary);
      _loadingDetail = false;
      _detailError = null;
      notifyListeners();

      // Tự động nạp metadata cho các thiết bị được tham chiếu trong bản nháp vừa tải.
      final refs = collectDistinctRuleDeviceIds(
        trigger: dto.trigger,
        conditions: dto.conditions,
        actions: dto.actions,
      );
      for (final devId in refs) {
        unawaited(loadDeviceSource(devId));
      }
    } on UnsupportedRuleSchemaException catch (error) {
      if (!_isCurrent(generation)) return;
      _editor = markUnsupportedRuleSchema(_editor, error.observedSchemaVersion);
      _loadingDetail = false;
      _detailError =
          'Rule này dùng schemaVersion ${error.observedSchemaVersion} mới hơn ứng dụng hiện tại; đã khóa chế độ chỉ đọc để tránh làm mất dữ liệu.';
      notifyListeners();
    } on WorkspaceFailure catch (failure) {
      if (!_isCurrent(generation)) return;
      if (_handleAuthFailure(failure)) return;
      if (failure.status == 404 || failure.status == 403) {
        _editor = purgeRuleEditorState(_editor.editGeneration);
        _selectedRuleId = null;
        _items = List.unmodifiable([
          for (final item in _items)
            if (item.id.toLowerCase() != ruleId.toLowerCase()) item,
        ]);
        _loadingDetail = false;
        _detailError = formatRuleFailureMessage(failure);
        notifyListeners();
        return;
      }
      final message = formatRuleFailureMessage(failure);
      if (preserveWorking) {
        _editor = markRuleConflictFetchFailed(_editor, message);
      } else {
        _detailError = message;
      }
      _loadingDetail = false;
      notifyListeners();
    } on Exception {
      if (!_isCurrent(generation)) return;
      const message = 'Không đọc được cấu trúc RuleDraft hợp lệ từ máy chủ.';
      if (preserveWorking) {
        _editor = markRuleConflictFetchFailed(_editor, message);
      } else {
        _detailError = message;
      }
      _loadingDetail = false;
      notifyListeners();
    }
  }

  /// Nạp metadata thiết bị theo UUID vào catalog cục bộ (`GET /api/v1/devices/{id}`).
  /// Input
  /// Param: rawDeviceId — UUID thiết bị cần kiểm quyền và đọc stream/capability.
  Future<void> loadDeviceSource(String rawDeviceId) async {
    final trimmed = rawDeviceId.trim();
    if (!isRuleContractUuid(trimmed)) {
      _catalogNotice = 'UUID thiết bị chưa đúng định dạng chuẩn.';
      notifyListeners();
      return;
    }
    _catalogNotice = null;
    final key = trimmed.toLowerCase();
    if (_deviceCatalog[key]?.status == 'loading') return;
    final generation = _contextGeneration;
    _deviceCatalog[key] = const RuleDeviceCatalogEntry.loading();
    notifyListeners();

    try {
      final source = await _repository.getDeviceSource(workspaceId, trimmed);
      if (!_isCurrent(generation)) return;
      _deviceCatalog[key] = RuleDeviceCatalogEntry.loaded(source);
    } on WorkspaceFailure catch (failure) {
      if (!_isCurrent(generation)) return;
      if (_handleAuthFailure(failure)) return;
      _deviceCatalog[key] = RuleDeviceCatalogEntry.unavailable(failure.code);
    } on Exception {
      if (!_isCurrent(generation)) return;
      _deviceCatalog[key] = const RuleDeviceCatalogEntry.unavailable(
        'BINDING_UNAVAILABLE',
      );
    }
    if (_isCurrent(generation)) notifyListeners();
  }

  /// Cập nhật `working` khi người dùng chỉnh sửa form và tăng `editGeneration`.
  /// Input
  /// Param: updater — hàm thuần chuyển đổi `RuleDraftContent`.
  void updateWorking(
    RuleDraftContent Function(RuleDraftContent current) updater,
  ) {
    final next = applyWorkingRuleEdit(_editor, updater);
    if (identical(next, _editor)) return;
    _editor = next;
    _serverFieldErrors = const [];
    _actionStatus = null;
    notifyListeners();
  }

  /// Lưu mới (`POST /api/v1/rules`) hoặc cập nhật (`PATCH /api/v1/rules/{id}/draft`) kèm `If-Match`.
  Future<void> saveRule() async {
    if (_editor.isReadOnly || _saving) return;
    final generation = _contextGeneration;
    _detailError = null;
    _serverFieldErrors = const [];
    _actionStatus = null;

    final localErrors = clientFieldErrors;
    if (localErrors.isNotEmpty) {
      _detailError =
          'Bản nháp còn ${localErrors.length} lỗi hợp lệ cần sửa trước khi lưu (${localErrors.first.path}: ${localErrors.first.code}).';
      notifyListeners();
      return;
    }

    _saving = true;
    final base = _editor.base;
    if (base == null) {
      notifyListeners();
      try {
        final created = await _repository.createRuleDraft(
          workspaceId,
          _editor.working,
          deviceSources: loadedDeviceSources,
        );
        if (!_isCurrent(generation)) return;
        _editor = commitRuleSaveSuccess(_editor, created);
        _selectedRuleId = created.id;
        _upsertSummary(created.summary, prepend: true);
        _actionStatus =
            'Đã tạo mới Rule "${created.name}" (${created.status.wireValue}, revision ${created.revision}, draftRevision ${created.draftRevision}).';
      } on WorkspaceFailure catch (failure) {
        if (!_isCurrent(generation)) return;
        if (_handleAuthFailure(failure)) return;
        if (failure.fieldErrors.isNotEmpty) {
          _serverFieldErrors = failure.fieldErrors;
        }
        _editor = handleRuleSaveFailure(_editor, failure);
        _detailError =
            '${formatRuleFailureMessage(failure)} Nếu vừa tạo mới và mất kết nối, hãy bấm "Tải lại danh sách" để đối soát (không tự gửi lại POST).';
      } on Exception {
        if (!_isCurrent(generation)) return;
        _editor = handleRuleSaveFailure(_editor, Exception('UNEXPECTED'));
        _detailError = 'Không xác nhận được phản hồi tạo Rule. Hãy tải lại danh sách để đối soát trước khi thử lại.';
      } finally {
        if (_isCurrent(generation)) {
          _saving = false;
          notifyListeners();
        }
      }
      return;
    }

    // Gửi PATCH kèm aggregate revision trong If-Match; giữ snapshot gửi để phát hiện chỉnh sửa khi đang bay.
    _editor = beginRulePatchSave(_editor);
    notifyListeners();
    try {
      final updated = await _repository.patchRuleDraft(
        workspaceId,
        base.id,
        expectedRevision: base.revision,
        base: base.content,
        working: _editor.working,
        deviceSources: loadedDeviceSources,
        allowNoOp: true,
      );
      if (!_isCurrent(generation)) return;
      _editor = commitRuleSaveSuccess(_editor, updated);
      _upsertSummary(updated.summary);
      _actionStatus =
          'Đã lưu nháp "${updated.name}" (revision ${updated.revision}, draftRevision ${updated.draftRevision}; giữ nguyên activeVersionId & lịch chạy).';
    } on WorkspaceFailure catch (failure) {
      if (!_isCurrent(generation)) return;
      if (_handleAuthFailure(failure)) return;
      if (failure.fieldErrors.isNotEmpty) {
        _serverFieldErrors = failure.fieldErrors;
      }
      if (failure.status == 404 || failure.status == 403) {
        _editor = purgeRuleEditorState(_editor.editGeneration);
        _selectedRuleId = null;
        _items = List.unmodifiable([
          for (final item in _items)
            if (item.id.toLowerCase() != base.id.toLowerCase()) item,
        ]);
        _detailError = formatRuleFailureMessage(failure);
        return;
      }
      _editor = handleRuleSaveFailure(_editor, failure);
      if (failure.status == 412 && failure.code == 'VERSION_CONFLICT') {
        _detailError =
            'Xung đột revision (412 VERSION_CONFLICT · server revision ${failure.currentRevision ?? "?"}). Bản nháp của bạn được giữ nguyên; đang tải bản mới nhất để đối chiếu.';
        _saving = false;
        notifyListeners();
        // Sau 412, thực hiện GET có kiểm quyền để lấy snapshot mới nhất thay vì tự nâng If-Match.
        unawaited(openRuleDraft(base.id, preserveWorking: true));
        return;
      }
      _detailError = formatRuleFailureMessage(failure);
    } on Exception {
      if (!_isCurrent(generation)) return;
      _editor = handleRuleSaveFailure(_editor, Exception('UNEXPECTED'));
      _detailError = 'Mất kết nối hoặc phản hồi không xác định khi lưu PATCH; vui lòng tải lại từ server để đối chiếu revision trước khi lưu tiếp.';
    } finally {
      if (_isCurrent(generation)) {
        _saving = false;
        notifyListeners();
      }
    }
  }

  /// Chọn nguồn dữ liệu cho một trường trong bảng đối chiếu xung đột 412.
  void selectConflictFieldSource(
    RuleDiffField field, {
    required bool useServer,
  }) {
    _editor = applyConflictFieldResolution(
      _editor,
      field,
      useServer: useServer,
    );
    notifyListeners();
  }

  /// Áp dụng bản nháp hiện tại lên `serverSnapshot` mới nhất để người dùng bấm Lưu lại tường minh.
  void reapplyOntoServerSnapshot() {
    _editor = reapplyWorkingOntoServerSnapshot(_editor);
    _detailError = null;
    notifyListeners();
  }

  /// Hủy bỏ thay đổi cục bộ sau xác nhận hai bước và đồng bộ sạch theo bản server.
  void discardWorkingToServer() {
    _editor = discardWorkingToServerSnapshot(_editor);
    _detailError = null;
    _serverFieldErrors = const [];
    notifyListeners();
  }

  /// Nạp thiết bị theo exact `serial` vào catalog khi user có quyền ADMIN (`023/026`).
  /// Input
  /// Param: rawSerial — chuỗi serial thiết bị cần tìm trong workspace hiện hành.
  Future<void> lookupDeviceBySerial(String rawSerial) async {
    final lookup = lookupDeviceIdsBySerial;
    final serial = rawSerial.trim();
    if (lookup == null || serial.isEmpty) return;
    final generation = _contextGeneration;
    _catalogNotice = null;
    notifyListeners();
    try {
      final ids = await lookup(serial);
      if (!_isCurrent(generation)) return;
      if (ids.isEmpty) {
        _catalogNotice =
            'Không tìm thấy thiết bị nào có serial "$serial" trong workspace.';
        notifyListeners();
        return;
      }
      await loadDeviceSource(ids.first);
    } on WorkspaceFailure catch (failure) {
      if (!_isCurrent(generation)) return;
      if (_handleAuthFailure(failure)) return;
      _catalogNotice = formatRuleFailureMessage(failure);
      notifyListeners();
    } on Exception {
      if (!_isCurrent(generation)) return;
      _catalogNotice = 'Không thể tra cứu serial thiết bị.';
      notifyListeners();
    }
  }

  /// Đồng bộ metadata và con trỏ phiên bản từ phản hồi `publish`/`enable`/`disable`/`archive` (`030`).
  /// Bảo toàn thay đổi nháp chưa lưu (`working`) và không phá trạng thái CAS hiện tại.
  void syncLifecycleSummary(RuleLifecycleSummaryDto summary) {
    if (_disposed ||
        summary.workspaceId.toLowerCase() != workspaceId.toLowerCase() ||
        summary.ownerId.toLowerCase() != accountId.toLowerCase()) {
      return;
    }
    final nextSummary = RuleSummary(
      id: summary.id,
      workspaceId: summary.workspaceId,
      ownerId: summary.ownerId,
      name: summary.name,
      status: summary.status,
      publishedVersionId: summary.publishedVersionId,
      activeVersionId: summary.activeVersionId,
      nextRunAt: summary.nextRunAtUtc,
      revision: summary.revision,
      draftRevision: summary.draftRevision,
      createdAt: summary.createdAtUtc,
      updatedAt: summary.updatedAtUtc,
    );
    _upsertSummary(nextSummary);

    final base = _editor.base;
    if (base != null && base.id.toLowerCase() == summary.id.toLowerCase()) {
      final updatedBase = RuleDraft(
        summary: nextSummary,
        content: base.content,
      );
      _editor = RuleEditorState(
        base: updatedBase,
        working: _editor.working,
        editGeneration: _editor.editGeneration,
        dirty: _editor.dirty,
        inFlightSave: _editor.inFlightSave,
        conflict: null,
        unsupportedSchemaVersion: _editor.unsupportedSchemaVersion,
        lastCommitNotice:
            'Đã đồng bộ trạng thái vòng đời (${summary.status.wireValue} · Rev ${summary.revision}).',
        uncertainSave: false,
      );
      _actionStatus =
          'Đã cập nhật trạng thái Rule (${summary.status.wireValue} · Aggregate Rev ${summary.revision}).';
    }
    notifyListeners();
  }

  /// Đóng bảng so sánh 412 nhưng giữ nguyên `working` và `base`.
  void cancelConflictComparison() {
    _editor = cancelRuleConflictComparison(_editor);
    notifyListeners();
  }

  /// Cập nhật hoặc chèn `RuleSummary` mới vào danh sách hiển thị mà không đổi scope.
  void _upsertSummary(RuleSummary summary, {bool prepend = false}) {
    final targetId = summary.id.toLowerCase();
    final filtered = [
      for (final item in _items)
        if (item.id.toLowerCase() != targetId) item,
    ];
    if (prepend) {
      _items = List.unmodifiable([summary, ...filtered]);
    } else {
      final replaced = <RuleSummary>[];
      var found = false;
      for (final item in _items) {
        if (item.id.toLowerCase() == targetId) {
          replaced.add(summary);
          found = true;
        } else {
          replaced.add(item);
        }
      }
      if (!found) replaced.insert(0, summary);
      _items = List.unmodifiable(replaced);
    }
  }

  /// Xử lý lỗi phiên (401/403 đổi mật khẩu) để xóa ngay draft nhạy cảm khỏi RAM.
  bool _handleAuthFailure(WorkspaceFailure failure) {
    if (failure.status == 401 ||
        failure.code == 'AUTH_REQUIRED' ||
        failure.code == 'SESSION_EXPIRED' ||
        failure.code == 'SESSION_REVOKED' ||
        failure.code == 'PASSWORD_CHANGE_REQUIRED') {
      purgeForContextChange();
      _listPhase = RuleListPhase.authRequired;
      onSessionExpired?.call();
      notifyListeners();
      return true;
    }
    return false;
  }
}

/// Định dạng thông báo lỗi API/CAS an toàn, không lộ thông tin tài nguyên hoặc thiết bị khác workspace.
/// Input
/// Param: failure — lỗi `WorkspaceFailure` từ repository.
/// Output: thông báo tiếng Việt rõ hành động phục hồi cho người dùng.
String formatRuleFailureMessage(WorkspaceFailure failure) {
  return switch ((failure.status, failure.code)) {
    (428, _) || (_, 'PRECONDITION_REQUIRED') => 'Thiếu header If-Match (428 PRECONDITION_REQUIRED). Hãy tải lại bản nháp mới nhất từ server trước khi lưu.',
    (400, 'INVALID_IF_MATCH') => 'Header If-Match không hợp lệ (400 INVALID_IF_MATCH). Hãy tải lại bản mới nhất từ server.',
    (412, 'VERSION_CONFLICT') =>
      'Bản nháp đã bị cập nhật ở phiên khác (412 VERSION_CONFLICT · server revision ${failure.currentRevision ?? "?"}).',
    (409, 'RULE_STATE_CONFLICT') => 'Rule đang ở trạng thái ARCHIVED (409 RULE_STATE_CONFLICT) và không thể chỉnh sửa.',
    (409, 'REVISION_LIMIT_REACHED') =>
      'Rule đã đạt giới hạn revision tối đa (409 REVISION_LIMIT_REACHED).',
    (404, 'RULE_NOT_FOUND') => 'Không tìm thấy Rule trong quyền sở hữu của bạn tại workspace này (404 RULE_NOT_FOUND).',
    (_, 'RULE_LIMIT_EXCEEDED') => 'Vượt quá giới hạn số lá điều kiện (≤ 8), độ sâu nhóm (≤ 2) hoặc số thiết bị (≤ 5).',
    (_, 'ACTION_INVALID') => 'Hành động không hợp lệ (1–5 actions, tối đa 1 NOTIFY, WAIT 5–600s và tổng ≤ 600s).',
    (_, 'RULE_BINDING_INVALID') => 'Thiết bị hoặc datastream tham chiếu không khả dụng trong quyền hiện tại (RULE_BINDING_INVALID).',
    (_, 'RULE_POLICY_INVALID') => 'Chính sách Rule không hợp lệ (cooldown 10–3600s, executionDeadlineSeconds = 900).',
    (_, 'SCHEDULE_INVALID') =>
      'Lịch SCHEDULE không hợp lệ hoặc mốc ONCE không nằm trong tương lai.',
    (_, 'MESSAGE_INVALID') => 'Nội dung NOTIFY chỉ hỗ trợ 1–500 ký tự và placeholder {{rule.name}} hoặc {{execution.id}}.',
    (_, 'AUDIT_UNAVAILABLE' || 'SERVICE_UNAVAILABLE') || (503, _) =>
      'Dịch vụ tạm thời gián đoạn (${failure.code}); bản nháp của bạn vẫn được giữ. Hãy tải lại để đối chiếu trước khi lưu tiếp.',
    (_, 'NETWORK_UNAVAILABLE') => 'Không có kết nối mạng. Không tự gửi lại lưu; hãy kiểm tra mạng và tải lại để đối chiếu.',
    (_, 'SCOPE_REQUIRED') ||
    (403, _) => 'Không có quyền thực hiện thao tác này (${failure.code}).',
    _ => 'Yêu cầu thất bại (${failure.code}).',
  };
}
