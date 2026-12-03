import '../../../core/validation/uuid_validation.dart';

/// Ngưỡng 15 giây đánh dấu dữ liệu snapshot quá cũ theo đặc tả FEAT-TN-010 mục 8.5.
const Duration deviceSnapshotStaleThreshold = Duration(seconds: 15);

/// Vòng đời quản trị của thiết bị trong workspace hiện hành.
enum DeviceLifecycle {
  registered,
  active,
  suspended,
  archived;

  /// Chuyển chuỗi enum wire thành giá trị Dart cố định, không chấp nhận giá trị ngoài schema.
  /// Input
  /// Param: value — giá trị chuỗi thô từ payload JSON chưa đáng tin.
  /// Output: enum DeviceLifecycle tương ứng.
  /// Errors: FormatException cố định khi thiếu hoặc sai enum hợp đồng.
  static DeviceLifecycle fromWire(Object? value) => switch (value) {
    'REGISTERED' => DeviceLifecycle.registered,
    'ACTIVE' => DeviceLifecycle.active,
    'SUSPENDED' => DeviceLifecycle.suspended,
    'ARCHIVED' => DeviceLifecycle.archived,
    _ => throw const FormatException('PROTOCOL_ERROR'),
  };

  /// Output: nhãn tiếng Việt mô tả đúng trạng thái vòng đời cho người dùng.
  String get label => switch (this) {
    registered => 'Đã đăng ký',
    active => 'Đang hoạt động',
    suspended => 'Tạm ngưng',
    archived => 'Đã lưu trữ',
  };
}

/// Trạng thái kết nối vật lý do backend xác định; `UNKNOWN` không bao giờ là `ONLINE`.
enum DeviceConnectivity {
  unknown,
  online,
  offline;

  /// Parse trạng thái kết nối theo đúng danh sách enum của hợp đồng v1.
  /// Input
  /// Param: value — giá trị chuỗi từ JSON.
  /// Output: enum DeviceConnectivity hợp lệ.
  /// Errors: FormatException cố định khi sai kiểu hoặc ngoài tập cho phép.
  static DeviceConnectivity fromWire(Object? value) => switch (value) {
    'UNKNOWN' => DeviceConnectivity.unknown,
    'ONLINE' => DeviceConnectivity.online,
    'OFFLINE' => DeviceConnectivity.offline,
    _ => throw const FormatException('PROTOCOL_ERROR'),
  };

  /// Output: nhãn tiếng Việt tách biệt rõ `UNKNOWN`, `ONLINE` và `OFFLINE`.
  String get label => switch (this) {
    unknown => 'Chưa xác định',
    online => 'Trực tuyến',
    offline => 'Ngoại tuyến',
  };
}

/// Trạng thái credential của thiết bị; DTO không bao giờ chứa secret hay username/password MQTT.
enum DeviceCredentialStatus {
  provisioning,
  active,
  revocationPending,
  revoked;

  /// Parse trạng thái credential thiết bị từ wire JSON.
  /// Input
  /// Param: value — giá trị chuỗi trong DTO.
  /// Output: enum DeviceCredentialStatus tương ứng.
  /// Errors: FormatException cố định nếu sai định dạng.
  static DeviceCredentialStatus fromWire(Object? value) => switch (value) {
    'PROVISIONING' => DeviceCredentialStatus.provisioning,
    'ACTIVE' => DeviceCredentialStatus.active,
    'REVOCATION_PENDING' => DeviceCredentialStatus.revocationPending,
    'REVOKED' => DeviceCredentialStatus.revoked,
    _ => throw const FormatException('PROTOCOL_ERROR'),
  };

  /// Output: nhãn tiếng Việt hiển thị trạng thái cấp phát thông tin xác thực.
  String get label => switch (this) {
    provisioning => 'Đang cấp phát',
    active => 'Đang hiệu lực',
    revocationPending => 'Đang chờ thu hồi',
    revoked => 'Đã thu hồi',
  };
}

/// Trạng thái bảo trì thiết bị; `OTA` khóa toàn bộ điều khiển trên UI theo FEAT-TN-010.
enum DeviceMaintenance {
  none,
  ota;

