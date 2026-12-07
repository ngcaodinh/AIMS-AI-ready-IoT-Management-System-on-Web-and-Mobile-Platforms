import 'dart:async';
import 'dart:collection';

import 'device_realtime_client.dart';

/// Bộ lọc `eventId` FIFO có giới hạn kích thước, dùng riêng cho chống trùng frame WS
/// (đặc biệt với `telemetry.stored` mang `revision: null` không thể xếp thứ tự số).
final class BoundedEventIdDeduper {
  /// Tạo bộ nhớ `eventId` tối đa [maxEntries] phần tử.
  BoundedEventIdDeduper({this.maxEntries = 2048});

  final int maxEntries;
  final _seen = <String>{};
  final _order = Queue<String>();

  /// Ghi nhận [eventId] (không phân biệt hoa/thường); trả `true` nếu mới và `false` nếu trùng.
  /// Input
  /// Param: eventId — UUID `eventId` của frame WS.
  /// Output: `true` khi cần xử lý sự kiện, `false` khi cần bỏ qua frame trùng.
  bool accept(String eventId) {
    final normalized = eventId.toLowerCase();
    if (!_seen.add(normalized)) {
      return false;
    }
    _order.addLast(normalized);
    while (_order.length > maxEntries) {
      final oldest = _order.removeFirst();
      _seen.remove(oldest);
    }
    return true;
  }

  /// Xóa toàn bộ bộ nhớ `eventId` khi đổi workspace hoặc reset phiên.
  void clear() {
    _seen.clear();
    _order.clear();
  }
}

/// Điều phối vòng refetch hậu `subscribe.ack` có coalescing theo 010 §8.5 / 042 §8.3:
/// gộp invalidation đến trong khi GET đang chạy (tối đa 3 vòng ngay lập tức, sau đó giữ syncing
/// và lùi backoff có giới hạn cho tới khi sạch).
final class CoalescedPostAckSync {
  /// Khởi tạo bộ điều phối refetch hậu ACK.
  /// Input
  /// Param: runFetch — tác vụ async tải lại tập GET theo scope hiện tại.
  /// Param: onPhaseChanged — callback báo `true` khi đang `syncing` và `false` khi đã sạch.
  /// Param: maxImmediateRounds — số vòng refetch liên tiếp tối đa trước khi lùi backoff (mặc định 3).
  /// Param: retryDelays — chuỗi độ trễ backoff có giới hạn sau 3 vòng.
  CoalescedPostAckSync({
    required Future<void> Function() runFetch,
    required void Function(bool syncing) onPhaseChanged,
    this.maxImmediateRounds = 3,
    this.retryDelays = const [
      Duration(milliseconds: 250),
      Duration(milliseconds: 500),
      Duration(milliseconds: 1000),
      Duration(milliseconds: 2000),
    ],
  }) : _runFetch = runFetch,
       _onPhaseChanged = onPhaseChanged;

  final Future<void> Function() _runFetch;
  final void Function(bool syncing) _onPhaseChanged;
  final int maxImmediateRounds;
  final List<Duration> retryDelays;

  bool _disposed = false;
  bool _inFlight = false;
  bool _dirty = false;
  bool _hasSyncedOnce = false;
  int _immediateRounds = 0;
  int _overflowCount = 0;
  Timer? _retryTimer;

  /// Bắt đầu một chu kỳ đồng bộ hậu ACK hoặc đánh dấu bẩn nếu vòng trước đang chạy.
  void requestSync() {
    if (_disposed) return;
    _immediateRounds = 0;
    if (_inFlight) {
      _dirty = true;
      return;
    }
    unawaited(_executeRound());
  }

  /// Ghi nhận invalidation mới tới để gộp refetch ngay sau vòng GET hiện hành.
  void notifyInvalidation() {
    if (_disposed) return;
    if (_inFlight || (_retryTimer?.isActive ?? false)) {
      _dirty = true;
      return;
    }
    if (!_hasSyncedOnce) return;
  }

