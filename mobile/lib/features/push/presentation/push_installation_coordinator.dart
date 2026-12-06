import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../batch3/data/batch3_capability_gates.dart';
import '../../batch3/data/batch3_http_transport.dart';
import '../../notifications/data/notification_models.dart';
import '../data/http_push_repository.dart';
import '../data/push_installation_store.dart';
import '../data/push_models.dart';
import '../data/push_platform_adapter.dart';

/// Điều phối vòng đời quyền OS, đăng ký FCM `PushInstallation`, push-test và chẩn đoán Admin (`FEAT-TN-045` / `048`).
final class PushInstallationCoordinator extends ChangeNotifier {
  /// Khởi tạo coordinator gắn store bảo vệ, platform adapter và repository.
  /// Input
  /// Param: repository — giao tiếp các route push đã/chưa mở trên server.
  /// Param: store — lưu bền vững `installationId`, `installationProof` và `installationSequence`.
  /// Param: platform — adapter đọc quyền OS, channel và token FCM thật.
  /// Param: accountId — UUID tài khoản đang đăng nhập (nullable nếu chưa auth).
  /// Param: sessionGeneration — thế hệ phiên để loại bỏ phản hồi cũ khi đổi tài khoản.
  /// Param: workspaceId — UUID workspace đang chọn (cho push-test và chẩn đoán Admin).
  /// Param: isWorkspaceAdmin — true khi caller là ADMIN ở workspace hiện tại.
  /// Param: contextGeneration — thế hệ ngữ cảnh workspace để cô lập A/B.
  /// Param: isOnline — hàm kiểm tra online/synced trước khi cho phép gửi push-test.
  /// Param: uuidGenerator — hàm sinh UUID v4 ngẫu nhiên cho `installationId` (mặc định CSPRNG).
  PushInstallationCoordinator({
    required PushRepository repository,
    required PushInstallationStore store,
    required PushPlatformAdapter platform,
    String? accountId,
    int sessionGeneration = 0,
    String? workspaceId,
    bool isWorkspaceAdmin = false,
    int contextGeneration = 0,
    bool Function()? isOnline,
    String Function()? uuidGenerator,
    Future<PushTestStatusDto?> Function(
      String workspaceId,
      String notificationId,
      bool Function() isCurrent,
    )?
    fetchPushTestStatus,
  }) : _repository = repository,
       _store = store,
       _platform = platform,
       _accountId = accountId,
       _sessionGeneration = sessionGeneration,
       _workspaceId = workspaceId,
       _isWorkspaceAdmin = isWorkspaceAdmin,
       _contextGeneration = contextGeneration,
       _isOnline = isOnline ?? _alwaysOnline,
       _uuidGenerator = uuidGenerator ?? _generateUuidV4,
       _fetchPushTestStatus = fetchPushTestStatus;

  static bool _alwaysOnline() => true;

  final PushRepository _repository;
  final PushInstallationStore _store;
  final PushPlatformAdapter _platform;
  final bool Function() _isOnline;
  final String Function() _uuidGenerator;
  final Future<PushTestStatusDto?> Function(
    String workspaceId,
    String notificationId,
    bool Function() isCurrent,
  )?
  _fetchPushTestStatus;

  String? _accountId;
  int _sessionGeneration;
  String? _workspaceId;
  bool _isWorkspaceAdmin;
  int _contextGeneration;
  bool _disposed = false;

  PushInstallationRecord? _record;
  PushInstallationStatusDto? _serverStatus;
  PushPlatformStatusSnapshot _platformSnapshot =
      const PushPlatformStatusSnapshot(
        sdkAvailable: false,
        permissionStatus: PushPermissionStatus.notDetermined,
        channelEnabled: false,
      );
  bool _showRationaleBanner = false;
  bool _busy = false;
  String? _statusMessage;

  // Trạng thái Push-Test (048) theo generation hiện tại.
  bool _pushTestBusy = false;
  String? _pendingPushTestKey;
  PushTestAdmissionDto? _lastPushTestAdmission;
  PushTestStatusDto? _lastPushTestStatus;
  int _pushTestRetryAfterSeconds = 0;
  String? _pushTestMessage;

  // Trạng thái Admin Diagnostics (`GET /push-deliveries`) theo workspace.
  bool _diagnosticsLoading = false;
  Object? _diagnosticsRequest;
  PushDeliveryStatus? _diagnosticsFilterStatus;
  List<PushDeliveryDiagnosticDto> _diagnostics = const [];
  String? _diagnosticsNextCursor;
  String? _diagnosticsMessage;