  /// Parse cờ bảo trì của thiết bị từ JSON contract.
  /// Input
  /// Param: value — chuỗi `NONE` hoặc `OTA`.
  /// Output: enum DeviceMaintenance hợp lệ.
  /// Errors: FormatException cố định khi ngoài enum.
  static DeviceMaintenance fromWire(Object? value) => switch (value) {
    'NONE' => DeviceMaintenance.none,
    'OTA' => DeviceMaintenance.ota,
    _ => throw const FormatException('PROTOCOL_ERROR'),
  };

  /// Output: nhãn tiếng Việt biểu diễn trạng thái bảo trì.
  String get label => switch (this) {
    none => 'Bình thường',
    ota => 'Đang cập nhật OTA',
  };
}

/// Kiểu dữ liệu của stream trong template đã pin.
enum TemplateStreamType {
  number,
  boolean,
  string,
  enumType;

  /// Parse kiểu dữ liệu stream trong `templateSnapshot.streams`.
  /// Input
  /// Param: value — chuỗi enum từ schema v1.
  /// Output: enum TemplateStreamType hợp lệ.
  /// Errors: FormatException cố định nếu sai kiểu.
  static TemplateStreamType fromWire(Object? value) => switch (value) {
    'NUMBER' => TemplateStreamType.number,
    'BOOLEAN' => TemplateStreamType.boolean,
    'STRING' => TemplateStreamType.string,
    'ENUM' => TemplateStreamType.enumType,
    _ => throw const FormatException('PROTOCOL_ERROR'),
  };
}

/// Phân loại kênh dữ liệu của stream (`TELEMETRY` hoặc `STATE`).
enum TemplateStreamChannelKind {
  telemetry,
  state;

  /// Parse kênh stream từ wire JSON.
  /// Input
  /// Param: value — chuỗi `TELEMETRY` hoặc `STATE`.
  /// Output: enum TemplateStreamChannelKind.
  /// Errors: FormatException cố định khi ngoài schema.
  static TemplateStreamChannelKind fromWire(Object? value) => switch (value) {
    'TELEMETRY' => TemplateStreamChannelKind.telemetry,
    'STATE' => TemplateStreamChannelKind.state,
    _ => throw const FormatException('PROTOCOL_ERROR'),
  };
}

/// Hướng truy cập của stream (`READ`, `WRITE`, `READ_WRITE`).
enum TemplateStreamDirection {
  read,
  write,
  readWrite;

  /// Parse hướng stream từ wire JSON.
  /// Input
  /// Param: value — chuỗi `READ`, `WRITE` hoặc `READ_WRITE`.
  /// Output: enum TemplateStreamDirection.
  /// Errors: FormatException cố định khi ngoài schema.
  static TemplateStreamDirection fromWire(Object? value) => switch (value) {
    'READ' => TemplateStreamDirection.read,
    'WRITE' => TemplateStreamDirection.write,
    'READ_WRITE' => TemplateStreamDirection.readWrite,
    _ => throw const FormatException('PROTOCOL_ERROR'),
  };
}

/// Định nghĩa một lệnh điều khiển từ template đã pin (`SET_VALUE`).
final class DeviceCapabilityCommand {
  /// Khởi tạo descriptor bất biến cho một capability đã pin.
  /// Input
  /// Param: type — luôn là `SET_VALUE` theo contract v1.
  /// Param: stream — khóa stream đích khớp mẫu `^[a-z][a-z0-9_]{0,63}$`.
  /// Param: safeValue — giá trị an toàn (`num`, `bool`, hoặc `String`), không suy thành trạng thái thực.
  const DeviceCapabilityCommand({
    required this.type,
    required this.stream,
    required this.safeValue,
  });

  final String type;
  final String stream;
  final Object safeValue;

