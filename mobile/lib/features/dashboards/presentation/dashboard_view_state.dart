import '../../commands/data/command_models.dart';
import '../data/dashboard_detail.dart';
import '../data/dashboard_runtime_models.dart';

/// Khóa chuẩn hóa lưu trạng thái actuator ngoài widget (chia sẻ khi nhiều widget cùng trỏ một actuator).
/// Input
/// Param: deviceId — UUID thiết bị.
/// Param: actuatorKey — khóa capability điều khiển.
/// Output: khóa chuỗi chuẩn hóa chữ thường phần UUID để so khớp nhất quán.
String actuatorSnapshotKey(String deviceId, String actuatorKey) =>
    '${deviceId.toLowerCase()}::$actuatorKey';

/// Snapshot trình bày bất biến cho màn chi tiết dashboard 6 widget (FEAT-TN-021).
final class DashboardViewState {
  /// Gom cấu hình dashboard, runtime thiết bị đã dedupe, chart và trạng thái lệnh theo actuator.
  /// Input
  /// Param: generation — thế hệ context hiện tại; mọi callback cũ lệch generation bị từ chối.
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: workspaceName — tên workspace để hiển thị ngữ cảnh.
  /// Param: dashboardId — UUID dashboard đang mở.
  /// Param: syncPhase — trạng thái đồng bộ tổng thể (021-B / 042 / 043).
  /// Param: realtimeConnected — chỉ true sau khi WS ticket + subscribe ACK hoàn tất.
  /// Param: readResult — kết quả parser 021-A (DashboardDetail hoặc DashboardReadOnly).
  /// Param: deniedBindings — tập binding mất quyền hoặc không tồn tại ở runtime.
  /// Param: devicesById — map deviceId chữ thường → runtime thiết bị đã dedupe.
  /// Param: chartsByWidgetId — map widgetId → dữ liệu/lỗi của widget CHART.
  /// Param: actuatorSnapshots — map khóa actuatorSnapshotKey → trạng thái lệnh/reported chung.
  /// Param: lastSyncedAt — thời điểm đồng bộ thành công gần nhất UTC (dùng khi offline/stale).
  /// Param: errorMessage — thông điệp lỗi an toàn cho banner màn hình nếu có.
  DashboardViewState({
    required this.generation,
    required this.workspaceId,
    required this.workspaceName,
    required this.dashboardId,
    required this.syncPhase,
    this.realtimeConnected = false,
    this.readResult,
    Set<DashboardBinding> deniedBindings = const {},
    Map<String, DashboardDeviceRuntime> devicesById = const {},
    Map<String, DashboardChartRuntime> chartsByWidgetId = const {},
    Map<String, ActuatorCommandSnapshot> actuatorSnapshots = const {},
    this.lastSyncedAt,
    this.errorMessage,
  }) : deniedBindings = Set.unmodifiable(deniedBindings),
       devicesById = Map.unmodifiable(devicesById),
       chartsByWidgetId = Map.unmodifiable(chartsByWidgetId),
       actuatorSnapshots = Map.unmodifiable(actuatorSnapshots);

  final int generation;
  final String workspaceId;
  final String workspaceName;
  final String dashboardId;
  final DashboardSyncPhase syncPhase;
  final bool realtimeConnected;
  final DashboardReadResult? readResult;
  final Set<DashboardBinding> deniedBindings;
  final Map<String, DashboardDeviceRuntime> devicesById;
  final Map<String, DashboardChartRuntime> chartsByWidgetId;
  final Map<String, ActuatorCommandSnapshot> actuatorSnapshots;
  final String? lastSyncedAt;
  final String? errorMessage;

  /// Output: chỉ mở khả năng gửi lệnh khi sync xong hoàn toàn và có kênh realtime sau ACK.
  bool get isControlSyncReady =>
      syncPhase == DashboardSyncPhase.ready && realtimeConnected;

  /// Tra runtime thiết bị theo binding mà không phân biệt hoa/thường UUID.
  /// Input
  /// Param: deviceId — UUID thiết bị của widget.
  /// Output: DashboardDeviceRuntime hoặc null nếu chưa tải xong.
  DashboardDeviceRuntime? deviceFor(String deviceId) =>
      devicesById[deviceId.toLowerCase()];

  /// Tra trạng thái lệnh dùng chung ngoài widget cho cặp (deviceId, actuatorKey).
  /// Input
  /// Param: deviceId — UUID thiết bị.
  /// Param: actuatorKey — khóa capability điều khiển.
  /// Output: ActuatorCommandSnapshot hoặc null nếu chưa có dữ liệu lệnh.
  ActuatorCommandSnapshot? actuatorFor(String deviceId, String actuatorKey) =>
      actuatorSnapshots[actuatorSnapshotKey(deviceId, actuatorKey)];
}
