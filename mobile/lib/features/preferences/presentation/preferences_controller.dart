import 'package:flutter/foundation.dart';

import '../../batch3/data/batch3_capability_gates.dart';
import '../../batch3/data/batch3_http_transport.dart';
import '../../workspaces/data/workspace_access_detail.dart';
import '../data/http_preferences_repository.dart';
import '../data/preferences_models.dart';

/// Trạng thái xử lý xung đột CAS / mất phản hồi cho biểu mẫu tùy chọn cá nhân.
enum PreferenceMutationPhase {
  idle,
  loading,
  saving,
  saved,
  conflict412,
  uncertainReconcile,
  blockedDependency,
  error,
}

/// Controller quản lý tùy chọn múi giờ cá nhân (041), push theo workspace (048) và cấu hình workspace (065).
final class PreferencesController extends ChangeNotifier {
  /// Khởi tạo controller gắn với tài khoản và workspace hiện tại, phân tách hoàn toàn các aggregate.
  /// Input
  /// Param: repository — `PreferencesRepository` cung cấp API và cổng capability.
  /// Param: accountId — UUID tài khoản đang đăng nhập.
  /// Param: sessionGeneration — thế hệ phiên để bỏ response thuộc phiên cũ.
  /// Param: initialDisplayTimezone — múi giờ từ `/me` đã đọc khi bootstrap.
  /// Param: initialPreferencesRevision — revision `/me` đã đọc khi bootstrap.
  /// Param: workspaceId — UUID workspace hiện đang chọn (nullable nếu chưa chọn).
  /// Param: workspaceRole — role của caller trong workspace (`ADMIN` hoặc `USER`).
  /// Param: contextGeneration — thế hệ ngữ cảnh workspace để cô lập A/B.
  /// Param: isOnline — hàm kiểm tra trạng thái online/synced trước khi cho phép mutation.
  /// Param: onProfileApplied — callback báo host cập nhật múi giờ hiển thị toàn app sau khi server ACK.
  PreferencesController({
    required PreferencesRepository repository,
    required String accountId,
    required int sessionGeneration,
    required String initialDisplayTimezone,
    required int initialPreferencesRevision,
    String? workspaceId,
    String? workspaceRole,
    int contextGeneration = 0,
    bool Function()? isOnline,
    bool Function()? isProfileOnline,
    void Function(String displayTimezone, int revision)? onProfileApplied,
  }) : _repository = repository,
       _accountId = accountId,
       _sessionGeneration = sessionGeneration,
       _baseTimezone = initialDisplayTimezone,
       _workingTimezone = initialDisplayTimezone,
       _basePreferencesRevision = initialPreferencesRevision,
       _workspaceId = workspaceId,
       _workspaceRole = workspaceRole,
       _contextGeneration = contextGeneration,
       _isOnline = isOnline ?? _alwaysOnline,
       _isProfileOnline = isProfileOnline ?? (isOnline ?? _alwaysOnline),
       _onProfileApplied = onProfileApplied;

  static bool _alwaysOnline() => true;

  final PreferencesRepository _repository;
  final bool Function() _isOnline;
  final bool Function() _isProfileOnline;
  final void Function(String displayTimezone, int revision)? _onProfileApplied;

  String _accountId;
  int _sessionGeneration;
  String? _workspaceId;
  String? _workspaceRole;
  int _contextGeneration;
  bool _disposed = false;

  // --- Trạng thái 041 Profile displayTimezone (base / working / submitted / server) ---
  String _baseTimezone;
  String _workingTimezone;
  String? _submittedTimezone;
  int _basePreferencesRevision;
  String? _serverTimezone;
  int? _serverPreferencesRevision;
  PreferenceMutationPhase _profilePhase = PreferenceMutationPhase.idle;
  String? _profileMessage;

  // --- Trạng thái 048 WorkspaceNotificationPreference theo từng workspaceId ---
  final Map<String, WorkspacePushPreferenceDto> _workspacePushById = {};
  bool _workingPushEnabled = false;
  PushMinSeverity _workingMinSeverity = PushMinSeverity.info;
  bool? _submittedPushEnabled;
  PushMinSeverity? _submittedMinSeverity;
  int _baseWorkspacePushRevision = 0;
  String? _workspacePushEffectiveAt;
  PreferenceMutationPhase _workspacePushPhase = PreferenceMutationPhase.idle;
  String? _workspacePushMessage;

  // --- Trạng thái 065 Workspace Settings (chỉ Admin workspace) ---
  WorkspaceAccessDetail? _workspaceDetail;
  String _workingWorkspaceName = '';
  String _workingWorkspaceDescription = '';
  String _workingWorkspaceTimezone = 'UTC';
  PreferenceMutationPhase _workspaceSettingsPhase =
      PreferenceMutationPhase.idle;
  String? _workspaceSettingsMessage;