  /// Output: bảng cổng endpoint để UI hiển thị `BLOCKED_DEPENDENCY`.
  Batch3CapabilityRegistry get capabilities => _repository.capabilities;

  /// Output: trạng thái quyền OS thực tế (độc lập với `pushEnabled` của workspace).
  PushPermissionStatus get osPermissionStatus =>
      _platformSnapshot.permissionStatus;

  /// Output: `true` khi FCM SDK/Play Services sẵn sàng trên thiết bị.
  bool get isSdkAvailable => _platformSnapshot.sdkAvailable;

  /// Output: `true` khi NotificationChannel cảnh báo của app đang bật trên OS.
  bool get isChannelEnabled => _platformSnapshot.channelEnabled;

  /// Output: `true` nếu server đã ghi nhận `PushInstallation` hợp lệ và `enabled == true`.
  bool get isServerInstallationEnabled => _serverStatus?.enabled ?? false;

  /// Output: ID cài đặt không bí mật hiển thị phục vụ kiểm thử/hỗ trợ (không lộ proof/token).
  String? get installationId => _record?.installationId;

  /// Output: `true` khi đang cần hiện giải thích mục đích trước khi mở OS permission prompt.
  bool get showRationalePrompt => _showRationaleBanner;

  /// Output: `true` khi coordinator đang đồng bộ installation.
  bool get busy => _busy;

  /// Output: thông điệp trạng thái cài đặt push an toàn.
  String? get statusMessage => _statusMessage;

  /// Output: kết quả tiếp nhận push-test 202 gần nhất (chưa phải đã hiển thị trên OS).
  PushTestAdmissionDto? get lastPushTestAdmission => _lastPushTestAdmission;

  /// Output: trạng thái giao gần nhất từ projection `GET /notifications/{id}` của chính test.
  PushTestStatusDto? get lastPushTestStatus => _lastPushTestStatus;

  /// Output: có bộ đọc trạng thái push-test qua own Notification hay không.
  bool get canRefreshPushTestStatus => _fetchPushTestStatus != null;

  /// Output: số giây còn lại nếu push-test đang bị giới hạn 429 (1 lần/phút).
  int get pushTestRetryAfterSeconds => _pushTestRetryAfterSeconds;

  /// Output: thông điệp trạng thái của thao tác push-test.
  String? get pushTestMessage => _pushTestMessage;

  /// Output: true khi đang gửi yêu cầu push-test.
  bool get pushTestBusy => _pushTestBusy;

  /// Output: danh sách `PushDeliveryDiagnosticDto` đã redaction cho Admin workspace hiện tại.
  List<PushDeliveryDiagnosticDto> get diagnostics => _diagnostics;

  /// Output: bộ lọc trạng thái chẩn đoán đang chọn.
  PushDeliveryStatus? get diagnosticsFilterStatus => _diagnosticsFilterStatus;

  /// Output: còn trang chẩn đoán tiếp theo hay không.
  bool get diagnosticsHasMore => _diagnosticsNextCursor != null;

  /// Output: trạng thái tải danh sách chẩn đoán Admin.
  bool get diagnosticsLoading => _diagnosticsLoading;

  /// Output: thông điệp trạng thái chẩn đoán Admin.
  String? get diagnosticsMessage => _diagnosticsMessage;

  /// Tính trạng thái sức khỏe thực tế của kênh push Android (phân biệt rõ OS vs SDK vs Server).
  PushClientHealthState get healthState {
    if (_record?.recoveryRequired == true) {
      return PushClientHealthState.registrationRecoveryRequired;
    }
    if (!capabilities.isReady(Batch3CapabilityId.pushInstallations)) {
      return PushClientHealthState.blockedDependency;
    }
    if (!_platformSnapshot.sdkAvailable) {
      return PushClientHealthState.sdkUnavailable;
    }
    if (_platformSnapshot.permissionStatus == PushPermissionStatus.denied) {
      return PushClientHealthState.permissionDenied;
    }
    if (_platformSnapshot.permissionStatus ==
        PushPermissionStatus.notDetermined) {
      return PushClientHealthState.needsExplanationPrompt;
    }
    if (!_platformSnapshot.channelEnabled) {
      return PushClientHealthState.channelDisabled;
    }
    if (_serverStatus != null && _serverStatus!.enabled) {
      return PushClientHealthState.ready;
    }
    return PushClientHealthState.registrationPending;
  }

