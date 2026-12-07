import '../../batch3/data/batch3_capability_gates.dart';
import '../../batch3/data/batch3_http_transport.dart';
import 'notification_models.dart';

/// Giao diện repository hộp thư cá nhân (037/038/047) và sự kiện cảnh báo workspace.
abstract interface class NotificationsRepository {
  /// Bảng cổng năng lực hiện hành để báo `BLOCKED_DEPENDENCY` khi backend chưa sẵn sàng.
  Batch3CapabilityRegistry get capabilities;

  /// Đọc danh sách thông báo hộp thư cá nhân (`GET /api/v1/notifications`).
  Future<NotificationsPageDto> listNotifications(
    String workspaceId, {
    String? cursor,
    int limit = 20,
    bool Function()? isCurrent,
  });

  /// Đọc chi tiết một thông báo theo `workspaceId` tường minh (`GET /api/v1/notifications/{id}`).
  /// Dùng được cho bước preflight B khi người dùng đang đứng ở workspace A (`RC-DEEPLINK-004`).
  Future<NotificationDto> getNotification(
    String workspaceId,
    String notificationId, {
    bool Function()? isCurrent,
  });

  /// Đánh dấu đã đọc một thông báo (`POST /api/v1/notifications/{id}/read`).
  /// Body rỗng, không dùng `If-Match` hay `Idempotency-Key` (`FEAT-TN-038` §14).
  Future<NotificationDto> markNotificationRead(
    String workspaceId,
    String notificationId, {
    bool Function()? isCurrent,
  });

  /// Đọc danh sách sự kiện của workspace (`GET /api/v1/events`).
  Future<EventsPageDto> listEvents(
    String workspaceId, {
    String? cursor,
    int limit = 20,
    bool Function()? isCurrent,
  });

  /// Đọc chi tiết một sự kiện theo ID (`GET /api/v1/events/{id}`, G1 additive `FEAT-TN-047` §8.2).
  Future<EventDto> getEvent(
    String workspaceId,
    String eventId, {
    bool Function()? isCurrent,
  });

  /// Xác nhận sự kiện (`POST /api/v1/events/{id}/ack`).
  Future<EventMutationDto> ackEvent(
    String workspaceId,
    String eventId, {
    bool Function()? isCurrent,
  });

  /// Đóng sự kiện kèm lý do 1..500 Unicode code points (`POST /api/v1/events/{id}/resolve`).
  Future<EventMutationDto> resolveEvent(
    String workspaceId,
    String eventId,
    String reason, {
    bool Function()? isCurrent,
  });
}

/// Triển khai HTTP thật cho `NotificationsRepository`, giữ cổng `BLOCKED_DEPENDENCY` trung thực.
final class HttpNotificationsRepository implements NotificationsRepository {
  /// Khởi tạo repository gắn `Batch3Transport` và `Batch3CapabilityRegistry`.
  const HttpNotificationsRepository({
    required Batch3Transport transport,
    this.capabilities = const Batch3CapabilityRegistry(),
  }) : _transport = transport;

  final Batch3Transport _transport;

  @override
  final Batch3CapabilityRegistry capabilities;

  static const int maxResolveReasonCodePoints = 500;

