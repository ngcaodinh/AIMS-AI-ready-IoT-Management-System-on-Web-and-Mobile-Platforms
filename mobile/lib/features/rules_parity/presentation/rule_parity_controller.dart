import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../../core/validation/batch_wire.dart';
import '../../batch3/data/batch3_capability_gates.dart';
import '../../batch3/data/batch3_http_transport.dart';
import '../../devices/data/device_realtime_client.dart';
import '../../sync/data/ambiguous_intent_tracker.dart';
import '../data/http_rule_parity_repository.dart';
import '../data/rule_parity_models.dart';

/// Controller quản lý Dry-run `SIMULATION`, xác nhận `RunNow` và lịch sử thực thi `MB-08` (`FEAT-TN-044`).
final class RuleParityController extends ChangeNotifier {
  /// Khởi tạo controller gắn scope `(accountId, workspaceId)` và tracker đối soát RunNow mất phản hồi.
  RuleParityController({
    required RuleParityRepository repository,
    required String accountId,
    required String workspaceId,
    int sessionGeneration = 0,
    int contextGeneration = 0,
    AmbiguousIntentTracker? intentTracker,
    bool Function()? isOnline,
  }) : _repository = repository,
       _accountId = accountId,
       _workspaceId = workspaceId,
       _sessionGeneration = sessionGeneration,
       _contextGeneration = contextGeneration,
       _intentTracker = intentTracker,
       _isOnline = isOnline ?? _alwaysOnline;

  static bool _alwaysOnline() => true;

  final RuleParityRepository _repository;
  final AmbiguousIntentTracker? _intentTracker;
  final bool Function() _isOnline;

  String _accountId;
  String _workspaceId;
  int _sessionGeneration;
  int _contextGeneration;
  bool _disposed = false;

  bool _dryRunBusy = false;
  DryRunResultDto? _lastDryRun;
  int? _dryRunSourceDraftGeneration;
  bool _dryRunStaleByEdit = false;
  String? _dryRunMessage;
  String? _dryRunErrorCode;

  bool _lifecycleBusy = false;
  RuleLifecycleSummaryDto? _lastLifecycleSummary;
  String? _lifecycleMessage;
  String? _lifecycleErrorCode;
  int? _lifecycleConflictRevision;

  bool _runNowBusy = false;
  RuleRunNowAdmissionDto? _lastRunNowAdmission;
  bool _runNowSubmissionUncertain = false;
  String? _runNowMessage;

  bool _executionsLoading = false;
  int _historyReadGeneration = 0;
  String? _historyRuleId;
  RuleExecutionStatus? _historyStatus;
  DateTime? _historyFrom;
  DateTime? _historyTo;
  List<ExecutionDetailDto> _executions = const [];
  String? _executionsNextCursor;
  ExecutionDetailDto? _selectedExecution;
  String? _executionsMessage;

  final Set<String> _seenWsEventIds = <String>{};
  final Map<String, int> _lastWsRevisionByRule = <String, int>{};
  String? _pendingRefetchRuleId;
  int? _pendingRefetchRevision;

  /// Output: bảng cổng năng lực hiện hành.
  Batch3CapabilityRegistry get capabilities => _repository.capabilities;

  /// Output: kết quả mô phỏng Dry-run (`simulation: true`, null nếu chưa chạy hoặc vừa đổi scope).
  DryRunResultDto? get lastDryRun => _lastDryRun;

  /// Output: true nếu draft vừa được sửa sau lần Test gần nhất (không hiển thị như kết quả của bản mới, `RC-WIZARD-005`).
  bool get isDryRunStaleByEdit => _dryRunStaleByEdit;

  /// Output: thông điệp trạng thái Dry-run.
  String? get dryRunMessage => _dryRunMessage;

  /// Output: mã lỗi Dry-run gần nhất (ví dụ `SIMULATION_INPUT_INVALID`, `SIMULATION_BUDGET_EXCEEDED`).
  String? get dryRunErrorCode => _dryRunErrorCode;

  /// Output: đang chạy Dry-run hay không.
  bool get dryRunBusy => _dryRunBusy;

  /// Output: true khi đang gửi yêu cầu xuất bản/bật/tắt/lưu trữ Rule.
  bool get lifecycleBusy => _lifecycleBusy;

