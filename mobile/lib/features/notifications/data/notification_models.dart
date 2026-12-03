import '../../../core/validation/uuid_validation.dart';
import '../../batch3/data/batch3_http_transport.dart';
import '../../preferences/data/preferences_models.dart';
import '../../push/data/push_models.dart';

/// Loại thông báo phân biệt sự kiện nghiệp vụ và push kiểm thử (`ADR-002 DEC-04`).
enum NotificationKind {
  event('EVENT'),
  pushTest('PUSH_TEST');

  const NotificationKind(this.wireValue);

  final String wireValue;

  /// Giải mã loại thông báo từ JSON wire.
  static NotificationKind fromWire(Object? value) {
    for (final item in NotificationKind.values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_NOTIFICATION_KIND');
  }
}

/// Loại đích điều hướng nội bộ nằm trong allowlist (`FEAT-TN-047` §8.2 & `ADR-002 DEC-04`).
enum NotificationTargetType {
  event('EVENT'),
  execution('EXECUTION'),
  device('DEVICE'),
  notification('NOTIFICATION');

  const NotificationTargetType(this.wireValue);

  final String wireValue;

  /// Giải mã `routeType` hoặc `target.type` từ wire; từ chối URL hay route ngoài allowlist.
  static NotificationTargetType fromWire(Object? value) {
    for (final item in NotificationTargetType.values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_NOTIFICATION_TARGET_TYPE');
  }
}

/// Trạng thái vòng đời của một `Event` nghiệp vụ (`FEAT-TN-038` §8.2).
enum EventLifecycleState {
  open('OPEN'),
  acknowledged('ACKNOWLEDGED'),
  resolved('RESOLVED');

  const EventLifecycleState(this.wireValue);

  final String wireValue;

  /// Giải mã trạng thái `OPEN|ACKNOWLEDGED|RESOLVED` từ server.
  static EventLifecycleState fromWire(Object? value) {
    for (final item in EventLifecycleState.values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_EVENT_STATE');
  }
}

/// Gợi ý định tuyến tối thiểu đọc từ map `data` của FCM Android (`FEAT-TN-047` §8.2).
/// Chỉ giữ 4 trường chuỗi định danh; không mang quyền truy cập, không chứa nội dung riêng tư hay URL/action.
final class PushNotificationDataHint {
  /// Khởi tạo hint điều hướng trong bộ nhớ sau khi vượt qua allowlist parser.
  /// Input
  /// Param: schemaVersion — phiên bản payload hợp lệ (`"1"`).
  /// Param: notificationId — UUID thông báo cần xác thực qua `GET /notifications/{id}`.
  /// Param: workspaceId — UUID workspace đích cần kiểm Membership.
  /// Param: routeType — loại màn hình nội bộ được phép (`EVENT|EXECUTION|DEVICE|NOTIFICATION`).
  const PushNotificationDataHint({
    required this.schemaVersion,
    required this.notificationId,
    required this.workspaceId,
    required this.routeType,
  });

  final String schemaVersion;
  final String notificationId;
  final String workspaceId;
  final NotificationTargetType routeType;

  static const Set<String> _allowedKeys = {
    'schemaVersion',
    'notificationId',
    'workspaceId',
    'routeType',
  };

