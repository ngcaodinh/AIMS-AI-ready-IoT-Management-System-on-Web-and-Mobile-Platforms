import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../core/validation/uuid_validation.dart';
import 'device_detail_snapshot.dart';

/// Phản hồi cấp ticket realtime dùng một lần từ `POST /api/v1/realtime/tickets`.
final class RealtimeTicketResponse {
  /// Khởi tạo đối tượng ticket ngắn hạn chỉ giữ trong RAM tới khi gửi frame đầu tiên.
  /// Input
  /// Param: ticket — chuỗi hex 64 ký tự từ máy chủ, không ghi log hay lưu disk.
  /// Param: expiresAt — mốc hết hạn UTC (tối đa 30 giây theo clock server).
  const RealtimeTicketResponse({required this.ticket, required this.expiresAt});

  final String ticket;
  final DateTime expiresAt;

  /// Kiểm tra cấu trúc `RealtimeTicketResponse` (`additionalProperties: false`).
  /// Input
  /// Param: value — JSON từ response 201 `POST /api/v1/realtime/tickets`.
  /// Output: đối tượng bất biến chứa ticket và thời điểm hết hạn.
  /// Errors: FormatException cố định khi thiếu/dư trường hoặc ticket không phải 64 hex thường.
  factory RealtimeTicketResponse.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        value.length != 2 ||
        !value.containsKey('ticket') ||
        !value.containsKey('expiresAt')) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    final ticket = value['ticket'];
    final expiresAt = value['expiresAt'];
    if (ticket is! String) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    final match = _ticketHexPattern.firstMatch(ticket);
    if (match == null || match.end != ticket.length) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    return RealtimeTicketResponse(
      ticket: ticket,
      expiresAt: _parseStrictUtc(expiresAt),
    );
  }
}

/// Trạng thái kết nối WebSocket theo ngữ cảnh workspace hiện hành.
enum RealtimeConnectionPhase {
  disconnected,
  connecting,
  authenticated,
  failed;

  /// Output: nhãn tiếng Việt mô tả trung thực trạng thái kênh realtime.
  String get label => switch (this) {
    disconnected => 'Realtime chưa kết nối',
    connecting => 'Đang xác thực realtime',
    authenticated => 'Realtime đã xác thực',
    failed => 'Mất kết nối realtime',
  };
}

/// Khung sự kiện realtime chuẩn hóa theo `contracts/schemas/device/device-presence-event.v1.json`.
final class RealtimeEventFrame {
  /// Khởi tạo bản ghi sự kiện đã kiểm workspace/resource scope.
  /// Input
  /// Param: eventId — UUID duy nhất của lần chuyển trạng thái từ outbox.
  /// Param: type — tên loại sự kiện (`device.presence.changed`).
  /// Param: workspaceId — UUID workspace phát sự kiện.
  /// Param: resourceId — UUID thiết bị gắn với sự kiện.
  /// Param: revision — số revision dương của presence stream.
  /// Param: occurredAt — thời điểm phát sinh sự kiện (UTC).
  /// Param: connectivityTo — trạng thái kết nối đích nếu có trong payload.
  /// Param: lastSeen — thời điểm lastSeen mới nếu có.
  const RealtimeEventFrame({
    required this.eventId,
    required this.type,
    required this.workspaceId,
    required this.resourceId,
    required this.revision,
    required this.occurredAt,
    this.connectivityTo,
    this.lastSeen,
  });

  final String eventId;
  final String type;
  final String workspaceId;
  final String resourceId;
  final int revision;
  final DateTime occurredAt;
  final DeviceConnectivity? connectivityTo;
  final DateTime? lastSeen;

  /// Parse frame JSON bất kỳ từ server; từ chối frame sai cấu trúc, dư field hoặc thiếu UTC `Z`.
  /// Input
  /// Param: value — payload JSON decode từ text frame WebSocket.
  /// Output: `RealtimeEventFrame` hợp lệ.
  /// Errors: FormatException cố định nếu vi phạm schema envelope v1.
  factory RealtimeEventFrame.fromJson(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    const allowedTop = {
      'eventId',
      'type',
      'workspaceId',
      'resourceId',
      'revision',
      'occurredAt',
      'data',
    };
    if (value.length != allowedTop.length ||
        !allowedTop.every(value.containsKey)) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    final eventId = value['eventId'];
    final type = value['type'];
    final workspaceId = value['workspaceId'];
    final resourceId = value['resourceId'];
    final revision = value['revision'];
    final data = value['data'];
    if (!_strictUuid(eventId) ||
        type != 'device.presence.changed' ||
        !_strictUuid(workspaceId) ||
        !_strictUuid(resourceId) ||
        revision is! int ||
        revision < 1 ||
        data is! Map<String, dynamic>) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    const allowedData = {
      'transitionId',
      'from',
      'to',
      'reason',
      'lastSeen',
      'maintenanceJobId',
    };
    if (data.length != allowedData.length ||
        !allowedData.every(data.containsKey)) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    final transitionId = data['transitionId'];
    final from = data['from'];
    final to = data['to'];
    final reason = data['reason'];
    final maintenanceJobId = data['maintenanceJobId'];
    if (!_strictUuid(transitionId) ||
        !const {'UNKNOWN', 'ONLINE', 'OFFLINE'}.contains(from) ||
        !const {'ONLINE', 'OFFLINE'}.contains(to) ||
        from == to ||
        !const {'NORMAL', 'OTA_MAINTENANCE'}.contains(reason) ||
        (maintenanceJobId != null && !_strictUuid(maintenanceJobId))) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    return RealtimeEventFrame(
      eventId: eventId as String,
      type: type as String,
      workspaceId: workspaceId as String,
      resourceId: resourceId as String,
      revision: revision,
      occurredAt: _parseStrictUtc(value['occurredAt']),
      connectivityTo: DeviceConnectivity.fromWire(to),
      lastSeen: _parseStrictUtc(data['lastSeen']),
    );
  }
}

