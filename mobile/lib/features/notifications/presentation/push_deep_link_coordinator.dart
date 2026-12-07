import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../../batch3/data/batch3_http_transport.dart';
import '../data/http_notifications_repository.dart';
import '../data/notification_models.dart';

/// Các trạng thái điều hướng bảo vệ của `MB-15` (`FEAT-TN-047` §17).
enum DeepLinkPhase {
  idle,
  rejectedToInbox,
  authPending,
  verifyingScope,
  switchingWorkspace,
  loadingTarget,
  detailReady,
  unavailable,
}

/// Bộ lọc chống hiển thị trùng banner foreground theo `notificationId` (`FEAT-TN-046` §8.5/17).
/// Chỉ phục vụ trình bày thông báo; KHÔNG chặn user tap lại hoặc tự đánh dấu `readAt`.
final class ForegroundBannerDeduper {
  /// Khởi tạo hàng đợi LRU có giới hạn dung lượng (mặc định 256 notificationId).
  ForegroundBannerDeduper({this.maxEntries = 256});

  final int maxEntries;
  final LinkedHashSet<String> _seenIds = LinkedHashSet<String>();

  /// Trả về `true` nếu đây là lần đầu nhận `notificationId` này trong cửa sổ hiện tại (được phép hiện 1 banner).
  /// Input
  /// Param: notificationId — định danh notification ổn định (tag Android).
  /// Output: `true` cho lần đầu, `false` nếu nhận lặp (dedupe).
  bool claimBannerDisplay(String notificationId) {
    final normalized = notificationId.toLowerCase();
    if (_seenIds.contains(normalized)) return false;
    if (_seenIds.length >= maxEntries) {
      _seenIds.remove(_seenIds.first);
    }
    _seenIds.add(normalized);
    return true;
  }

  /// Xóa lịch sử dedupe banner khi logout hoặc đổi tài khoản.
  void clear() => _seenIds.clear();
}

/// Điều phối an toàn từ push receipt/tap đến màn chi tiết và `read-on-view` (`FEAT-TN-046` / `047`).
final class PushDeepLinkCoordinator extends ChangeNotifier {
  /// Khởi tạo coordinator gắn với repository hộp thư và callback kiểm tra target/đổi workspace.
  /// Input
  /// Param: repository — repository đọc `NotificationDTO`, `POST /read` và `EventDTO`.
  /// Param: verifyTargetAccessible — hàm đọc target thực (`EVENT|EXECUTION|DEVICE`) sau khi Notification hợp lệ.
  /// Param: hasActiveMembership — kiểm tra user hiện tại có ACTIVE Membership cho `workspaceId` đích (đủ phân trang).
  /// Param: switchWorkspace — callback đổi workspace theo `FEAT-TN-067` (trả `false` nếu user hủy do draft bẩn).
  /// Param: bannerDeduper — bộ chống trùng banner foreground.
  /// Param: nowUtc — hàm lấy thời điểm UTC cho telemetry `openedAt` (khác `readAt`).
  PushDeepLinkCoordinator({
    required NotificationsRepository repository,
    required Future<void> Function(
      String workspaceId,
      NotificationTargetDto target,
      bool Function() isCurrent,
    )
    verifyTargetAccessible,
    required Future<bool> Function(String workspaceId) hasActiveMembership,
    required Future<bool> Function(String workspaceId) switchWorkspace,
    ForegroundBannerDeduper? bannerDeduper,
    DateTime Function()? nowUtc,
  }) : _repository = repository,
       _verifyTargetAccessible = verifyTargetAccessible,
       _hasActiveMembership = hasActiveMembership,
       _switchWorkspace = switchWorkspace,
       _bannerDeduper = bannerDeduper ?? ForegroundBannerDeduper(),
       _nowUtc = nowUtc ?? (() => DateTime.now().toUtc());

  final NotificationsRepository _repository;
  final Future<void> Function(
    String workspaceId,
    NotificationTargetDto target,
    bool Function() isCurrent,
  )
  _verifyTargetAccessible;
  final Future<bool> Function(String workspaceId) _hasActiveMembership;
  final Future<bool> Function(String workspaceId) _switchWorkspace;
  final ForegroundBannerDeduper _bannerDeduper;
  final DateTime Function() _nowUtc;

  int _navigationGeneration = 0;
  bool _isForeground = true;
  bool _disposed = false;

  String? _accountId;
  int _sessionGeneration = 0;
  String? _activeWorkspaceId;
  int _contextGeneration = 0;