  Future<void> _executeRound() async {
    if (_disposed) return;
    if (_inFlight) {
      _dirty = true;
      return;
    }
    _retryTimer?.cancel();
    _retryTimer = null;
    _inFlight = true;
    _dirty = false;
    _onPhaseChanged(true);

    try {
      await _runFetch();
    } finally {
      _inFlight = false;
    }
    if (_disposed) return;
    _hasSyncedOnce = true;

    if (!_dirty) {
      _immediateRounds = 0;
      _overflowCount = 0;
      _onPhaseChanged(false);
      return;
    }

    if (_immediateRounds + 1 < maxImmediateRounds) {
      _immediateRounds += 1;
      unawaited(_executeRound());
      return;
    }

    final delay =
        retryDelays[_overflowCount < retryDelays.length
            ? _overflowCount
            : retryDelays.length - 1];
    _overflowCount += 1;
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      if (!_disposed) {
        unawaited(_executeRound());
      }
    });
  }

  /// Dừng toàn bộ timer backoff và chặn mọi callback sau khi đóng scope.
  void dispose() {
    _disposed = true;
    _dirty = false;
    _retryTimer?.cancel();
    _retryTimer = null;
  }
}

/// Quản lý kết nối WebSocket theo `do_an_3-473`:
/// cấp ticket mới mỗi lần mở/nối lại -> chờ `"AUTHENTICATED"` -> gửi diff `subscribe`/`unsubscribe`
/// -> chỉ báo `onSubscribed` sau `subscribe.ack` khớp `requestId` & đúng thứ tự `resources`,
/// khử trùng `eventId` và hỗ trợ reconnect backoff có giới hạn (dừng ngay khi gặp `1008`).
final class RealtimeSubscriptionController {
  /// Khởi tạo bộ điều khiển kết nối scoped cho một workspace và generation.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: contextGeneration — generation chống rò callback cũ.
  /// Param: createTicket — callback `POST /api/v1/realtime/tickets`.
  /// Param: realtimeClient — `AppDeviceRealtimeClient` mở socket.
  /// Param: initialResources — danh sách tài nguyên ban đầu cần subscribe.
  /// Param: onSubscribed — gọi sau khi nhận `subscribe.ack` khớp (`isInitialForSocket`, `isReconnect`).
  /// Param: onInvalidation — gọi cho sự kiện `device.presence.changed` hoặc các `RealtimeInvalidationMessage` đã khử trùng `eventId`.
  /// Param: onDisconnected — gọi khi socket ngắt kết nối (`failed`, `closeCode`, `errorCode`).
  /// Param: onPolicyClose — gọi khi đóng mã `1008` hoặc ticket auth fail; không auto-reconnect.
  /// Param: backoffDelays — độ trễ reconnect backoff có giới hạn.
  RealtimeSubscriptionController({
    required this.workspaceId,
    required this.contextGeneration,
    required Future<RealtimeTicketResponse> Function(String workspaceId)
    createTicket,
    required AppDeviceRealtimeClient realtimeClient,
    required List<RealtimeResourceRef> initialResources,
    required void Function(
      List<RealtimeResourceRef> resources,
      bool isInitialForSocket,
      bool isReconnect,
    )
    onSubscribed,
    required void Function(AppRealtimeSocketEvent event) onInvalidation,
    required void Function({
      required bool failed,
      int? closeCode,
      String? errorCode,
    })
    onDisconnected,
    required void Function(String reason) onPolicyClose,
    this.backoffDelays = const [
      Duration(milliseconds: 250),
      Duration(milliseconds: 500),
      Duration(milliseconds: 1000),
    ],
  }) : _createTicket = createTicket,
       _realtimeClient = realtimeClient,
       _onSubscribed = onSubscribed,
       _onInvalidation = onInvalidation,
       _onDisconnected = onDisconnected,
       _onPolicyClose = onPolicyClose,
       _desiredResources = dedupeRealtimeResources(initialResources);

  final String workspaceId;
  final int contextGeneration;
  final Future<RealtimeTicketResponse> Function(String workspaceId)
  _createTicket;
  final AppDeviceRealtimeClient _realtimeClient;
  final void Function(
    List<RealtimeResourceRef> resources,
    bool isInitialForSocket,
    bool isReconnect,
  )
  _onSubscribed;
  final void Function(AppRealtimeSocketEvent event) _onInvalidation;
  final void Function({required bool failed, int? closeCode, String? errorCode})
  _onDisconnected;
  final void Function(String reason) _onPolicyClose;
  final List<Duration> backoffDelays;

  final _deduper = BoundedEventIdDeduper();
  final _activeResources = <String, RealtimeResourceRef>{};
  List<RealtimeResourceRef> _desiredResources;

  AppRealtimeHandle? _handle;
  StreamSubscription<AppRealtimeSocketEvent>? _sub;
  Timer? _reconnectTimer;
  bool _disposed = false;
  bool _authenticated = false;
  bool _socketHasAckedInitial = false;
  bool _everAcked = false;
  bool _blockedByError = false;
  int _reconnectAttempt = 0;