  /// Output: bản tóm tắt Rule gần nhất từ server sau thao tác publish/lifecycle.
  RuleLifecycleSummaryDto? get lastLifecycleSummary => _lastLifecycleSummary;

  /// Output: thông điệp trạng thái publish/enable/disable/archive.
  String? get lifecycleMessage => _lifecycleMessage;

  /// Output: mã lỗi vòng đời gần nhất (`VERSION_CONFLICT`, `RULE_STATE_CONFLICT`, ...).
  String? get lifecycleErrorCode => _lifecycleErrorCode;

  /// Output: revision hiện hành từ 412 khi publish/enable/disable/archive bị xung đột CAS.
  int? get lifecycleConflictRevision => _lifecycleConflictRevision;

  /// Output: định danh Rule đang cần refetch sau khung WS `config.updated` (`resourceType == RULE`).
  String? get pendingRefetchRuleId => _pendingRefetchRuleId;

  /// Output: aggregate revision mới nhất quan sát từ WS `config.updated`.
  int? get pendingRefetchRevision => _pendingRefetchRevision;

  /// Output: kết quả RunNow 202 gần nhất (`ADMITTED|SKIPPED`).
  RuleRunNowAdmissionDto? get lastRunNowAdmission => _lastRunNowAdmission;

  /// Output: true khi RunNow mất phản hồi 202 (`RC-WIZARD-008`), cần tra lịch sử thay vì auto-POST lại.
  bool get runNowSubmissionUncertain => _runNowSubmissionUncertain;

  /// Output: thông điệp trạng thái RunNow.
  String? get runNowMessage => _runNowMessage;

  /// Output: đang gửi RunNow hay không.
  bool get runNowBusy => _runNowBusy;

  /// Output: danh sách lịch sử thực thi (`MB-08`).
  List<ExecutionDetailDto> get executions => _executions;

  /// Rule gắn với lịch sử hiện tại; màn hình khác không được dùng snapshot này.
  String? get historyRuleId => _historyRuleId;

  /// Output: còn trang lịch sử tiếp theo hay không.
  bool get hasMoreExecutions => _executionsNextCursor != null;

  /// Output: chi tiết lượt thực thi đang chọn (gắn cố định `ruleVersionId`).
  ExecutionDetailDto? get selectedExecution => _selectedExecution;

  /// Output: trạng thái đang tải lịch sử.
  bool get executionsLoading => _executionsLoading;

  /// Output: thông điệp trạng thái/cổng `BLOCKED_DEPENDENCY` của lịch sử thực thi.
  String? get executionsMessage => _executionsMessage;

  /// Đổi ngữ cảnh account/workspace: xóa toàn bộ dry-run, admission và execution history cũ.
  void updateScope({
    required String accountId,
    required String workspaceId,
    required int sessionGeneration,
    required int contextGeneration,
  }) {
    if (_disposed) return;
    if (accountId == _accountId &&
        workspaceId == _workspaceId &&
        sessionGeneration == _sessionGeneration &&
        contextGeneration == _contextGeneration) {
      return;
    }
    _accountId = accountId;
    _workspaceId = workspaceId;
    _sessionGeneration = sessionGeneration;
    _contextGeneration = contextGeneration;
    _lastDryRun = null;
    _dryRunSourceDraftGeneration = null;
    _dryRunStaleByEdit = false;
    _dryRunMessage = null;
    _dryRunErrorCode = null;
    _lastLifecycleSummary = null;
    _lifecycleMessage = null;
    _lifecycleErrorCode = null;
    _lifecycleConflictRevision = null;
    _lastRunNowAdmission = null;
    _runNowSubmissionUncertain = false;
    _runNowMessage = null;
    _historyReadGeneration++;
    _historyRuleId = null;
    _executionsLoading = false;
    _executions = const [];
    _executionsNextCursor = null;
    _selectedExecution = null;
    _executionsMessage = null;
    _seenWsEventIds.clear();
    _lastWsRevisionByRule.clear();
    _pendingRefetchRuleId = null;
    _pendingRefetchRevision = null;
    notifyListeners();
  }

  /// Đánh dấu kết quả Dry-run trước đó đã cũ khi user chỉnh tiếp draft (`RC-WIZARD-005`).
  void markDraftEditedAfterDryRun() {
    if (_disposed || _lastDryRun == null) return;
    _dryRunStaleByEdit = true;
    notifyListeners();
  }