  /// Kiểm tra chặt chẽ map `data` từ FCM: chỉ nhận đúng 4 key chuỗi, `schemaVersion == "1"`, UUID hợp lệ.
  /// Từ chối mọi key lạ (`action`, `url`, `command`, `deviceId`) hoặc giá trị không phải chuỗi.
  /// Input
  /// Param: rawData — bản đồ `data` ứng dụng lấy từ thông báo FCM (không phải OS envelope).
  /// Param: allowPushTestRoute — cho phép `routeType=NOTIFICATION` theo `ADR-002 DEC-04`.
  /// Output: `PushNotificationDataHint` hoặc `null` nếu payload sai/giả mạo (caller fallback inbox).
  static PushNotificationDataHint? tryParseFcmDataMap(
    Map<Object?, Object?> rawData, {
    bool allowPushTestRoute = true,
  }) {
    if (rawData.length != _allowedKeys.length) return null;
    for (final key in _allowedKeys) {
      if (!rawData.containsKey(key)) return null;
    }
    final schemaVersion = rawData['schemaVersion'];
    final notificationId = rawData['notificationId'];
    final workspaceId = rawData['workspaceId'];
    final routeTypeRaw = rawData['routeType'];
    if (schemaVersion != '1' ||
        notificationId is! String ||
        workspaceId is! String ||
        routeTypeRaw is! String) {
      return null;
    }
    if (notificationId.length != 36 ||
        !isUuid(notificationId) ||
        workspaceId.length != 36 ||
        !isUuid(workspaceId)) {
      return null;
    }
    final NotificationTargetType routeType;
    try {
      routeType = NotificationTargetType.fromWire(routeTypeRaw);
    } on FormatException {
      return null;
    }
    if (!allowPushTestRoute &&
        routeType == NotificationTargetType.notification) {
      return null;
    }
    return PushNotificationDataHint(
      schemaVersion: '1',
      notificationId: notificationId,
      workspaceId: workspaceId,
      routeType: routeType,
    );
  }
}

/// Đích điều hướng bất biến gắn trên `NotificationDTO` do server quyết định.
final class NotificationTargetDto {
  /// Giữ loại đích và UUID đích do server đối chiếu khi tạo notification.
  const NotificationTargetDto({required this.type, required this.id});

  final NotificationTargetType type;
  final String id;

  /// Giải mã đối tượng `target` đóng `{type, id}`.
  factory NotificationTargetDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'type', 'id'},
    );
    return NotificationTargetDto(
      type: NotificationTargetType.fromWire(map['type']),
      id: requireWireUuid(map['id']),
    );
  }
}

/// Trạng thái kiểm thử của riêng `Notification` có `kind == PUSH_TEST` (`FEAT-TN-048` §8.4).
final class PushTestStatusDto {
  /// Giữ trạng thái delivery của chính lần push-test (chỉ hiển thị cho người tạo).
  const PushTestStatusDto({
    required this.status,
    required this.reasonCode,
    required this.attemptCount,
    required this.updatedAt,
  });

  final PushDeliveryStatus status;
  final String? reasonCode;
  final int attemptCount;
  final String updatedAt;

  /// Giải mã projection `pushTestStatus` từ `NotificationDTO`.
  factory PushTestStatusDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'status', 'reasonCode', 'attemptCount', 'updatedAt'},
    );
    final rawReason = map['reasonCode'];
    if (rawReason != null && rawReason is! String) {
      throw const FormatException('INVALID_PUSH_TEST_REASON');
    }
    return PushTestStatusDto(
      status: PushDeliveryStatus.fromWire(map['status']),
      reasonCode: rawReason as String?,
      attemptCount: requireWireInt(map['attemptCount'], min: 0, max: 4),
      updatedAt: requireWireUtc(map['updatedAt']),
    );
  }
}

/// Bản ghi thông báo hộp thư cá nhân (`NotificationDTO` schemaVersion=1, đồng bộ Web 497).
final class NotificationDto {
  /// Khởi tạo DTO thông báo bất biến theo hợp đồng `FEAT-TN-037/038/047/048` & `ADR-002 DEC-04`.
  const NotificationDto({
    required this.schemaVersion,
    required this.notificationId,
    required this.kind,
    required this.eventId,
    required this.workspaceId,
    required this.recipientId,
    required this.text,
    required this.target,
    required this.createdAt,
    required this.readAt,
    required this.revision,
    required this.updatedAt,
    this.pushTestStatus,
  });

  final int schemaVersion;
  final String notificationId;
  final NotificationKind kind;
  final String? eventId;
  final String workspaceId;
  final String recipientId;
  final String text;
  final NotificationTargetDto target;
  final String createdAt;
  final String? readAt;
  final int revision;
  final String updatedAt;
  final PushTestStatusDto? pushTestStatus;