/// Capability đọc chi tiết thiết bị theo UUID và xin ticket WebSocket đã scope workspace.
abstract interface class AppDeviceApi {
  /// Gọi `GET /api/v1/devices/{id}` kèm `X-Workspace-Id` và bearer từ repository.
  /// Input
  /// Param: token — bearer thuộc phiên hiện hành.
  /// Param: workspaceId — UUID workspace đang chọn.
  /// Param: deviceId — UUID thiết bị cần đọc chi tiết.
  /// Output: `DeviceDetailSnapshot` bất biến, không chứa secret.
  Future<DeviceDetailSnapshot> getDeviceDetail(
    String token,
    String workspaceId,
    String deviceId,
  );

  /// Xin ticket single-use 30 giây từ `POST /api/v1/realtime/tickets` (body rỗng).
  /// Input
  /// Param: token — bearer thuộc phiên hiện hành.
  /// Param: workspaceId — UUID workspace đích.
  /// Output: ticket hex 64 ký tự dùng đúng một lần.
  Future<RealtimeTicketResponse> createRealtimeTicket(
    String token,
    String workspaceId,
  );
}

/// Sự kiện vòng đời từ một kết nối WebSocket đã gắn chặt `contextGeneration` và `workspaceId`.
sealed class AppRealtimeSocketEvent {
  /// Khởi tạo sự kiện gắn định danh ngữ cảnh để tầng repository lọc stale generation.
  /// Input
  /// Param: workspaceId — UUID workspace mà kết nối này thuộc về.
  /// Param: contextGeneration — thế hệ ngữ cảnh lúc mở kết nối.
  const AppRealtimeSocketEvent({
    required this.workspaceId,
    required this.contextGeneration,
  });

  final String workspaceId;
  final int contextGeneration;
}

/// Thông báo socket đã hoàn tất first-frame ticket và nhận `"AUTHENTICATED"` từ server.
final class AppRealtimeAuthenticatedEvent extends AppRealtimeSocketEvent {
  /// Tạo sự kiện đã xác thực cho đúng generation.
  const AppRealtimeAuthenticatedEvent({
    required super.workspaceId,
    required super.contextGeneration,
  });
}

/// Thông báo nhận được frame sự kiện đã parse hợp lệ từ server.
final class AppRealtimeFrameEvent extends AppRealtimeSocketEvent {
  /// Tạo sự kiện mang frame đã kiểm cấu trúc.
  /// Input
  /// Param: frame — sự kiện hợp lệ đã kiểm schema.
  const AppRealtimeFrameEvent({
    required super.workspaceId,
    required super.contextGeneration,
    required this.frame,
  });

  final RealtimeEventFrame frame;
}

/// Loại tài nguyên được phép đăng ký trên kênh WebSocket scoped (`DASHBOARD`, `DEVICE`, `COMMAND`).
enum RealtimeResourceType {
  dashboard('DASHBOARD'),
  device('DEVICE'),
  command('COMMAND'),
  execution('EXECUTION'),
  event('EVENT'),
  notification('NOTIFICATION'),
  notificationFeed('NOTIFICATION_FEED');

  /// Gắn tên wire chữ hoa bắt buộc theo hợp đồng `do_an_3-473`.
  const RealtimeResourceType(this.wireValue);

  final String wireValue;

  /// Giải mã chuỗi loại tài nguyên chữ hoa từ JSON server trả về.
  /// Input
  /// Param: raw — giá trị chuỗi `resourceType`.
  /// Output: `RealtimeResourceType` tương ứng hoặc `null` nếu không hợp lệ.
  static RealtimeResourceType? tryParse(Object? raw) => switch (raw) {
    'DASHBOARD' => RealtimeResourceType.dashboard,
    'DEVICE' => RealtimeResourceType.device,
    'COMMAND' => RealtimeResourceType.command,
    'EXECUTION' => RealtimeResourceType.execution,
    'EVENT' => RealtimeResourceType.event,
    'NOTIFICATION' => RealtimeResourceType.notification,
    'NOTIFICATION_FEED' => RealtimeResourceType.notificationFeed,
    _ => null,
  };
}

/// Tham chiếu tài nguyên bất biến dùng cho frame `subscribe` / `unsubscribe` và ACK.
final class RealtimeResourceRef {
  /// Khởi tạo cặp tài nguyên hợp lệ với UUID chuẩn hóa chữ thường.
  /// Input
  /// Param: resourceType — loại tài nguyên (`DASHBOARD`, `DEVICE`, `COMMAND`).
  /// Param: resourceId — UUID tài nguyên (sẽ chuẩn hóa chữ thường khi tạo khóa).
  const RealtimeResourceRef({
    required this.resourceType,
    required this.resourceId,
  });

  final RealtimeResourceType resourceType;
  final String resourceId;

  /// Output: khóa duy nhất dạng `<TYPE>:<uuid_lowercase>`.
  String get key => '${resourceType.wireValue}:${resourceId.toLowerCase()}';

  /// Output: map JSON sẵn sàng serialize vào mảng `resources`.
  Map<String, Object?> toJson() => <String, Object?>{
    'resourceType': resourceType.wireValue,
    'resourceId': resourceId.toLowerCase(),
  };

  @override
  bool operator ==(Object other) =>
      other is RealtimeResourceRef &&
      other.resourceType == resourceType &&
      other.resourceId.toLowerCase() == resourceId.toLowerCase();

  @override
  int get hashCode => Object.hash(resourceType, resourceId.toLowerCase());
}

const int realtimeMaxResourcesPerSocket = 64;
const int realtimeMaxFrameBytes = 8 * 1024;
final _requestIdAsciiPattern = RegExp(r'^[!-~]{1,64}$');
int _realtimeRequestCounter = 0;

/// Sinh `requestId` ASCII 1–64 byte không khoảng trắng cho mỗi frame `subscribe` / `unsubscribe`.
/// Output: chuỗi ASCII hợp lệ theo hợp đồng `do_an_3-473`.
String createRealtimeRequestId() {
  _realtimeRequestCounter = (_realtimeRequestCounter + 1) & 0x7fffffff;
  final ts = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
  return 'req_${ts}_$_realtimeRequestCounter';
}