  // Tối đa 1 pending hint trong RAM; tuyệt đối không chứa body nhạy cảm hay lưu disk (`OQ-DEEPLINK-003`).
  PushNotificationDataHint? _pendingHint;
  DeepLinkPhase _phase = DeepLinkPhase.idle;
  NotificationDto? _openedNotification;
  String? _openedAtTelemetryUtc;
  String? _statusMessage;
  bool _readSyncInFlight = false;
  bool _readSyncUncertain = false;
  PushNotificationDataHint? _foregroundBannerHint;

  /// Output: pha điều hướng bảo vệ hiện tại (`MB-15`).
  DeepLinkPhase get phase => _phase;

  /// Output: số thế hệ điều hướng hiện tại (tăng mỗi tap, hủy hoặc đổi ngữ cảnh).
  int get navigationGeneration => _navigationGeneration;

  /// Output: hint đang chờ xác thực/xử lý (chỉ đọc phục vụ UI auth/scope gate).
  PushNotificationDataHint? get pendingHint => _pendingHint;

  /// Output: notification đã qua toàn bộ guard (chỉ non-null ở `detailReady`).
  NotificationDto? get openedNotification => _openedNotification;

  /// Output: thời điểm người dùng chạm mở push (`openedAt` telemetry, KHÔNG thay `readAt`).
  String? get openedAtTelemetryUtc => _openedAtTelemetryUtc;

  /// Output: thông điệp trạng thái an toàn (không lộ tên resource hay ID khi từ chối).
  String? get statusMessage => _statusMessage;

  /// Output: true khi thao tác `POST /read` sau render bị mất phản hồi cần GET đối soát.
  bool get readSyncUncertain => _readSyncUncertain;

  /// Output: banner thông báo foreground tối giản đã khử trùng theo `notificationId` (không đổi `readAt`).
  PushNotificationDataHint? get foregroundBannerHint => _foregroundBannerHint;

  /// Chuyển `foregroundBannerHint` sang dạng map 4 trường an toàn để đưa vào pipeline khi user chạm `Xem`.
  /// Output: map data hoặc `null` nếu không có banner foreground đang hiển thị.
  Map<String, String>? consumeForegroundBannerData() {
    final hint = _foregroundBannerHint;
    if (hint == null) return null;
    _foregroundBannerHint = null;
    notifyListeners();
    return {
      'schemaVersion': hint.schemaVersion,
      'notificationId': hint.notificationId,
      'workspaceId': hint.workspaceId,
      'routeType': hint.routeType.wireValue,
    };
  }

  /// Đóng banner foreground mà không đánh dấu `readAt` hoặc gọi điều hướng.
  void dismissForegroundBanner() {
    if (_disposed || _foregroundBannerHint == null) return;
    _foregroundBannerHint = null;
    notifyListeners();
  }

  /// Xử lý khi nhận message push ở foreground/background mà KHÔNG có thao tác chạm (`RC-DEEPLINK-001`).
  /// Tuyệt đối không chuyển workspace, không điều hướng, không đánh dấu đã đọc hoặc phát lệnh.
  /// Input
  /// Param: rawData — bản đồ `data` ứng dụng từ FCM.
  /// Output: `true` nếu payload hợp lệ và chưa từng hiện banner (được phép hiện 1 banner).
  bool onMessageReceived(Map<Object?, Object?> rawData) {
    final hint = PushNotificationDataHint.tryParseFcmDataMap(rawData);
    if (hint == null) return false;
    final accepted = _bannerDeduper.claimBannerDisplay(hint.notificationId);
    if (accepted && !_disposed && _isForeground) {
      _foregroundBannerHint = hint;
      notifyListeners();
    }
    return accepted;
  }

  /// Cập nhật trạng thái foreground/background từ lifecycle App (dùng chặn read-on-view khi ở nền).
  void setForegroundState(bool isForeground) {
    _isForeground = isForeground;
  }