  /// Kiểm chặt cấu trúc `Command` (`additionalProperties: false`) từ JSON.
  /// Input
  /// Param: value — JSON chưa đáng tin của một phần tử trong `capabilities` hoặc `commands`.
  /// Output: instance `DeviceCapabilityCommand` bất biến.
  /// Errors: FormatException cố định nếu thiếu trường, dư trường hoặc sai kiểu.
  factory DeviceCapabilityCommand.fromJson(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    _assertAllowedKeys(value, const {'type', 'stream', 'safeValue'});
    final type = value['type'];
    final stream = value['stream'];
    final safeValue = value['safeValue'];
    if (type != 'SET_VALUE' ||
        stream is! String ||
        !_isValidStreamKey(stream) ||
        !_isScalarJsonValue(safeValue)) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    return DeviceCapabilityCommand(
      type: type as String,
      stream: stream,
      safeValue: safeValue as Object,
    );
  }
}

/// Mô tả một stream đã công bố trong bản chiếu bất biến `templateSnapshot`.
final class PinnedTemplateStream {
  /// Khởi tạo thông số stream bất biến từ bản pin đã xuất bản.
  /// Input
  /// Param: key — định danh stream hợp lệ.
  /// Param: type — kiểu giá trị (`NUMBER`, `BOOLEAN`, `STRING`, `ENUM`).
  /// Param: channelKind — `TELEMETRY` hoặc `STATE`.
  /// Param: direction — `READ`, `WRITE`, hoặc `READ_WRITE`.
  /// Param: unit — đơn vị đo nullable.
  /// Param: min — cận dưới nullable cho `NUMBER`.
  /// Param: max — cận trên nullable cho `NUMBER`.
  /// Param: enumValues — danh sách giá trị hợp lệ nếu là `ENUM`.
  /// Param: defaultValue — mặc định hiển thị/cấu hình tùy chọn, không thay thế telemetry thật.
  PinnedTemplateStream({
    required this.key,
    required this.type,
    required this.channelKind,
    required this.direction,
    this.unit,
    this.min,
    this.max,
    List<Object>? enumValues,
    this.defaultValue,
  }) : enumValues = enumValues == null ? null : List.unmodifiable(enumValues);

  final String key;
  final TemplateStreamType type;
  final TemplateStreamChannelKind channelKind;
  final TemplateStreamDirection direction;
  final String? unit;
  final num? min;
  final num? max;
  final List<Object>? enumValues;
  final Object? defaultValue;

  /// Parse một `StreamOutput` từ `templateSnapshot.streams` với kiểm tra khóa nghiêm ngặt.
  /// Input
  /// Param: value — phần tử JSON chưa đáng tin.
  /// Output: `PinnedTemplateStream` bất biến.
  /// Errors: FormatException cố định nếu sai schema hoặc có field lạ.
  factory PinnedTemplateStream.fromJson(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    _assertAllowedKeys(value, const {
      'key',
      'type',
      'channelKind',
      'direction',
      'unit',
      'min',
      'max',
      'enumValues',
      'default',
    });
    final key = value['key'];
    if (key is! String || !_isValidStreamKey(key)) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    final type = TemplateStreamType.fromWire(value['type']);
    final channelKind = TemplateStreamChannelKind.fromWire(
      value['channelKind'],
    );
    final direction = TemplateStreamDirection.fromWire(value['direction']);
    final unit = value['unit'];
    // Đếm theo Unicode code point (runes) thay vì UTF-16 code unit để khớp ràng buộc schema 1..32 ký tự.
    if (unit != null &&
        (unit is! String || unit.isEmpty || unit.runes.length > 32)) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    final minVal = value['min'];
    final maxVal = value['max'];
    if ((minVal != null && (minVal is! num || !minVal.isFinite)) ||
        (maxVal != null && (maxVal is! num || !maxVal.isFinite))) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    List<Object>? enumValues;
    if (value.containsKey('enumValues')) {
      final rawEnums = value['enumValues'];
      if (rawEnums is! List || rawEnums.isEmpty) {
        throw const FormatException('PROTOCOL_ERROR');
      }
      final parsedEnums = <Object>[];
      for (final item in rawEnums) {
        if (item is String) {
          parsedEnums.add(item);
        } else if (item is num && item.isFinite) {
          parsedEnums.add(item);
        } else {
          throw const FormatException('PROTOCOL_ERROR');
        }
      }
      enumValues = parsedEnums;
    }
    final defaultValue = value['default'];
    if (defaultValue != null && !_isScalarJsonValue(defaultValue)) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    return PinnedTemplateStream(
      key: key,
      type: type,
      channelKind: channelKind,
      direction: direction,
      unit: unit as String?,
      min: minVal as num?,
      max: maxVal as num?,
      enumValues: enumValues,
      defaultValue: defaultValue,
    );
  }
}