  /// Thực thi Dry-run (`FEAT-TN-029`), tách biệt hoàn toàn với `RunNow` và tôn trọng gate `BLOCKED_DEPENDENCY`.
  Future<void> executeDryRun({
    required String ruleId,
    required Map<String, Object?> body,
    required int draftEditGeneration,
    int? ifMatchRevision,
  }) async {
    if (_disposed) return;
    if (!_isOnline()) {
      _dryRunMessage =
          'Đang ngoại tuyến hoặc chưa đồng bộ; không thể chạy mô phỏng.';
      notifyListeners();
      return;
    }
    if (!capabilities.isReady(Batch3CapabilityId.ruleDryRun)) {
      _dryRunMessage = capabilities
          .describe(Batch3CapabilityId.ruleDryRun)
          .reason;
      notifyListeners();
      return;
    }
    final capturedAccount = _accountId;
    final capturedWorkspace = _workspaceId;
    final capturedContext = _contextGeneration;
    _dryRunBusy = true;
    _dryRunErrorCode = null;
    _dryRunMessage = 'Đang chạy mô phỏng SIMULATION...';
    notifyListeners();

    try {
      final result = await _repository.dryRunRule(
        capturedWorkspace,
        ruleId,
        body: body,
        ifMatchRevision: ifMatchRevision,
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _workspaceId == capturedWorkspace &&
            _contextGeneration == capturedContext,
      );
      if (_disposed || _contextGeneration != capturedContext) return;
      _lastDryRun = result;
      _dryRunSourceDraftGeneration = draftEditGeneration;
      _dryRunStaleByEdit = false;
      _dryRunErrorCode = null;
      _dryRunMessage = 'Hoàn tất mô phỏng SIMULATION (không tạo lệnh thiết bị hay ghi audit/outbox).';
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      _dryRunErrorCode = e.reason ?? e.code;
      if (e.status == 404 && e.code == 'RULE_NOT_FOUND') {
        _lastDryRun = null;
        _dryRunSourceDraftGeneration = null;
        _dryRunStaleByEdit = false;
        _executions = const [];
        _selectedExecution = null;
        _dryRunMessage =
            'Không tìm thấy Rule trong phạm vi sở hữu hiện hành (404).';
      } else if (e.status == 412 && e.code == 'VERSION_CONFLICT') {
        _dryRunMessage =
            'Bản nháp trên server đã chuyển sang rev ${e.currentRevision ?? '?'} (412); hãy tải lại trước khi mô phỏng.';
      } else if (e.status == 503 && e.reason == 'SIMULATION_BUDGET_EXCEEDED') {
        _dryRunMessage = 'Vượt ngân sách thời gian/tài nguyên mô phỏng trên máy chủ (503 SIMULATION_BUDGET_EXCEEDED).';
      } else {
        _dryRunMessage = e.message;
      }
    } finally {
      if (!_disposed) {
        _dryRunBusy = false;
        notifyListeners();
      }
    }
  }

  /// Xuất bản bản nháp thành phiên bản bất biến (`POST /api/v1/rules/{id}/publish` kèm `If-Match`).
  /// Lưu ý: `{activate: false}` dùng cổng `rulePublish`; `{activate: true}` yêu cầu thêm `ruleLifecycle`.
  Future<RuleLifecycleSummaryDto?> publishRule({
    required String ruleId,
    required int ifMatchRevision,
    bool activate = false,
  }) async {
    if (_disposed) return null;
    if (!_isOnline()) {
      _lifecycleMessage =
          'Đang ngoại tuyến hoặc chưa đồng bộ; không thể xuất bản Rule.';
      notifyListeners();
      return null;
    }
    if (!capabilities.isReady(Batch3CapabilityId.rulePublish)) {
      _lifecycleMessage = capabilities
          .describe(Batch3CapabilityId.rulePublish)
          .reason;
      notifyListeners();
      return null;
    }
    if (activate && !capabilities.isReady(Batch3CapabilityId.ruleLifecycle)) {
      _lifecycleMessage = capabilities
          .describe(Batch3CapabilityId.ruleLifecycle)
          .reason;
      notifyListeners();
      return null;
    }

    final capturedAccount = _accountId;
    final capturedWorkspace = _workspaceId;
    final capturedContext = _contextGeneration;
    _lifecycleBusy = true;
    _lifecycleErrorCode = null;
    _lifecycleConflictRevision = null;
    _lifecycleMessage = activate
        ? 'Đang xuất bản và kích hoạt Rule...'
        : 'Đang xuất bản bản nháp bất hoạt (activate=false)...';
    notifyListeners();

    try {
      final summary = await _repository.publishRule(
        capturedWorkspace,
        ruleId,
        activate: activate,
        ifMatchRevision: ifMatchRevision,
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _workspaceId == capturedWorkspace &&
            _contextGeneration == capturedContext,
      );
      if (_disposed || _contextGeneration != capturedContext) return null;
      _lastLifecycleSummary = summary;
      _lifecycleMessage = activate
          ? 'Đã xuất bản và kích hoạt (rev ${summary.revision}, active=${summary.activeVersionId ?? '-'}).'
          : 'Đã xuất bản phiên bản bất hoạt (rev ${summary.revision}, published=${summary.publishedVersionId ?? '-'}).';
      return summary;
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return null;
      _handleLifecycleException(e);
      return null;
    } finally {
      if (!_disposed) {
        _lifecycleBusy = false;
        notifyListeners();
      }
    }
  }