  /// Đồng bộ lại context khi user đổi account, đổi workspace hoặc chuyển quyền Admin.
  void updateContext({
    required String? accountId,
    required int sessionGeneration,
    required String? workspaceId,
    required bool isWorkspaceAdmin,
    required int contextGeneration,
  }) {
    if (_disposed) return;
    final accountChanged =
        accountId != _accountId || sessionGeneration != _sessionGeneration;
    final workspaceChanged =
        workspaceId != _workspaceId || contextGeneration != _contextGeneration;
    final adminAccessLost = _isWorkspaceAdmin && !isWorkspaceAdmin;
    _accountId = accountId;
    _sessionGeneration = sessionGeneration;
    _workspaceId = workspaceId;
    _isWorkspaceAdmin = isWorkspaceAdmin;
    _contextGeneration = contextGeneration;

    if (accountChanged) {
      // Đổi account hủy mọi kết quả push-test, server binding UI và diagnostic của account cũ.
      _serverStatus = null;
      _pendingPushTestKey = null;
      _lastPushTestAdmission = null;
      _lastPushTestStatus = null;
      _pushTestRetryAfterSeconds = 0;
      _pushTestMessage = null;
    } else if (workspaceChanged) {
      _pendingPushTestKey = null;
      _lastPushTestAdmission = null;
      _lastPushTestStatus = null;
      _pushTestMessage = null;
    }
    if (accountChanged || workspaceChanged || adminAccessLost) {
      _diagnosticsRequest = null;
      _diagnosticsLoading = false;
      _diagnostics = const [];
      _diagnosticsNextCursor = null;
      _diagnosticsMessage = null;
    }
    notifyListeners();
  }

  /// Nạp trạng thái OS permission + secure installation record và đồng bộ binding nếu cần (`FEAT-TN-045` §10).
  /// Không tự động bật hộp thoại OS permission khi resume (`E1`).
  Future<void> syncOnResume() async {
    if (_disposed) return;
    final capturedAccount = _accountId;
    final capturedSession = _sessionGeneration;
    _busy = true;
    notifyListeners();
    try {
      _record ??= await _store.readRecord();
      _record ??= await _initializeNewRecord();
      _platformSnapshot = await _platform.readStatus();
      if (_disposed ||
          _accountId != capturedAccount ||
          _sessionGeneration != capturedSession) {
        return;
      }
      if (_record!.recoveryRequired) {
        _statusMessage = 'Mất khóa xác thực cài đặt push; cần khôi phục sang installation mới.';
        return;
      }
      if (capturedAccount == null ||
          !capabilities.isReady(Batch3CapabilityId.pushInstallations) ||
          !_platformSnapshot.sdkAvailable) {
        return;
      }
      await _reconcileBindingWithServer(
        capturedAccount: capturedAccount,
        capturedSession: capturedSession,
      );
    } on FormatException {
      if (_disposed) return;
      // Record trong secure storage bị hỏng: không phục hồi một nửa, chuyển recovery (`RC-PUSHREG-002`).
      await _markRecoveryRequired(
        'Dữ liệu cài đặt push cục bộ bị lỗi; cần đặt lại cài đặt mới.',
      );
    } catch (_) {
      if (_disposed) return;
      _statusMessage = 'Chưa thể kiểm tra trạng thái cài đặt push.';
    } finally {
      if (!_disposed) {
        _busy = false;
        notifyListeners();
      }
    }
  }

  /// Bước 1 khi user bật cảnh báo: hiển thị giải thích mục đích trước khi mở OS permission prompt (`FEAT-TN-045` §10).
  void beginOptInExplanation() {
    if (_disposed) return;
    _showRationaleBanner = true;
    notifyListeners();
  }