  /// Output: true khi người dùng đã đánh dấu đọc trên server (`readAt != null`).
  bool get isRead => readAt != null;

  /// Giải mã và kiểm tra ràng buộc `EVENT` vs `PUSH_TEST` theo `ADR-002 DEC-04`.
  factory NotificationDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'schemaVersion',
        'notificationId',
        'kind',
        'eventId',
        'workspaceId',
        'recipientId',
        'text',
        'target',
        'createdAt',
        'readAt',
        'revision',
        'updatedAt',
      },
      optionalKeys: const {'pushTestStatus'},
    );
    final schemaVersion = requireWireInt(map['schemaVersion'], min: 1, max: 1);
    final notificationId = requireWireUuid(map['notificationId']);
    final kind = NotificationKind.fromWire(map['kind']);
    final rawEventId = map['eventId'];
    final eventId = rawEventId == null ? null : requireWireUuid(rawEventId);
    final workspaceId = requireWireUuid(map['workspaceId']);
    final recipientId = requireWireUuid(map['recipientId']);
    final text = map['text'];
    if (text is! String) {
      throw const FormatException('INVALID_NOTIFICATION_TEXT');
    }
    final target = NotificationTargetDto.fromJson(map['target']);
    final createdAt = requireWireUtc(map['createdAt']);
    final rawReadAt = map['readAt'];
    final readAt = rawReadAt == null ? null : requireWireUtc(rawReadAt);
    final revision = requireWireInt(map['revision'], min: 1);
    final updatedAt = requireWireUtc(map['updatedAt']);
    final rawPushTestStatus = map['pushTestStatus'];
    final pushTestStatus = rawPushTestStatus == null
        ? null
        : PushTestStatusDto.fromJson(rawPushTestStatus);

    // Ràng buộc phân biệt EVENT và PUSH_TEST theo ADR-002 DEC-04 & FEAT-TN-047 §8.2.
    if (kind == NotificationKind.event) {
      if (eventId == null ||
          target.type == NotificationTargetType.notification ||
          pushTestStatus != null) {
        throw const FormatException('INVALID_EVENT_NOTIFICATION_SHAPE');
      }
    } else {
      if (eventId != null ||
          target.type != NotificationTargetType.notification ||
          target.id.toLowerCase() != notificationId.toLowerCase()) {
        throw const FormatException('INVALID_PUSH_TEST_NOTIFICATION_SHAPE');
      }
    }

    return NotificationDto(
      schemaVersion: schemaVersion,
      notificationId: notificationId,
      kind: kind,
      eventId: eventId,
      workspaceId: workspaceId,
      recipientId: recipientId,
      text: text,
      target: target,
      createdAt: createdAt,
      readAt: readAt,
      revision: revision,
      updatedAt: updatedAt,
      pushTestStatus: pushTestStatus,
    );
  }
}

/// Trang kết quả danh sách hộp thư cá nhân `GET /api/v1/notifications`.
final class NotificationsPageDto {
  /// Giữ danh sách notification và con trỏ trang kế tiếp.
  const NotificationsPageDto({required this.items, required this.nextCursor});

  final List<NotificationDto> items;
  final String? nextCursor;

  /// Giải mã JSON trang `NotificationsPageDto`.
  factory NotificationsPageDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'items', 'nextCursor'},
    );
    final rawItems = map['items'];
    if (rawItems is! List<Object?>) {
      throw const FormatException('INVALID_NOTIFICATION_ITEMS');
    }
    final nextCursor = map['nextCursor'];
    if (nextCursor != null && (nextCursor is! String || nextCursor.isEmpty)) {
      throw const FormatException('INVALID_NOTIFICATION_CURSOR');
    }
    return NotificationsPageDto(
      items: List<NotificationDto>.unmodifiable(
        rawItems.map(NotificationDto.fromJson),
      ),
      nextCursor: nextCursor as String?,
    );
  }
}