  /// Output: thông tin cổng năng lực dùng cho UI hiển thị banner `BLOCKED_DEPENDENCY`.
  Batch3CapabilityRegistry get capabilities => _repository.capabilities;

  /// Output: múi giờ đang dùng để định dạng nhãn trong toàn app (chỉ đổi khi server xác nhận hoặc bootstrap).
  String get activeDisplayTimezone => _baseTimezone;

  /// Output: múi giờ nháp người dùng đang chọn trên form.
  String get workingDisplayTimezone => _workingTimezone;

  /// Output: revision hồ sơ đang làm cơ sở cho `If-Match`.
  int get basePreferencesRevision => _basePreferencesRevision;

  /// Output: múi giờ mới nhất từ server khi xảy ra xung đột 412 hoặc mất phản hồi.
  String? get conflictServerTimezone => _serverTimezone;

  /// Output: revision mới nhất từ server khi xảy ra xung đột 412.
  int? get conflictServerRevision => _serverPreferencesRevision;

  /// Output: trạng thái hiện tại của thao tác lưu múi giờ cá nhân.
  PreferenceMutationPhase get profilePhase => _profilePhase;

  /// Output: thông điệp hướng dẫn an toàn cho phần múi giờ cá nhân.
  String? get profileMessage => _profileMessage;

  /// Output: `true` khi form múi giờ có thay đổi chưa lưu lên server.
  bool get hasProfileDirtyChanges => _workingTimezone != _baseTimezone;

  /// Output: `workspaceId` hiện đang được bind vào controller.
  String? get workspaceId => _workspaceId;

  /// Output: `true` khi caller đang giữ vai trò ADMIN ở workspace hiện tại.
  bool get isWorkspaceAdmin => _workspaceRole == 'ADMIN';

  /// Output: trạng thái bật/tắt push đang chỉnh trên UI của workspace hiện tại.
  bool get workingPushEnabled => _workingPushEnabled;

  /// Output: ngưỡng severity đang chỉnh trên UI của workspace hiện tại.
  PushMinSeverity get workingMinSeverity => _workingMinSeverity;

  /// Output: revision của `WorkspaceNotificationPreference` (`0` nếu missing row).
  int get workspacePushRevision => _baseWorkspacePushRevision;

  /// Output: thời điểm hiệu lực UTC của preference workspace sau lần commit gần nhất.
  String? get workspacePushEffectiveAt => _workspacePushEffectiveAt;

  /// Output: trạng thái hiện tại của thao tác preference push theo workspace.
  PreferenceMutationPhase get workspacePushPhase => _workspacePushPhase;

  /// Output: thông báo trạng thái cho preference push theo workspace.
  String? get workspacePushMessage => _workspacePushMessage;

  /// Output: bản ghi preference server đã nạp cho `workspaceId` hiện tại (nếu có).
  WorkspacePushPreferenceDto? get currentWorkspacePushServer =>
      _workspaceId == null ? null : _workspacePushById[_workspaceId!];

  /// Output: chi tiết workspace phục vụ màn hình cấu hình Admin (FEAT-TN-065).
  WorkspaceAccessDetail? get workspaceDetail => _workspaceDetail;

  /// Output: tên workspace đang nhập trong form cấu hình Admin.
  String get workingWorkspaceName => _workingWorkspaceName;

  /// Output: mô tả workspace đang nhập trong form cấu hình Admin.
  String get workingWorkspaceDescription => _workingWorkspaceDescription;

  /// Output: múi giờ mặc định cho rule tương lai đang nhập trong form cấu hình Admin.
  String get workingWorkspaceTimezone => _workingWorkspaceTimezone;

  /// Output: trạng thái màn hình cấu hình Admin workspace.
  PreferenceMutationPhase get workspaceSettingsPhase => _workspaceSettingsPhase;

  /// Output: thông điệp trạng thái cấu hình Admin workspace.
  String? get workspaceSettingsMessage => _workspaceSettingsMessage;