  /// Bước 2 sau khi user đọc giải thích: xin quyền OS và đăng ký lên server nếu được cấp.
  Future<void> confirmAndRequestOsPermission() async {
    if (_disposed) return;
    final capturedAccount = _accountId;
    final capturedSession = _sessionGeneration;
    _showRationaleBanner = false;
    _busy = true;
    notifyListeners();

    try {
      _record ??= await _store.readRecord() ?? await _initializeNewRecord();
      _platformSnapshot = await _platform.requestPermission();
      if (_disposed ||
          _accountId != capturedAccount ||
          _sessionGeneration != capturedSession) {
        return;
      }

      // Ghi dấu đã từng hỏi để không prompt lại ở mỗi lần mở App nếu bị từ chối (`FEAT-TN-045` §8.5).
      final updatedRecord = _record!.copyWith(hasAskedPermission: true);
      await _store.writeRecord(updatedRecord);
      _record = updatedRecord;

      if (_platformSnapshot.permissionStatus == PushPermissionStatus.denied) {
        // First deny khi chưa có server installation chỉ lưu cục bộ, KHÔNG POST token rỗng (`RC-PUSHREG-008`).
        if (_record!.serverId != null &&
            _record!.installationProof != null &&
            capturedAccount != null &&
            capabilities.isReady(Batch3CapabilityId.pushInstallations)) {
          await _patchPermissionOnly(
            capturedAccount: capturedAccount,
            capturedSession: capturedSession,
            permissionStatus: PushPermissionStatus.denied,
          );
        } else {
          _statusMessage = 'Quyền thông báo OS bị từ chối. Inbox, điều khiển và rule vẫn hoạt động bình thường; bạn có thể bật lại trong Cài đặt hệ thống.';
        }
        return;
      }

      if (capturedAccount != null &&
          capabilities.isReady(Batch3CapabilityId.pushInstallations) &&
          _platformSnapshot.sdkAvailable) {
        await _reconcileBindingWithServer(
          capturedAccount: capturedAccount,
          capturedSession: capturedSession,
        );
      }
    } catch (e) {
      if (!_disposed) {
        _statusMessage = e is Batch3ApiException
            ? e.message
            : 'Không thể cập nhật quyền thông báo.';
      }
    } finally {
      if (!_disposed) {
        _busy = false;
        notifyListeners();
      }
    }
  }

  /// Khi FCM token refresh hoặc session thay đổi, đồng bộ atomic lên server (`AT-WF-045-01`, `03`).
  Future<void> onTokenRefreshed(String newToken) async {
    final normalized = newToken.trim();
    if (_disposed || normalized.isEmpty) return;
    final capturedAccount = _accountId;
    final capturedSession = _sessionGeneration;
    if (capturedAccount == null ||
        !_platformSnapshot.sdkAvailable ||
        _platformSnapshot.permissionStatus != PushPermissionStatus.granted) {
      // Không cập nhật hay tiết lộ token khi chưa đăng nhập hoặc chưa có quyền OS GRANTED.
      return;
    }
    _record ??= await _store.readRecord() ?? await _initializeNewRecord();
    if (_disposed ||
        _accountId != capturedAccount ||
        _sessionGeneration != capturedSession ||
        _record!.recoveryRequired) {
      return;
    }
    _platformSnapshot = PushPlatformStatusSnapshot(
      sdkAvailable: _platformSnapshot.sdkAvailable,
      permissionStatus: _platformSnapshot.permissionStatus,
      channelEnabled: _platformSnapshot.channelEnabled,
      fcmToken: normalized,
    );
    if (!capabilities.isReady(Batch3CapabilityId.pushInstallations)) {
      notifyListeners();
      return;
    }
    await _reconcileBindingWithServer(
      capturedAccount: capturedAccount,
      capturedSession: capturedSession,
      explicitToken: normalized,
    );
    if (!_disposed) notifyListeners();
  }

  /// Xử lý logout phiên A: vô hiệu binding A nếu biết `serverId`, tắt auto-init native nhưng GIỮ NGUYÊN `installationId`/`proof`/`sequence` cho B (`UT-PUSHREG-005`).
  Future<void> handleLogout() async {
    if (_disposed) return;
    final serverId = _record?.serverId;
    if (serverId != null &&
        _accountId != null &&
        capabilities.isReady(Batch3CapabilityId.pushInstallations)) {
      try {
        await _repository.deleteInstallation(serverId);
      } catch (_) {
        // Logout route phía backend cũng CAS vô hiệu binding theo `activeSessionId`; không chặn logout cục bộ.
      }
    }
    final platform = _platform;
    if (platform is PushPlatformMessagingPort) {
      await platform.revokeSessionPushState();
    }
    if (_record != null) {
      final clearedBinding = _record!.copyWith(clearBoundAccount: true);
      try {
        await _store.writeRecord(clearedBinding);
        _record = clearedBinding;
      } catch (_) {
        // Không làm lộ proof nếu storage tạm lỗi.
      }
    }
    _accountId = null;
    _serverStatus = null;
    _pendingPushTestKey = null;
    _lastPushTestAdmission = null;
    _lastPushTestStatus = null;
    _diagnosticsRequest = null;
    _diagnosticsLoading = false;
    _diagnostics = const [];
    _diagnosticsNextCursor = null;
    _diagnosticsMessage = null;
    notifyListeners();
  }