/// Bản ghi sự kiện cảnh báo trong workspace (`GET /api/v1/events` & `GET /api/v1/events/{id}`).
final class EventDto {
  /// Khởi tạo DTO sự kiện bất biến đồng bộ Web 497.
  const EventDto({
    required this.schemaVersion,
    required this.eventType,
    required this.workspaceId,
    required this.eventId,
    required this.episodeKey,
    required this.payloadHash,
    required this.severity,
    required this.state,
    required this.ruleId,
    required this.deviceId,
    required this.createdAt,
    required this.acknowledgedAt,
    required this.acknowledgedBy,
    required this.resolvedAt,
    required this.resolvedBy,
    required this.resolutionReason,
    required this.revision,
    required this.updatedAt,
  });

  final int schemaVersion;
  final String eventType;
  final String workspaceId;
  final String eventId;
  final String episodeKey;
  final String payloadHash;
  final PushMinSeverity severity;
  final EventLifecycleState state;
  final String? ruleId;
  final String? deviceId;
  final String createdAt;
  final String? acknowledgedAt;
  final String? acknowledgedBy;
  final String? resolvedAt;
  final String? resolvedBy;
  final String? resolutionReason;
  final int revision;
  final String updatedAt;

  /// Giải mã JSON đóng cho `EventDTO` (yêu cầu có ít nhất `deviceId` hoặc `ruleId` theo `038` §8.2).
  factory EventDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'schemaVersion',
        'eventType',
        'workspaceId',
        'eventId',
        'episodeKey',
        'payloadHash',
        'severity',
        'state',
        'ruleId',
        'deviceId',
        'createdAt',
        'acknowledgedAt',
        'acknowledgedBy',
        'resolvedAt',
        'resolvedBy',
        'resolutionReason',
        'revision',
        'updatedAt',
      },
    );
    final ruleId = map['ruleId'] == null
        ? null
        : requireWireUuid(map['ruleId']);
    final deviceId = map['deviceId'] == null
        ? null
        : requireWireUuid(map['deviceId']);
    // Event thiếu cả deviceId lẫn ruleId là dữ liệu không hợp lệ theo FEAT-TN-038 §8.2 (fail-closed).
    if (ruleId == null && deviceId == null) {
      throw const FormatException('ORPHAN_EVENT_MISSING_SOURCE');
    }
    final rawAckAt = map['acknowledgedAt'];
    final rawAckBy = map['acknowledgedBy'];
    final rawResAt = map['resolvedAt'];
    final rawResBy = map['resolvedBy'];
    final rawReason = map['resolutionReason'];
    if (rawReason != null && rawReason is! String) {
      throw const FormatException('INVALID_EVENT_REASON');
    }
    return EventDto(
      schemaVersion: requireWireInt(map['schemaVersion'], min: 1, max: 1),
      eventType: _requireNonEmptyString(map['eventType']),
      workspaceId: requireWireUuid(map['workspaceId']),
      eventId: requireWireUuid(map['eventId']),
      episodeKey: _requireNonEmptyString(map['episodeKey']),
      payloadHash: _requireNonEmptyString(map['payloadHash']),
      severity: PushMinSeverity.fromWire(map['severity']),
      state: EventLifecycleState.fromWire(map['state']),
      ruleId: ruleId,
      deviceId: deviceId,
      createdAt: requireWireUtc(map['createdAt']),
      acknowledgedAt: rawAckAt == null ? null : requireWireUtc(rawAckAt),
      acknowledgedBy: rawAckBy == null ? null : requireWireUuid(rawAckBy),
      resolvedAt: rawResAt == null ? null : requireWireUtc(rawResAt),
      resolvedBy: rawResBy == null ? null : requireWireUuid(rawResBy),
      resolutionReason: rawReason as String?,
      revision: requireWireInt(map['revision'], min: 1),
      updatedAt: requireWireUtc(map['updatedAt']),
    );
  }

  static String _requireNonEmptyString(Object? value) {
    if (value is! String || value.isEmpty) {
      throw const FormatException('INVALID_EVENT_STRING');
    }
    return value;
  }
}

