/// Nguồn khởi tạo lệnh do server gán theo FEAT-TN-016.
enum CommandSource { manual, integration, automation }

/// Trạng thái vòng đời chi tiết trong command ledger theo command.v1.json (0.1.2).
enum CommandState {
  admitted,
  dispatching,
  dispatched,
  accepted,
  failed,
  expiredBeforeDispatch,
  cancelled,
  succeeded,
  timedOut,
}

/// Trục kết quả tổng quát tách bạch với state và resolutionStatus.
enum CommandOutcome { pending, succeeded, failed, unknown }

/// Nguồn chứng cứ read-back chính thức của lệnh; chỉ có giá trị khi reported != null.
enum CommandProvenance { deviceResult }

/// Trục đối soát cho các lệnh TIMED_OUT/UNKNOWN (FEAT-TN-019).
enum CommandResolutionStatus {
  unresolved,
  acknowledgedUnknown,
  deviceConfirmedLate,
}

/// Quan sát thủ công do Admin/owner ghi qua acknowledge-unknown, tách riêng với Device reported.
final class CommandManualObservation {
  /// Tạo bản ghi quan sát thủ công chỉ đọc từ CommandDTO.
  /// Input
  /// Param: value — giá trị quan sát được (bool, num hoặc String).
  /// Param: actorId — UUID người xác nhận do server gán.
  /// Param: recordedAt — UTC timestamp server lúc ghi nhận.
  const CommandManualObservation({
    required this.value,
    required this.actorId,
    required this.recordedAt,
  });

  final Object value;
  final String actorId;
  final String recordedAt;
}

/// Bằng chứng muộn từ thiết bị gửi về sau khi lệnh đã hết hạn TIMED_OUT/UNKNOWN.
final class CommandLateEvidence {
  /// Lưu một bằng chứng hợp lệ đã qua kiểm định của FEAT-TN-017/019.
  /// Input
  /// Param: id — UUID bản ghi bằng chứng trên server.
  /// Param: receivedAt — thời điểm server nhận gói MQTT result muộn.
  /// Param: bodyHash — SHA256 hex 64 ký tự để khử trùng lặp.
  /// Param: state — terminal state thiết bị báo (SUCCEEDED hoặc FAILED).
  /// Param: resultCode — mã kết quả từ allowlist firmware.
  /// Param: reported — read-back một khóa actuator nếu có.
  /// Param: appliedAt — mốc thời gian thiết bị áp dụng nếu hợp lệ.
  const CommandLateEvidence({
    required this.id,
    required this.receivedAt,
    required this.bodyHash,
    required this.state,
    required this.resultCode,
    this.reported,
    this.appliedAt,
  });

  final String id;
  final String receivedAt;
  final String bodyHash;
  final CommandState state;
  final String resultCode;
  final Map<String, Object?>? reported;
  final String? appliedAt;
}