  /// Khôi phục khi mất proof hoặc lỗi ghi storage sau 201 (`FEAT-TN-045` §8.4, `RC-PUSHREG-001/002`):
  /// Tạo `installationId` mới + vô hiệu token cũ qua SDK + đăng ký mới.
  Future<void> recoverWithNewInstallation() async {
    if (_disposed) return;
    final capturedAccount = _accountId;
    final capturedSession = _sessionGeneration;
    _busy = true;
    notifyListeners();
    try {
      // Nếu biết serverId và còn session hiện tại, thu hồi bản ghi orphan trước khi đổi sang I2.
      final oldServerId = _record?.serverId;
      if (oldServerId != null &&
          capturedAccount != null &&
          capabilities.isReady(Batch3CapabilityId.pushInstallations)) {
        try {
          await _repository.deleteInstallation(oldServerId);
        } catch (_) {
          // Tiếp tục cấp installation mới dù bản ghi cũ đã bị thu hồi hoặc không còn tồn tại.
        }
      }
      final rotatedToken = await _platform.rotateTokenAfterInvalidation();
      await _store.deleteRecord();
      final freshRecord = await _initializeNewRecord();
      _record = freshRecord;
      _serverStatus = null;
      if (rotatedToken != null) {
        _platformSnapshot = PushPlatformStatusSnapshot(
          sdkAvailable: true,
          permissionStatus: _platformSnapshot.permissionStatus,
          channelEnabled: _platformSnapshot.channelEnabled,
          fcmToken: rotatedToken,
        );
      }
      if (capturedAccount != null &&
          capabilities.isReady(Batch3CapabilityId.pushInstallations) &&
          _platformSnapshot.sdkAvailable &&
          _platformSnapshot.fcmToken != null) {
        await _reconcileBindingWithServer(
          capturedAccount: capturedAccount,
          capturedSession: capturedSession,
          explicitToken: _platformSnapshot.fcmToken,
        );
      } else {
        _statusMessage = 'Đã đặt lại định danh cài đặt mới.';
      }
    } catch (e) {
      if (!_disposed) {
        _statusMessage = e is Batch3ApiException
            ? e.message
            : 'Chưa thể khôi phục đăng ký push.';
      }
    } finally {
      if (!_disposed) {
        _busy = false;
        notifyListeners();
      }
    }
  }

  /// Mở trang Cài đặt thông báo của hệ điều hành Android khi quyền đang DENIED hoặc channel bị tắt.
  Future<bool> openSystemSettings() => _platform.openAppNotificationSettings();