/// Khử trùng lặp và giới hạn tối đa 64 tài nguyên UUID hợp lệ trên một kết nối WS.
/// Input
/// Param: resources — tập tham chiếu đầu vào từ state UI.
/// Output: danh sách `RealtimeResourceRef` duy nhất giữ nguyên thứ tự đầu tiên (tối đa 64).
List<RealtimeResourceRef> dedupeRealtimeResources(
  Iterable<RealtimeResourceRef> resources,
) {
  final seen = <String>{};
  final result = <RealtimeResourceRef>[];
  for (final item in resources) {
    final normalizedId = item.resourceId.trim().toLowerCase();
    if (!_strictUuid(normalizedId)) continue;
    final canonical = RealtimeResourceRef(
      resourceType: item.resourceType,
      resourceId: normalizedId,
    );
    if (!seen.add(canonical.key)) continue;
    result.add(canonical);
    if (result.length >= realtimeMaxResourcesPerSocket) break;
  }
  return List<RealtimeResourceRef>.unmodifiable(result);
}

/// Kiểm tra hai danh sách tài nguyên khớp chính xác từng phần tử và thứ tự trong `subscribe.ack` / `unsubscribe.ack`.
/// Input
/// Param: expected — mảng đã gửi từ client.
/// Param: actual — mảng server trả lại trong frame ACK.
/// Output: `true` khi độ dài và từng vị trí đều trùng khớp.
bool haveSameOrderedResources(
  List<RealtimeResourceRef> expected,
  List<RealtimeResourceRef> actual,
) {
  if (expected.length != actual.length) return false;
  for (var i = 0; i < expected.length; i++) {
    if (expected[i] != actual[i]) return false;
  }
  return true;
}

/// Đóng gói frame JSON `subscribe` hoặc `unsubscribe` hợp lệ (1–64 resource, `requestId` 1–64 ASCII, <= 8 KiB).
/// Input
/// Param: action — `'subscribe'` hoặc `'unsubscribe'`.
/// Param: requestId — định danh yêu cầu ASCII không khoảng trắng.
/// Param: resources — danh sách tài nguyên duy nhất cần gửi.
/// Output: chuỗi JSON text frame hợp lệ.
/// Errors: `FormatException('PROTOCOL_ERROR')` nếu vượt giới hạn hoặc sai định dạng.
String buildRealtimeSubscriptionFrame({
  required String action,
  required String requestId,
  required List<RealtimeResourceRef> resources,
}) {
  if ((action != 'subscribe' && action != 'unsubscribe') ||
      !_requestIdAsciiPattern.hasMatch(requestId) ||
      resources.isEmpty ||
      resources.length > realtimeMaxResourcesPerSocket) {
    throw const FormatException('PROTOCOL_ERROR');
  }
  final canonical = dedupeRealtimeResources(resources);
  if (canonical.length != resources.length) {
    throw const FormatException('PROTOCOL_ERROR');
  }
  final encoded = jsonEncode(<String, Object?>{
    'type': action,
    'requestId': requestId,
    'resources': canonical.map((r) => r.toJson()).toList(),
  });
  if (utf8.encode(encoded).length > realtimeMaxFrameBytes) {
    throw const FormatException('PROTOCOL_ERROR');
  }
  return encoded;
}

/// Phân biệt loại frame điều khiển từ WS server (`subscribe.ack`, `unsubscribe.ack`, `error`).
enum RealtimeControlKind { subscribeAck, unsubscribeAck, error }

/// Thông báo điều khiển (`subscribe.ack`, `unsubscribe.ack` hoặc `error` từ chối atomic).
final class AppRealtimeControlEvent extends AppRealtimeSocketEvent {
  /// Tạo sự kiện điều khiển gắn `workspaceId` và `contextGeneration`.
  /// Input
  /// Param: kind — loại frame điều khiển.
  /// Param: requestId — ID yêu cầu client hoặc `null` nếu frame lỗi cú pháp.
  /// Param: resources — danh sách tài nguyên được ACK (rỗng khi `error`).
  /// Param: errorCode — mã lỗi khi `kind == error` (`RESOURCE_NOT_FOUND` | `INVALID_SUBSCRIPTION`).
  const AppRealtimeControlEvent({
    required super.workspaceId,
    required super.contextGeneration,
    required this.kind,
    required this.requestId,
    this.resources = const [],
    this.errorCode,
  });

  final RealtimeControlKind kind;
  final String? requestId;
  final List<RealtimeResourceRef> resources;
  final String? errorCode;

  /// Giải mã frame điều khiển nếu JSON thuộc nhóm ACK hoặc error; ngược lại trả `null`.
  /// Input
  /// Param: raw — object JSON đã decode từ text frame WS.
  /// Param: workspaceId — UUID workspace của kết nối hiện tại.
  /// Param: contextGeneration — `contextGeneration` hiện hành.
  /// Output: `AppRealtimeControlEvent` hợp lệ hoặc `null` nếu là event envelope thông thường.
  static AppRealtimeControlEvent? tryFromJson(
    Object? raw, {
    required String workspaceId,
    required int contextGeneration,
  }) {
    if (raw is! Map<String, dynamic>) return null;
    final type = raw['type'];
    if (type == 'subscribe.ack' || type == 'unsubscribe.ack') {
      final requestId = raw['requestId'];
      final rawResources = raw['resources'];
      if (requestId is! String ||
          !_requestIdAsciiPattern.hasMatch(requestId) ||
          rawResources is! List ||
          rawResources.isEmpty ||
          rawResources.length > realtimeMaxResourcesPerSocket) {
        return null;
      }
      final parsed = <RealtimeResourceRef>[];
      for (final item in rawResources) {
        if (item is! Map<String, dynamic>) return null;
        final resType = RealtimeResourceType.tryParse(item['resourceType']);
        final resId = item['resourceId'];
        if (resType == null || !_strictUuid(resId)) return null;
        parsed.add(
          RealtimeResourceRef(
            resourceType: resType,
            resourceId: (resId as String).toLowerCase(),
          ),
        );
      }
      return AppRealtimeControlEvent(
        workspaceId: workspaceId,
        contextGeneration: contextGeneration,
        kind: type == 'subscribe.ack'
            ? RealtimeControlKind.subscribeAck
            : RealtimeControlKind.unsubscribeAck,
        requestId: requestId,
        resources: List<RealtimeResourceRef>.unmodifiable(parsed),
      );
    }
    if (type == 'error') {
      final rawReqId = raw['requestId'];
      final code = raw['code'];
      final String? requestId =
          rawReqId is String && _requestIdAsciiPattern.hasMatch(rawReqId)
          ? rawReqId
          : null;
      if ((rawReqId != null && requestId == null) ||
          code is! String ||
          code.isEmpty) {
        return null;
      }
      return AppRealtimeControlEvent(
        workspaceId: workspaceId,
        contextGeneration: contextGeneration,
        kind: RealtimeControlKind.error,
        requestId: requestId,
        errorCode: code,
      );
    }
    return null;
  }
}