/// DTO canonical dùng chung cho POST 202, GET /commands/{id}, lookup và acknowledge-unknown.
final class CommandDto {
  /// Tạo snapshot bất biến khớp toàn bộ 24 trường bắt buộc của command.v1.json (0.1.2).
  /// Input
  /// Param: id — UUID lệnh do server sinh.
  /// Param: workspaceId — UUID workspace sở hữu lệnh.
  /// Param: deviceId — UUID thiết bị đích.
  /// Param: actuatorKey — khóa capability điều khiển.
  /// Param: source — MANUAL/INTEGRATION/AUTOMATION.
  /// Param: state — trạng thái chi tiết của ledger.
  /// Param: outcome — PENDING/SUCCEEDED/FAILED/UNKNOWN.
  /// Param: requestedValue — giá trị người dùng yêu cầu qua SET_VALUE.
  /// Param: reported — map 1 khóa read-back của chính lệnh này, null nếu chưa có.
  /// Param: issuedAt — thời điểm admission UTC.
  /// Param: expiresAt — hạn cố định issuedAt + 10s, không gia hạn khi retry.
  /// Param: revision — revision tăng đơn điệu để chặn dữ liệu cũ ghi đè trạng thái mới.
  /// Param: resultCode — mã kết quả firmware/dispatcher nếu có.
  /// Param: acceptedAt — mốc thiết bị nhận lệnh (chưa phải thành công).
  /// Param: completedAt — mốc kết thúc terminal hoặc timeout trên server.
  /// Param: resultReceivedAt — mốc server nhận result packet.
  /// Param: observedAt — appliedAt hợp lệ khi có read-back, null nếu không có reported.
  /// Param: provenance — DEVICE_RESULT chỉ khi reported != null.
  /// Param: resolutionStatus — UNRESOLVED/ACKNOWLEDGED_UNKNOWN/DEVICE_CONFIRMED_LATE.
  /// Param: resolutionReason — lý do đối soát thủ công nếu đã xác nhận.
  /// Param: resolvedBy — UUID người đối soát thủ công.
  /// Param: resolvedAt — thời điểm đối soát thủ công UTC.
  /// Param: manualObservation — quan sát thủ công tách khỏi Device reported.
  /// Param: lateEvidence — danh sách bằng chứng muộn (rỗng khi chưa có).
  const CommandDto({
    required this.id,
    required this.workspaceId,
    required this.deviceId,
    required this.actuatorKey,
    required this.source,
    required this.state,
    required this.outcome,
    required this.requestedValue,
    required this.reported,
    required this.issuedAt,
    required this.expiresAt,
    required this.revision,
    required this.resultCode,
    required this.acceptedAt,
    required this.completedAt,
    required this.resultReceivedAt,
    required this.observedAt,
    required this.provenance,
    required this.resolutionStatus,
    required this.resolutionReason,
    required this.resolvedBy,
    required this.resolvedAt,
    required this.manualObservation,
    required this.lateEvidence,
  });

  final String id;
  final String workspaceId;
  final String deviceId;
  final String actuatorKey;
  final CommandSource source;
  final CommandState state;
  final CommandOutcome outcome;
  final Object requestedValue;
  final Map<String, Object?>? reported;
  final String issuedAt;
  final String expiresAt;
  final int revision;
  final String? resultCode;
  final String? acceptedAt;
  final String? completedAt;
  final String? resultReceivedAt;
  final String? observedAt;
  final CommandProvenance? provenance;
  final CommandResolutionStatus resolutionStatus;
  final String? resolutionReason;
  final String? resolvedBy;
  final String? resolvedAt;
  final CommandManualObservation? manualObservation;
  final List<CommandLateEvidence> lateEvidence;

  /// Output: true khi lệnh vẫn đang xử lý hoặc chưa chốt terminal.
  bool get isPending => outcome == CommandOutcome.pending;

  /// Output: true khi lệnh TIMED_OUT/UNKNOWN và chưa được xác nhận thủ công hoặc thiết bị xác nhận muộn.
  bool get canAcknowledgeUnknown =>
      state == CommandState.timedOut &&
      outcome == CommandOutcome.unknown &&
      resolutionStatus == CommandResolutionStatus.unresolved;
}

/// Descriptor bền phân vùng theo account/workspace (TTL ≤ 24h) để đối soát chỉ đọc khi mất 202.
final class PendingCommandDescriptor {
  /// Lưu danh tính ý định đã gửi, tuyệt đối không chứa bearer token hay tạo auto-POST offline.
  /// Input
  /// Param: accountId — định danh tài khoản hiện tại.
  /// Param: workspaceId — UUID workspace của intent.
  /// Param: deviceId — UUID thiết bị.
  /// Param: actuatorKey — khóa actuator mục tiêu.
  /// Param: idempotencyKey — khóa ASCII 16..128 đã sinh cho intent này.
  /// Param: bodyHash — SHA256/JCS của body SET_VALUE.
  /// Param: submittedAt — mốc gửi UTC để kiểm tra trần 24h.
  /// Param: commandId — UUID lệnh nếu đã nhận được từ server, null khi mất response.
  /// Param: submissionUncertain — true nếu mất kết nối/timeout trước khi nhận 202 (khác outcome UNKNOWN).
  const PendingCommandDescriptor({
    required this.accountId,
    required this.workspaceId,
    required this.deviceId,
    required this.actuatorKey,
    required this.idempotencyKey,
    required this.bodyHash,
    required this.submittedAt,
    this.commandId,
    this.submissionUncertain = false,
  });