  /// Bật hoặc tắt Rule (`POST /api/v1/rules/{id}/enable|disable` kèm `If-Match`).
  Future<RuleLifecycleSummaryDto?> setRuleEnabled({
    required String ruleId,
    required bool enable,
    required int ifMatchRevision,
  }) async {
    if (_disposed) return null;
    if (!_isOnline()) {
      _lifecycleMessage =
          'Đang ngoại tuyến hoặc chưa đồng bộ; không thể đổi trạng thái Rule.';
      notifyListeners();
      return null;
    }
    if (!capabilities.isReady(Batch3CapabilityId.ruleLifecycle)) {
      _lifecycleMessage = capabilities
          .describe(Batch3CapabilityId.ruleLifecycle)
          .reason;
      notifyListeners();
      return null;
    }
    final capturedAccount = _accountId;
    final capturedWorkspace = _workspaceId;
    final capturedContext = _contextGeneration;
    _lifecycleBusy = true;
    _lifecycleErrorCode = null;
    _lifecycleConflictRevision = null;
    _lifecycleMessage = enable ? 'Đang bật Rule...' : 'Đang tắt Rule...';
    notifyListeners();

    try {
      final summary = await _repository.setRuleEnabled(
        capturedWorkspace,
        ruleId,
        enable: enable,
        ifMatchRevision: ifMatchRevision,
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _workspaceId == capturedWorkspace &&
            _contextGeneration == capturedContext,
      );
      if (_disposed || _contextGeneration != capturedContext) return null;
      if (summary != null) {
        _lastLifecycleSummary = summary;
      }
      _lifecycleMessage = enable
          ? 'Đã bật Rule (${summary?.status.wireValue ?? 'ENABLED'}).'
          : 'Đã tắt Rule (${summary?.status.wireValue ?? 'DISABLED'}).';
      return summary;
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return null;
      _handleLifecycleException(e);
      return null;
    } finally {
      if (!_disposed) {
        _lifecycleBusy = false;
        notifyListeners();
      }
    }
  }

  /// Lưu trữ vĩnh viễn Rule ở chế độ chỉ đọc (`POST /api/v1/rules/{id}/archive` kèm `If-Match`).
  Future<RuleLifecycleSummaryDto?> archiveRule({
    required String ruleId,
    required int ifMatchRevision,
  }) async {
    if (_disposed) return null;
    if (!_isOnline()) {
      _lifecycleMessage =
          'Đang ngoại tuyến hoặc chưa đồng bộ; không thể lưu trữ Rule.';
      notifyListeners();
      return null;
    }
    if (!capabilities.isReady(Batch3CapabilityId.ruleLifecycle)) {
      _lifecycleMessage = capabilities
          .describe(Batch3CapabilityId.ruleLifecycle)
          .reason;
      notifyListeners();
      return null;
    }
    final capturedAccount = _accountId;
    final capturedWorkspace = _workspaceId;
    final capturedContext = _contextGeneration;
    _lifecycleBusy = true;
    _lifecycleErrorCode = null;
    _lifecycleConflictRevision = null;
    _lifecycleMessage = 'Đang lưu trữ Rule...';
    notifyListeners();

    try {
      final summary = await _repository.archiveRule(
        capturedWorkspace,
        ruleId,
        ifMatchRevision: ifMatchRevision,
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _workspaceId == capturedWorkspace &&
            _contextGeneration == capturedContext,
      );
      if (_disposed || _contextGeneration != capturedContext) return null;
      if (summary != null) {
        _lastLifecycleSummary = summary;
      }
      _lifecycleMessage = 'Đã chuyển Rule sang ARCHIVED (chỉ đọc; lịch sử thực thi cũ vẫn được giữ nguyên).';
      return summary;
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return null;
      _handleLifecycleException(e);
      return null;
    } finally {
      if (!_disposed) {
        _lifecycleBusy = false;
        notifyListeners();
      }
    }
  }