/// Bản chiếu template đã công bố được pin theo `Device.templateVersionId`, bất biến kể cả khi root đổi.
final class PinnedTemplateSnapshot {
  /// Khởi tạo projection immutable của phiên bản template đã pin.
  /// Input
  /// Param: id — UUID phiên bản template khớp `DeviceDetailSnapshot.templateVersionId`.
  /// Param: schemaVersion — cố định bằng 1 ở hợp đồng v1.
  /// Param: model — định danh model phần cứng khớp thiết bị.
  /// Param: streams — tối thiểu 1, tối đa 64 stream.
  /// Param: commands — tối đa 64 lệnh.
  PinnedTemplateSnapshot({
    required this.id,
    required this.schemaVersion,
    required this.model,
    required List<PinnedTemplateStream> streams,
    required List<DeviceCapabilityCommand> commands,
  }) : streams = List.unmodifiable(streams),
       commands = List.unmodifiable(commands);

  final String id;
  final int schemaVersion;
  final String model;
  final List<PinnedTemplateStream> streams;
  final List<DeviceCapabilityCommand> commands;

  /// Parse `PinnedTemplateSnapshot` theo `contracts/openapi/device-detail.v1.json`.
  /// Input
  /// Param: value — object JSON của trường `templateSnapshot`.
  /// Output: snapshot bất biến đã kiểm đủ ràng buộc độ dài và trường bắt buộc.
  /// Errors: FormatException cố định nếu schemaVersion != 1 hoặc vi phạm biên.
  factory PinnedTemplateSnapshot.fromJson(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    _assertAllowedKeys(value, const {
      'id',
      'schemaVersion',
      'model',
      'streams',
      'commands',
    });
    final id = value['id'];
    final schemaVersion = value['schemaVersion'];
    final model = value['model'];
    final rawStreams = value['streams'];
    final rawCommands = value['commands'];
    if (!_isStrictUuid(id) ||
        schemaVersion != 1 ||
        model is! String ||
        model.trim().isEmpty ||
        model.runes.length > 64 ||
        rawStreams is! List ||
        rawStreams.isEmpty ||
        rawStreams.length > 64 ||
        rawCommands is! List ||
        rawCommands.length > 64) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    return PinnedTemplateSnapshot(
      id: id as String,
      schemaVersion: schemaVersion as int,
      model: model,
      streams: [
        for (final item in rawStreams) PinnedTemplateStream.fromJson(item),
      ],
      commands: [
        for (final item in rawCommands) DeviceCapabilityCommand.fromJson(item),
      ],
    );
  }
}