  final String accountId;
  final String workspaceId;
  final String deviceId;
  final String actuatorKey;
  final String idempotencyKey;
  final String bodyHash;
  final String submittedAt;
  final String? commandId;
  final bool submissionUncertain;
}

/// Dữ liệu hợp nhất ngoài widget cho một actuator, giúp nhiều widget dùng chung trạng thái pending.
final class ActuatorCommandSnapshot {
  /// Giữ tách bạch reportedValue mới nhất từ thiết bị và lệnh đang theo dõi gần nhất.
  /// Input
  /// Param: deviceId — UUID thiết bị.
  /// Param: actuatorKey — khóa capability điều khiển.
  /// Param: reportedValue — giá trị thực tế đã đọc lại gần nhất từ thiết bị, null nếu chưa có.
  /// Param: reportedAt — mốc thời gian hiệu lực của reportedValue.
  /// Param: activeCommand — lệnh mới nhất (pending, terminal hoặc TIMED_OUT/UNKNOWN).
  /// Param: pendingDescriptor — tracker mất response (chưa có commandId) nếu đang đối soát.
  const ActuatorCommandSnapshot({
    required this.deviceId,
    required this.actuatorKey,
    this.reportedValue,
    this.reportedAt,
    this.activeCommand,
    this.pendingDescriptor,
  });

  final String deviceId;
  final String actuatorKey;
  final Object? reportedValue;
  final String? reportedAt;
  final CommandDto? activeCommand;
  final PendingCommandDescriptor? pendingDescriptor;

  /// Output: true nếu actuator đang bị giữ slot pending hoặc còn submission chưa đối soát xong.
  bool get hasInFlightOrUncertain =>
      (activeCommand?.isPending ?? false) ||
      (pendingDescriptor?.submissionUncertain ?? false);
}

/// Tham số gửi lệnh SET_VALUE qua `POST /api/v1/devices/{id}/commands`.
final class SubmitSetValueRequest {
  /// Tạo yêu cầu gửi lệnh gắn kèm Idempotency-Key do tầng điều phối sinh một lần cho mỗi ý định mới.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: deviceId — UUID thiết bị.
  /// Param: actuatorKey — khóa capability có quyền ghi.
  /// Param: value — giá trị literal (bool, num hoặc String enum).
  /// Param: idempotencyKey — khóa 16..128 ký tự printable ASCII.
  const SubmitSetValueRequest({
    required this.workspaceId,
    required this.deviceId,
    required this.actuatorKey,
    required this.value,
    required this.idempotencyKey,
  });

  final String workspaceId;
  final String deviceId;
  final String actuatorKey;
  final Object value;
  final String idempotencyKey;
}

/// Tham số gửi `POST /api/v1/commands/{id}/acknowledge-unknown` (FEAT-TN-019).
final class AcknowledgeUnknownRequest {
  /// Đóng gói lý do đối soát thủ công, revision CAS và khóa idempotency.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: commandId — UUID lệnh đang TIMED_OUT/UNKNOWN.
  /// Param: expectedRevision — số revision dùng cho header If-Match.
  /// Param: idempotencyKey — khóa ASCII 16..128 chống lặp khi mất response.
  /// Param: reason — lý do đã NFC/trim, độ dài 1..1000 codepoints.
  /// Param: observedValue — giá trị quan sát thủ công tùy chọn, không ghi đè reported thiết bị.
  const AcknowledgeUnknownRequest({
    required this.workspaceId,
    required this.commandId,
    required this.expectedRevision,
    required this.idempotencyKey,
    required this.reason,
    this.observedValue,
  });

