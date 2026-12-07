import '../../batch3/data/batch3_http_transport.dart';

/// Trạng thái quyền thông báo của hệ điều hành Android (`FEAT-TN-045` §8.5).
enum PushPermissionStatus {
  granted('GRANTED'),
  denied('DENIED'),
  notDetermined('NOT_DETERMINED');

  const PushPermissionStatus(this.wireValue);

  final String wireValue;

  /// Giải mã trạng thái quyền từ wire hoặc fallback an toàn khi nhận chuỗi chuẩn.
  /// Input
  /// Param: value — chuỗi wire từ API hoặc platform adapter.
  /// Output: `PushPermissionStatus` tương ứng.
  /// Errors: `FormatException` nếu chuỗi không thuộc enum G1.
  static PushPermissionStatus fromWire(Object? value) {
    for (final item in PushPermissionStatus.values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_PUSH_PERMISSION_STATUS');
  }
}

/// Trạng thái sức khỏe thực tế của kênh push trên thiết bị (tách biệt với `pushEnabled` của workspace).
enum PushClientHealthState {
  ready,
  needsExplanationPrompt,
  permissionDenied,
  channelDisabled,
  sdkUnavailable,
  registrationPending,
  registrationRecoveryRequired,
  blockedDependency,
}

/// Trạng thái xử lý của `PushDelivery` trong hàng đợi bền vững (`FEAT-TN-046` §8.3).
enum PushDeliveryStatus {
  pending('PENDING'),
  sending('SENDING'),
  retryWait('RETRY_WAIT'),
  accepted('ACCEPTED'),
  failed('FAILED'),
  expired('EXPIRED'),
  suppressed('SUPPRESSED');

  const PushDeliveryStatus(this.wireValue);

  final String wireValue;

  /// Giải mã trạng thái `PushDelivery` từ wire (không dùng `SUPPRESSED_PERMISSION` làm state).
  /// Input
  /// Param: value — chuỗi wire từ server.
  /// Output: giá trị `PushDeliveryStatus` tương ứng.
  /// Errors: `FormatException` nếu không khớp enum chuẩn.
  static PushDeliveryStatus fromWire(Object? value) {
    for (final item in PushDeliveryStatus.values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_PUSH_DELIVERY_STATUS');
  }
}

/// Bản ghi bền vững của cài đặt push cục bộ trong OS secure storage (`FEAT-TN-045` §8.2–8.4).
/// Tuyệt đối không đưa `installationProof` hay `lastRegisteredToken` vào `toString()`, cache DTO hoặc log.
final class PushInstallationRecord {
  /// Khởi tạo thông tin cài đặt gắn với `installationId`, `installationProof` và `installationSequence`.
  /// Input
  /// Param: installationId — UUID ngẫu nhiên của cài đặt hiện tại (khác server `id`).
  /// Param: installationSequence — bộ đếm đơn điệu tăng bền vững trước mỗi POST/PATCH.
  /// Param: serverId — UUID bản ghi `PushInstallation` do server trả về sau khi tạo.
  /// Param: installationProof — secret 32-byte one-time để rebind/PATCH (chỉ lưu trong secure storage).
  /// Param: lastAcceptedSequence — sequence mới nhất đã được server xác nhận.
  /// Param: lastRegisteredToken — FCM token gần nhất đã gửi thành công (để phát hiện token refresh).
  /// Param: boundAccountId — UUID account đang gắn với bản ghi trên thiết bị này.
  /// Param: hasAskedPermission — đánh dấu đã từng hỏi OS permission để tránh lặp mỗi lần mở App.
  /// Param: recoveryRequired — true nếu mất proof hoặc ghi storage lỗi sau 201 (`RC-PUSHREG-001/002`).
  const PushInstallationRecord({
    required this.installationId,
    required this.installationSequence,
    this.serverId,
    this.installationProof,
    this.lastAcceptedSequence = 0,
    this.lastRegisteredToken,
    this.boundAccountId,
    this.hasAskedPermission = false,
    this.recoveryRequired = false,
    this.lastRegisteredPermission,
  });

  final String installationId;
  final int installationSequence;
  final String? serverId;
  final String? installationProof;
  final int lastAcceptedSequence;
  final String? lastRegisteredToken;
  final String? boundAccountId;
  final bool hasAskedPermission;
  final bool recoveryRequired;
  final PushPermissionStatus? lastRegisteredPermission;