/// DTO chi tiết thiết bị đã được xác thực theo `GET /api/v1/devices/{id}`, không chứa secret/credential.
final class DeviceDetailSnapshot {
  /// Khởi tạo bản chụp chi tiết bất biến cho tầng presentation và bộ nhớ đệm theo workspace.
  /// Input
  /// Param: id — UUID thiết bị toàn cục.
  /// Param: workspaceId — UUID workspace sở hữu thiết bị.
  /// Param: ownerId — UUID user được gán quyền sở hữu thiết bị.
  /// Param: templateVersionId — UUID phiên bản template đã pin.
  /// Param: serial — số serial canonical của thiết bị.
  /// Param: name — tên hiển thị của thiết bị.
  /// Param: model — mã model thiết bị.
  /// Param: room — phòng lắp đặt nullable.
  /// Param: tags — danh sách nhãn bất biến.
  /// Param: lifecycle — vòng đời quản trị thiết bị.
  /// Param: connectivity — trạng thái kết nối từ backend.
  /// Param: lastSeen — thời điểm cuối cùng backend ghi nhận kết nối (UTC, nullable).
  /// Param: firmwareVersion — phiên bản firmware thiết bị báo lên (nullable).
  /// Param: firmwareDigest — mã băm firmware thiết bị báo lên (nullable).
  /// Param: hardwareRevision — phiên bản phần cứng (nullable).
  /// Param: credentialStatus — trạng thái credential thiết bị.
  /// Param: maintenance — cờ bảo trì (`NONE` hoặc `OTA`).
  /// Param: capabilities — danh sách lệnh từ template đã pin.
  /// Param: revision — số phiên bản cấu hình dương.
  /// Param: createdAt — thời điểm tạo UTC.
  /// Param: updatedAt — thời điểm cập nhật UTC.
  /// Param: templateSnapshot — bản chiếu template bất biến đi kèm.
  /// Param: snapshotAt — thời điểm server đọc bản chiếu (UTC).
  DeviceDetailSnapshot({
    required this.id,
    required this.workspaceId,
    required this.ownerId,
    required this.templateVersionId,
    required this.serial,
    required this.name,
    required this.model,
    required this.room,
    required List<String> tags,
    required this.lifecycle,
    required this.connectivity,
    required this.lastSeen,
    required this.firmwareVersion,
    required this.firmwareDigest,
    required this.hardwareRevision,
    required this.credentialStatus,
    required this.maintenance,
    required List<DeviceCapabilityCommand> capabilities,
    required this.revision,
    required this.createdAt,
    required this.updatedAt,
    required this.templateSnapshot,
    required this.snapshotAt,
  }) : tags = List.unmodifiable(tags),
       capabilities = List.unmodifiable(capabilities);

  final String id;
  final String workspaceId;
  final String ownerId;
  final String templateVersionId;
  final String serial;
  final String name;
  final String model;
  final String? room;
  final List<String> tags;
  final DeviceLifecycle lifecycle;
  final DeviceConnectivity connectivity;
  final DateTime? lastSeen;
  final String? firmwareVersion;
  final String? firmwareDigest;
  final String? hardwareRevision;
  final DeviceCredentialStatus credentialStatus;
  final DeviceMaintenance maintenance;
  final List<DeviceCapabilityCommand> capabilities;
  final int revision;
  final DateTime createdAt;
  final DateTime updatedAt;
  final PinnedTemplateSnapshot templateSnapshot;
  final DateTime snapshotAt;

  /// Output: true khi thời điểm `lastSeen` cách `snapshotAt` hơn 15 giây theo ngưỡng FEAT-TN-010.
  bool get isLastSeenStale => isDeviceSnapshotStale(lastSeen, snapshotAt);