  /// Cập nhật ngữ cảnh account/workspace khi người dùng đổi tài khoản, đổi workspace hoặc resume.
  /// Input
  /// Param: accountId — UUID account hiện hành.
  /// Param: sessionGeneration — thế hệ phiên hiện hành.
  /// Param: displayTimezone — múi giờ mới nhất từ `/me` (nếu có).
  /// Param: preferencesRevision — revision mới nhất từ `/me` (nếu có).
  /// Param: workspaceId — UUID workspace mới chọn hoặc null.
  /// Param: workspaceRole — role trong workspace mới chọn.
  /// Param: contextGeneration — thế hệ workspace mới.
  /// Side effects: xóa hoàn toàn draft/cache nếu đổi account; cô lập preference A/B khi đổi workspace.
  void updateScope({
    required String accountId,
    required int sessionGeneration,
    required String displayTimezone,
    required int preferencesRevision,
    String? workspaceId,
    String? workspaceRole,
    required int contextGeneration,
  }) {
    if (_disposed) return;
    final accountChanged =
        accountId != _accountId || sessionGeneration != _sessionGeneration;
    final workspaceChanged =
        workspaceId != _workspaceId || contextGeneration != _contextGeneration;

    _accountId = accountId;
    _sessionGeneration = sessionGeneration;
    _workspaceId = workspaceId;
    _workspaceRole = workspaceRole;
    _contextGeneration = contextGeneration;

    if (accountChanged) {
      // Đổi account hoặc session generation phải xóa sạch draft, xung đột và cache A/B của tài khoản cũ (RC-PREF-004).
      _workspacePushById.clear();
      _baseTimezone = displayTimezone;
      _workingTimezone = displayTimezone;
      _submittedTimezone = null;
      _basePreferencesRevision = preferencesRevision;
      _serverTimezone = null;
      _serverPreferencesRevision = null;
      _profilePhase = PreferenceMutationPhase.idle;
      _profileMessage = null;
      _resetWorkspaceScopedFields();
    } else {
      // Cùng account: chỉ cập nhật base nếu server trả revision mới hơn, không lùi revision (RC-PREF-005).
      if (preferencesRevision > _basePreferencesRevision) {
        final wasClean = !hasProfileDirtyChanges;
        _baseTimezone = displayTimezone;
        _basePreferencesRevision = preferencesRevision;
        if (wasClean) {
          _workingTimezone = displayTimezone;
        }
      }
      if (workspaceChanged) {
        _resetWorkspaceScopedFields();
      }
    }
    notifyListeners();
  }

  /// Đặt lại các trường nháp gắn với một workspace cụ thể khi chuyển A -> B.
  void _resetWorkspaceScopedFields() {
    _submittedPushEnabled = null;
    _submittedMinSeverity = null;
    final cached = _workspaceId == null
        ? null
        : _workspacePushById[_workspaceId!];
    if (cached != null) {
      _workingPushEnabled = cached.pushEnabled;
      _workingMinSeverity = cached.minSeverity;
      _baseWorkspacePushRevision = cached.revision;
      _workspacePushEffectiveAt = cached.effectiveAt;
    } else {
      _workingPushEnabled = false;
      _workingMinSeverity = PushMinSeverity.info;
      _baseWorkspacePushRevision = 0;
      _workspacePushEffectiveAt = null;
    }
    _workspacePushPhase = PreferenceMutationPhase.idle;
    _workspacePushMessage = null;

    _workspaceDetail = null;
    _workingWorkspaceName = '';
    _workingWorkspaceDescription = '';
    _workingWorkspaceTimezone = 'UTC';
    _workspaceSettingsPhase = PreferenceMutationPhase.idle;
    _workspaceSettingsMessage = null;
  }

  /// Thay đổi lựa chọn múi giờ trên form cục bộ (chỉ là bản nháp, chưa gọi server).
  /// Input
  /// Param: timezone — tên vùng IANA người dùng chọn.
  void setWorkingDisplayTimezone(String timezone) {
    if (_disposed) return;
    _workingTimezone = timezone;
    if (_profilePhase == PreferenceMutationPhase.saved ||
        _profilePhase == PreferenceMutationPhase.error) {
      _profilePhase = PreferenceMutationPhase.idle;
      _profileMessage = null;
    }
    notifyListeners();
  }