  /// Tạo bản sao cập nhật một phần trường giữ nguyên bất biến các thông tin còn lại.
  PushInstallationRecord copyWith({
    String? installationId,
    int? installationSequence,
    String? serverId,
    bool clearServerId = false,
    String? installationProof,
    bool clearProof = false,
    int? lastAcceptedSequence,
    String? lastRegisteredToken,
    bool clearToken = false,
    String? boundAccountId,
    bool clearBoundAccount = false,
    bool? hasAskedPermission,
    bool? recoveryRequired,
    PushPermissionStatus? lastRegisteredPermission,
  }) => PushInstallationRecord(
    installationId: installationId ?? this.installationId,
    installationSequence: installationSequence ?? this.installationSequence,
    serverId: clearServerId ? null : (serverId ?? this.serverId),
    installationProof: clearProof
        ? null
        : (installationProof ?? this.installationProof),
    lastAcceptedSequence: lastAcceptedSequence ?? this.lastAcceptedSequence,
    lastRegisteredToken: clearToken
        ? null
        : (lastRegisteredToken ?? this.lastRegisteredToken),
    boundAccountId: clearBoundAccount
        ? null
        : (boundAccountId ?? this.boundAccountId),
    hasAskedPermission: hasAskedPermission ?? this.hasAskedPermission,
    recoveryRequired: recoveryRequired ?? this.recoveryRequired,
    lastRegisteredPermission:
        lastRegisteredPermission ?? this.lastRegisteredPermission,
  );

  /// Chuyển sang JSON để ghi vào `FlutterSecureStorage` namespace riêng (không dùng cho cache DTO).
  Map<String, Object?> toJson() => {
    'version': 1,
    'installationId': installationId,
    'installationSequence': installationSequence,
    'serverId': serverId,
    'installationProof': installationProof,
    'lastAcceptedSequence': lastAcceptedSequence,
    'lastRegisteredToken': lastRegisteredToken,
    'boundAccountId': boundAccountId,
    'hasAskedPermission': hasAskedPermission,
    'recoveryRequired': recoveryRequired,
    if (lastRegisteredPermission != null)
      'lastRegisteredPermission': lastRegisteredPermission!.wireValue,
  };

  /// Giải mã từ JSON trong secure storage, kiểm tra kiểu chặt chẽ.
  factory PushInstallationRecord.fromJson(Object? value) {
    if (value is! Map<Object?, Object?> || value['version'] != 1) {
      throw const FormatException('INVALID_PUSH_INSTALLATION_RECORD');
    }
    final installationId = requireWireUuid(value['installationId']);
    final sequence = requireWireInt(value['installationSequence'], min: 0);
    final rawServerId = value['serverId'];
    final serverId = rawServerId == null ? null : requireWireUuid(rawServerId);
    final rawBound = value['boundAccountId'];
    final boundAccountId = rawBound == null ? null : requireWireUuid(rawBound);
    final rawPermission = value['lastRegisteredPermission'];
    return PushInstallationRecord(
      installationId: installationId,
      installationSequence: sequence,
      serverId: serverId,
      installationProof: value['installationProof'] as String?,
      lastAcceptedSequence: requireWireInt(
        value['lastAcceptedSequence'] ?? 0,
        min: 0,
      ),
      lastRegisteredToken: value['lastRegisteredToken'] as String?,
      boundAccountId: boundAccountId,
      hasAskedPermission: (value['hasAskedPermission'] as bool?) ?? false,
      recoveryRequired: (value['recoveryRequired'] as bool?) ?? false,
      lastRegisteredPermission: rawPermission == null
          ? null
          : PushPermissionStatus.fromWire(rawPermission),
    );
  }

  /// Bảo vệ thông tin nhạy cảm: tuyệt đối không in proof hoặc token trong `toString()`.
  @override
  String toString() =>
      'PushInstallationRecord(seq=$installationSequence, hasProof=${installationProof != null}, recovery=$recoveryRequired)';
}

/// DTO phản hồi đã redaction từ `POST/PATCH /api/v1/me/push-installations` (`FEAT-TN-045` §8.2).
final class PushInstallationStatusDto {
  /// Giữ trạng thái cài đặt và proof một lần (chỉ xuất hiện ở HTTP 201 first create).
  /// Input
  /// Param: id — UUID bản ghi `PushInstallation` phía server (dùng cho PATCH/DELETE).
  /// Param: installationId — UUID ngẫu nhiên client tạo.
  /// Param: platform — luôn là `ANDROID` trong phạm vi đồ án.
  /// Param: permissionStatus — trạng thái quyền OS được ghi nhận.
  /// Param: enabled — trạng thái tổng hợp từ binding hợp lệ + permission GRANTED + token usable.
  /// Param: appVersion — phiên bản app đã đăng ký.
  /// Param: lastAcceptedSequence — sequence cuối server đã chấp nhận.
  /// Param: lastRegisteredAt — mốc UTC đăng ký gần nhất.
  /// Param: updatedAt — mốc UTC cập nhật bản ghi.
  /// Param: installationProof — secret 32-byte chỉ trả đúng 1 lần khi 201; null ở 200/PATCH.
  const PushInstallationStatusDto({
    required this.id,
    required this.installationId,
    required this.platform,
    required this.permissionStatus,
    required this.enabled,
    required this.appVersion,
    required this.lastAcceptedSequence,
    required this.lastRegisteredAt,
    required this.updatedAt,
    this.installationProof,
  });