  /// Phân loại lỗi HTTP vòng đời Rule (`412 VERSION_CONFLICT`, `404 RULE_NOT_FOUND`, `409 RULE_STATE_CONFLICT`) để giữ trạng thái an toàn.
  void _handleLifecycleException(Batch3ApiException e) {
    _lifecycleErrorCode = e.code;
    if (e.status == 412 && e.code == 'VERSION_CONFLICT') {
      _lifecycleConflictRevision = e.currentRevision;
      _lifecycleMessage =
          'Xung đột CAS (412 VERSION_CONFLICT): server đang ở rev ${e.currentRevision ?? '?'}; hãy tải lại trạng thái mới nhất.';
      return;
    }
    if (e.status == 404 && e.code == 'RULE_NOT_FOUND') {
      _lastLifecycleSummary = null;
      _lastDryRun = null;
      _executions = const [];
      _lifecycleMessage = 'Rule không tồn tại hoặc không thuộc quyền sở hữu (404 RULE_NOT_FOUND).';
      return;
    }
    if (e.status == 409 && e.code == 'RULE_STATE_CONFLICT') {
      _lifecycleMessage = 'Trạng thái vòng đời không cho phép thao tác này (409 RULE_STATE_CONFLICT).';
      return;
    }
    _lifecycleMessage = e.correlationId != null
        ? '${e.message} (correlationId=${e.correlationId})'
        : e.message;
  }

  /// Tiếp nhận khung invalidation WebSocket `config.updated` cho `RULE`, khử trùng lặp `eventId` và chống giật lùi revision.
  /// Input
  /// Param: frame — khung `RuleRealtimeInvalidationFrame` đã giải mã đóng cấu trúc.
  /// Output: true nếu khung hợp lệ, cùng workspace và mới hơn revision đã biết để kích hoạt refetch.
  bool acceptRealtimeInvalidation(RuleRealtimeInvalidationFrame frame) {
    if (_disposed || !sameWireId(frame.workspaceId, _workspaceId)) {
      return false;
    }
    if (!_seenWsEventIds.add(frame.eventId)) {
      return false;
    }
    final key = frame.resourceId.toLowerCase();
    final previousRevision = _lastWsRevisionByRule[key];
    if (previousRevision != null && frame.revision <= previousRevision) {
      return false;
    }
    _lastWsRevisionByRule[key] = frame.revision;
    _pendingRefetchRuleId = frame.resourceId;
    _pendingRefetchRevision = frame.revision;
    notifyListeners();
    return true;
  }

  /// Xóa cờ chờ refetch sau khi luồng UI đã tải lại `RuleDraft` mới nhất từ server.
  void clearPendingRefetch() {
    if (_disposed || _pendingRefetchRuleId == null) return;
    _pendingRefetchRuleId = null;
    _pendingRefetchRevision = null;
    notifyListeners();
  }