  /// Tải lại `/me` để đồng bộ `displayTimezone` và `preferencesRevision` mới nhất (dùng khi conflict hoặc lost response).
  Future<void> refreshProfilePreferences() async {
    if (_disposed) return;
    final capturedAccount = _accountId;
    final capturedSession = _sessionGeneration;
    _profilePhase = PreferenceMutationPhase.loading;
    _profileMessage = 'Đang tải tùy chọn cá nhân từ máy chủ...';
    notifyListeners();
    try {
      final profile = await _repository.getProfile(
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _sessionGeneration == capturedSession,
      );
      if (_disposed ||
          _accountId != capturedAccount ||
          _sessionGeneration != capturedSession) {
        return;
      }
      // Không cho phép response có revision cũ ghi đè bản mới hơn trong cùng account (RC-PREF-005).
      if (profile.preferencesRevision >= _basePreferencesRevision) {
        final wasDirty = hasProfileDirtyChanges;
        _baseTimezone = profile.displayTimezone;
        _basePreferencesRevision = profile.preferencesRevision;
        _serverTimezone = profile.displayTimezone;
        _serverPreferencesRevision = profile.preferencesRevision;
        if (!wasDirty) {
          _workingTimezone = profile.displayTimezone;
        }
      }
      _profilePhase = PreferenceMutationPhase.idle;
      _profileMessage = null;
      _onProfileApplied?.call(_baseTimezone, _basePreferencesRevision);
    } on Batch3ApiException catch (e) {
      if (_disposed ||
          _accountId != capturedAccount ||
          _sessionGeneration != capturedSession) {
        return;
      }
      _profilePhase = PreferenceMutationPhase.error;
      _profileMessage = e.message;
    } catch (_) {
      if (_disposed) return;
      _profilePhase = PreferenceMutationPhase.error;
      _profileMessage = 'Không thể đồng bộ tùy chọn hồ sơ từ máy chủ.';
    }
    notifyListeners();
  }

  /// Áp dụng bản server hiện tại vào form sau khi xem xung đột 412, bỏ bản nháp cục bộ.
  void adoptServerTimezoneChoice() {
    if (_disposed) return;
    if (_serverTimezone != null && _serverPreferencesRevision != null) {
      _baseTimezone = _serverTimezone!;
      _basePreferencesRevision = _serverPreferencesRevision!;
      _workingTimezone = _serverTimezone!;
    } else {
      _workingTimezone = _baseTimezone;
    }
    _profilePhase = PreferenceMutationPhase.idle;
    _profileMessage = 'Đã tải lại múi giờ mới nhất từ máy chủ.';
    notifyListeners();
  }

  /// Giữ lựa chọn nháp của người dùng nhưng đồng bộ base revision mới để bấm lưu lại có chủ đích.
  void prepareReapplyWorkingTimezone() {
    if (_disposed) return;
    if (_serverTimezone != null && _serverPreferencesRevision != null) {
      _baseTimezone = _serverTimezone!;
      _basePreferencesRevision = _serverPreferencesRevision!;
    }
    _profilePhase = PreferenceMutationPhase.idle;
    _profileMessage =
        'Sẵn sàng áp dụng lại lựa chọn "${_workingTimezone}" với revision $_basePreferencesRevision.';
    notifyListeners();
  }

  /// Gửi `PATCH /api/v1/me/preferences` có chủ đích từ người dùng với `If-Match`.
  /// Side effects: không queue khi offline; nếu mất phản hồi sẽ đọc lại `GET /me` để đối soát.
  Future<void> saveProfileTimezone() async {
    if (_disposed) return;
    if (!_isProfileOnline()) {
      _profilePhase = PreferenceMutationPhase.error;
      _profileMessage =
          'Đang ngoại tuyến hoặc chưa đồng bộ; không xếp hàng lưu múi giờ.';
      notifyListeners();
      return;
    }
    if (!capabilities.isReady(Batch3CapabilityId.patchProfilePreferences)) {
      _profilePhase = PreferenceMutationPhase.blockedDependency;
      _profileMessage = capabilities
          .describe(Batch3CapabilityId.patchProfilePreferences)
          .reason;
      notifyListeners();
      return;
    }
    final capturedAccount = _accountId;
    final capturedSession = _sessionGeneration;
    final candidate = _workingTimezone;
    final expectedRevision = _basePreferencesRevision;
    _submittedTimezone = candidate;
    _profilePhase = PreferenceMutationPhase.saving;
    _profileMessage = 'Đang lưu múi giờ hiển thị...';
    notifyListeners();

    try {
      final updated = await _repository.patchProfileTimezone(
        candidate,
        expectedRevision,
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _sessionGeneration == capturedSession,
      );
      if (_disposed ||
          _accountId != capturedAccount ||
          _sessionGeneration != capturedSession) {
        return;
      }
      _baseTimezone = updated.displayTimezone;
      _basePreferencesRevision = updated.preferencesRevision;
      _serverTimezone = updated.displayTimezone;
      _serverPreferencesRevision = updated.preferencesRevision;
      // Chỉ cập nhật ô nhập nếu người dùng chưa chọn giá trị khác trong lúc request đang chờ.
      if (_workingTimezone == _submittedTimezone) {
        _workingTimezone = updated.displayTimezone;
      }
      _submittedTimezone = null;
      _profilePhase = PreferenceMutationPhase.saved;
      _profileMessage =
          'Đã lưu múi giờ ${updated.displayTimezone} (revision ${updated.preferencesRevision}).';
      _onProfileApplied?.call(
        updated.displayTimezone,
        updated.preferencesRevision,
      );
    } on Batch3ApiException catch (e) {
      if (_disposed ||
          _accountId != capturedAccount ||
          _sessionGeneration != capturedSession) {
        return;
      }
      if (e.outcomeUnknown) {
        // Mất phản hồi PATCH: đọc /me để đối chiếu, không tự resend mù với revision mới (RC-PREF-010).
        await _reconcileLostProfilePatch(
          capturedAccount: capturedAccount,
          capturedSession: capturedSession,
          submittedTimezone: candidate,
        );
        return;
      }
      if (e.isRevisionConflict) {
        await _loadProfileConflictState(
          capturedAccount: capturedAccount,
          capturedSession: capturedSession,
          hintRevision: e.currentRevision,
        );
        return;
      }
      _profilePhase = e.code == 'BLOCKED_DEPENDENCY'
          ? PreferenceMutationPhase.blockedDependency
          : PreferenceMutationPhase.error;
      _profileMessage = e.message;
    } catch (_) {
      if (_disposed) return;
      _profilePhase = PreferenceMutationPhase.error;
      _profileMessage = 'Không thể lưu múi giờ cá nhân.';
    }
    notifyListeners();
  }