  final String id;
  final String installationId;
  final String platform;
  final PushPermissionStatus permissionStatus;
  final bool enabled;
  final String appVersion;
  final int lastAcceptedSequence;
  final String lastRegisteredAt;
  final String updatedAt;
  final String? installationProof;

  /// Kiểm tra cấu trúc JSON đóng, đảm bảo không có token rò rỉ trong phản hồi.
  /// Input
  /// Param: value — object JSON nhận từ HTTP 200 hoặc 201.
  /// Param: isFirstCreate — true khi vừa nhận HTTP 201 (có thể kèm `installationProof`).
  /// Output: `PushInstallationStatusDto` hợp lệ.
  factory PushInstallationStatusDto.fromJson(
    Object? value, {
    required bool isFirstCreate,
  }) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'id',
        'installationId',
        'platform',
        'permissionStatus',
        'enabled',
        'appVersion',
        'lastAcceptedSequence',
        'lastRegisteredAt',
        'updatedAt',
      },
      optionalKeys: const {'installationProof'},
    );
    final id = requireWireUuid(map['id']);
    final installationId = requireWireUuid(map['installationId']);
    final platform = map['platform'];
    if (platform != 'ANDROID') {
      throw const FormatException('INVALID_PUSH_PLATFORM');
    }
    final permission = PushPermissionStatus.fromWire(map['permissionStatus']);
    final enabled = map['enabled'];
    if (enabled is! bool) {
      throw const FormatException('INVALID_PUSH_ENABLED');
    }
    final appVersion = map['appVersion'];
    if (appVersion is! String || appVersion.isEmpty) {
      throw const FormatException('INVALID_APP_VERSION');
    }
    final lastSeq = requireWireInt(map['lastAcceptedSequence'], min: 1);
    final lastReg = requireWireUtc(map['lastRegisteredAt']);
    final updatedAt = requireWireUtc(map['updatedAt']);
    final proof = map['installationProof'];
    if (proof != null &&
        (!isFirstCreate || proof is! String || proof.isEmpty)) {
      throw const FormatException('UNEXPECTED_INSTALLATION_PROOF');
    }
    return PushInstallationStatusDto(
      id: id,
      installationId: installationId,
      platform: platform as String,
      permissionStatus: permission,
      enabled: enabled,
      appVersion: appVersion,
      lastAcceptedSequence: lastSeq,
      lastRegisteredAt: lastReg,
      updatedAt: updatedAt,
      installationProof: proof as String?,
    );
  }

  /// Bảo vệ không lộ `installationProof` khi in debug.
  @override
  String toString() =>
      'PushInstallationStatusDto(id=$id, enabled=$enabled, seq=$lastAcceptedSequence)';
}

/// Kết quả `202 Accepted` khi gọi `POST /api/v1/me/push-test` (`FEAT-TN-048` §8.4).
final class PushTestAdmissionDto {
  /// Giữ `notificationId` được tiếp nhận vào DB (chưa phải bằng chứng đã hiển thị trên OS).
  const PushTestAdmissionDto({required this.notificationId, this.status});

  final String notificationId;
  final String? status;

  /// Giải mã phản hồi 202 của push-test.
  factory PushTestAdmissionDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'notificationId'},
      optionalKeys: const {'status'},
    );
    final notificationId = requireWireUuid(map['notificationId']);
    final status = map['status'];
    if (status != null && status is! String) {
      throw const FormatException('INVALID_PUSH_TEST_STATUS');
    }
    return PushTestAdmissionDto(
      notificationId: notificationId,
      status: status as String?,
    );
  }
}

