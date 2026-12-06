import 'package:flutter/foundation.dart';

import '../../batch3/data/batch3_capability_gates.dart';
import '../../batch3/data/batch3_http_transport.dart';
import '../data/http_notifications_repository.dart';
import '../data/notification_models.dart';

/// Controller quản lý hộp thư cá nhân (`MB-09`) và sự kiện workspace với ACK/Resolve tách biệt `readAt`.
final class NotificationsInboxController extends ChangeNotifier {
  /// Khởi tạo controller gắn với `NotificationsRepository` và ngữ cảnh `(accountId, workspaceId)`.
  NotificationsInboxController({
    required NotificationsRepository repository,
    required String accountId,
    required String workspaceId,
    int sessionGeneration = 0,
    int contextGeneration = 0,
    bool Function()? isOnline,
  }) : _repository = repository,
       _accountId = accountId,
       _workspaceId = workspaceId,
       _sessionGeneration = sessionGeneration,
       _contextGeneration = contextGeneration,
       _isOnline = isOnline ?? _alwaysOnline;

  static bool _alwaysOnline() => true;

  final NotificationsRepository _repository;
  final bool Function() _isOnline;

  String _accountId;
  String _workspaceId;
  int _sessionGeneration;
  int _contextGeneration;
  bool _disposed = false;

  bool _loadingNotifications = false;
  List<NotificationDto> _notifications = const [];
  String? _notificationsNextCursor;
  String? _notificationsMessage;

  bool _loadingEvents = false;
  List<EventDto> _events = const [];
  String? _eventsNextCursor;
  String? _eventsMessage;

  String? _mutatingId;
  String? _mutationError;

  /// Output: bảng cổng endpoint cho UI hiển thị `BLOCKED_DEPENDENCY`.
  Batch3CapabilityRegistry get capabilities => _repository.capabilities;

  /// Output: danh sách thông báo cá nhân thuộc workspace hiện tại.
  List<NotificationDto> get notifications => _notifications;

  /// Output: true khi còn trang thông báo kế tiếp.
  bool get hasMoreNotifications => _notificationsNextCursor != null;

  /// Output: đang tải hộp thư hay không.
  bool get loadingNotifications => _loadingNotifications;

  /// Output: thông điệp trạng thái hoặc lỗi an toàn của hộp thư.
  String? get notificationsMessage => _notificationsMessage;

  /// Output: danh sách sự kiện của workspace hiện tại.
  List<EventDto> get events => _events;

  /// Output: true khi còn trang sự kiện kế tiếp.
  bool get hasMoreEvents => _eventsNextCursor != null;

  /// Output: đang tải danh sách sự kiện hay không.
  bool get loadingEvents => _loadingEvents;

  /// Output: thông điệp trạng thái hoặc lỗi của danh sách sự kiện.
  String? get eventsMessage => _eventsMessage;

  /// Output: ID đang thực hiện mutation (`read`/`ack`/`resolve`) để khóa bấm lặp.
  String? get mutatingId => _mutatingId;

  /// Output: thông báo lỗi gần nhất khi thực hiện mutation.
  String? get mutationError => _mutationError;