  /// Đối soát trạng thái server qua `GET /me` khi phản hồi `PATCH /me/preferences` bị mất trên đường truyền.
  Future<void> _reconcileLostProfilePatch({
    required String capturedAccount,
    required int capturedSession,
    required String submittedTimezone,
  }) async {
    try {
      final serverProfile = await _repository.getProfile(
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _sessionGeneration == capturedSession,
      );
      if (_disposed ||
          _accountId != capturedAccount ||
          _sessionGeneration != capturedSession) {
        return;
      }
      _serverTimezone = serverProfile.displayTimezone;
      _serverPreferencesRevision = serverProfile.preferencesRevision;
      _baseTimezone = serverProfile.displayTimezone;
      _basePreferencesRevision = serverProfile.preferencesRevision;
      if (serverProfile.displayTimezone == submittedTimezone) {
        _profilePhase = PreferenceMutationPhase.saved;
        _profileMessage =
            'Đã đối chiếu máy chủ: múi giờ hiện là ${serverProfile.displayTimezone} (revision ${serverProfile.preferencesRevision}).';
        _onProfileApplied?.call(
          serverProfile.displayTimezone,
          serverProfile.preferencesRevision,
        );
      } else {
        // Giữ nguyên working draft của user nếu server đang có giá trị khác (RC-PREF-010).
        _profilePhase = PreferenceMutationPhase.uncertainReconcile;
        _profileMessage =
            'Mất phản hồi lưu trước đó. Máy chủ đang giữ ${serverProfile.displayTimezone} (rev ${serverProfile.preferencesRevision}); bạn có thể bấm áp dụng lại.';
      }
    } catch (_) {
      if (_disposed) return;
      _profilePhase = PreferenceMutationPhase.uncertainReconcile;
      _profileMessage = 'Chưa xác nhận được kết quả lưu múi giờ. Hãy tải lại hồ sơ khi có mạng.';
    }
    notifyListeners();
  }

  /// Tải lại trạng thái hiện tại trên server khi nhận 412 `VERSION_CONFLICT`, giữ nguyên lựa chọn nháp.
  Future<void> _loadProfileConflictState({
    required String capturedAccount,
    required int capturedSession,
    int? hintRevision,
  }) async {
    try {
      final current = await _repository.getProfile(
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _sessionGeneration == capturedSession,
      );
      if (_disposed ||
          _accountId != capturedAccount ||
          _sessionGeneration != capturedSession) {
        return;
      }
      _serverTimezone = current.displayTimezone;
      _serverPreferencesRevision = current.preferencesRevision;
      _profilePhase = PreferenceMutationPhase.conflict412;
      _profileMessage =
          'Xung đột revision (412): máy chủ đang ở ${current.displayTimezone} (rev ${current.preferencesRevision}). Đã giữ nguyên lựa chọn "${_workingTimezone}" của bạn.';
    } catch (_) {
      if (_disposed) return;
      _serverPreferencesRevision = hintRevision;
      _profilePhase = PreferenceMutationPhase.conflict412;
      _profileMessage =
          'Xung đột revision (412). Vui lòng tải lại tùy chọn trước khi lưu.';
    }
    notifyListeners();
  }

  // --- Phần FEAT-TN-048: Workspace Notification Preferences ---

