import '../data/command_models.dart';

/// Trạng thái tải hoặc đối soát của màn chi tiết lệnh (FEAT-TN-016–019, 043).
enum CommandDetailPhase {
  loading,
  ready,
  submittingAck,
  versionConflict,
  notFound,
  unauthorized,
  offline,
  error,
}

/// Snapshot trình bày bất biến cho màn chi tiết lệnh và đối soát TIMED_OUT/UNKNOWN.
final class CommandDetailState {
  /// Gom CommandDto hoặc PendingCommandDescriptor chưa có ID cùng trạng thái lỗi/quyền.
  /// Input
  /// Param: generation — thế hệ context; loại bỏ callback cũ sau chuyển workspace/đăng xuất.
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: deviceName — tên thiết bị plain text.
  /// Param: phase — trạng thái tải/submit đối soát hiện tại.
  /// Param: command — DTO lệnh mới nhất theo revision đơn điệu, null nếu mới chỉ có descriptor mất response.
  /// Param: pendingDescriptor — tracker mất 202 response (chưa có commandId) theo FEAT-TN-043.
  /// Param: canAcknowledge — quyền UI hiện hành cho form acknowledge-unknown (Admin hoặc owner).
  /// Param: lookupInconclusive — true nếu lookup trả 404 COMMAND_INTENT_NOT_FOUND (vẫn chưa chắc chắn).
  /// Param: errorMessage — thông điệp lỗi an toàn đã khử secret/stacktrace.
  const CommandDetailState({
    required this.generation,
    required this.workspaceId,
    required this.deviceName,
    required this.phase,
    this.command,
    this.pendingDescriptor,
    this.canAcknowledge = false,
    this.lookupInconclusive = false,
    this.errorMessage,
  });

  final int generation;
  final String workspaceId;
  final String deviceName;
  final CommandDetailPhase phase;
  final CommandDto? command;
  final PendingCommandDescriptor? pendingDescriptor;
  final bool canAcknowledge;
  final bool lookupInconclusive;
  final String? errorMessage;

  /// Output: true khi người dùng đang mất response 202 và chưa có commandId từ lookup/GET.
  bool get isSubmissionUncertain =>
      command == null &&
      pendingDescriptor != null &&
      pendingDescriptor!.submissionUncertain;
}