  /// Parse và kiểm tra toàn vẹn `DeviceDetailDTO` từ response 200 của `GET /api/v1/devices/{id}`.
  /// Input
  /// Param: value — payload JSON đã decode trong giới hạn byte transport.
  /// Output: `DeviceDetailSnapshot` bất biến, sạch secret và đồng nhất pin template.
  /// Errors: FormatException cố định nếu thiếu trường, dư trường, chứa secret hoặc lệch pin.
  factory DeviceDetailSnapshot.fromJson(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    // Chặn tuyệt đối các trường bí mật/credential nếu server hoặc proxy trả sai hợp đồng.
    if (_containsForbiddenSecretField(value)) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    _assertAllowedKeys(value, _requiredDeviceDetailKeys);
    for (final requiredKey in _requiredDeviceDetailKeys) {
      if (!value.containsKey(requiredKey)) {
        throw const FormatException('PROTOCOL_ERROR');
      }
    }
    final id = value['id'];
    final workspaceId = value['workspaceId'];
    final ownerId = value['ownerId'];
    final templateVersionId = value['templateVersionId'];
    final serial = value['serial'];
    final name = value['name'];
    final model = value['model'];
    final room = value['room'];
    final rawTags = value['tags'];
    final firmwareVersion = value['firmwareVersion'];
    final firmwareDigest = value['firmwareDigest'];
    final hardwareRevision = value['hardwareRevision'];
    final rawCapabilities = value['capabilities'];
    final revision = value['revision'];

    if (!_isStrictUuid(id) ||
        !_isStrictUuid(workspaceId) ||
        !_isStrictUuid(ownerId) ||
        !_isStrictUuid(templateVersionId) ||
        serial is! String ||
        !_isValidSerial(serial) ||
        name is! String ||
        name.trim().isEmpty ||
        // Đếm theo Unicode code point (runes) cho các ký tự bổ sung ngoài BMP để khớp contract 1..100 / 1..64.
        name.runes.length > 100 ||
        model is! String ||
        model.trim().isEmpty ||
        model.runes.length > 64 ||
        (room != null && room is! String) ||
        rawTags is! List ||
        (firmwareVersion != null && firmwareVersion is! String) ||
        (firmwareDigest != null && firmwareDigest is! String) ||
        (hardwareRevision != null && hardwareRevision is! String) ||
        rawCapabilities is! List ||
        revision is! int ||
        revision < 1) {
      throw const FormatException('PROTOCOL_ERROR');
    }

    final tags = <String>[];
    for (final tag in rawTags) {
      if (tag is! String) throw const FormatException('PROTOCOL_ERROR');
      tags.add(tag);
    }

    final capabilities = <DeviceCapabilityCommand>[
      for (final cap in rawCapabilities) DeviceCapabilityCommand.fromJson(cap),
    ];
    final templateSnapshot = PinnedTemplateSnapshot.fromJson(
      value['templateSnapshot'],
    );
    // Pin invariant: templateSnapshot phải khớp chính xác templateVersionId và model của thiết bị.
    if (templateSnapshot.id.toLowerCase() !=
            (templateVersionId as String).toLowerCase() ||
        templateSnapshot.model != model) {
      throw const FormatException('PROTOCOL_ERROR');
    }

    return DeviceDetailSnapshot(
      id: id as String,
      workspaceId: workspaceId as String,
      ownerId: ownerId as String,
      templateVersionId: templateVersionId,
      serial: serial,
      name: name,
      model: model,
      room: room as String?,
      tags: tags,
      lifecycle: DeviceLifecycle.fromWire(value['lifecycle']),
      connectivity: DeviceConnectivity.fromWire(value['connectivity']),
      lastSeen: value['lastSeen'] == null
          ? null
          : _parseStrictUtcTimestamp(value['lastSeen']),
      firmwareVersion: firmwareVersion as String?,
      firmwareDigest: firmwareDigest as String?,
      hardwareRevision: hardwareRevision as String?,
      credentialStatus: DeviceCredentialStatus.fromWire(
        value['credentialStatus'],
      ),
      maintenance: DeviceMaintenance.fromWire(value['maintenance']),
      capabilities: capabilities,
      revision: revision,
      createdAt: _parseStrictUtcTimestamp(value['createdAt']),
      updatedAt: _parseStrictUtcTimestamp(value['updatedAt']),
      templateSnapshot: templateSnapshot,
      snapshotAt: _parseStrictUtcTimestamp(value['snapshotAt']),
    );
  }
}

/// Lý do xác định vì sao điều khiển thiết bị bị khóa hoặc chưa khả dụng theo FEAT-TN-010.
enum DeviceControlBlockReason {
  workspaceInactive,
  lifecycleNotActive,
  otaMaintenance,
  connectivityNotOnline,
  credentialNotActive,
  realtimeNotSynced,
  commandDispatchUnavailable,
}

/// Kết quả đánh giá trạng thái điều khiển thiết bị không giả lập hành động bị cấm.
final class DeviceControlState {
  /// Khởi tạo trạng thái điều khiển với cờ khả dụng và lý do tiếng Việt rõ ràng.
  /// Input
  /// Param: canSendCommand — true chỉ khi mọi điều kiện runtime, sync và endpoint đều thỏa.
  /// Param: blockReason — phân loại lý do khóa điều khiển khi `canSendCommand` là false.
  /// Param: message — giải thích trung thực hiển thị cạnh nút điều khiển đang khóa.
  const DeviceControlState({
    required this.canSendCommand,
    required this.blockReason,
    required this.message,
  });

  final bool canSendCommand;
  final DeviceControlBlockReason? blockReason;
  final String message;
}