  /// Cập nhật draft bật/tắt push cho workspace hiện tại (chưa gửi lên server).
  void setWorkingPushEnabled(bool enabled) {
    if (_disposed) return;
    _workingPushEnabled = enabled;
    if (_workspacePushPhase == PreferenceMutationPhase.saved ||
        _workspacePushPhase == PreferenceMutationPhase.error) {
      _workspacePushPhase = PreferenceMutationPhase.idle;
      _workspacePushMessage = null;
    }
    notifyListeners();
  }

  /// Cập nhật draft ngưỡng severity cho workspace hiện tại (chưa gửi lên server).
  void setWorkingMinSeverity(PushMinSeverity severity) {
    if (_disposed) return;
    _workingMinSeverity = severity;
    if (_workspacePushPhase == PreferenceMutationPhase.saved ||
        _workspacePushPhase == PreferenceMutationPhase.error) {
      _workspacePushPhase = PreferenceMutationPhase.idle;
      _workspacePushMessage = null;
    }
    notifyListeners();
  }

  /// Đọc tùy chọn push cho workspace đang chọn; bỏ qua nếu contextGeneration đổi giữa chừng.
  /// Input
  /// Param: reportFailure — chuyển lỗi cho bộ điều phối resume để retry hoặc báo đồng bộ một phần.
  Future<void> loadWorkspacePushPreference({bool reportFailure = false}) async {
    final targetWorkspace = _workspaceId;
    if (_disposed || targetWorkspace == null) return;
    if (!capabilities.isReady(Batch3CapabilityId.workspacePushPreference)) {
      _workspacePushPhase = PreferenceMutationPhase.blockedDependency;
      _workspacePushMessage = capabilities
          .describe(Batch3CapabilityId.workspacePushPreference)
          .reason;
      notifyListeners();
      return;
    }
    final capturedAccount = _accountId;
    final capturedSession = _sessionGeneration;
    final capturedContext = _contextGeneration;

    /// Kiểm tra phiên và workspace trước khi áp dụng dữ liệu hoặc lỗi.
    bool isCurrent() =>
        !_disposed &&
        _accountId == capturedAccount &&
        _sessionGeneration == capturedSession &&
        _workspaceId == targetWorkspace &&
        _contextGeneration == capturedContext;
    _workspacePushPhase = PreferenceMutationPhase.loading;
    _workspacePushMessage = 'Đang tải tùy chọn thông báo workspace...';
    notifyListeners();

    try {
      final dto = await _repository.getWorkspacePushPreference(
        targetWorkspace,
        isCurrent: isCurrent,
      );
      if (!isCurrent()) return;
      _workspacePushById[targetWorkspace] = dto;
      _workingPushEnabled = dto.pushEnabled;
      _workingMinSeverity = dto.minSeverity;
      _baseWorkspacePushRevision = dto.revision;
      _workspacePushEffectiveAt = dto.effectiveAt;
      _workspacePushPhase = PreferenceMutationPhase.idle;
      _workspacePushMessage = null;
    } on Batch3ApiException catch (e) {
      if (!isCurrent()) return;
      _workspacePushPhase = e.code == 'BLOCKED_DEPENDENCY'
          ? PreferenceMutationPhase.blockedDependency
          : PreferenceMutationPhase.error;
      _workspacePushMessage = e.message;
      if (reportFailure) rethrow;
    } catch (_) {
      if (!isCurrent()) return;
      _workspacePushPhase = PreferenceMutationPhase.error;
      _workspacePushMessage = 'Không thể tải tùy chọn push của workspace.';
      if (reportFailure) rethrow;
    } finally {
      if (isCurrent()) notifyListeners();
    }
  }