/// Chi tiết một lần gửi push đã redaction trong `GET /api/v1/push-deliveries` (`FEAT-TN-048` §8.5).
final class PushDeliveryAttemptDto {
  /// Tạo bản ghi attempt từ 1 đến 4, không chứa token, proof hay raw response nhạy cảm.
  const PushDeliveryAttemptDto({
    required this.attemptNo,
    required this.startedAt,
    required this.finishedAt,
    required this.httpStatus,
    required this.errorCode,
    required this.latencyMs,
    required this.resultKnown,
  });

  final int attemptNo;
  final String startedAt;
  final String? finishedAt;
  final int? httpStatus;
  final String? errorCode;
  final int? latencyMs;
  final bool resultKnown;

  /// Kiểm tra cấu trúc JSON đóng cho mỗi `DeliveryAttempt` (tối đa 4 attempt).
  factory PushDeliveryAttemptDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'attemptNo', 'startedAt', 'resultKnown'},
      optionalKeys: const {
        'finishedAt',
        'httpStatus',
        'errorCode',
        'latencyMs',
      },
    );
    final attemptNo = requireWireInt(map['attemptNo'], min: 1, max: 4);
    final startedAt = requireWireUtc(map['startedAt']);
    final rawFinished = map['finishedAt'];
    final finishedAt = rawFinished == null ? null : requireWireUtc(rawFinished);
    final rawHttp = map['httpStatus'];
    final httpStatus = rawHttp == null
        ? null
        : requireWireInt(rawHttp, min: 100, max: 599);
    final rawError = map['errorCode'];
    if (rawError != null && rawError is! String) {
      throw const FormatException('INVALID_ATTEMPT_ERROR_CODE');
    }
    final rawLatency = map['latencyMs'];
    final latencyMs = rawLatency == null ? null : requireWireInt(rawLatency);
    final resultKnown = map['resultKnown'];
    if (resultKnown is! bool) {
      throw const FormatException('INVALID_ATTEMPT_RESULT_KNOWN');
    }
    return PushDeliveryAttemptDto(
      attemptNo: attemptNo,
      startedAt: startedAt,
      finishedAt: finishedAt,
      httpStatus: httpStatus,
      errorCode: rawError as String?,
      latencyMs: latencyMs,
      resultKnown: resultKnown,
    );
  }
}

/// Projection chẩn đoán `PushDelivery` đã redaction cho Admin workspace (`FEAT-TN-048` §8.5).
final class PushDeliveryDiagnosticDto {
  /// Giữ metadata điều phối và danh sách tối đa 4 attempt, không lộ recipient/token/private text.
  const PushDeliveryDiagnosticDto({
    required this.deliveryId,
    required this.workspaceId,
    required this.createdAt,
    required this.status,
    required this.reasonCode,
    required this.attemptCount,
    required this.nextAttemptAt,
    required this.expiresAt,
    required this.updatedAt,
    required this.revision,
    required this.attempts,
  });

  final String deliveryId;
  final String workspaceId;
  final String createdAt;
  final PushDeliveryStatus status;
  final String? reasonCode;
  final int attemptCount;
  final String? nextAttemptAt;
  final String expiresAt;
  final String updatedAt;
  final int revision;
  final List<PushDeliveryAttemptDto> attempts;

  /// Giải mã item chẩn đoán từ `GET /api/v1/push-deliveries`, đồng bộ 100% với Web 497.
  factory PushDeliveryDiagnosticDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'deliveryId',
        'workspaceId',
        'createdAt',
        'status',
        'attemptCount',
        'expiresAt',
        'updatedAt',
        'revision',
        'attempts',
      },
      optionalKeys: const {'reasonCode', 'nextAttemptAt'},
    );
    final deliveryId = requireWireUuid(map['deliveryId']);
    final workspaceId = requireWireUuid(map['workspaceId']);
    final createdAt = requireWireUtc(map['createdAt']);
    final status = PushDeliveryStatus.fromWire(map['status']);
    final rawReason = map['reasonCode'];
    if (rawReason != null && rawReason is! String) {
      throw const FormatException('INVALID_DELIVERY_REASON_CODE');
    }
    final attemptCount = requireWireInt(map['attemptCount'], min: 0, max: 4);
    final rawNext = map['nextAttemptAt'];
    final nextAttemptAt = rawNext == null ? null : requireWireUtc(rawNext);
    final expiresAt = requireWireUtc(map['expiresAt']);
    final updatedAt = requireWireUtc(map['updatedAt']);
    final revision = requireWireInt(map['revision'], min: 1);
    final rawAttempts = map['attempts'];
    if (rawAttempts is! List<Object?> || rawAttempts.length > 4) {
      throw const FormatException('INVALID_DELIVERY_ATTEMPTS');
    }
    final attempts = List<PushDeliveryAttemptDto>.unmodifiable(
      rawAttempts.map(PushDeliveryAttemptDto.fromJson),
    );
    return PushDeliveryDiagnosticDto(
      deliveryId: deliveryId,
      workspaceId: workspaceId,
      createdAt: createdAt,
      status: status,
      reasonCode: rawReason as String?,
      attemptCount: attemptCount,
      nextAttemptAt: nextAttemptAt,
      expiresAt: expiresAt,
      updatedAt: updatedAt,
      revision: revision,
      attempts: attempts,
    );
  }
}