  /// Đồng bộ ngữ cảnh account/workspace hiện tại; tự động hủy hint/detail nếu đổi tài khoản hoặc logout.
  void updateAuthAndWorkspace({
    required String? accountId,
    required int sessionGeneration,
    required String? activeWorkspaceId,
    required int contextGeneration,
  }) {
    if (_disposed) return;
    final accountChanged =
        accountId != _accountId || sessionGeneration != _sessionGeneration;
    final workspaceChanged = activeWorkspaceId != _activeWorkspaceId;

    _accountId = accountId;
    _sessionGeneration = sessionGeneration;
    _activeWorkspaceId = activeWorkspaceId;
    _contextGeneration = contextGeneration;

    if (accountChanged) {
      if (accountId == null) {
        // Logout: xóa mọi hint/chi tiết đang mở và lịch sử banner của phiên trước (`OQ-DEEPLINK-003`).
        _navigationGeneration++;
        _pendingHint = null;
        _openedNotification = null;
        _openedAtTelemetryUtc = null;
        _readSyncUncertain = false;
        _foregroundBannerHint = null;
        _phase = DeepLinkPhase.idle;
        _bannerDeduper.clear();
      } else {
        // Login mới (ví dụ cold-start tap rồi login): nếu đang có hint `authPending`, xóa chi tiết cũ giữ hint để kiểm recipient!
        _openedNotification = null;
        _readSyncUncertain = false;
        _foregroundBannerHint = null;
        if (_pendingHint == null) {
          _navigationGeneration++;
          _phase = DeepLinkPhase.idle;
        }
      }
      notifyListeners();
      return;
    }

    // Nếu người dùng tự chuyển sang workspace khác trong lúc đang mở detail cũ thì đóng detail cũ.
    if (workspaceChanged &&
        _phase == DeepLinkPhase.detailReady &&
        _openedNotification != null &&
        _openedNotification!.workspaceId.toLowerCase() !=
            activeWorkspaceId?.toLowerCase()) {
      _navigationGeneration++;
      _openedNotification = null;
      _pendingHint = null;
      _phase = DeepLinkPhase.idle;
      notifyListeners();
    }
  }

  /// Tiếp nhận thao tác CHẠM vào thông báo từ foreground, background hoặc cold start (`FEAT-TN-047` §8.3).
  /// Input
  /// Param: rawData — bản đồ `data` từ payload FCM (đã tách khỏi OS envelope).
  /// Param: isForeground — trạng thái foreground hiện tại của App.
  Future<void> onNotificationTapped(
    Map<Object?, Object?> rawData, {
    bool isForeground = true,
  }) async {
    if (_disposed) return;
    _isForeground = isForeground;
    final hint = PushNotificationDataHint.tryParseFcmDataMap(rawData);
    if (hint == null) {
      // Payload giả (ví dụ routeType COMMAND, có URL/action lạ, sai schemaVersion) -> về inbox an toàn (`AT-WF-047-03`).
      _navigationGeneration++;
      _pendingHint = null;
      _openedNotification = null;
      _openedAtTelemetryUtc = null;
      _phase = DeepLinkPhase.rejectedToInbox;
      _statusMessage = 'Thông báo không đúng định dạng điều hướng cho phép; đã chuyển về hộp thư.';
      notifyListeners();
      return;
    }

    // Gộp các callback trùng cho cùng `(accountId, workspaceId, notificationId)` đang mở hoặc đang xử lý (`RC-DEEPLINK-007`).
    final activeOrPending = _pendingHint ?? _toHint(_openedNotification);
    if (activeOrPending != null &&
        activeOrPending.workspaceId.toLowerCase() ==
            hint.workspaceId.toLowerCase() &&
        activeOrPending.notificationId.toLowerCase() ==
            hint.notificationId.toLowerCase() &&
        (_phase == DeepLinkPhase.verifyingScope ||
            _phase == DeepLinkPhase.switchingWorkspace ||
            _phase == DeepLinkPhase.loadingTarget ||
            _phase == DeepLinkPhase.detailReady ||
            _phase == DeepLinkPhase.authPending)) {
      return;
    }

    // Chạm thông báo mới (N2 thắng N1): tăng generation để loại phản hồi N1 muộn (`RC-DEEPLINK-006`).
    final navGen = ++_navigationGeneration;
    _pendingHint = hint;
    _openedNotification = null;
    _readSyncUncertain = false;
    _openedAtTelemetryUtc = _nowUtc().toUtc().toIso8601String();

    if (_accountId == null) {
      // Cold start hoặc đã logout: giữ pending hint không nội dung và chờ login xong (`AT-WF-047-01`).
      _phase = DeepLinkPhase.authPending;
      _statusMessage = 'Cần đăng nhập để xác minh quyền truy cập thông báo.';
      notifyListeners();
      return;
    }

    await _resolveHintPipeline(hint, navGen);
  }