  /// Lưu tùy chọn push của workspace hiện tại qua `PATCH` + `If-Match` (chỉ tác động đúng workspace này).
  Future<void> saveWorkspacePushPreference() async {
    final targetWorkspace = _workspaceId;
    if (_disposed || targetWorkspace == null) return;
    if (!_isOnline()) {
      _workspacePushPhase = PreferenceMutationPhase.error;
      _workspacePushMessage = 'Đang ngoại tuyến hoặc chưa đồng bộ; không xếp hàng lưu cài đặt push.';
      notifyListeners();
      return;
    }
    if (!capabilities.isReady(Batch3CapabilityId.workspacePushPreference)) {
      _workspacePushPhase = PreferenceMutationPhase.blockedDependency;
      _workspacePushMessage = capabilities
          .describe(Batch3CapabilityId.workspacePushPreference)
          .reason;
      notifyListeners();
      return;
    }
    final capturedAccount = _accountId;
    final capturedSession = _sessionGeneration;
    final capturedContext = _contextGeneration;
    final desiredEnabled = _workingPushEnabled;
    final desiredSeverity = _workingMinSeverity;
    final expectedRev = _baseWorkspacePushRevision;
    _submittedPushEnabled = desiredEnabled;
    _submittedMinSeverity = desiredSeverity;
    _workspacePushPhase = PreferenceMutationPhase.saving;
    _workspacePushMessage = 'Đang lưu cài đặt push cho workspace...';
    notifyListeners();

    try {
      final updated = await _repository.patchWorkspacePushPreference(
        targetWorkspace,
        expectedRev,
        pushEnabled: desiredEnabled,
        minSeverity: desiredSeverity,
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _sessionGeneration == capturedSession &&
            _workspaceId == targetWorkspace &&
            _contextGeneration == capturedContext,
      );
      if (_disposed ||
          _accountId != capturedAccount ||
          _sessionGeneration != capturedSession ||
          _workspaceId != targetWorkspace ||
          _contextGeneration != capturedContext) {
        return;
      }
      _workspacePushById[targetWorkspace] = updated;
      _baseWorkspacePushRevision = updated.revision;
      _workspacePushEffectiveAt = updated.effectiveAt;
      if (_workingPushEnabled == _submittedPushEnabled &&
          _workingMinSeverity == _submittedMinSeverity) {
        _workingPushEnabled = updated.pushEnabled;
        _workingMinSeverity = updated.minSeverity;
      }
      _submittedPushEnabled = null;
      _submittedMinSeverity = null;
      _workspacePushPhase = PreferenceMutationPhase.saved;
      _workspacePushMessage =
          'Đã lưu cài đặt push workspace (revision ${updated.revision}).';
    } on Batch3ApiException catch (e) {
      if (_disposed ||
          _workspaceId != targetWorkspace ||
          _contextGeneration != capturedContext) {
        return;
      }
      if (e.isRevisionConflict) {
        try {
          final current = await _repository.getWorkspacePushPreference(
            targetWorkspace,
            isCurrent: () =>
                !_disposed &&
                _workspaceId == targetWorkspace &&
                _contextGeneration == capturedContext,
          );
          if (_disposed ||
              _workspaceId != targetWorkspace ||
              _contextGeneration != capturedContext) {
            return;
          }
          _workspacePushById[targetWorkspace] = current;
          _baseWorkspacePushRevision = current.revision;
          _workspacePushEffectiveAt = current.effectiveAt;
        } catch (_) {
          // Giữ draft của user dù refetch lỗi.
        }
        _workspacePushPhase = PreferenceMutationPhase.conflict412;
        _workspacePushMessage = 'Xung đột revision (412): đã giữ nguyên lựa chọn push bạn đang chỉnh; hãy kiểm tra và lưu lại.';
        notifyListeners();
        return;
      }
      _workspacePushPhase = e.code == 'BLOCKED_DEPENDENCY'
          ? PreferenceMutationPhase.blockedDependency
          : PreferenceMutationPhase.error;
      _workspacePushMessage = e.message;
    } catch (_) {
      if (_disposed) return;
      _workspacePushPhase = PreferenceMutationPhase.error;
      _workspacePushMessage = 'Không thể lưu tùy chọn push workspace.';
    }
    notifyListeners();
  }

  // --- Phần FEAT-TN-065: Workspace Settings (Admin) ---

  /// Cập nhật các trường nhập nháp cho cấu hình Admin workspace.
  /// Input
  /// Param: name — tên workspace đang chỉnh.
  /// Param: description — mô tả workspace đang chỉnh.
  /// Param: defaultTimezone — múi giờ mặc định cho rule draft mới.
  void updateWorkspaceSettingsDraft({
    String? name,
    String? description,
    String? defaultTimezone,
  }) {
    if (_disposed) return;
    if (name != null) _workingWorkspaceName = name;
    if (description != null) _workingWorkspaceDescription = description;
    if (defaultTimezone != null) _workingWorkspaceTimezone = defaultTimezone;
    notifyListeners();
  }