  ({
    String action,
    String requestId,
    List<RealtimeResourceRef> resources,
    bool isInitialForSocket,
  })?
  _pending;

  /// Bắt đầu lượt kết nối đầu tiên (lấy ticket mới -> `"AUTHENTICATED"` -> `subscribe`).
  void start() {
    if (_disposed) return;
    unawaited(_openAttempt());
  }

  /// Cập nhật danh sách tài nguyên (`DASHBOARD`/`DEVICE`/`COMMAND`) qua diff trên socket hiện có.
  /// Input
  /// Param: nextResources — danh sách mong muốn mới.
  void setResources(List<RealtimeResourceRef> nextResources) {
    if (_disposed) return;
    _desiredResources = dedupeRealtimeResources(nextResources);
    if (_blockedByError && _desiredResources.isNotEmpty && _authenticated) {
      _blockedByError = false;
    }
    _flushDiff();
  }

  /// Chủ động xin ticket mới và nối lại ngay (dùng cho nút `"Kết nối lại"`).
  void reconnectNow() {
    if (_disposed) return;
    _blockedByError = false;
    _reconnectAttempt = 0;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    unawaited(_openAttempt());
  }

  Future<void> _openAttempt() async {
    if (_disposed) return;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _teardownSocket();
    if (_disposed) return;

    final RealtimeTicketResponse ticket;
    try {
      ticket = await _createTicket(workspaceId);
    } on Exception catch (error) {
      if (_disposed) return;
      final message = error.toString();
      if (message.contains('sessionExpired') ||
          message.contains('sessionRevoked') ||
          message.contains('authContextMismatch') ||
          message.contains('passwordChangeRequired') ||
          message.contains('401') ||
          message.contains('403')) {
        _blockedByError = true;
        _onPolicyClose('TICKET_AUTH_REJECTED');
        return;
      }
      _onDisconnected(failed: true);
      _scheduleReconnect();
      return;
    }
    if (_disposed) return;

    final handle = _realtimeClient.connect(
      ticket: ticket.ticket,
      workspaceId: workspaceId,
      contextGeneration: contextGeneration,
    );
    _handle = handle;
    _sub = handle.events.listen(
      /// Xử lý `"AUTHENTICATED"`, control ACK/error, invalidation và đóng socket.
      (event) {
        if (_disposed || !identical(_handle, handle)) return;
        if (event.contextGeneration != contextGeneration ||
            event.workspaceId.toLowerCase() != workspaceId.toLowerCase()) {
          unawaited(_teardownSocket());
          return;
        }
        switch (event) {
          case AppRealtimeAuthenticatedEvent():
            _authenticated = true;
            if (handle is SubscribableRealtimeHandle) {
              _flushDiff();
            } else {
              // Tương thích các fake test PR29 chưa cài `SubscribableRealtimeHandle`.
              final isReconnect = _everAcked;
              _socketHasAckedInitial = true;
              _everAcked = true;
              _reconnectAttempt = 0;
              _onSubscribed(_desiredResources, true, isReconnect);
            }
          case AppRealtimeControlEvent():
            _handleControl(event);
          case AppRealtimeFrameEvent(:final frame):
            if (_deduper.accept(frame.eventId)) {
              _onInvalidation(event);
            }
          case AppRealtimeInvalidationEvent(:final message):
            if (message is RealtimePrivateInvalidationMessage &&
                !_acceptPrivateResource(message))
              return;
            if (_deduper.accept(message.eventId)) {
              _onInvalidation(event);
            }
          case AppRealtimeClosedEvent(:final failed, :final closeCode):
            _handleClosed(failed: failed, closeCode: closeCode);
        }
      },
    );
  }

  /// Chỉ nhận resource đã ACK và còn được yêu cầu; feed cá nhân cấp quyền khám phá Notification mới.
  bool _acceptPrivateResource(RealtimePrivateInvalidationMessage message) {
    return _desiredResources.any((ref) {
      if (!_activeResources.containsKey(ref.key)) return false;
      if (message.resourceType == RealtimeResourceType.notification &&
          ref.resourceType == RealtimeResourceType.notificationFeed)
        return true;
      return ref.resourceType == message.resourceType &&
          ref.resourceId.toLowerCase() == message.resourceId;
    });
  }