/// Tập payload invalidation đã chuẩn hóa ngoài `device.presence.changed` (`config.updated`, `device.updated`, `command.updated`, `telemetry.stored`).
sealed class RealtimeInvalidationMessage {
  /// Thông tin envelope chung của mọi invalidation WS theo hợp đồng `do_an_3-473`.
  const RealtimeInvalidationMessage({
    required this.eventId,
    required this.workspaceId,
    required this.resourceId,
    required this.occurredAt,
  });

  final String eventId;
  final String workspaceId;
  final String resourceId;
  final DateTime occurredAt;

  /// Giải mã các loại invalidation mới ngoài `device.presence.changed`.
  /// Input
  /// Param: raw — object JSON frame đã parse.
  /// Output: `RealtimeInvalidationMessage` hoặc `null` nếu type không thuộc nhóm hỗ trợ.
  /// Errors: `FormatException('PROTOCOL_ERROR')` khi cùng type nhưng sai schema wire.
  static RealtimeInvalidationMessage? tryParseOther(Map<String, dynamic> raw) {
    final type = raw['type'];
    final privateResource = switch (type) {
      'execution.updated' => RealtimeResourceType.execution,
      'event.updated' => RealtimeResourceType.event,
      'notification.created' ||
      'notification.updated' => RealtimeResourceType.notification,
      _ => null,
    };
    if (privateResource == null &&
        type != 'config.updated' &&
        type != 'device.updated' &&
        type != 'command.updated' &&
        type != 'telemetry.stored') {
      return null;
    }
    final eventId = raw['eventId'];
    final workspaceId = raw['workspaceId'];
    final resourceId = raw['resourceId'];
    final data = raw['data'];
    if (!_strictUuid(eventId) ||
        !_strictUuid(workspaceId) ||
        !_strictUuid(resourceId) ||
        data is! Map<String, dynamic>) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    final occurredAt = _parseStrictUtc(raw['occurredAt']);
    final evId = (eventId as String).toLowerCase();
    final wsId = (workspaceId as String).toLowerCase();
    final resId = (resourceId as String).toLowerCase();

    if (type == 'telemetry.stored') {
      // telemetry.stored bắt buộc revision=null và data={}, chỉ khử trùng bằng eventId.
      if (raw['revision'] != null || data.isNotEmpty) {
        throw const FormatException('PROTOCOL_ERROR');
      }
      return RealtimeTelemetryStoredMessage(
        eventId: evId,
        workspaceId: wsId,
        resourceId: resId,
        occurredAt: occurredAt,
      );
    }

    final revision = raw['revision'];
    if (revision is! int || revision < 1) {
      throw const FormatException('PROTOCOL_ERROR');
    }

    if (privateResource != null) {
      // Payload chỉ dùng để kiểm tra frame; GET scoped mới cung cấp dữ liệu cho UI.
      final valid = switch (type) {
        'execution.updated' => data.length == 1 && _strictUuid(data['ruleId']),
        'event.updated' =>
          data.length == 1 &&
              const {
                'OPEN',
                'ACKNOWLEDGED',
                'RESOLVED',
              }.contains(data['state']),
        'notification.created' =>
          revision == 1 &&
              data.length == 4 &&
              data['schemaVersion'] == 1 &&
              data['kind'] == 'EVENT' &&
              data['notificationId'] == resId &&
              _strictUuid(data['eventId']),
        'notification.updated' =>
          revision == 2 &&
              data.length == 7 &&
              data['schemaVersion'] == 1 &&
              data['revision'] == 2 &&
              data['notificationId'] == resId &&
              (data['kind'] == 'EVENT' && _strictUuid(data['eventId']) ||
                  data['kind'] == 'PUSH_TEST' &&
                      data.containsKey('eventId') &&
                      data['eventId'] == null),
        _ => false,
      };
      if (!valid) throw const FormatException('PROTOCOL_ERROR');
      if (type == 'notification.updated') {
        _parseStrictUtc(data['readAt']);
        _parseStrictUtc(data['updatedAt']);
      }
      return RealtimePrivateInvalidationMessage(
        eventId: evId,
        workspaceId: wsId,
        resourceId: resId,
        occurredAt: occurredAt,
        resourceType: privateResource,
        revision: revision,
      );
    }

    if (type == 'config.updated') {
      final resourceType = data['resourceType'];
      final changeKind = data['changeKind'];
      if (resourceType != 'DASHBOARD' ||
          (changeKind != 'UPDATED' && changeKind != 'DELETED')) {
        throw const FormatException('PROTOCOL_ERROR');
      }
      return RealtimeDashboardConfigUpdatedMessage(
        eventId: evId,
        workspaceId: wsId,
        resourceId: resId,
        revision: revision,
        occurredAt: occurredAt,
        changeKind: changeKind as String,
      );
    }

    if (type == 'device.updated') {
      final resourceType = data['resourceType'];
      final changeKind = data['changeKind'];
      final changedFields = data['changedFields'];
      if (resourceType != 'DEVICE' ||
          changeKind != 'UPDATED' ||
          changedFields is! List ||
          changedFields.any(
            (f) => f is! String || !const {'name', 'room', 'tags'}.contains(f),
          )) {
        throw const FormatException('PROTOCOL_ERROR');
      }
      return RealtimeDeviceUpdatedMessage(
        eventId: evId,
        workspaceId: wsId,
        resourceId: resId,
        revision: revision,
        occurredAt: occurredAt,
        changedFields: List<String>.unmodifiable(changedFields.cast<String>()),
      );
    }

    final deviceId = data['deviceId'];
    if (!_strictUuid(deviceId)) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    return RealtimeCommandUpdatedMessage(
      eventId: evId,
      workspaceId: wsId,
      resourceId: resId,
      revision: revision,
      occurredAt: occurredAt,
      deviceId: (deviceId as String).toLowerCase(),
      rawPayload: Map<String, Object?>.unmodifiable(raw),
    );
  }
}