  /// Tiếp tục pipeline sau khi người dùng login thành công hoặc khi resume hoàn tất auth.
  Future<void> resumePendingIfAuthenticated() async {
    if (_disposed || _accountId == null || _pendingHint == null) return;
    if (_phase != DeepLinkPhase.authPending) return;
    await _resolveHintPipeline(_pendingHint!, _navigationGeneration);
  }

  /// Thực thi chuỗi kiểm tra: Membership B -> GET Notification với `X-Workspace-Id=B` -> kiểm recipient/target -> switch B -> tải target.
  Future<void> _resolveHintPipeline(
    PushNotificationDataHint hint,
    int navGen,
  ) async {
    final capturedAccount = _accountId!;
    final capturedSession = _sessionGeneration;

    bool isNavCurrent({bool allowWorkspaceSwitch = false}) =>
        !_disposed &&
        navGen == _navigationGeneration &&
        _accountId == capturedAccount &&
        _sessionGeneration == capturedSession &&
        (allowWorkspaceSwitch ||
            _activeWorkspaceId == null ||
            _activeWorkspaceId!.toLowerCase() ==
                hint.workspaceId.toLowerCase() ||
            _phase == DeepLinkPhase.verifyingScope);

    _phase = DeepLinkPhase.verifyingScope;
    _statusMessage = 'Đang xác minh quyền truy cập thông báo...';
    notifyListeners();

    try {
      // 1) Kiểm tra ACTIVE Membership cho workspace B (đủ mọi trang phân trang).
      final hasMember = await _hasActiveMembership(hint.workspaceId);
      if (!isNavCurrent(allowWorkspaceSwitch: true)) return;
      if (!hasMember) {
        _setUnavailable(
          'Thông báo không khả dụng hoặc bạn không còn quyền truy cập workspace này.',
        );
        return;
      }

      // 2) Preflight `GET /notifications/{id}` với header tường minh `X-Workspace-Id = hint.workspaceId`
      //    mà KHÔNG làm thay đổi workspace A đang hoạt động trước khi được phép (`RC-DEEPLINK-004`).
      final notification = await _repository.getNotification(
        hint.workspaceId,
        hint.notificationId,
        isCurrent: () => isNavCurrent(allowWorkspaceSwitch: true),
      );
      if (!isNavCurrent(allowWorkspaceSwitch: true)) return;

      // 3) Kiểm tra recipient = chính account hiện tại và payload routeType khớp target server (`RC-DEEPLINK-003`).
      if (notification.recipientId.toLowerCase() !=
              capturedAccount.toLowerCase() ||
          notification.target.type != hint.routeType ||
          notification.workspaceId.toLowerCase() !=
              hint.workspaceId.toLowerCase()) {
        _setUnavailable(
          'Đích thông báo không hợp lệ hoặc không thuộc quyền xem của bạn.',
        );
        return;
      }

      // 4) Nếu đang ở workspace A, thực hiện chuyển sang workspace B theo `FEAT-TN-067`.
      if (_activeWorkspaceId?.toLowerCase() != hint.workspaceId.toLowerCase()) {
        _phase = DeepLinkPhase.switchingWorkspace;
        _statusMessage = 'Đang chuyển sang workspace đích...';
        notifyListeners();

        final switched = await _switchWorkspace(hint.workspaceId);
        if (_disposed ||
            navGen != _navigationGeneration ||
            _accountId != capturedAccount ||
            _sessionGeneration != capturedSession) {
          return;
        }
        if (!switched) {
          // Người dùng hủy chuyển workspace (ví dụ giữ form đang sửa ở A): hủy điều hướng an toàn (`RC-DEEPLINK-005`).
          _pendingHint = null;
          _phase = DeepLinkPhase.idle;
          _statusMessage = null;
          notifyListeners();
          return;
        }
      }

      // 5) Đọc chi tiết đích theo `notification.target` (server authoritative ID).
      _phase = DeepLinkPhase.loadingTarget;
      _statusMessage = 'Đang tải nội dung chi tiết...';
      notifyListeners();

      if (notification.kind == NotificationKind.event) {
        await _verifyTargetAccessible(
          hint.workspaceId,
          notification.target,
          () => isNavCurrent(allowWorkspaceSwitch: true),
        );
        if (!isNavCurrent(allowWorkspaceSwitch: true)) return;
      }

      _pendingHint = null;
      _openedNotification = notification;
      _phase = DeepLinkPhase.detailReady;
      _statusMessage = null;
      notifyListeners();
    } on Batch3ApiException catch (e) {
      if (_disposed ||
          navGen != _navigationGeneration ||
          _accountId != capturedAccount ||
          _sessionGeneration != capturedSession) {
        return;
      }
      if (e.isSessionInvalid) {
        _phase = DeepLinkPhase.authPending;
        _statusMessage = e.message;
      } else if (e.code == 'BLOCKED_DEPENDENCY') {
        _setUnavailable(e.message);
      } else if (e.status == 403 || e.status == 404) {
        // Chung thông báo không khả dụng, không tiết lộ đã xóa hay hết retention (`FEAT-TN-047` §8.4).
        _setUnavailable('Nội dung thông báo không còn khả dụng.');
      } else {
        _setUnavailable(e.message);
      }
      notifyListeners();
    } catch (_) {
      if (_disposed || navGen != _navigationGeneration) return;
      _setUnavailable('Không thể mở thông báo vào lúc này.');
      notifyListeners();
    }
  }