  /// Gửi `RunNow` sau khi người dùng đã xác nhận rõ ràng `versionId` đang active (`AT-WF-044`, `RC-WIZARD-003`).
  Future<void> confirmAndRunNow({
    required String ruleId,
    required String confirmedVersionId,
  }) async {
    if (_disposed) return;
    if (!_isOnline()) {
      _runNowMessage = 'Đang ngoại tuyến hoặc chưa đồng bộ; tuyệt đối không xếp hàng RunNow.';
      notifyListeners();
      return;
    }
    if (!capabilities.isReady(Batch3CapabilityId.ruleLifecycle)) {
      _runNowMessage = capabilities
          .describe(Batch3CapabilityId.ruleLifecycle)
          .reason;
      notifyListeners();
      return;
    }
    final capturedAccount = _accountId;
    final capturedWorkspace = _workspaceId;
    final capturedContext = _contextGeneration;
    final key = _generateIdempotencyKey();
    final bodyHash = base64UrlEncode(
      utf8.encode('$ruleId:$confirmedVersionId'),
    );

    _runNowBusy = true;
    _runNowSubmissionUncertain = false;
    _runNowMessage = 'Đang gửi yêu cầu RunNow...';
    notifyListeners();

    // Ghi descriptor bền vững trước khi phát POST RunNow (`FEAT-TN-043` / `044` §8.3).
    if (_intentTracker != null) {
      try {
        await _intentTracker.recordBeforePost(
          AmbiguousIntentDescriptor(
            accountId: capturedAccount,
            workspaceId: capturedWorkspace,
            targetId: ruleId,
            kind: AmbiguousIntentKind.ruleRunNow,
            idempotencyKey: key,
            bodyHash: bodyHash,
            submittedAtUtc: DateTime.now().toUtc(),
          ),
        );
      } catch (_) {
        _runNowBusy = false;
        _runNowMessage =
            'Không thể lưu nhật ký an toàn trước khi phát RunNow; đã hủy gửi.';
        notifyListeners();
        return;
      }
    }

    try {
      final admission = await _repository.runRuleNow(
        capturedWorkspace,
        ruleId,
        versionId: confirmedVersionId,
        idempotencyKey: key,
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _workspaceId == capturedWorkspace &&
            _contextGeneration == capturedContext,
      );
      if (_disposed || _contextGeneration != capturedContext) return;
      _lastRunNowAdmission = admission;
      await _intentTracker?.reconcile(
        accountId: capturedAccount,
        workspaceId: capturedWorkspace,
        idempotencyKey: key,
        serverOperationId: admission.executionId,
        serverState: admission.status.wireValue,
        revision: 1,
      );
      if (admission.status == RuleRunNowStatus.admitted) {
        _runNowMessage =
            'Đã tiếp nhận RunNow (202 ADMITTED, executionId=${admission.executionId}).';
      } else {
        _runNowMessage =
            'RunNow bị bỏ qua (202 SKIPPED${admission.reasonCode != null ? ': ${admission.reasonCode}' : ''}).';
      }
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      if (e.outcomeUnknown) {
        _runNowSubmissionUncertain = true;
        _runNowMessage = 'Mất phản hồi RunNow: chưa xác nhận tiếp nhận. Hãy làm mới lịch sử thực thi trước khi quyết định gửi lại.';
      } else {
        _runNowMessage = e.message;
      }
    } finally {
      if (!_disposed) {
        _runNowBusy = false;
        notifyListeners();
      }
    }
  }

  /// Tải lịch sử theo bộ lọc; cursor chỉ được dùng lại với cùng rule và bộ lọc.
  Future<void> loadExecutions(
    String ruleId, {
    bool loadMore = false,
    RuleExecutionStatus? status,
    DateTime? from,
    DateTime? to,
    bool refresh = false,
  }) async {
    if (_disposed || !capabilities.isReady(Batch3CapabilityId.ruleExecutions))
      return;
    if (loadMore && (_historyRuleId != ruleId || _executionsNextCursor == null))
      return;

    if (!loadMore && !refresh) {
      _historyRuleId = ruleId;
      _historyStatus = status;
      _historyFrom = from;
      _historyTo = to;
      _executions = const [];
      _executionsNextCursor = null;
      _selectedExecution = null;
    }
    final cursor = loadMore ? _executionsNextCursor : null;
    final workspace = _workspaceId;
    final generation = ++_historyReadGeneration;

    /// Chặn kết quả đọc cũ khi bộ lọc, lựa chọn hoặc scope thay đổi.
    bool isCurrent() => !_disposed && generation == _historyReadGeneration;
    _executionsLoading = true;
    _executionsMessage = 'Đang tải lịch sử thực thi...';
    notifyListeners();
    try {
      final page = await _repository.listRuleExecutions(
        workspace,
        ruleId,
        cursor: cursor,
        status: _historyStatus,
        from: _historyFrom,
        to: _historyTo,
        isCurrent: isCurrent,
      );
      if (!isCurrent()) return;
      final items = <String, ExecutionDetailDto>{
        if (loadMore)
          for (final item in _executions) item.id: item,
        for (final item in page.items) item.id: item,
      };
      _executions = List.unmodifiable(items.values);
      _executionsNextCursor = page.nextCursor;
      _executionsMessage = _executions.isEmpty
          ? 'Chưa có lượt thực thi phù hợp.'
          : null;
    } on Batch3ApiException catch (e) {
      if (!isCurrent()) return;
      if (const {401, 403, 404}.contains(e.status)) _clearHistory();
      _executionsMessage = e.message;
    } on FormatException {
      if (isCurrent()) _executionsMessage = 'Dữ liệu lịch sử không hợp lệ.';
    } finally {
      if (isCurrent()) {
        _executionsLoading = false;
        notifyListeners();
      }
    }
  }

