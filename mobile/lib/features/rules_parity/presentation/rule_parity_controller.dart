import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../batch3/data/batch3_capability_gates.dart';
import '../../batch3/data/batch3_http_transport.dart';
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

  bool _runNowBusy = false;
  RuleRunNowAdmissionDto? _lastRunNowAdmission;
  bool _runNowSubmissionUncertain = false;
  String? _runNowMessage;

  bool _executionsLoading = false;
  List<ExecutionDetailDto> _executions = const [];
  String? _executionsNextCursor;
  ExecutionDetailDto? _selectedExecution;
  String? _executionsMessage;

  /// Output: bảng cổng năng lực hiện hành.
  Batch3CapabilityRegistry get capabilities => _repository.capabilities;

  /// Output: kết quả mô phỏng Dry-run (`simulation: true`, null nếu chưa chạy hoặc vừa đổi scope).
  DryRunResultDto? get lastDryRun => _lastDryRun;

  /// Output: true nếu draft vừa được sửa sau lần Test gần nhất (không hiển thị như kết quả của bản mới, `RC-WIZARD-005`).
  bool get isDryRunStaleByEdit => _dryRunStaleByEdit;

  /// Output: thông điệp trạng thái Dry-run.
  String? get dryRunMessage => _dryRunMessage;

  /// Output: đang chạy Dry-run hay không.
  bool get dryRunBusy => _dryRunBusy;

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
    _lastRunNowAdmission = null;
    _runNowSubmissionUncertain = false;
    _runNowMessage = null;
    _executions = const [];
    _executionsNextCursor = null;
    _selectedExecution = null;
    _executionsMessage = null;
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
      _dryRunMessage =
          'Hoàn tất mô phỏng SIMULATION (không tạo lệnh thiết bị).';
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      _dryRunMessage = e.message;
    } finally {
      if (!_disposed) {
        _dryRunBusy = false;
        notifyListeners();
      }
    }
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

  /// Tải danh sách lịch sử thực thi của rule (`MB-08`).
  Future<void> loadExecutions(String ruleId, {bool loadMore = false}) async {
    if (_disposed) return;
    if (!capabilities.isReady(Batch3CapabilityId.ruleExecutions)) {
      _executionsMessage = capabilities
          .describe(Batch3CapabilityId.ruleExecutions)
          .reason;
      notifyListeners();
      return;
    }
    final cursor = loadMore ? _executionsNextCursor : null;
    if (loadMore && cursor == null) return;

    final capturedWorkspace = _workspaceId;
    final capturedContext = _contextGeneration;
    _executionsLoading = true;
    _executionsMessage = 'Đang tải lịch sử thực thi...';
    notifyListeners();

    try {
      final page = await _repository.listRuleExecutions(
        capturedWorkspace,
        ruleId,
        cursor: cursor,
        isCurrent: () =>
            !_disposed &&
            _workspaceId == capturedWorkspace &&
            _contextGeneration == capturedContext,
      );
      if (_disposed || _contextGeneration != capturedContext) return;
      _executions = loadMore
          ? List<ExecutionDetailDto>.unmodifiable([
              ..._executions,
              ...page.items,
            ])
          : page.items;
      _executionsNextCursor = page.nextCursor;
      _executionsMessage = _executions.isEmpty
          ? 'Chưa có lượt thực thi nào cho rule này.'
          : null;
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      _executionsMessage = e.message;
    } finally {
      if (!_disposed) {
        _executionsLoading = false;
        notifyListeners();
      }
    }
  }

  /// Tải chi tiết một lượt thực thi theo `executionId` (bảo toàn đúng `ruleVersionId`).
  Future<void> loadExecutionDetail(String executionId) async {
    if (_disposed) return;
    if (!capabilities.isReady(Batch3CapabilityId.ruleExecutions)) {
      _executionsMessage = capabilities
          .describe(Batch3CapabilityId.ruleExecutions)
          .reason;
      notifyListeners();
      return;
    }
    final capturedWorkspace = _workspaceId;
    final capturedContext = _contextGeneration;
    _executionsLoading = true;
    notifyListeners();

    try {
      final detail = await _repository.getExecutionDetail(
        capturedWorkspace,
        executionId,
        isCurrent: () =>
            !_disposed &&
            _workspaceId == capturedWorkspace &&
            _contextGeneration == capturedContext,
      );
      if (_disposed || _contextGeneration != capturedContext) return;
      _selectedExecution = detail;
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      _executionsMessage = e.message;
    } finally {
      if (!_disposed) {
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