/// Đánh giá trung thực trạng thái nút điều khiển dựa trên DTO thiết bị, workspace và kết nối realtime.
/// Input
/// Param: detail — snapshot thiết bị đã được authorize từ backend.
/// Param: workspaceOperational — true khi workspace và membership hiện tại đều `ACTIVE`.
/// Param: realtimeAuthenticated — true khi kết nối WS thuộc đúng `contextGeneration` đã `AUTHENTICATED`.
/// Param: commandApiAvailable — false ở bản dựng hiện tại vì API gửi lệnh FEAT-TN-016 chưa merge vào `dev`.
/// Output: `DeviceControlState` nêu rõ điều kiện chặn thực tế để UI khóa nút điều khiển.
DeviceControlState evaluateDeviceControlEligibility(
  DeviceDetailSnapshot detail, {
  required bool workspaceOperational,
  required bool realtimeAuthenticated,
  bool commandApiAvailable = false,
}) {
  if (!workspaceOperational) {
    return const DeviceControlState(
      canSendCommand: false,
      blockReason: DeviceControlBlockReason.workspaceInactive,
      message:
          'Workspace hoặc tư cách thành viên không ở trạng thái hoạt động.',
    );
  }
  if (detail.maintenance == DeviceMaintenance.ota) {
    return const DeviceControlState(
      canSendCommand: false,
      blockReason: DeviceControlBlockReason.otaMaintenance,
      message: 'Thiết bị đang bảo trì OTA — tạm khóa điều khiển.',
    );
  }
  if (detail.lifecycle != DeviceLifecycle.active) {
    return DeviceControlState(
      canSendCommand: false,
      blockReason: DeviceControlBlockReason.lifecycleNotActive,
      message:
          'Thiết bị ở trạng thái ${detail.lifecycle.label} — chưa thể điều khiển.',
    );
  }
  // SECURITY/FEAT-010: `UNKNOWN` tuyệt đối không được xem là `ONLINE`.
  if (detail.connectivity != DeviceConnectivity.online) {
    return DeviceControlState(
      canSendCommand: false,
      blockReason: DeviceControlBlockReason.connectivityNotOnline,
      message:
          'Kết nối thiết bị đang là ${detail.connectivity.label} — tạm khóa điều khiển.',
    );
  }
  if (detail.credentialStatus != DeviceCredentialStatus.active) {
    return DeviceControlState(
      canSendCommand: false,
      blockReason: DeviceControlBlockReason.credentialNotActive,
      message:
          'Credential thiết bị ở trạng thái ${detail.credentialStatus.label} — tạm khóa điều khiển.',
    );
  }
  if (!realtimeAuthenticated) {
    return const DeviceControlState(
      canSendCommand: false,
      blockReason: DeviceControlBlockReason.realtimeNotSynced,
      message:
          'Chưa đồng bộ realtime cho ngữ cảnh hiện tại — chỉ xem snapshot.',
    );
  }
  if (!commandApiAvailable) {
    return const DeviceControlState(
      canSendCommand: false,
      blockReason: DeviceControlBlockReason.commandDispatchUnavailable,
      message: 'Đủ điều kiện runtime, nhưng tính năng gửi lệnh điều khiển chưa được kích hoạt ở bản dựng hiện tại.',
    );
  }
  return const DeviceControlState(
    canSendCommand: true,
    blockReason: null,
    message: 'Sẵn sàng điều khiển.',
  );
}

/// Kiểm tra snapshot có vượt ngưỡng 15 giây giữa `lastSeen` và `snapshotAt` hay không.
/// Input
/// Param: lastSeen — thời điểm thiết bị hoạt động cuối cùng (nullable).
/// Param: snapshotAt — thời điểm đọc snapshot từ máy chủ.
/// Output: true nếu `lastSeen != null` và độ trễ vượt quá 15 giây.
bool isDeviceSnapshotStale(DateTime? lastSeen, DateTime snapshotAt) {
  if (lastSeen == null) return false;
  return snapshotAt.difference(lastSeen) > deviceSnapshotStaleThreshold;
}

const _requiredDeviceDetailKeys = <String>{
  'id',
  'workspaceId',
  'ownerId',
  'templateVersionId',
  'serial',
  'name',
  'model',
  'room',
  'tags',
  'lifecycle',
  'connectivity',
  'lastSeen',
  'firmwareVersion',
  'firmwareDigest',
  'hardwareRevision',
  'credentialStatus',
  'maintenance',
  'capabilities',
  'revision',
  'createdAt',
  'updatedAt',
  'templateSnapshot',
  'snapshotAt',
};