  /// Chỉ gọi `POST /notifications/{id}/read` sau khi frame đầu tiên của màn chi tiết đã render ở foreground (`RC-DEEPLINK-008`).
  /// Input
  /// Param: expectedNavGeneration — thế hệ điều hướng gắn với màn hình đã render frame.
  Future<void> confirmFirstFrameRendered(int expectedNavGeneration) async {
    final current = _openedNotification;
    final capturedAccount = _accountId;
    final capturedSession = _sessionGeneration;
    final capturedContext = _contextGeneration;

    if (_disposed ||
        !_isForeground ||
        _phase != DeepLinkPhase.detailReady ||
        expectedNavGeneration != _navigationGeneration ||
        current == null ||
        capturedAccount == null ||
        current.isRead ||
        _readSyncInFlight) {
      return;
    }

    _readSyncInFlight = true;
    try {
      final updated = await _repository.markNotificationRead(
        current.workspaceId,
        current.notificationId,
        isCurrent: () =>
            !_disposed &&
            _isForeground &&
            expectedNavGeneration == _navigationGeneration &&
            _accountId == capturedAccount &&
            _sessionGeneration == capturedSession &&
            _contextGeneration == capturedContext,
      );
      if (_disposed ||
          expectedNavGeneration != _navigationGeneration ||
          _accountId != capturedAccount ||
          _sessionGeneration != capturedSession) {
        return;
      }
      _openedNotification = updated;
      _readSyncUncertain = false;
      notifyListeners();
    } on Batch3ApiException catch (e) {
      if (_disposed || expectedNavGeneration != _navigationGeneration) return;
      if (e.outcomeUnknown) {
        // Mất phản hồi POST /read: đối chiếu lại bằng GET trước khi báo đồng bộ (`RC-DEEPLINK-009`).
        try {
          final reconciled = await _repository.getNotification(
            current.workspaceId,
            current.notificationId,
            isCurrent: () =>
                !_disposed &&
                expectedNavGeneration == _navigationGeneration &&
                _accountId == capturedAccount &&
                _sessionGeneration == capturedSession,
          );
          if (_disposed || expectedNavGeneration != _navigationGeneration) {
            return;
          }
          _openedNotification = reconciled;
          _readSyncUncertain = !reconciled.isRead;
        } catch (_) {
          _readSyncUncertain = true;
        }
        notifyListeners();
      }
    } finally {
      _readSyncInFlight = false;
    }
  }

  /// Đóng màn hình chi tiết deep link hoặc hủy pending hint hiện tại (`RC-DEEPLINK-007`).
  void closeDetailOrCancel() {
    if (_disposed) return;
    _navigationGeneration++;
    _pendingHint = null;
    _openedNotification = null;
    _openedAtTelemetryUtc = null;
    _readSyncUncertain = false;
    _phase = DeepLinkPhase.idle;
    _statusMessage = null;
    notifyListeners();
  }

  void _setUnavailable(String message) {
    _pendingHint = null;
    _openedNotification = null;
    _phase = DeepLinkPhase.unavailable;
    _statusMessage = message;
  }

  PushNotificationDataHint? _toHint(NotificationDto? dto) {
    if (dto == null) return null;
    return PushNotificationDataHint(
      schemaVersion: '1',
      notificationId: dto.notificationId,
      workspaceId: dto.workspaceId,
      routeType: dto.target.type,
    );
  }

  /// Hủy coordinator an toàn.
  @override
  void dispose() {
    _disposed = true;
    _pendingHint = null;
    _openedNotification = null;
    _foregroundBannerHint = null;
    super.dispose();
  }
}