  /// Đăng ký riêng từng execution, ưu tiên chi tiết đang mở.
  List<RealtimeResourceRef> executionRealtimeResources() => [
    if (_selectedExecution case final detail?)
      RealtimeResourceRef(
        resourceType: RealtimeResourceType.execution,
        resourceId: detail.id,
      ),
    for (final item in _executions)
      if (item.id != _selectedExecution?.id)
        RealtimeResourceRef(
          resourceType: RealtimeResourceType.execution,
          resourceId: item.id,
        ),
  ];

  /// Đọc lại lịch sử và chi tiết đang mở sau ACK hoặc invalidation của socket.
  Future<void> refreshHistory() async {
    final rule = _historyRuleId;
    if (rule == null || _disposed) return;
    final selection = _selectedExecution?.id;
    final pending = loadExecutions(rule, refresh: true);
    final generation = _historyReadGeneration;
    await pending;
    if (!_disposed &&
        generation == _historyReadGeneration &&
        selection != null &&
        _executionsMessage == null) {
      await loadExecutionDetail(selection, refresh: true);
    }
  }

  /// Xóa bằng chứng lịch sử ngay khi mất quyền hoặc socket bị từ chối.
  void clearHistoryAccess() {
    if (_disposed) return;
    _historyReadGeneration++;
    _executionsLoading = false;
    _clearHistory();
    _executionsMessage = 'Cần tải lại lịch sử để xác minh quyền truy cập.';
    notifyListeners();
  }

  /// Bỏ dữ liệu, cursor và lựa chọn cùng lúc để không hiển thị sai scope.
  void _clearHistory() {
    _executions = const [];
    _executionsNextCursor = null;
    _selectedExecution = null;
  }

  /// Tải chi tiết một lượt thực thi theo định danh riêng được API kiểm quyền lại.
  Future<void> loadExecutionDetail(
    String executionId, {
    bool refresh = false,
  }) async {
    if (_disposed || !capabilities.isReady(Batch3CapabilityId.ruleExecutions))
      return;
    final workspace = _workspaceId;
    final generation = ++_historyReadGeneration;

    /// Fence chung cho danh sách và chi tiết tránh ghép hai lựa chọn khác nhau.
    bool isCurrent() => !_disposed && generation == _historyReadGeneration;
    if (!refresh) _selectedExecution = null;
    _executionsLoading = true;
    _executionsMessage = null;
    notifyListeners();
    try {
      final detail = await _repository.getExecutionDetail(
        workspace,
        executionId,
        isCurrent: isCurrent,
      );
      if (!isCurrent()) return;
      final pinnedVersion = _executions
          .where((item) => item.id == executionId)
          .firstOrNull
          ?.ruleVersionId;
      if (pinnedVersion != null && pinnedVersion != detail.ruleVersionId) {
        throw const FormatException('INVALID_EXECUTION_VERSION');
      }
      _selectedExecution = detail;
    } on Batch3ApiException catch (e) {
      if (!isCurrent()) return;
      if (const {401, 403, 404}.contains(e.status)) _clearHistory();
      _executionsMessage = e.message;
    } on FormatException {
      if (isCurrent())
        _executionsMessage = 'Dữ liệu chi tiết thực thi không hợp lệ.';
    } finally {
      if (isCurrent()) {
        _executionsLoading = false;
        notifyListeners();
      }
    }
  }

  /// Output: số thế hệ bản nháp gắn với kết quả Dry-run gần nhất.
  int? get dryRunSourceDraftGeneration => _dryRunSourceDraftGeneration;

  static String _generateIdempotencyKey() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return 'run_$hex';
  }

  /// Hủy controller an toàn.
  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