const _forbiddenSecretFields = <String>{
  'password',
  'username',
  'clientid',
  'token',
  'secret',
  'fingerprint',
  'escrowciphertext',
  'brokeradmin',
};

final _streamKeyPattern = RegExp(r'^[a-z][a-z0-9_]{0,63}$');
final _serialPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$');
final _utcTimestampPattern = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d+)?Z$',
);

/// Kiểm tra khóa stream hợp lệ khớp schema v1 và không có ký tự xuống dòng.
/// Input
/// Param: key — tên stream cần xác thực.
/// Output: true khi toàn bộ chuỗi khớp `^[a-z][a-z0-9_]{0,63}$`.
bool _isValidStreamKey(String key) {
  final match = _streamKeyPattern.firstMatch(key);
  return match != null && match.end == key.length;
}

/// Kiểm tra serial thiết bị canonical theo `$defs/Device/properties/serial`.
/// Input
/// Param: serial — chuỗi serial từ DTO.
/// Output: true khi khớp regex và không chứa ký tự xuống dòng cuối.
bool _isValidSerial(String serial) {
  final match = _serialPattern.firstMatch(serial);
  return match != null && match.end == serial.length;
}

/// Kiểm tra UUID 36 ký tự chuẩn hợp đồng và chặn ký tự xuống dòng.
/// Input
/// Param: value — giá trị chưa đáng tin cậy.
/// Output: true khi là chuỗi UUID 36 ký tự hợp lệ.
bool _isStrictUuid(Object? value) =>
    value is String &&
    value.length == 36 &&
    !value.contains('\n') &&
    !value.contains('\r') &&
    isUuid(value);

/// Kiểm tra giá trị vô hướng JSON (`number`, `boolean`, `string`) cho `safeValue`/`default`.
/// Input
/// Param: value — giá trị từ JSON.
/// Output: true nếu là `String`, `bool`, hoặc `num` hữu hạn.
bool _isScalarJsonValue(Object? value) =>
    value is String || value is bool || (value is num && value.isFinite);

/// Từ chối mọi key ngoài danh sách cho phép để bảo toàn `additionalProperties: false`.
/// Input
/// Param: map — đối tượng JSON cần kiểm.
/// Param: allowed — tập tên field được schema cho phép.
/// Errors: FormatException cố định khi phát hiện khóa lạ.
void _assertAllowedKeys(Map<String, dynamic> map, Set<String> allowed) {
  for (final key in map.keys) {
    if (!allowed.contains(key)) {
      throw const FormatException('PROTOCOL_ERROR');
    }
  }
}

/// Quét đệ quy để phát hiện trường bí mật hoặc credential lọt vào payload thiết bị.
/// Input
/// Param: value — node JSON bất kỳ từ response detail.
/// Output: true nếu tìm thấy key cấm như `password`, `token`, `username`, `*secret`.
bool _containsForbiddenSecretField(Object? value) {
  if (value is Map<String, dynamic>) {
    for (final entry in value.entries) {
      final normalized = entry.key.replaceAll('_', '').toLowerCase();
      if (_forbiddenSecretFields.contains(normalized) ||
          normalized.endsWith('secret')) {
        return true;
      }
      if (_containsForbiddenSecretField(entry.value)) return true;
    }
  } else if (value is List) {
    for (final item in value) {
      if (_containsForbiddenSecretField(item)) return true;
    }
  }
  return false;
}

/// Parse timestamp UTC RFC3339 kết thúc bằng `Z` và kiểm lịch chặt trước `DateTime.tryParse`.
/// Input
/// Param: value — chuỗi timestamp từ contract v1.
/// Output: `DateTime` UTC bất biến.
/// Errors: FormatException cố định khi sai định dạng hoặc ngày không hợp lệ.
DateTime _parseStrictUtcTimestamp(Object? value) {
  if (value is! String) throw const FormatException('PROTOCOL_ERROR');
  final match = _utcTimestampPattern.firstMatch(value);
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