/// Tín hiệu thay đổi đã commit cho tài nguyên riêng của Batch 2B.
final class RealtimePrivateInvalidationMessage
    extends RealtimeInvalidationMessage {
  /// Giữ định danh và revision cần cho việc làm mới GET theo scope.
  const RealtimePrivateInvalidationMessage({
    required super.eventId,
    required super.workspaceId,
    required super.resourceId,
    required super.occurredAt,
    required this.resourceType,
    required this.revision,
  });

  final RealtimeResourceType resourceType;
  final int revision;
}

/// Sự kiện `config.updated` của dashboard (`UPDATED` hoặc `DELETED` kèm revision dương).
final class RealtimeDashboardConfigUpdatedMessage
    extends RealtimeInvalidationMessage {
  /// Tạo bản ghi `config.updated` cho dashboard.
  const RealtimeDashboardConfigUpdatedMessage({
    required super.eventId,
    required super.workspaceId,
    required super.resourceId,
    required this.revision,
    required super.occurredAt,
    required this.changeKind,
  });

  final int revision;
  final String changeKind;
}

/// Sự kiện `device.updated` báo thay đổi metadata `name`/`room`/`tags` kèm revision dương.
final class RealtimeDeviceUpdatedMessage extends RealtimeInvalidationMessage {
  /// Tạo bản ghi `device.updated` cho thiết bị.
  const RealtimeDeviceUpdatedMessage({
    required super.eventId,
    required super.workspaceId,
    required super.resourceId,
    required this.revision,
    required super.occurredAt,
    required this.changedFields,
  });

  final int revision;
  final List<String> changedFields;
}

/// Sự kiện `command.updated` mang `commandId` (`resourceId`), revision dương và `data.deviceId`.
final class RealtimeCommandUpdatedMessage extends RealtimeInvalidationMessage {
  /// Tạo bản ghi `command.updated` giữ nguyên payload gốc để repository refetch an toàn.
  const RealtimeCommandUpdatedMessage({
    required super.eventId,
    required super.workspaceId,
    required super.resourceId,
    required this.revision,
    required super.occurredAt,
    required this.deviceId,
    required this.rawPayload,
  });

  final int revision;
  final String deviceId;
  final Map<String, Object?> rawPayload;
}

/// Sự kiện `telemetry.stored` không có revision (`revision: null`, `data: {}`), chỉ dedupe theo `eventId`.
final class RealtimeTelemetryStoredMessage extends RealtimeInvalidationMessage {
  /// Tạo bản ghi `telemetry.stored` gắn với `deviceId` (`resourceId`).
  const RealtimeTelemetryStoredMessage({
    required super.eventId,
    required super.workspaceId,
    required super.resourceId,
    required super.occurredAt,
  });
}

/// Thông báo sự kiện invalidation ngoài `device.presence.changed` qua stream của socket handle.
final class AppRealtimeInvalidationEvent extends AppRealtimeSocketEvent {
  /// Gắn bản ghi invalidation đã kiểm workspace/schema vào stream sự kiện của socket.
  const AppRealtimeInvalidationEvent({
    required super.workspaceId,
    required super.contextGeneration,
    required this.message,
  });

  final RealtimeInvalidationMessage message;
}

/// Thông báo socket đã đóng hoặc xác thực thất bại.
final class AppRealtimeClosedEvent extends AppRealtimeSocketEvent {
  /// Tạo sự kiện đóng kết nối.
  /// Input
  /// Param: failed — true nếu đóng bất thường, lỗi transport hoặc đóng do chính sách (`1008`).
  /// Param: closeCode — mã đóng WebSocket do peer gửi (ví dụ `1008` policy violation) nếu có.
  const AppRealtimeClosedEvent({
    required super.workspaceId,
    required super.contextGeneration,
    required this.failed,
    this.closeCode,
  });

  final bool failed;
  final int? closeCode;

  /// Output: true khi máy chủ đóng socket với mã chính sách/thu hồi phiên `1008`.
  bool get isPolicyClose => closeCode == 1008;
}

/// Handle điều khiển một kết nối WebSocket duy nhất; đóng là idempotent.
abstract interface class AppRealtimeHandle {
  /// Output: stream sự kiện thuộc đúng kết nối này.
  Stream<AppRealtimeSocketEvent> get events;

  /// Đóng kết nối WebSocket ngay lập tức khi đổi workspace, suspend hoặc logout.
  Future<void> close();
}

/// Mở rộng `AppRealtimeHandle` cho phép gửi TEXT frame (`subscribe` / `unsubscribe`) sau `"AUTHENTICATED"`.
abstract interface class SubscribableRealtimeHandle
    implements AppRealtimeHandle {
  /// Gửi một frame TEXT (JSON subscribe/unsubscribe) qua kết nối WebSocket hiện đang mở.
  /// Input
  /// Param: textFrame — chuỗi JSON đã đóng gói qua `buildRealtimeSubscriptionFrame`.
  void sendText(String textFrame);
}

/// Client trừu tượng mở kết nối WebSocket qua first-frame ticket mà không đưa ticket vào URL.
abstract interface class AppDeviceRealtimeClient {
  /// Mở kết nối `wss://.../api/v1/realtime` và gửi `ticket` ở text frame đầu tiên.
  /// Input
  /// Param: ticket — ticket 64 hex từ `POST /api/v1/realtime/tickets`.
  /// Param: workspaceId — UUID workspace đích gắn với kết nối.
  /// Param: contextGeneration — `contextGeneration` hiện hành để chặn callback muộn.
  /// Output: handle quản lý vòng đời socket và stream sự kiện.
  AppRealtimeHandle connect({
    required String ticket,
    required String workspaceId,
    required int contextGeneration,
  });
}

