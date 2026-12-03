import '../data/device_detail_snapshot.dart';
import '../data/device_realtime_client.dart';

/// Trạng thái tải và phân quyền của màn hình chi tiết thiết bị theo ngữ cảnh workspace hiện hành.
enum DeviceDetailPhase {
  idle,
  loading,
  ready,
  notFound,
  validationError,
  permissionDenied,
  workspaceRequired,
  unavailable,
  networkUnavailable,
  protocolError,
}

/// Snapshot bất biến của chi tiết thiết bị gắn chặt với `contextGeneration` và `workspaceId`.
final class DeviceDetailState {
  /// Tạo trạng thái hiển thị thiết bị cho đúng thế hệ ngữ cảnh đang hoạt động.
  /// Input
  /// Param: contextGeneration — bộ đếm ngữ cảnh workspace để loại callback/UI cũ.
  /// Param: workspaceId — UUID workspace hiện tại, null khi chưa chọn thiết bị.
  /// Param: deviceId — UUID thiết bị đang mở hoặc tra cứu.
  /// Param: phase — trạng thái nạp/lỗi đã chuẩn hóa.
  /// Param: detail — DTO thiết bị đã kiểm pin (chỉ có khi `phase == ready`).
  /// Param: realtimePhase — trạng thái kết nối WebSocket cho ngữ cảnh hiện hành.
  /// Param: lastPresenceRevision — revision presence mới nhất quan sát được qua WS (nếu có).
  /// Param: lastRealtimeEventAt — thời điểm nhận khung sự kiện hợp lệ gần nhất.
  /// Param: isCachedSnapshot — true khi snapshot đang hiển thị là bản lưu tạm ngoại tuyến chưa kiểm chứng lại quyền từ máy chủ.
  /// Param: isPresenceStale — true khi đồng bộ lại sau sự kiện presence thất bại hoặc quá giới hạn vòng refetch.
  const DeviceDetailState({
    required this.contextGeneration,
    required this.phase,
    this.workspaceId,
    this.deviceId,
    this.detail,
    this.realtimePhase = RealtimeConnectionPhase.disconnected,
    this.lastPresenceRevision,
    this.lastRealtimeEventAt,
    this.isCachedSnapshot = false,
    this.isPresenceStale = false,
  });

  /// Tạo trạng thái rỗng an toàn sau khi xóa/đổi workspace hoặc đăng xuất.
  /// Input
  /// Param: contextGeneration — thế hệ ngữ cảnh mới sau khi dọn sạch dữ liệu cũ.
  const DeviceDetailState.idle({this.contextGeneration = 0})
    : workspaceId = null,
      deviceId = null,
      phase = DeviceDetailPhase.idle,
      detail = null,
      realtimePhase = RealtimeConnectionPhase.disconnected,
      lastPresenceRevision = null,
      lastRealtimeEventAt = null,
      isCachedSnapshot = false,
      isPresenceStale = false;

  final int contextGeneration;
  final String? workspaceId;
  final String? deviceId;
  final DeviceDetailPhase phase;
  final DeviceDetailSnapshot? detail;
  final RealtimeConnectionPhase realtimePhase;
  final int? lastPresenceRevision;
  final DateTime? lastRealtimeEventAt;
  final bool isCachedSnapshot;
  final bool isPresenceStale;

  /// Output: tiêu đề lỗi thống nhất, không phân biệt thiết bị thiếu, khác workspace hay khác owner.
  String? get errorTitle => switch (phase) {
    DeviceDetailPhase.notFound => 'Không tìm thấy thiết bị',
    DeviceDetailPhase.validationError => 'Mã thiết bị không hợp lệ',
    DeviceDetailPhase.permissionDenied => 'Không có quyền truy cập',
    DeviceDetailPhase.workspaceRequired => 'Thiếu ngữ cảnh workspace',
    DeviceDetailPhase.unavailable => 'Dịch vụ tạm thời gián đoạn',
    DeviceDetailPhase.networkUnavailable => 'Không thể kết nối máy chủ',
    DeviceDetailPhase.protocolError => 'Phản hồi máy chủ không hợp lệ',
    _ => null,
  };

  /// Output: hướng dẫn xử lý an toàn, không phản chiếu thông điệp lỗi thô hay tồn tại tài nguyên.
  String? get errorDescription => switch (phase) {
    DeviceDetailPhase.notFound => 'Thiết bị không tồn tại trong workspace hiện tại hoặc bạn không có quyền xem.',
    DeviceDetailPhase.validationError =>
      'Vui lòng kiểm tra lại định dạng UUID 36 ký tự của thiết bị.',
    DeviceDetailPhase.permissionDenied =>
      'Quyền truy cập workspace hoặc thiết bị đã bị từ chối.',
    DeviceDetailPhase.workspaceRequired =>
      'Vui lòng chọn lại workspace đang hoạt động trước khi mở thiết bị.',
    DeviceDetailPhase.unavailable =>
      'Hệ thống đang bận hoặc tạm ngưng. Hãy thử tải lại sau giây lát.',
    DeviceDetailPhase.networkUnavailable =>
      'Kiểm tra kết nối mạng rồi chủ động tải lại chi tiết thiết bị.',
    DeviceDetailPhase.protocolError =>
      'Dữ liệu nhận về không khớp hợp đồng hiện hành. Hãy thử tải lại.',
    _ => null,
  };

  /// Tạo bản sao cập nhật trạng thái realtime và có thể thay snapshot mới từ máy chủ sau invalidation.
  /// Input
  /// Param: realtimePhase — trạng thái kết nối WS mới trong cùng `contextGeneration`.
  /// Param: detail — snapshot chi tiết thiết bị vừa refetch (nếu có).
  /// Param: lastPresenceRevision — revision presence cập nhật nếu cao hơn bản hiện tại.
  /// Param: lastRealtimeEventAt — mốc thời gian nhận event hợp lệ mới nhất.
  /// Param: isCachedSnapshot — cập nhật cờ hiển thị bản lưu tạm ngoại tuyến nếu cần.
  /// Param: isPresenceStale — cập nhật trạng thái stale khi refetch invalidation thất bại hoặc quá ngưỡng.
  /// Output: `DeviceDetailState` mới bất biến.
  DeviceDetailState copyWithRealtime({
    required RealtimeConnectionPhase realtimePhase,
    DeviceDetailSnapshot? detail,
    int? lastPresenceRevision,
    DateTime? lastRealtimeEventAt,
    bool? isCachedSnapshot,
    bool? isPresenceStale,
  }) => DeviceDetailState(
    contextGeneration: contextGeneration,
    workspaceId: workspaceId,
    deviceId: deviceId,
    phase: phase,
    detail: detail ?? this.detail,
    realtimePhase: realtimePhase,
    lastPresenceRevision: lastPresenceRevision ?? this.lastPresenceRevision,
    lastRealtimeEventAt: lastRealtimeEventAt ?? this.lastRealtimeEventAt,
    isCachedSnapshot: isCachedSnapshot ?? this.isCachedSnapshot,
    isPresenceStale: isPresenceStale ?? this.isPresenceStale,
  );
}