/// Trang kết quả danh sách sự kiện `GET /api/v1/events`.
final class EventsPageDto {
  /// Giữ danh sách sự kiện và con trỏ trang kế tiếp.
  const EventsPageDto({required this.items, required this.nextCursor});

  final List<EventDto> items;
  final String? nextCursor;

  /// Giải mã JSON trang `EventsPageDto`.
  factory EventsPageDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'items', 'nextCursor'},
    );
    final rawItems = map['items'];
    if (rawItems is! List<Object?>) {
      throw const FormatException('INVALID_EVENT_ITEMS');
    }
    final nextCursor = map['nextCursor'];
    if (nextCursor != null && (nextCursor is! String || nextCursor.isEmpty)) {
      throw const FormatException('INVALID_EVENT_CURSOR');
    }
    return EventsPageDto(
      items: List<EventDto>.unmodifiable(rawItems.map(EventDto.fromJson)),
      nextCursor: nextCursor as String?,
    );
  }
}

/// Kết quả mutation `POST /events/{id}/ack` hoặc `POST /events/{id}/resolve` (`FEAT-TN-038` §8.2).
final class EventMutationDto {
  /// Giữ kết quả trạng thái Event sau ACK hoặc Resolve kèm cờ `idempotent`.
  const EventMutationDto({
    required this.schemaVersion,
    required this.eventId,
    required this.state,
    required this.acknowledgedAt,
    required this.acknowledgedBy,
    required this.resolvedAt,
    required this.resolvedBy,
    required this.resolutionReason,
    required this.revision,
    required this.updatedAt,
    required this.correlationId,
    required this.idempotent,
  });

  final int schemaVersion;
  final String eventId;
  final EventLifecycleState state;
  final String? acknowledgedAt;
  final String? acknowledgedBy;
  final String? resolvedAt;
  final String? resolvedBy;
  final String? resolutionReason;
  final int revision;
  final String updatedAt;
  final String correlationId;
  final bool idempotent;

  /// Giải mã phản hồi HTTP 200 từ ACK/Resolve, kiểm đủ trường bắt buộc.
  factory EventMutationDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'schemaVersion',
        'eventId',
        'state',
        'acknowledgedAt',
        'acknowledgedBy',
        'resolvedAt',
        'resolvedBy',
        'resolutionReason',
        'revision',
        'updatedAt',
        'correlationId',
        'idempotent',
      },
    );
    final rawAckAt = map['acknowledgedAt'];
    final rawAckBy = map['acknowledgedBy'];
    final rawResAt = map['resolvedAt'];
    final rawResBy = map['resolvedBy'];
    final rawReason = map['resolutionReason'];
    if (rawReason != null && rawReason is! String) {
      throw const FormatException('INVALID_EVENT_MUTATION_REASON');
    }
    final correlationId = map['correlationId'];
    final idempotent = map['idempotent'];
    if (correlationId is! String ||
        correlationId.isEmpty ||
        idempotent is! bool) {
      throw const FormatException('INVALID_EVENT_MUTATION_META');
    }
    return EventMutationDto(
      schemaVersion: requireWireInt(map['schemaVersion'], min: 1, max: 1),
      eventId: requireWireUuid(map['eventId']),
      state: EventLifecycleState.fromWire(map['state']),
      acknowledgedAt: rawAckAt == null ? null : requireWireUtc(rawAckAt),
      acknowledgedBy: rawAckBy == null ? null : requireWireUuid(rawAckBy),
      resolvedAt: rawResAt == null ? null : requireWireUtc(rawResAt),
      resolvedBy: rawResBy == null ? null : requireWireUuid(rawResBy),
      resolutionReason: rawReason as String?,
      revision: requireWireInt(map['revision'], min: 1),
      updatedAt: requireWireUtc(map['updatedAt']),
      correlationId: correlationId,
      idempotent: idempotent,
    );
  }
}