  final String workspaceId;
  final String commandId;
  final int expectedRevision;
  final String idempotencyKey;
  final String reason;
  final Object? observedValue;
}

/// Phân loại lỗi hợp đồng lệnh 016–019 để UI hiển thị đúng hướng phục hồi.
enum CommandFailureKind {
  commandInvalid,
  idempotencyKeyInvalid,
  idempotencyConflict,
  idempotencyKeyExpired,
  deviceOffline,
  deviceMaintenance,
  deviceBusy,
  deviceStateConflict,
  clockUnsynced,
  preconditionRequired,
  versionConflict,
  commandNotUnknown,
  commandAlreadyResolved,
  intentNotFound,
  resourceNotFound,
  forbidden,
  unauthorized,
  networkUncertain,
  protocol,
}

/// Ngoại lệ typed cho mọi thao tác lệnh và đối soát.
final class CommandRepositoryException implements Exception {
  /// Tạo lỗi an toàn mang mã nghiệp vụ và revision hiện tại (khi gặp 412).
  /// Input
  /// Param: kind — mã lỗi chuẩn hóa từ command.v1.json.
  /// Param: message — thông điệp tiếng Việt giải thích nguyên nhân, không lộ secret.
  /// Param: currentRevision — revision server trả về khi xảy ra 412 VERSION_CONFLICT.
  const CommandRepositoryException(
    this.kind,
    this.message, {
    this.currentRevision,
  });

  final CommandFailureKind kind;
  final String message;
  final int? currentRevision;
}

/// Ranh giới repository sản phẩm cho command 016–019; quản lý descriptor ngoài widget.
abstract interface class CommandRepository {
  /// Gửi lệnh SET_VALUE mới (hoặc phát lại cùng key/body khi user chủ động xác nhận).
  /// Input
  /// Param: request — tham số lệnh và Idempotency-Key.
  /// Output: CommandDto snapshot ban đầu (thường 202 ADMITTED/PENDING).
  Future<CommandDto> submitSetValue(SubmitSetValueRequest request);

  /// Đọc trạng thái lệnh hiện tại theo ID qua `GET /api/v1/commands/{id}`.
  /// Input
  /// Param: workspaceId — UUID workspace hiện tại.
  /// Param: commandId — UUID lệnh cần kiểm.
  /// Output: CommandDto mới nhất từ server.
  Future<CommandDto> getCommand(String workspaceId, String commandId);

  /// Đối soát chỉ đọc qua `GET /api/v1/devices/{id}/commands/lookup` khi mất 202 response.
  /// Input
  /// Param: workspaceId — UUID workspace hiện tại.
  /// Param: deviceId — UUID thiết bị.
  /// Param: idempotencyKey — khóa đã ghi trong PendingCommandDescriptor trước đó.
  /// Output: CommandDto nếu đã admit, null nếu 404 COMMAND_INTENT_NOT_FOUND (vẫn chưa kết luận).
  Future<CommandDto?> lookupCommandByKey(
    String workspaceId,
    String deviceId,
    String idempotencyKey,
  );

  /// Gửi xác nhận đã đối soát lệnh UNKNOWN kèm If-Match và Idempotency-Key.
  /// Input
  /// Param: request — lý do, quan sát thủ công tùy chọn và revision CAS.
  /// Output: CommandDto đã chuyển resolutionStatus sang ACKNOWLEDGED_UNKNOWN (outcome giữ UNKNOWN).
  Future<CommandDto> acknowledgeUnknown(AcknowledgeUnknownRequest request);
}