/// Cài đặt WebSocket thật dùng chung `HttpClient` TLS factory (`AUTH_LAB_CA_CERT` / SDK roots).
final class WebSocketDeviceRealtimeClient implements AppDeviceRealtimeClient {
  /// Khởi tạo client với HTTPS origin cố định và factory TLS dùng chung với `HttpAppAuthApi`.
  /// Input
  /// Param: baseUri — HTTPS origin-only đã được kiểm ở bootstrap.
  /// Param: createClient — factory tạo `HttpClient` riêng mỗi lần nâng cấp WebSocket.
  /// Param: handshakeTimeout — thời gian tối đa chờ upgrade + `"AUTHENTICATED"` (mặc định 5 giây).
  WebSocketDeviceRealtimeClient(
    Uri baseUri, {
    HttpClient Function()? createClient,
    Duration handshakeTimeout = const Duration(seconds: 5),
  }) : _wsUri = _buildWsUri(baseUri),
       _createClient = createClient ?? HttpClient.new,
       _handshakeTimeout = handshakeTimeout;

  final Uri _wsUri;
  final HttpClient Function() _createClient;
  final Duration _handshakeTimeout;

  /// Xây dựng URI `wss://.../api/v1/realtime` sạch, không query hoặc fragment để không lộ ticket.
  /// Input
  /// Param: baseUri — HTTPS origin đã xác thực ở startup.
  /// Output: URI WebSocket thuần path `/api/v1/realtime` kèm effective port (mặc định 443 nếu bỏ trống).
  static Uri _buildWsUri(Uri baseUri) {
    final effectivePort = baseUri.hasPort ? baseUri.port : 443;
    if (baseUri.scheme != 'https' ||
        !baseUri.hasAuthority ||
        baseUri.host.isEmpty ||
        baseUri.userInfo.isNotEmpty ||
        baseUri.hasQuery ||
        baseUri.hasFragment ||
        (baseUri.path.isNotEmpty && baseUri.path != '/') ||
        effectivePort < 1 ||
        effectivePort > 65535) {
      throw ArgumentError('INVALID_AUTH_API_ORIGIN');
    }
    // Đặt port tường minh vào URI wss vì Uri Dart trả port=0 cho scheme wss khi không ghi port.
    return baseUri.replace(
      scheme: 'wss',
      port: effectivePort,
      path: '/api/v1/realtime',
      query: null,
      fragment: null,
    );
  }

  /// Mở socket mới với TLS context riêng và giao thức first-frame ticket.
  /// Input
  /// Param: ticket — capability 64 hex giữ trong RAM.
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: contextGeneration — thế hệ ngữ cảnh lúc khởi tạo kết nối.
  /// Output: `_ManagedWebSocketHandle` tự động đóng nếu quá hạn handshake hoặc bị thu hồi.
  @override
  AppRealtimeHandle connect({
    required String ticket,
    required String workspaceId,
    required int contextGeneration,
  }) => _ManagedWebSocketHandle(
    wsUri: _wsUri,
    createClient: _createClient,
    handshakeTimeout: _handshakeTimeout,
    ticket: ticket,
    workspaceId: workspaceId,
    contextGeneration: contextGeneration,
  );
}

/// Quản lý vòng đời bất đồng bộ của một WebSocket thật, bảo đảm đóng sạch và không rò ticket.
final class _ManagedWebSocketHandle implements SubscribableRealtimeHandle {
  /// Bắt đầu nâng cấp và gửi ticket trong frame đầu tiên mà không ghi log ticket.
  _ManagedWebSocketHandle({
    required Uri wsUri,
    required HttpClient Function() createClient,
    required Duration handshakeTimeout,
    required String ticket,
    required this.workspaceId,
    required this.contextGeneration,
  }) {
    unawaited(_run(wsUri, createClient, handshakeTimeout, ticket));
  }

  final String workspaceId;
  final int contextGeneration;
  final _controller = StreamController<AppRealtimeSocketEvent>.broadcast();
  HttpClient? _client;
  WebSocket? _socket;
  StreamSubscription<dynamic>? _subscription;
  Timer? _authTimer;
  bool _closed = false;
  bool _authenticated = false;

  /// Output: stream sự kiện đã gắn đúng `workspaceId` và `contextGeneration`.
  @override
  Stream<AppRealtimeSocketEvent> get events => _controller.stream;

  /// Gửi frame JSON subscribe/unsubscribe sau khi đã xác thực; bỏ qua an toàn nếu socket đã đóng.
  @override
  void sendText(String textFrame) {
    if (_closed || !_authenticated) return;
    _socket?.add(textFrame);
  }