  /// Đọc danh sách thông báo cá nhân thuộc `workspaceId`.
  @override
  Future<NotificationsPageDto> listNotifications(
    String workspaceId, {
    String? cursor,
    int limit = 20,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.notificationsInbox);
    final query = <String, String>{'limit': '$limit'};
    if (cursor != null) query['cursor'] = cursor;
    final res = await _transport(
      Batch3HttpRequest(
        method: 'GET',
        pathSegments: const ['notifications'],
        queryParameters: query,
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final page = NotificationsPageDto.fromJson(res.json);
    if (page.items.any(
      (item) => item.workspaceId.toLowerCase() != workspaceId.toLowerCase(),
    )) {
      throw const FormatException('INVALID_WORKSPACE_SCOPE');
    }
    return page;
  }

  /// Đọc chi tiết notification bằng `X-Workspace-Id` tường minh và đối khớp ID/workspace.
  @override
  Future<NotificationDto> getNotification(
    String workspaceId,
    String notificationId, {
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.notificationsInbox);
    final res = await _transport(
      Batch3HttpRequest(
        method: 'GET',
        pathSegments: ['notifications', notificationId],
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final dto = NotificationDto.fromJson(res.json);
    if (dto.notificationId.toLowerCase() != notificationId.toLowerCase() ||
        dto.workspaceId.toLowerCase() != workspaceId.toLowerCase()) {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Notification trả về không khớp định danh hoặc workspace.',
      );
    }
    return dto;
  }

  /// Gửi `POST /api/v1/notifications/{id}/read` với body rỗng tuyệt đối (không `If-Match`/`Idempotency-Key`).
  @override
  Future<NotificationDto> markNotificationRead(
    String workspaceId,
    String notificationId, {
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.notificationsInbox);
    final res = await _transport(
      Batch3HttpRequest(
        method: 'POST',
        pathSegments: ['notifications', notificationId, 'read'],
        body: null,
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final dto = NotificationDto.fromJson(res.json);
    if (dto.notificationId.toLowerCase() != notificationId.toLowerCase() ||
        dto.workspaceId.toLowerCase() != workspaceId.toLowerCase()) {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Phản hồi mark-read không khớp thông báo đã mở.',
      );
    }
    return dto;
  }

  /// Đọc danh sách sự kiện cảnh báo của workspace (`GET /api/v1/events`).
  @override
  Future<EventsPageDto> listEvents(
    String workspaceId, {
    String? cursor,
    int limit = 20,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.workspaceEvents);
    final query = <String, String>{'limit': '$limit'};
    if (cursor != null) query['cursor'] = cursor;
    final res = await _transport(
      Batch3HttpRequest(
        method: 'GET',
        pathSegments: const ['events'],
        queryParameters: query,
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final page = EventsPageDto.fromJson(res.json);
    if (page.items.any(
      (item) => item.workspaceId.toLowerCase() != workspaceId.toLowerCase(),
    )) {
      throw const FormatException('INVALID_WORKSPACE_SCOPE');
    }
    return page;
  }

  /// Đọc chi tiết sự kiện (`GET /api/v1/events/{id}`).
  @override
  Future<EventDto> getEvent(
    String workspaceId,
    String eventId, {
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.workspaceEvents);
    final res = await _transport(
      Batch3HttpRequest(
        method: 'GET',
        pathSegments: ['events', eventId],
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final dto = EventDto.fromJson(res.json);
    if (dto.eventId.toLowerCase() != eventId.toLowerCase() ||
        dto.workspaceId.toLowerCase() != workspaceId.toLowerCase()) {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Sự kiện trả về không khớp định danh hoặc workspace.',
      );
    }
    return dto;
  }

  /// Gửi ACK sự kiện (`POST /api/v1/events/{id}/ack`).
  @override
  Future<EventMutationDto> ackEvent(
    String workspaceId,
    String eventId, {
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.workspaceEventMutations);
    final res = await _transport(
      Batch3HttpRequest(
        method: 'POST',
        pathSegments: ['events', eventId, 'ack'],
        body: null,
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final result = EventMutationDto.fromJson(res.json);
    if (result.eventId.toLowerCase() != eventId.toLowerCase()) {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Phản hồi cập nhật không khớp sự kiện.',
      );
    }
    return result;
  }

  /// Gửi Resolve sự kiện với `reason` đã trim và kiểm độ dài 1..500 Unicode code points.
  @override
  Future<EventMutationDto> resolveEvent(
    String workspaceId,
    String eventId,
    String reason, {
    bool Function()? isCurrent,
  }) async {
    final trimmed = reason.trim();
    final length = countUnicodeCodePoints(trimmed);
    if (trimmed.isEmpty || length > maxResolveReasonCodePoints) {
      throw const Batch3ApiException(
        code: 'EVENT_REASON_INVALID',
        message: 'Lý do đóng sự kiện phải từ 1 đến 500 ký tự.',
        status: 422,
      );
    }
    _ensureReady(Batch3CapabilityId.workspaceEventMutations);
    final res = await _transport(
      Batch3HttpRequest(
        method: 'POST',
        pathSegments: ['events', eventId, 'resolve'],
        body: {'reason': trimmed},
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final result = EventMutationDto.fromJson(res.json);
    if (result.eventId.toLowerCase() != eventId.toLowerCase()) {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Phản hồi cập nhật không khớp sự kiện.',
      );
    }
    return result;
  }

  /// Kiểm tra cổng backend trước khi gọi route; ném `BLOCKED_DEPENDENCY` nếu chưa sẵn sàng.
  void _ensureReady(Batch3CapabilityId capability) {
    if (!capabilities.isReady(capability)) {
      final desc = capabilities.describe(capability);
      throw Batch3ApiException(
        code: 'BLOCKED_DEPENDENCY',
        message: desc.reason,
      );
    }
  }
}