  /// Đổi ngữ cảnh account/workspace: xóa toàn bộ danh sách cũ để không bao giờ flash inbox A sang B (`AT-WF-042-02`).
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
    _notifications = const [];
    _notificationsNextCursor = null;
    _notificationsMessage = null;
    _events = const [];
    _eventsNextCursor = null;
    _eventsMessage = null;
    _mutatingId = null;
    _mutationError = null;
    notifyListeners();
  }

  /// Tải lại hộp thư từ trang đầu (khi resume luôn invalidate page cũ thay vì dùng cursor cũ làm changefeed, `RC-RESUME-013`).
  Future<void> loadNotifications({bool loadMore = false}) async {
    if (_disposed) return;
    if (!capabilities.isReady(Batch3CapabilityId.notificationsInbox)) {
      _notificationsMessage = capabilities
          .describe(Batch3CapabilityId.notificationsInbox)
          .reason;
      notifyListeners();
      return;
    }
    final cursor = loadMore ? _notificationsNextCursor : null;
    if (loadMore && cursor == null) return;

    final capturedAccount = _accountId;
    final capturedWorkspace = _workspaceId;
    final capturedSession = _sessionGeneration;
    final capturedContext = _contextGeneration;
    _loadingNotifications = true;
    _notificationsMessage = 'Đang tải hộp thư thông báo...';
    notifyListeners();

    try {
      final page = await _repository.listNotifications(
        capturedWorkspace,
        cursor: cursor,
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _workspaceId == capturedWorkspace &&
            _sessionGeneration == capturedSession &&
            _contextGeneration == capturedContext,
      );
      if (_disposed ||
          _accountId != capturedAccount ||
          _workspaceId != capturedWorkspace ||
          _sessionGeneration != capturedSession ||
          _contextGeneration != capturedContext) {
        return;
      }
      _notifications = loadMore
          ? List<NotificationDto>.unmodifiable([
              ..._notifications,
              ...page.items,
            ])
          : page.items;
      _notificationsNextCursor = page.nextCursor;
      _notificationsMessage = _notifications.isEmpty
          ? 'Chưa có thông báo nào trong workspace này.'
          : null;
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      _notificationsMessage = e.message;
    } catch (_) {
      if (_disposed) return;
      _notificationsMessage = 'Không thể tải hộp thư thông báo.';
    } finally {
      if (!_disposed) {
        _loadingNotifications = false;
        notifyListeners();
      }
    }
  }

  /// Tải danh sách sự kiện của workspace (`GET /api/v1/events`).
  Future<void> loadEvents({bool loadMore = false}) async {
    if (_disposed) return;
    if (!capabilities.isReady(Batch3CapabilityId.workspaceEvents)) {
      _eventsMessage = capabilities
          .describe(Batch3CapabilityId.workspaceEvents)
          .reason;
      notifyListeners();
      return;
    }
    final cursor = loadMore ? _eventsNextCursor : null;
    if (loadMore && cursor == null) return;

    final capturedAccount = _accountId;
    final capturedWorkspace = _workspaceId;
    final capturedSession = _sessionGeneration;
    final capturedContext = _contextGeneration;
    _loadingEvents = true;
    _eventsMessage = 'Đang tải danh sách sự kiện...';
    notifyListeners();

    try {
      final page = await _repository.listEvents(
        capturedWorkspace,
        cursor: cursor,
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _workspaceId == capturedWorkspace &&
            _sessionGeneration == capturedSession &&
            _contextGeneration == capturedContext,
      );
      if (_disposed ||
          _accountId != capturedAccount ||
          _workspaceId != capturedWorkspace ||
          _sessionGeneration != capturedSession ||
          _contextGeneration != capturedContext) {
        return;
      }
      _events = loadMore
          ? List<EventDto>.unmodifiable([..._events, ...page.items])
          : page.items;
      _eventsNextCursor = page.nextCursor;
      _eventsMessage = _events.isEmpty
          ? 'Chưa có sự kiện nào trong workspace này.'
          : null;
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      _eventsMessage = e.message;
    } catch (_) {
      if (_disposed) return;
      _eventsMessage = 'Không thể tải danh sách sự kiện.';
    } finally {
      if (!_disposed) {
        _loadingEvents = false;
        notifyListeners();
      }
    }
  }

  /// Đánh dấu đã đọc một thông báo có chủ đích (`POST /notifications/{id}/read`); không tự ACK Event.
  Future<void> markRead(String notificationId) async {
    if (_disposed) return;
    if (!_isOnline()) {
      _mutationError =
          'Đang ngoại tuyến hoặc chưa đồng bộ; không xếp hàng đánh dấu đã đọc.';
      notifyListeners();
      return;
    }
    if (!capabilities.isReady(Batch3CapabilityId.notificationsInbox)) {
      _mutationError = capabilities
          .describe(Batch3CapabilityId.notificationsInbox)
          .reason;
      notifyListeners();
      return;
    }
    final capturedAccount = _accountId;
    final capturedWorkspace = _workspaceId;
    final capturedContext = _contextGeneration;
    _mutatingId = notificationId;
    _mutationError = null;
    notifyListeners();

    try {
      final updated = await _repository.markNotificationRead(
        capturedWorkspace,
        notificationId,
        isCurrent: () =>
            !_disposed &&
            _accountId == capturedAccount &&
            _workspaceId == capturedWorkspace &&
            _contextGeneration == capturedContext,
      );
      if (_disposed || _contextGeneration != capturedContext) return;
      _notifications = List<NotificationDto>.unmodifiable([
        for (final item in _notifications)
          if (item.notificationId.toLowerCase() == notificationId.toLowerCase())
            updated
          else
            item,
      ]);
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      _mutationError = e.message;
    } finally {
      if (!_disposed) {
        _mutatingId = null;
        notifyListeners();
      }
    }
  }

  /// Xác nhận sự kiện (`POST /events/{id}/ack`) — hoàn toàn tách khỏi `readAt`.
  Future<void> ackEvent(String eventId) async {
    if (_disposed) return;
    if (!_isOnline()) {
      _mutationError =
          'Đang ngoại tuyến hoặc chưa đồng bộ; không xếp hàng ACK sự kiện.';
      notifyListeners();
      return;
    }
    if (!capabilities.isReady(Batch3CapabilityId.workspaceEventMutations)) {
      _mutationError = capabilities
          .describe(Batch3CapabilityId.workspaceEventMutations)
          .reason;
      notifyListeners();
      return;
    }
    final capturedWorkspace = _workspaceId;
    final capturedContext = _contextGeneration;
    _mutatingId = eventId;
    _mutationError = null;
    notifyListeners();

    try {
      final result = await _repository.ackEvent(
        capturedWorkspace,
        eventId,
        isCurrent: () =>
            !_disposed &&
            _workspaceId == capturedWorkspace &&
            _contextGeneration == capturedContext,
      );
      if (_disposed || _contextGeneration != capturedContext) return;
      _applyEventMutation(result);
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      _mutationError = e.message;
    } finally {
      if (!_disposed) {
        _mutatingId = null;
        notifyListeners();
      }
    }
  }

  /// Đóng sự kiện kèm lý do (`POST /events/{id}/resolve`, 1..500 code points).
  Future<void> resolveEvent(String eventId, String reason) async {
    if (_disposed) return;
    if (!_isOnline()) {
      _mutationError =
          'Đang ngoại tuyến hoặc chưa đồng bộ; không xếp hàng Resolve sự kiện.';
      notifyListeners();
      return;
    }
    if (!capabilities.isReady(Batch3CapabilityId.workspaceEventMutations)) {
      _mutationError = capabilities
          .describe(Batch3CapabilityId.workspaceEventMutations)
          .reason;
      notifyListeners();
      return;
    }
    final capturedWorkspace = _workspaceId;
    final capturedContext = _contextGeneration;
    _mutatingId = eventId;
    _mutationError = null;
    notifyListeners();

    try {
      final result = await _repository.resolveEvent(
        capturedWorkspace,
        eventId,
        reason,
        isCurrent: () =>
            !_disposed &&
            _workspaceId == capturedWorkspace &&
            _contextGeneration == capturedContext,
      );
      if (_disposed || _contextGeneration != capturedContext) return;
      _applyEventMutation(result);
    } on Batch3ApiException catch (e) {
      if (_disposed || _contextGeneration != capturedContext) return;
      _mutationError = e.message;
    } finally {
      if (!_disposed) {
        _mutatingId = null;
        notifyListeners();
      }
    }
  }

  void _applyEventMutation(EventMutationDto result) {
    _events = List<EventDto>.unmodifiable([
      for (final item in _events)
        if (item.eventId.toLowerCase() == result.eventId.toLowerCase() &&
            result.revision >= item.revision)
          EventDto(
            schemaVersion: item.schemaVersion,
            eventType: item.eventType,
            workspaceId: item.workspaceId,
            eventId: item.eventId,
            episodeKey: item.episodeKey,
            payloadHash: item.payloadHash,
            severity: item.severity,
            state: result.state,
            ruleId: item.ruleId,
            deviceId: item.deviceId,
            createdAt: item.createdAt,
            acknowledgedAt: result.acknowledgedAt,
            acknowledgedBy: result.acknowledgedBy,
            resolvedAt: result.resolvedAt,
            resolvedBy: result.resolvedBy,
            resolutionReason: result.resolutionReason,
            revision: result.revision,
            updatedAt: result.updatedAt,
          )
        else
          item,
    ]);
  }

  /// Hủy controller an toàn.
  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
