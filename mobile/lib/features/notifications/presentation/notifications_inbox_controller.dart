import 'package:flutter/foundation.dart';

import '../../batch3/data/batch3_capability_gates.dart';
import '../../batch3/data/batch3_http_transport.dart';
import '../../devices/data/device_realtime_client.dart';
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
  Object? _notificationsRequest;
  List<NotificationDto> _notifications = const [];
  String? _notificationsNextCursor;
  String? _notificationsMessage;

  bool _loadingEvents = false;
  Object? _eventsRequest;
  List<EventDto> _events = const [];
  String? _eventsNextCursor;
  String? _eventsMessage;

  String? _mutatingId;
  Object? _mutationRequest;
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

  /// Khóa nút khi đang đồng bộ quyền hoặc đang chờ một thay đổi do người dùng gửi.
  bool get canMutate => _isOnline() && _mutatingId == null;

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
    _notificationsRequest = null;
    _loadingNotifications = false;
    _notifications = const [];
    _notificationsNextCursor = null;
    _notificationsMessage = null;
    _eventsRequest = null;
    _loadingEvents = false;
    _events = const [];
    _eventsNextCursor = null;
    _eventsMessage = null;
    _mutationRequest = null;
    _mutatingId = null;
    _mutationError = null;
    notifyListeners();
  }

  /// Tải lại hộp thư từ trang đầu (khi resume luôn invalidate page cũ thay vì dùng cursor cũ làm changefeed, `RC-RESUME-013`).
  /// Input
  /// Param: loadMore — nạp trang sau bằng con trỏ hiện tại.
  /// Param: reportFailure — chuyển lỗi cho bộ điều phối resume để retry hoặc báo đồng bộ một phần.
  Future<void> loadNotifications({
    bool loadMore = false,
    bool reportFailure = false,
  }) async {
    if (_disposed) return;
    if (!capabilities.isReady(Batch3CapabilityId.notificationsInbox)) {
      _notificationsMessage = capabilities
          .describe(Batch3CapabilityId.notificationsInbox)
          .reason;
      notifyListeners();
      return;
    }
    final cursor = loadMore ? _notificationsNextCursor : null;
    if (loadMore && (cursor == null || _loadingNotifications)) return;

    final capturedWorkspace = _workspaceId;
    final request = Object();
    _notificationsRequest = request;

    /// Kiểm tra yêu cầu còn sở hữu trạng thái hộp thư trước khi xác nhận phản hồi.
    /// Tải lại và đổi workspace đều hủy quyền cập nhật của yêu cầu cũ.
    bool isCurrent() => !_disposed && identical(_notificationsRequest, request);
    _loadingNotifications = true;
    _notificationsMessage = 'Đang tải hộp thư thông báo...';
    notifyListeners();

    try {
      final page = await _repository.listNotifications(
        capturedWorkspace,
        cursor: cursor,
        isCurrent: isCurrent,
      );
      if (!isCurrent()) return;
      final current = {
        for (final item in _notifications) item.notificationId: item,
      };
      final merged = <String, NotificationDto>{if (loadMore) ...current};
      // GET có thể hoàn tất sau mutation; giữ bản đã xác nhận có revision mới hơn.
      for (final item in page.items) {
        final previous = current[item.notificationId];
        merged[item.notificationId] =
            previous != null && previous.revision > item.revision
            ? previous
            : item;
      }
      _notifications = List.unmodifiable(merged.values);
      _notificationsNextCursor = page.nextCursor;
      _notificationsMessage = _notifications.isEmpty
          ? 'Chưa có thông báo nào trong workspace này.'
          : null;
    } on Batch3ApiException catch (e) {
      if (!isCurrent()) return;
      if (const {401, 403, 404}.contains(e.status)) {
        _notifications = const [];
        _notificationsNextCursor = null;
      }
      _notificationsMessage = e.message;
      if (reportFailure) rethrow;
    } catch (_) {
      if (!isCurrent()) return;
      _notificationsMessage = 'Không thể tải hộp thư thông báo.';
      if (reportFailure) rethrow;
    } finally {
      if (isCurrent()) {
        _notificationsRequest = null;
        _loadingNotifications = false;
        notifyListeners();
      }
    }
  }

  /// Tải danh sách sự kiện của workspace (`GET /api/v1/events`).
  /// Input
  /// Param: loadMore — nạp trang sau bằng con trỏ hiện tại.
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
    if (loadMore && (cursor == null || _loadingEvents)) return;

    final capturedWorkspace = _workspaceId;
    final request = Object();
    _eventsRequest = request;

    /// Kiểm tra yêu cầu còn sở hữu danh sách và trạng thái tải sự kiện.
    bool isCurrent() => !_disposed && identical(_eventsRequest, request);
    _loadingEvents = true;
    _eventsMessage = 'Đang tải danh sách sự kiện...';
    notifyListeners();

    try {
      final page = await _repository.listEvents(
        capturedWorkspace,
        cursor: cursor,
        isCurrent: isCurrent,
      );
      if (!isCurrent()) return;
      final current = {for (final item in _events) item.eventId: item};
      final merged = <String, EventDto>{if (loadMore) ...current};
      // GET có thể hoàn tất sau mutation; giữ bản đã xác nhận có revision mới hơn.
      for (final item in page.items) {
        final previous = current[item.eventId];
        merged[item.eventId] =
            previous != null && previous.revision > item.revision
            ? previous
            : item;
      }
      _events = List.unmodifiable(merged.values);
      _eventsNextCursor = page.nextCursor;
      _eventsMessage = _events.isEmpty
          ? 'Chưa có sự kiện nào trong workspace này.'
          : null;
    } on Batch3ApiException catch (e) {
      if (!isCurrent()) return;
      if (const {401, 403, 404}.contains(e.status)) {
        _events = const [];
        _eventsNextCursor = null;
      }
      _eventsMessage = e.message;
    } catch (_) {
      if (!isCurrent()) return;
      _eventsMessage = 'Không thể tải danh sách sự kiện.';
    } finally {
      if (isCurrent()) {
        _eventsRequest = null;
        _loadingEvents = false;
        notifyListeners();
      }
    }
  }

  /// Đánh dấu đã đọc một thông báo có chủ đích (`POST /notifications/{id}/read`); không tự ACK Event.
  Future<void> markRead(String notificationId) async {
    if (_disposed || _mutatingId != null) return;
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
    final capturedWorkspace = _workspaceId;
    final request = Object();
    _mutationRequest = request;

    /// Chỉ mutation của scope hiện tại được cập nhật dữ liệu hoặc mở khóa nút.
    bool isCurrent() => !_disposed && identical(request, _mutationRequest);
    _mutatingId = notificationId;
    _mutationError = null;
    notifyListeners();

    try {
      final updated = await _repository.markNotificationRead(
        capturedWorkspace,
        notificationId,
        isCurrent: isCurrent,
      );
      if (!isCurrent()) return;
      _notifications = List<NotificationDto>.unmodifiable([
        for (final item in _notifications)
          if (item.notificationId.toLowerCase() == notificationId.toLowerCase())
            updated
          else
            item,
      ]);
    } on Batch3ApiException catch (e) {
      if (!isCurrent()) return;
      if (const {401, 403, 404}.contains(e.status)) {
        clearRealtimeAccess();
      }
      _mutationError = e.outcomeUnknown
          ? 'Chưa xác nhận được cập nhật. Hãy tải lại trạng thái từ máy chủ.'
          : e.message;
    } on FormatException {
      if (isCurrent()) _mutationError = 'Phản hồi cập nhật không hợp lệ.';
    } finally {
      if (isCurrent()) {
        _mutationRequest = null;
        _mutatingId = null;
        notifyListeners();
      }
    }
  }

  /// Xác nhận sự kiện (`POST /events/{id}/ack`) — hoàn toàn tách khỏi `readAt`.
  Future<void> ackEvent(String eventId) async {
    if (_disposed || _mutatingId != null) return;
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
    final request = Object();
    _mutationRequest = request;

    /// Chỉ mutation của scope hiện tại được cập nhật dữ liệu hoặc mở khóa nút.
    bool isCurrent() => !_disposed && identical(request, _mutationRequest);
    _mutatingId = eventId;
    _mutationError = null;
    notifyListeners();

    try {
      final result = await _repository.ackEvent(
        capturedWorkspace,
        eventId,
        isCurrent: isCurrent,
      );
      if (!isCurrent()) return;
      _applyEventMutation(result);
    } on Batch3ApiException catch (e) {
      if (!isCurrent()) return;
      if (const {401, 403, 404}.contains(e.status)) {
        clearRealtimeAccess();
      }
      _mutationError = e.outcomeUnknown
          ? 'Chưa xác nhận được cập nhật. Hãy tải lại trạng thái từ máy chủ.'
          : e.message;
    } on FormatException {
      if (isCurrent()) _mutationError = 'Phản hồi cập nhật không hợp lệ.';
    } finally {
      if (isCurrent()) {
        _mutationRequest = null;
        _mutatingId = null;
        notifyListeners();
      }
    }
  }

  /// Đóng sự kiện kèm lý do (`POST /events/{id}/resolve`, 1..500 code points).
  Future<void> resolveEvent(String eventId, String reason) async {
    if (_disposed || _mutatingId != null) return;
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
    final request = Object();
    _mutationRequest = request;

    /// Chỉ mutation của scope hiện tại được cập nhật dữ liệu hoặc mở khóa nút.
    bool isCurrent() => !_disposed && identical(request, _mutationRequest);
    _mutatingId = eventId;
    _mutationError = null;
    notifyListeners();

    try {
      final result = await _repository.resolveEvent(
        capturedWorkspace,
        eventId,
        reason,
        isCurrent: isCurrent,
      );
      if (!isCurrent()) return;
      _applyEventMutation(result);
    } on Batch3ApiException catch (e) {
      if (!isCurrent()) return;
      if (const {401, 403, 404}.contains(e.status)) {
        clearRealtimeAccess();
      }
      _mutationError = e.outcomeUnknown
          ? 'Chưa xác nhận được cập nhật. Hãy tải lại trạng thái từ máy chủ.'
          : e.message;
    } on FormatException {
      if (isCurrent()) _mutationError = 'Phản hồi cập nhật không hợp lệ.';
    } finally {
      if (isCurrent()) {
        _mutationRequest = null;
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

  /// Đăng ký feed theo actor đã đăng nhập; Event vẫn cần ID đọc được từ API.
  List<RealtimeResourceRef> realtimeResources() => [
    RealtimeResourceRef(
      resourceType: RealtimeResourceType.notificationFeed,
      resourceId: _accountId,
    ),
    for (final item in _events.take(realtimeMaxResourcesPerSocket - 1))
      RealtimeResourceRef(
        resourceType: RealtimeResourceType.event,
        resourceId: item.eventId,
      ),
  ];

  /// Làm mới hai danh sách có quyền đọc sau ACK hoặc thay đổi đã commit.
  Future<void> refreshRealtime() async {
    await Future.wait([loadNotifications(), loadEvents()]);
  }

  /// Xóa danh sách và hủy đọc cũ nếu quyền truy cập socket bị từ chối.
  void clearRealtimeAccess() {
    if (_disposed) return;
    _notificationsRequest = null;
    _eventsRequest = null;
    _notifications = const [];
    _events = const [];
    _notificationsNextCursor = null;
    _eventsNextCursor = null;
    _loadingNotifications = false;
    _loadingEvents = false;
    _notificationsMessage = 'Cần tải lại hộp thư để xác minh quyền truy cập.';
    _eventsMessage = 'Cần tải lại sự kiện để xác minh quyền truy cập.';
    notifyListeners();
  }

  /// Hủy controller an toàn.
  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