  void _handleControl(AppRealtimeControlEvent control) {
    final pending = _pending;
    if (control.kind == RealtimeControlKind.error) {
      if (pending == null ||
          control.requestId == null ||
          control.requestId == pending.requestId) {
        _pending = null;
        _blockedByError = true;
        _onDisconnected(failed: true, errorCode: control.errorCode);
      }
      return;
    }
    if (pending == null) return;
    final expectedKind = pending.action == 'subscribe'
        ? RealtimeControlKind.subscribeAck
        : RealtimeControlKind.unsubscribeAck;
    if (control.kind != expectedKind ||
        control.requestId != pending.requestId ||
        !haveSameOrderedResources(pending.resources, control.resources)) {
      // Lệch ACK/resources -> đóng socket để reconnect sạch theo hợp đồng.
      unawaited(_teardownSocket());
      _onDisconnected(failed: true);
      _scheduleReconnect();
      return;
    }
    _pending = null;
    if (pending.action == 'subscribe') {
      for (final item in control.resources) {
        _activeResources[item.key] = item;
      }
      final isReconnect = _everAcked && pending.isInitialForSocket;
      _socketHasAckedInitial = true;
      _everAcked = true;
      _reconnectAttempt = 0;
      _onSubscribed(control.resources, pending.isInitialForSocket, isReconnect);
    } else {
      for (final item in control.resources) {
        _activeResources.remove(item.key);
      }
    }
    _flushDiff();
  }

  void _flushDiff() {
    final handle = _handle;
    if (_disposed ||
        _blockedByError ||
        !_authenticated ||
        _pending != null ||
        handle is! SubscribableRealtimeHandle) {
      return;
    }

    final desiredMap = <String, RealtimeResourceRef>{
      for (final item in _desiredResources) item.key: item,
    };

    final toSubscribe = <RealtimeResourceRef>[];
    for (final entry in desiredMap.entries) {
      if (!_activeResources.containsKey(entry.key)) {
        toSubscribe.add(entry.value);
      }
    }
    if (toSubscribe.isNotEmpty) {
      final slots = realtimeMaxResourcesPerSocket - _activeResources.length;
      if (slots > 0) {
        final batch = toSubscribe.take(slots).toList(growable: false);
        final reqId = createRealtimeRequestId();
        final rawFrame = buildRealtimeSubscriptionFrame(
          action: 'subscribe',
          requestId: reqId,
          resources: batch,
        );
        _pending = (
          action: 'subscribe',
          requestId: reqId,
          resources: batch,
          isInitialForSocket: !_socketHasAckedInitial,
        );
        handle.sendText(rawFrame);
        return;
      }
    }

    final toUnsubscribe = <RealtimeResourceRef>[];
    for (final entry in _activeResources.entries) {
      if (!desiredMap.containsKey(entry.key)) {
        toUnsubscribe.add(entry.value);
      }
    }
    if (toUnsubscribe.isNotEmpty) {
      final batch = toUnsubscribe
          .take(realtimeMaxResourcesPerSocket)
          .toList(growable: false);
      final reqId = createRealtimeRequestId();
      final rawFrame = buildRealtimeSubscriptionFrame(
        action: 'unsubscribe',
        requestId: reqId,
        resources: batch,
      );
      _pending = (
        action: 'unsubscribe',
        requestId: reqId,
        resources: batch,
        isInitialForSocket: false,
      );
      handle.sendText(rawFrame);
    }
  }

  void _handleClosed({required bool failed, int? closeCode}) {
    _authenticated = false;
    _socketHasAckedInitial = false;
    _pending = null;
    _activeResources.clear();
    _handle = null;
    unawaited(_sub?.cancel());
    _sub = null;

    if (closeCode == 1008) {
      _blockedByError = true;
      _onPolicyClose('WS_POLICY_CLOSE_1008');
      return;
    }
    _onDisconnected(failed: failed, closeCode: closeCode);
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_disposed || _blockedByError || (_reconnectTimer?.isActive ?? false)) {
      return;
    }
    if (_reconnectAttempt >= backoffDelays.length) return;
    final delay = backoffDelays[_reconnectAttempt];
    _reconnectAttempt += 1;
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      if (!_disposed) {
        unawaited(_openAttempt());
      }
    });
  }

  Future<void> _teardownSocket() async {
    _authenticated = false;
    _socketHasAckedInitial = false;
    _pending = null;
    _activeResources.clear();
    final sub = _sub;
    _sub = null;
    await sub?.cancel();
    final handle = _handle;
    _handle = null;
    await handle?.close();
  }

  /// Đóng kết nối WS và hủy toàn bộ subscription/timer backoff.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    await _teardownSocket();
  }
}