  /// Thực hiện upgrade TLS, gửi frame ticket đầu tiên và lắng nghe `AUTHENTICATED` + frame tiếp theo.
  /// Input
  /// Param: wsUri — đường dẫn `wss://.../api/v1/realtime`.
  /// Param: createClient — factory tạo `HttpClient` tách biệt khỏi pool mặc định.
  /// Param: handshakeTimeout — ngân sách tối đa chờ `"AUTHENTICATED"`.
  /// Param: ticket — chuỗi 64 hex gửi đúng một lần ở frame đầu.
  Future<void> _run(
    Uri wsUri,
    HttpClient Function() createClient,
    Duration handshakeTimeout,
    String ticket,
  ) async {
    try {
      if (_closed) return;
      final client = createClient();
      // Tắt proxy mặc định giống HTTP adapter để không rò ticket/handshake qua biến môi trường.
      client.findProxy = null;
      client.connectionTimeout = handshakeTimeout;
      _client = client;

      // Bọc HttpClient để tắt redirect trong quá trình nâng cấp WebSocket, giữ ticket tại origin gốc.
      final guardedClient = _NoRedirectHttpClient(
        inner: client,
        expectedWsUri: wsUri,
      );

      final socket = await WebSocket.connect(
        wsUri.toString(),
        customClient: guardedClient,
      ).timeout(handshakeTimeout);
      if (_closed) {
        await socket.close();
        client.close(force: true);
        return;
      }
      _socket = socket;

      // Đặt timer chặn trường hợp server im lặng quá 5s mà không trả `AUTHENTICATED`.
      _authTimer = Timer(
        handshakeTimeout,

        /// Đóng socket khi quá thời hạn chờ `"AUTHENTICATED"` từ server.
        () {
          if (!_authenticated && !_closed) {
            unawaited(_terminate(failed: true));
          }
        },
      );

      _subscription = socket.listen(
        _onMessage,

        /// Đánh dấu kết nối lỗi khi luồng WebSocket phát ngoại lệ transport.
        /// Input
        /// Param: error — lỗi từ luồng socket, không ghi ra UI.
        onError: (Object error) => unawaited(_terminate(failed: true)),

        /// Chuyển trạng thái sang đóng/lỗi và giữ nguyên mã đóng khi phía server ngắt kết nối.
        onDone: () {
          final code = socket.closeCode;
          unawaited(
            _terminate(
              // PR29-005: Sau AUTHENTICATED, mã đóng 1008 từ provider vẫn là đóng lỗi/chính sách.
              failed: !_authenticated || code == 1008,
              closeCode: code,
            ),
          );
        },
        cancelOnError: true,
      );

      // Giao thức bắt buộc: frame text đầu tiên là ticket thô 64 hex, không gửi trước hoặc qua URL.
      socket.add(ticket);
    } catch (_) {
      await _terminate(failed: true);
    }
  }

  /// Xử lý từng frame đến sau khi kiểm tra socket chưa bị đóng bởi switch/logout.
  /// Input
  /// Param: message — dữ liệu frame text/binary từ WebSocket.
  void _onMessage(dynamic message) {
    if (_closed || _controller.isClosed) return;
    if (message is! String) {
      unawaited(_terminate(failed: true));
      return;
    }
    if (!_authenticated) {
      if (message == 'AUTHENTICATED') {
        _authenticated = true;
        _authTimer?.cancel();
        _authTimer = null;
        _controller.add(
          AppRealtimeAuthenticatedEvent(
            workspaceId: workspaceId,
            contextGeneration: contextGeneration,
          ),
        );
      } else {
        // Không chấp nhận bất kỳ frame dữ liệu nào trước `"AUTHENTICATED"`.
        unawaited(_terminate(failed: true));
      }
      return;
    }

    try {
      final decoded = jsonDecode(message);
      final control = AppRealtimeControlEvent.tryFromJson(
        decoded,
        workspaceId: workspaceId,
        contextGeneration: contextGeneration,
      );
      if (control != null) {
        _controller.add(control);
        return;
      }

      if (decoded is Map<String, dynamic>) {
        final other = RealtimeInvalidationMessage.tryParseOther(decoded);
        if (other != null) {
          if (other.workspaceId.toLowerCase() != workspaceId.toLowerCase()) {
            return;
          }
          _controller.add(
            AppRealtimeInvalidationEvent(
              workspaceId: workspaceId,
              contextGeneration: contextGeneration,
              message: other,
            ),
          );
          return;
        }
      }

      final frame = RealtimeEventFrame.fromJson(decoded);
      // Bỏ qua ngay frame không thuộc workspace đã bind với kết nối này.
      if (frame.workspaceId.toLowerCase() != workspaceId.toLowerCase()) {
        return;
      }
      _controller.add(
        AppRealtimeFrameEvent(
          workspaceId: workspaceId,
          contextGeneration: contextGeneration,
          frame: frame,
        ),
      );
    } on FormatException {
      // Bỏ qua frame không đúng contract mà không làm sập app.
    }
  }

  /// Đóng socket an toàn theo yêu cầu đổi workspace/suspend/logout.
  @override
  Future<void> close() => _terminate(failed: false);

  /// Giải phóng timer, subscription, socket và stream controller đúng một lần.
  /// Input
  /// Param: failed — true nếu kết nối lỗi hoặc server đóng trước/sau xác thực bất thường.
  /// Param: closeCode — mã đóng WebSocket thu được từ peer trước khi đóng cục bộ (nếu có).
  Future<void> _terminate({required bool failed, int? closeCode}) async {
    if (_closed) return;
    _closed = true;
    _authTimer?.cancel();
    _authTimer = null;
    // Gọi cancel trực tiếp trên trường _subscription để thỏa rule tĩnh cancel_subscriptions.
    await _subscription?.cancel();
    _subscription = null;
    final socket = _socket;
    _socket = null;
    final observedCloseCode = closeCode ?? socket?.closeCode;
    try {
      await socket?.close();
    } catch (_) {
      // Bỏ qua lỗi transport khi đóng socket đã ngắt.
    }
    final client = _client;
    _client = null;
    client?.close(force: true);
    if (!_controller.isClosed) {
      _controller.add(
        AppRealtimeClosedEvent(
          workspaceId: workspaceId,
          contextGeneration: contextGeneration,
          failed: failed,
          closeCode: observedCloseCode,
        ),
      );
      await _controller.close();
    }
  }
}

/// Wrapper quanh `HttpClient` để khóa nâng cấp WebSocket tại origin gốc và cấm mọi HTTP redirect.
final class _NoRedirectHttpClient implements HttpClient {
  /// Tạo lớp bảo vệ `HttpClient` cho quá trình nâng cấp WebSocket realtime.
  /// Input
  /// Param: inner — `HttpClient` nền do factory cung cấp.
  /// Param: expectedWsUri — URI `wss://.../api/v1/realtime` gốc đã xác thực.
  _NoRedirectHttpClient({required HttpClient inner, required Uri expectedWsUri})
    : _inner = inner,
      _expectedWsUri = expectedWsUri;

  final HttpClient _inner;
  final Uri _expectedWsUri;

  /// Trả về effective port của URI `https`/`wss` (443 khi bỏ trống port, giữ nguyên `:0` nếu tường minh).
  /// Input
  /// Param: uri — URI cần lấy cổng hiệu lực.
  /// Output: số cổng nguyên dương hoặc `0` nếu truyền `:0` tường minh.
  int _effectivePort(Uri uri) =>
      !uri.hasPort && (uri.scheme == 'https' || uri.scheme == 'wss')
      ? 443
      : uri.port;