/// Trang kết quả phân trang keyset cho `GET /api/v1/push-deliveries`.
final class PushDeliveriesPageDto {
  /// Giữ danh sách metadata delivery và con trỏ trang kế tiếp.
  const PushDeliveriesPageDto({required this.items, required this.nextCursor});

  final List<PushDeliveryDiagnosticDto> items;
  final String? nextCursor;

  /// Giải mã JSON trang `PushDeliveriesPageDto`.
  factory PushDeliveriesPageDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'items', 'nextCursor'},
    );
    final rawItems = map['items'];
    if (rawItems is! List<Object?>) {
      throw const FormatException('INVALID_DELIVERIES_ITEMS');
    }
    final nextCursor = map['nextCursor'];
    if (nextCursor != null && (nextCursor is! String || nextCursor.isEmpty)) {
      throw const FormatException('INVALID_DELIVERIES_CURSOR');
    }
    return PushDeliveriesPageDto(
      items: List<PushDeliveryDiagnosticDto>.unmodifiable(
        rawItems.map(PushDeliveryDiagnosticDto.fromJson),
      ),
      nextCursor: nextCursor as String?,
    );
  }
}

// Bảng giải nghĩa bounded reasonCode sang nhãn tiếng Việt an toàn, đồng bộ Web 497.
const Map<String, String> safePushReasonLabels = {
  'SUPPRESSED_PERMISSION': 'Bị chặn do thiếu quyền OS trên cài đặt Android hoặc membership không còn hiệu lực.',
  'SUPPRESSED_PREFERENCE': 'Bị chặn do cài đặt nhận push của workspace đang tắt hoặc dưới mức minSeverity.',
  'INSTALLATION_REBOUND': 'Cài đặt Android đã chuyển sang tài khoản/phiên mới (bindingGeneration cũ).',
  'SESSION_REVOKED': 'Phiên gắn với cài đặt này đã bị thu hồi hoặc đăng xuất.',
  'TOKEN_DISABLED':
      'Token thiết bị đã bị vô hiệu hóa (ví dụ UNREGISTERED từ FCM).',
  'WORKSPACE_UNAVAILABLE': 'Workspace đang tạm ngưng hoặc đã lưu trữ.',
  'NOTIFICATION_UNAVAILABLE':
      'Bản ghi thông báo nguồn không còn khả dụng trong thời hạn lưu giữ.',
  'TOKEN_INVALID': 'Nhà cung cấp FCM báo token không hợp lệ / đã hủy đăng ký.',
  'PAYLOAD_INVALID': 'Payload không hợp lệ theo chuẩn nhà cung cấp.',
  'PROVIDER_CONFIGURATION': 'Lỗi cấu hình dịch vụ FCM phía backend.',
  'ATTEMPTS_EXHAUSTED': 'Đã dùng hết tối đa 4 lần thử gửi trong ngân sách.',
  'ATTEMPT_RESULT_UNKNOWN':
      'Kết quả gửi chưa xác định sau gián đoạn trước khi ghi nhận.',
  'RATE_LIMITED': 'Bị giới hạn tần suất (429).',
};

/// Ánh xạ `reasonCode` sang mô tả an toàn, không hiển thị raw provider text hoặc link lạ.
/// Input
/// Param: reasonCode — mã lý do có giới hạn từ server hoặc null.
/// Output: chuỗi tiếng Việt mô tả nguyên nhân an toàn.
String describeSafePushReason(String? reasonCode) {
  if (reasonCode == null || reasonCode.isEmpty) {
    return 'Không có mã lý do bổ sung.';
  }
  return safePushReasonLabels[reasonCode] ?? 'Mã trạng thái: $reasonCode';
}