  /// Tải `WorkspaceAccessDetail` từ `GET /api/v1/workspaces/{id}` để điền form cấu hình workspace.
  Future<void> loadWorkspaceSettings() async {
    final targetWorkspace = _workspaceId;
    if (_disposed || targetWorkspace == null) return;
    final capturedAccount = _accountId;
    final capturedSession = _sessionGeneration;
    final capturedContext = _contextGeneration;
    _workspaceSettingsPhase = PreferenceMutationPhase.loading;
    _workspaceSettingsMessage = 'Đang tải thông tin workspace...';
    notifyListeners();

    try {
      final detail = await _repository.getWorkspaceDetail(
        targetWorkspace,
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _sessionGeneration == capturedSession &&
            _workspaceId == targetWorkspace &&
            _contextGeneration == capturedContext,
      );
      if (_disposed ||
          _accountId != capturedAccount ||
          _sessionGeneration != capturedSession ||
          _workspaceId != targetWorkspace ||
          _contextGeneration != capturedContext) {
        return;
      }
      _workspaceDetail = detail;
      _workingWorkspaceName = detail.name;
      _workingWorkspaceDescription = detail.description ?? '';
      _workingWorkspaceTimezone = detail.defaultTimezone;
      _workspaceSettingsPhase = PreferenceMutationPhase.idle;
      _workspaceSettingsMessage = null;
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      _workspaceSettingsPhase = PreferenceMutationPhase.error;
      _workspaceSettingsMessage = e.message;
    } catch (_) {
      if (_disposed) return;
      _workspaceSettingsPhase = PreferenceMutationPhase.error;
      _workspaceSettingsMessage = 'Không thể tải cấu hình workspace.';
    }
    notifyListeners();
  }

  /// Lưu thay đổi cấu hình Admin workspace qua `PATCH /api/v1/workspaces/{id}` với `If-Match`.
  Future<void> saveWorkspaceSettings() async {
    final targetWorkspace = _workspaceId;
    final currentDetail = _workspaceDetail;
    if (_disposed || targetWorkspace == null || currentDetail == null) return;
    if (!isWorkspaceAdmin) {
      _workspaceSettingsPhase = PreferenceMutationPhase.error;
      _workspaceSettingsMessage =
          'Chỉ Quản trị viên (ADMIN) mới có quyền sửa cấu hình workspace.';
      notifyListeners();
      return;
    }
    if (!_isOnline()) {
      _workspaceSettingsPhase = PreferenceMutationPhase.error;
      _workspaceSettingsMessage = 'Đang ngoại tuyến hoặc chưa đồng bộ; không xếp hàng lưu cấu hình workspace.';
      notifyListeners();
      return;
    }
    if (!capabilities.isReady(Batch3CapabilityId.workspaceSettingsPatch)) {
      _workspaceSettingsPhase = PreferenceMutationPhase.blockedDependency;
      _workspaceSettingsMessage = capabilities
          .describe(Batch3CapabilityId.workspaceSettingsPatch)
          .reason;
      notifyListeners();
      return;
    }
    final capturedAccount = _accountId;
    final capturedSession = _sessionGeneration;
    final capturedContext = _contextGeneration;
    final normalizedDesc = _workingWorkspaceDescription.trim();
    final input = WorkspaceSettingsPatchInput(
      name: _workingWorkspaceName.trim(),
      includeDescription: true,
      description: normalizedDesc.isEmpty ? null : normalizedDesc,
      defaultTimezone: _workingWorkspaceTimezone,
    );
    _workspaceSettingsPhase = PreferenceMutationPhase.saving;
    _workspaceSettingsMessage = 'Đang lưu cấu hình workspace...';
    notifyListeners();

    try {
      final updated = await _repository.patchWorkspaceSettings(
        targetWorkspace,
        currentDetail.revision,
        input,
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _sessionGeneration == capturedSession &&
            _workspaceId == targetWorkspace &&
            _contextGeneration == capturedContext,
      );
      if (_disposed ||
          _accountId != capturedAccount ||
          _sessionGeneration != capturedSession ||
          _workspaceId != targetWorkspace ||
          _contextGeneration != capturedContext) {
        return;
      }
      _workspaceDetail = updated;
      _workingWorkspaceName = updated.name;
      _workingWorkspaceDescription = updated.description ?? '';
      _workingWorkspaceTimezone = updated.defaultTimezone;
      _workspaceSettingsPhase = PreferenceMutationPhase.saved;
      _workspaceSettingsMessage =
          'Đã cập nhật workspace (revision ${updated.revision}). Lịch rule đã publish giữ nguyên múi giờ cũ.';
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      _workspaceSettingsPhase = e.isRevisionConflict
          ? PreferenceMutationPhase.conflict412
          : (e.code == 'BLOCKED_DEPENDENCY'
                ? PreferenceMutationPhase.blockedDependency
                : PreferenceMutationPhase.error);
      _workspaceSettingsMessage = e.message;
    } catch (_) {
      if (_disposed) return;
      _workspaceSettingsPhase = PreferenceMutationPhase.error;
      _workspaceSettingsMessage = 'Không thể lưu cấu hình workspace.';
    }
    notifyListeners();
  }

  /// Hủy controller an toàn khi rời cây widget.
  @override
  void dispose() {
    _disposed = true;
    _workspacePushById.clear();
    super.dispose();
  }
}