  /// Kiểm tra URI mở kết nối vẫn đúng origin/path `wss`/`https` ban đầu.
  /// Input
  /// Param: uri — URI `HttpClient` chuẩn bị gọi.
  /// Errors: StateError nếu phát hiện đổi origin, cổng, query, userInfo hoặc path bất thường.
  void _assertSameOriginUri(Uri uri) {
    final schemeValid =
        (uri.scheme == 'https' && _expectedWsUri.scheme == 'wss') ||
        uri.scheme == _expectedWsUri.scheme;
    if (!schemeValid ||
        uri.host != _expectedWsUri.host ||
        _effectivePort(uri) != _effectivePort(_expectedWsUri) ||
        uri.path != _expectedWsUri.path ||
        uri.userInfo.isNotEmpty ||
        uri.query.isNotEmpty ||
        uri.fragment.isNotEmpty) {
      throw StateError('REDIRECT_OR_CROSS_ORIGIN_REJECTED');
    }
  }

  /// Cưỡng bức tắt redirect trên request nâng cấp WebSocket trước khi gửi header.
  /// Input
  /// Param: request — `HttpClientRequest` vừa tạo từ client nền.
  /// Output: chính `request` đã đặt `followRedirects = false` và `maxRedirects = 0`.
  HttpClientRequest _hardenRequest(HttpClientRequest request) {
    request.followRedirects = false;
    request.maxRedirects = 0;
    return request;
  }

  @override
  bool get autoUncompress => _inner.autoUncompress;

  @override
  set autoUncompress(bool value) => _inner.autoUncompress = value;

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;

  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;

  @override
  Duration get idleTimeout => _inner.idleTimeout;

  @override
  set idleTimeout(Duration value) => _inner.idleTimeout = value;

  @override
  int? get maxConnectionsPerHost => _inner.maxConnectionsPerHost;

  @override
  set maxConnectionsPerHost(int? value) => _inner.maxConnectionsPerHost = value;

  @override
  String? get userAgent => _inner.userAgent;

  @override
  set userAgent(String? value) => _inner.userAgent = value;

  @override
  set authenticate(
    Future<bool> Function(Uri url, String scheme, String? realm)? f,
  ) => _inner.authenticate = f;

  @override
  set authenticateProxy(
    Future<bool> Function(String host, int port, String scheme, String? realm)?
    f,
  ) => _inner.authenticateProxy = f;

  @override
  set badCertificateCallback(
    bool Function(X509Certificate cert, String host, int port)? callback,
  ) => _inner.badCertificateCallback = callback;

  @override
  set connectionFactory(
    Future<ConnectionTask<Socket>> Function(
      Uri url,
      String? proxyHost,
      int? proxyPort,
    )?
    f,
  ) => _inner.connectionFactory = f;

  @override
  set findProxy(String Function(Uri url)? f) => _inner.findProxy = f;

  @override
  set keyLog(void Function(String line)? callback) => _inner.keyLog = callback;

  @override
  void addCredentials(
    Uri url,
    String realm,
    HttpClientCredentials credentials,
  ) => _inner.addCredentials(url, realm, credentials);

  @override
  void addProxyCredentials(
    String host,
    int port,
    String realm,
    HttpClientCredentials credentials,
  ) => _inner.addProxyCredentials(host, port, realm, credentials);

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  Future<HttpClientRequest> open(
    String method,
    String host,
    int port,
    String path,
  ) {
    if (method.toUpperCase() != 'GET') {
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');
    }
    final candidate = Uri(scheme: 'https', host: host, port: port, path: path);
    _assertSameOriginUri(candidate);
    return _inner.open(method, host, port, path).then(_hardenRequest);
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    if (method.toUpperCase() != 'GET') {
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');
    }
    _assertSameOriginUri(url);
    return _inner.openUrl(method, url).then(_hardenRequest);
  }

  @override
  Future<HttpClientRequest> get(String host, int port, String path) =>
      open('GET', host, port, path);

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);

  @override
  Future<HttpClientRequest> post(String host, int port, String path) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> postUrl(Uri url) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> put(String host, int port, String path) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> putUrl(Uri url) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> delete(String host, int port, String path) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> deleteUrl(Uri url) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> patch(String host, int port, String path) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> patchUrl(Uri url) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> head(String host, int port, String path) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> headUrl(Uri url) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');
}

final _ticketHexPattern = RegExp(r'^[0-9a-f]{64}$');
final _utcPattern = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d+)?Z$',
);

/// Kiểm tra UUID 36 ký tự chuẩn hợp đồng và không chứa ký tự xuống dòng.
/// Input
/// Param: value — giá trị chưa đáng tin.
/// Output: true khi hợp lệ.
bool _strictUuid(Object? value) =>
    value is String &&
    value.length == 36 &&
    !value.contains('\n') &&
    !value.contains('\r') &&
    isUuid(value);

/// Parse timestamp UTC kết thúc bằng `Z` và kiểm lịch chặt.
/// Input
/// Param: value — chuỗi timestamp từ frame JSON.
/// Output: `DateTime` UTC.
/// Errors: FormatException cố định nếu sai định dạng.
DateTime _parseStrictUtc(Object? value) {
  if (value is! String) throw const FormatException('PROTOCOL_ERROR');
  final match = _utcPattern.firstMatch(value);
  if (match == null || match.end != value.length) {
    throw const FormatException('PROTOCOL_ERROR');
  }
  final year = int.parse(match[1]!);
  final month = int.parse(match[2]!);
  final day = int.parse(match[3]!);
  if (month < 1 ||
      month > 12 ||
      day < 1 ||
      day > DateTime.utc(year, month + 1, 0).day ||
      int.parse(match[4]!) > 23 ||
      int.parse(match[5]!) > 59 ||
      int.parse(match[6]!) > 59) {
    throw const FormatException('PROTOCOL_ERROR');
  }
  final parsed = DateTime.tryParse(value);
  if (parsed == null) throw const FormatException('PROTOCOL_ERROR');
  return parsed.toUtc();
}