  /// Gửi yêu cầu kiểm thử push cho chính cài đặt này (`POST /api/v1/me/push-test`, `FEAT-TN-048` §8.4).
  Future<void> sendPushTest() async {
    final targetWorkspace = _workspaceId;
    final currentRecord = _record;
    if (_disposed || targetWorkspace == null) return;
    if (!_isOnline()) {
      _pushTestMessage = 'Đang ngoại tuyến hoặc chưa đồng bộ; không gửi yêu cầu kiểm thử push.';
      notifyListeners();
      return;
    }
    if (!capabilities.isReady(Batch3CapabilityId.pushTest)) {
      _pushTestMessage = capabilities
          .describe(Batch3CapabilityId.pushTest)
          .reason;
      notifyListeners();
      return;
    }
    if (currentRecord == null || currentRecord.recoveryRequired) {
      _pushTestMessage =
          'Cài đặt push chưa sẵn sàng hoặc cần khôi phục trước khi kiểm thử.';
      notifyListeners();
      return;
    }

    final capturedAccount = _accountId;
    final capturedSession = _sessionGeneration;
    final capturedContext = _contextGeneration;
    // Giữ nguyên Idempotency-Key nếu lần gửi trước bị mất response trong cùng generation (`RC-PUSHPREF-005`).
    final key = _pendingPushTestKey ?? _generateIdempotencyKey();
    _pendingPushTestKey = key;
    _pushTestBusy = true;
    _pushTestRetryAfterSeconds = 0;
    _lastPushTestStatus = null;
    _pushTestMessage = 'Đang gửi yêu cầu kiểm thử push...';
    notifyListeners();

    try {
      final admission = await _repository.sendPushTest(
        workspaceId: targetWorkspace,
        installationId: currentRecord.installationId,
        idempotencyKey: key,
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
      _pendingPushTestKey = null;
      _lastPushTestAdmission = admission;
      _pushTestMessage =
          'Đã tiếp nhận yêu cầu kiểm thử (202, ID ${admission.notificationId}). Chưa phải bằng chứng banner đã hiển thị trên máy.';
    } on Batch3ApiException catch (e) {
      if (_disposed ||
          _workspaceId != targetWorkspace ||
          _contextGeneration != capturedContext) {
        return;
      }
      if (!e.outcomeUnknown) {
        _pendingPushTestKey = null;
      }
      if (e.status == 429) {
        _pushTestRetryAfterSeconds = e.retryAfterSeconds ?? 60;
        _pushTestMessage =
            'Giới hạn tối đa 1 lần kiểm thử mỗi phút. Vui lòng chờ ${_pushTestRetryAfterSeconds}s.';
      } else {
        _pushTestMessage = e.message;
      }
    } catch (_) {
      if (_disposed) return;
      _pushTestMessage = 'Không thể gửi yêu cầu kiểm thử push.';
    } finally {
      if (!_disposed) {
        _pushTestBusy = false;
        notifyListeners();
      }
    }
  }

  /// Đọc trạng thái giao gần nhất từ own Notification `GET /api/v1/notifications/{id}` cho push-test 202 (`FEAT-TN-048` §8.4).
  Future<void> refreshPushTestStatus() async {
    final targetWorkspace = _workspaceId;
    final admission = _lastPushTestAdmission;
    final fetcher = _fetchPushTestStatus;
    if (_disposed ||
        targetWorkspace == null ||
        admission == null ||
        fetcher == null) {
      return;
    }
    final capturedAccount = _accountId;
    final capturedSession = _sessionGeneration;
    final capturedContext = _contextGeneration;
    _pushTestBusy = true;
    notifyListeners();
    try {
      final status = await fetcher(
        targetWorkspace,
        admission.notificationId,
        () =>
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
      _lastPushTestStatus = status;
      if (status != null) {
        _pushTestMessage =
            'Trạng thái server của test ${admission.notificationId}: ${status.status.wireValue} (attempt ${status.attemptCount}/4). ${status.status == PushDeliveryStatus.accepted ? 'FCM đã nhận request; chưa chứng minh banner OS đã hiện.' : ''}';
      }
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      _pushTestMessage = e.message;
    } finally {
      if (!_disposed) {
        _pushTestBusy = false;
        notifyListeners();
      }
    }
  }

  /// Tải danh sách chẩn đoán `PushDelivery` dành riêng cho Admin workspace (`GET /api/v1/push-deliveries`).
  /// Input
  /// Param: status — bộ lọc trạng thái (tùy chọn); đổi filter tự động bắt đầu lại trang đầu.
  /// Param: loadMore — true để nạp trang kế tiếp bằng `nextCursor`.
  /// Param: reportFailure — chuyển lỗi cho bộ điều phối resume để retry hoặc báo đồng bộ một phần.
  Future<void> loadAdminDiagnostics({
    PushDeliveryStatus? status,
    bool updateFilter = false,
    bool loadMore = false,
    bool reportFailure = false,
  }) async {
    final targetWorkspace = _workspaceId;
    if (_disposed || targetWorkspace == null) return;
    if (!_isWorkspaceAdmin) {
      _diagnosticsMessage =
          'Chỉ Quản trị viên workspace mới được xem chẩn đoán push.';
      notifyListeners();
      return;
    }
    if (!capabilities.isReady(Batch3CapabilityId.adminPushDiagnostics)) {
      _diagnosticsMessage = capabilities
          .describe(Batch3CapabilityId.adminPushDiagnostics)
          .reason;
      notifyListeners();
      return;
    }
    if (updateFilter) {
      _diagnosticsFilterStatus = status;
      _diagnostics = const [];
      _diagnosticsNextCursor = null;
    }
    final cursor = loadMore ? _diagnosticsNextCursor : null;
    if (loadMore && (cursor == null || _diagnosticsLoading)) return;

    final request = Object();
    _diagnosticsRequest = request;

    /// Kiểm tra quyền Admin và quyền cập nhật danh sách sau khi đổi bộ lọc hoặc ngữ cảnh.
    bool isCurrent() =>
        !_disposed &&
        _isWorkspaceAdmin &&
        identical(_diagnosticsRequest, request);
    _diagnosticsLoading = true;
    _diagnosticsMessage = 'Đang tải nhật ký chẩn đoán push...';
    notifyListeners();

    try {
      final page = await _repository.listPushDeliveries(
        targetWorkspace,
        status: _diagnosticsFilterStatus,
        cursor: cursor,
        isCurrent: isCurrent,
      );
      if (!isCurrent()) return;
      _diagnostics = loadMore
          ? List<PushDeliveryDiagnosticDto>.unmodifiable([
              ..._diagnostics,
              ...page.items,
            ])
          : page.items;
      _diagnosticsNextCursor = page.nextCursor;
      _diagnosticsMessage = _diagnostics.isEmpty
          ? 'Chưa có bản ghi gửi push nào khớp bộ lọc.'
          : null;
    } on Batch3ApiException catch (e) {
      if (!isCurrent()) return;
      _diagnosticsMessage = e.message;
      if (reportFailure) rethrow;
    } catch (_) {
      if (!isCurrent()) return;
      _diagnosticsMessage = 'Không thể tải nhật ký chẩn đoán push.';
      if (reportFailure) rethrow;
    } finally {
      if (isCurrent()) {
        _diagnosticsRequest = null;
        _diagnosticsLoading = false;
        notifyListeners();
      }
    }
  }

  /// Tạo mới `PushInstallationRecord` và ghi bền vững trước khi gửi bất kỳ POST nào.
  Future<PushInstallationRecord> _initializeNewRecord() async {
    final fresh = PushInstallationRecord(
      installationId: _uuidGenerator(),
      installationSequence: 0,
    );
    await _store.writeRecord(fresh);
    return fresh;
  }

  /// Đồng bộ hoặc rebind cài đặt hiện tại lên server khi có token/permission/account mới.
  Future<void> _reconcileBindingWithServer({
    required String capturedAccount,
    required int capturedSession,
    String? explicitToken,
  }) async {
    final currentRecord = _record!;
    final token = explicitToken ?? _platformSnapshot.fcmToken;
    final permission = _platformSnapshot.permissionStatus;

    final needsCreateOrRebind =
        currentRecord.installationProof == null ||
        currentRecord.boundAccountId != capturedAccount;
    final needsTokenOrPermissionPatch =
        !needsCreateOrRebind &&
        ((token != null && token != currentRecord.lastRegisteredToken) ||
            (_serverStatus != null &&
                _serverStatus!.permissionStatus != permission) ||
            (currentRecord.lastRegisteredPermission != null &&
                currentRecord.lastRegisteredPermission != permission));

    if (!needsCreateOrRebind && !needsTokenOrPermissionPatch) {
      // Không upsert lặp vô cớ khi token/permission/account binding không đổi (`FEAT-TN-042` §8.0).
      return;
    }

    if (needsCreateOrRebind) {
      if (permission != PushPermissionStatus.granted ||
          token == null ||
          token.isEmpty) {
        return;
      }
      // Tăng và ghi bền vững `installationSequence` TRƯỚC KHI gửi request (`FEAT-TN-045` §8.2).
      final nextSeq = currentRecord.installationSequence + 1;
      final reserved = currentRecord.copyWith(installationSequence: nextSeq);
      await _store.writeRecord(reserved);
      _record = reserved;

      try {
        final dto = await _repository.upsertInstallation(
          installationId: reserved.installationId,
          appVersion: _platform.appVersion,
          token: token,
          permissionStatus: permission,
          installationSequence: nextSeq,
          installationProof: reserved.installationProof,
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
        final proofToKeep = dto.installationProof ?? reserved.installationProof;
        if (proofToKeep == null) {
          await _markRecoveryRequired(
            'Máy chủ chưa trả về bằng chứng cài đặt hợp lệ; cần đặt lại cài đặt mới.',
          );
          return;
        }
        final committed = reserved.copyWith(
          serverId: dto.id,
          installationProof: proofToKeep,
          lastAcceptedSequence: dto.lastAcceptedSequence,
          lastRegisteredToken: token,
          boundAccountId: capturedAccount,
          recoveryRequired: false,
          lastRegisteredPermission: permission,
        );
        try {
          await _store.writeRecord(committed);
        } catch (_) {
          // Lỗi ghi proof vào secure storage sau 201 -> chuyển REGISTRATION_RECOVERY_REQUIRED (`RC-PUSHREG-002`).
          await _markRecoveryRequired(
            'Không thể lưu khóa cài đặt push an toàn trên thiết bị; cần khôi phục.',
          );
          return;
        }
        _record = committed;
        _serverStatus = dto;
        _statusMessage = 'Đã đồng bộ đăng ký push cho thiết bị hiện tại.';
      } on Batch3ApiException catch (e) {
        if (_disposed ||
            _accountId != capturedAccount ||
            _sessionGeneration != capturedSession) {
          return;
        }
        if (e.outcomeUnknown && reserved.installationProof == null) {
          // Mất phản hồi 201 first create: proof một lần không thể đọc lại -> đi recovery (`RC-PUSHREG-001`).
          await _markRecoveryRequired(
            'Mất phản hồi đăng ký ban đầu; không thể đọc lại proof cũ, hãy đặt lại cài đặt mới.',
          );
          return;
        }
        _statusMessage = e.message;
      }
      return;
    }

    if (needsTokenOrPermissionPatch &&
        currentRecord.serverId != null &&
        currentRecord.installationProof != null) {
      if (token != null && token != currentRecord.lastRegisteredToken) {
        final nextSeq = currentRecord.installationSequence + 1;
        final reserved = currentRecord.copyWith(installationSequence: nextSeq);
        await _store.writeRecord(reserved);
        _record = reserved;
        final dto = await _repository.patchInstallation(
          serverId: reserved.serverId!,
          installationProof: reserved.installationProof!,
          installationSequence: nextSeq,
          token: token,
          permissionStatus: permission,
          appVersion: _platform.appVersion,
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
        final committed = reserved.copyWith(
          lastAcceptedSequence: dto.lastAcceptedSequence,
          lastRegisteredToken: token,
          lastRegisteredPermission: permission,
        );
        await _store.writeRecord(committed);
        _record = committed;
        _serverStatus = dto;
        _statusMessage = 'Đã cập nhật token push mới.';
      } else {
        await _patchPermissionOnly(
          capturedAccount: capturedAccount,
          capturedSession: capturedSession,
          permissionStatus: permission,
        );
      }
    }
  }

  /// Chỉ gửi PATCH trạng thái permission (khi không đổi token, ví dụ cấp/tắt quyền OS sau đó).
  Future<void> _patchPermissionOnly({
    required String capturedAccount,
    required int capturedSession,
    required PushPermissionStatus permissionStatus,
  }) async {
    final current = _record;
    if (current == null ||
        current.serverId == null ||
        current.installationProof == null) {
      return;
    }
    final nextSeq = current.installationSequence + 1;
    final reserved = current.copyWith(installationSequence: nextSeq);
    await _store.writeRecord(reserved);
    _record = reserved;

    final dto = await _repository.patchInstallation(
      serverId: reserved.serverId!,
      installationProof: reserved.installationProof!,
      installationSequence: nextSeq,
      permissionStatus: permissionStatus,
      appVersion: _platform.appVersion,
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
    final committed = reserved.copyWith(
      lastAcceptedSequence: dto.lastAcceptedSequence,
      lastRegisteredPermission: permissionStatus,
    );
    await _store.writeRecord(committed);
    _record = committed;
    _serverStatus = dto;
  }

  /// Đặt trạng thái `REGISTRATION_RECOVERY_REQUIRED` khi mất proof hoặc ghi storage lỗi.
  Future<void> _markRecoveryRequired(String reason) async {
    if (_record != null) {
      final flagged = _record!.copyWith(recoveryRequired: true);
      try {
        await _store.writeRecord(flagged);
      } catch (_) {
        // Nếu storage đang lỗi vẫn giữ cờ trong RAM để khóa trạng thái ready.
      }
      _record = flagged;
    }
    _serverStatus = null;
    _statusMessage = reason;
  }

  /// Sinh UUID v4 ngẫu nhiên bằng `Random.secure()` cho `installationId`.
  static String _generateUuidV4() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    bytes[6] = (bytes[6] & 0x0F) | 0x40;
    bytes[8] = (bytes[8] & 0x3F) | 0x80;
    String hex(int start, int end) => bytes
        .sublist(start, end)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
  }

  /// Sinh khóa `Idempotency-Key` printable ASCII 32 ký tự cho `POST /me/push-test`.
  static String _generateIdempotencyKey() =>
      'pt_${_generateUuidV4().replaceAll('-', '')}';

  /// Hủy coordinator an toàn.
  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
