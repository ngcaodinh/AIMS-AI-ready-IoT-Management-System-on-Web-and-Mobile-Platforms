import '../../commands/data/command_models.dart';
import '../../telemetry/data/telemetry_history_models.dart';
import 'dashboard_detail.dart';
import 'dashboard_list_item.dart';

/// Trạng thái vòng đời thiết bị từ hợp đồng FEAT-TN-007/010.
enum DeviceLifecycleState { registered, active, suspended, archived }

/// Trạng thái kết nối vật lý của thiết bị; UNKNOWN không được coi là OFFLINE hay ONLINE.
enum DeviceConnectivityState { online, offline, unknown }

/// Chế độ bảo trì thiết bị từ hợp đồng device-detail.v1.json.
enum DeviceMaintenanceState { none, ota }

/// Trạng thái đồng bộ đồng hồ thiết bị (tiền điều kiện FEAT-TN-010/016 chưa chốt wire ở v0.1.2).
enum DeviceClockStatus { synced, unsynced, unknown }

/// Trạng thái chứng chỉ thiết bị từ hợp đồng device-detail.v1.json.
enum DeviceCredentialState { provisioning, active, revocationPending, revoked }

/// Trạng thái đồng bộ tổng thể của màn dashboard theo 021-B / FEAT-TN-042 / FEAT-TN-043.
enum DashboardSyncPhase {
  loading,
  syncing,
  ready,
  partialSync,
  offline,
  realtimeDisconnected,
  authRequired,
  notFound,
  error,
}

/// Điểm đo mới nhất cho một stream (ranh giới giao diện chờ hợp đồng `010 telemetry/latest` chốt).
final class LatestStreamReading {
  /// Giữ nguyên phân biệt số 0, giá trị null và provenance đồng hồ DEVICE/SERVER.
  /// Input
  /// Param: key — stream key đã pin.
  /// Param: value — giá trị mới nhất (num, bool, String hoặc null khi point NULL).
  /// Param: quality — chất lượng mẫu GOOD/NULL/SERVER_TIME.
  /// Param: observedAt — thời gian thiết bị, có thể null khi SERVER_TIME.
  /// Param: receivedAt — thời gian server nhận mẫu.
  /// Param: effectiveAt — thời gian hiệu lực dùng tính độ cũ (>15s) và hiển thị.
  /// Param: timeBasis — nguồn đồng hồ DEVICE hoặc SERVER.
  /// Param: pointId — UUID của point đã commit.
  /// Param: isStale — cờ đánh dấu dữ liệu đã quá ngưỡng freshness (15s theo 010).
  const LatestStreamReading({
    required this.key,
    required this.value,
    required this.quality,
    required this.observedAt,
    required this.receivedAt,
    required this.effectiveAt,
    required this.timeBasis,
    required this.pointId,
    this.isStale = false,
  });

  final String key;
  final Object? value;
  final TelemetryQuality quality;
  final String? observedAt;
  final String receivedAt;
  final String effectiveAt;
  final TelemetryTimeBasis timeBasis;
  final String pointId;
  final bool isStale;
}

/// Thông tin thiết bị đã tổng hợp cho các widget cùng trỏ tới một Device (dedupe theo deviceId).
final class DashboardDeviceRuntime {
  /// Lưu trạng thái runtime đã kiểm từ GET device detail/latest (010) để mở hoặc khóa control.
  /// Input
  /// Param: deviceId — UUID thiết bị.
  /// Param: deviceName — tên hiển thị plain text.
  /// Param: lifecycle — trạng thái vòng đời thiết bị.
  /// Param: connectivity — ONLINE/OFFLINE/UNKNOWN.
  /// Param: maintenance — NONE hoặc OTA.
  /// Param: credentialStatus — chỉ ACTIVE mới đủ điều kiện điều khiển.
  /// Param: clockStatus — SYNCED/UNSYNCED/UNKNOWN (tiền điều kiện 010/016).
  /// Param: lastSeen — mốc lần cuối thấy thiết bị UTC nếu có.
  /// Param: presenceVersion — bộ đếm presence tách khỏi config revision (chờ 010 wire).
  /// Param: snapshotAt — thời điểm server đọc snapshot.
  /// Param: streams — metadata các stream đã pin trong templateSnapshot.
  /// Param: latestByStream — bản đồ streamKey → LatestStreamReading (trống nếu chưa có điểm).
  /// Param: authorized — false nếu device bị thu hồi quyền hoặc trả 404 sau khi lưu dashboard.
  const DashboardDeviceRuntime({
    required this.deviceId,
    required this.deviceName,
    this.ownerId,
    required this.lifecycle,
    required this.connectivity,
    required this.maintenance,
    required this.credentialStatus,
    this.clockStatus = DeviceClockStatus.unknown,
    this.lastSeen,
    this.presenceVersion,
    this.snapshotAt,
    this.streams = const {},
    this.latestByStream = const {},
    this.authorized = true,
    this.presenceControlBlockReason,
  });

  final String deviceId;
  final String deviceName;
  final String? ownerId;
  final DeviceLifecycleState lifecycle;
  final DeviceConnectivityState connectivity;
  final DeviceMaintenanceState maintenance;
  final DeviceCredentialState credentialStatus;
  final DeviceClockStatus clockStatus;
  final String? lastSeen;
  final int? presenceVersion;
  final String? snapshotAt;
  final Map<String, TelemetryStreamDescriptor> streams;
  final Map<String, LatestStreamReading> latestByStream;
  final bool authorized;
  final String? presenceControlBlockReason;

  /// Kiểm tra stream/actuator có cho phép ghi lệnh hay chỉ đọc (READ).
  /// Input
  /// Param: streamKey — khóa stream/actuator cần kiểm tra.
  /// Output: `true` chỉ khi tìm thấy stream trong pinned snapshot và `writable == true`.
  bool isStreamWritable(String streamKey) =>
      streams[streamKey]?.writable ?? false;

  /// Tạo bản sao cập nhật các trường presence/telemetry mới nhất mà không làm rơi metadata đã pin.
  DashboardDeviceRuntime copyWith({
    DeviceLifecycleState? lifecycle,
    DeviceConnectivityState? connectivity,
    DeviceMaintenanceState? maintenance,
    DeviceCredentialState? credentialStatus,
    DeviceClockStatus? clockStatus,
    String? lastSeen,
    int? presenceVersion,
    String? snapshotAt,
    Map<String, LatestStreamReading>? latestByStream,
    bool? authorized,
    String? presenceControlBlockReason,
    bool clearPresenceControlBlockReason = false,
  }) => DashboardDeviceRuntime(
    deviceId: deviceId,
    deviceName: deviceName,
    ownerId: ownerId,
    lifecycle: lifecycle ?? this.lifecycle,
    connectivity: connectivity ?? this.connectivity,
    maintenance: maintenance ?? this.maintenance,
    credentialStatus: credentialStatus ?? this.credentialStatus,
    clockStatus: clockStatus ?? this.clockStatus,
    lastSeen: lastSeen ?? this.lastSeen,
    presenceVersion: presenceVersion ?? this.presenceVersion,
    snapshotAt: snapshotAt ?? this.snapshotAt,
    streams: streams,
    latestByStream: latestByStream ?? this.latestByStream,
    authorized: authorized ?? this.authorized,
    presenceControlBlockReason: clearPresenceControlBlockReason
        ? null
        : (presenceControlBlockReason ?? this.presenceControlBlockReason),
  );

  /// Kiểm tra toàn bộ điều kiện phần cứng/phiên thiết bị trước khi cho phép gửi SET_VALUE.
  /// Output: null nếu đủ điều kiện, hoặc lý do khóa hiển thị rõ ràng trên widget điều khiển.
  String? get controlBlockReason {
    if (!authorized) return 'Không còn quyền truy cập thiết bị';
    if (presenceControlBlockReason != null) {
      return presenceControlBlockReason;
    }
    if (lifecycle != DeviceLifecycleState.active) {
      return 'Thiết bị chưa ở trạng thái ACTIVE';
    }
    if (maintenance == DeviceMaintenanceState.ota) {
      return 'Thiết bị đang bảo trì OTA';
    }
    if (credentialStatus != DeviceCredentialState.active) {
      return 'Chứng chỉ thiết bị chưa sẵn sàng';
    }
    if (connectivity != DeviceConnectivityState.online) {
      return connectivity == DeviceConnectivityState.offline
          ? 'Thiết bị đang OFFLINE'
          : 'Trạng thái kết nối chưa xác định';
    }
    if (clockStatus != DeviceClockStatus.synced) {
      return 'Đồng hồ thiết bị chưa đồng bộ';
    }
    return null;
  }
}

/// Trạng thái tải dữ liệu cục bộ của riêng một widget (loading/empty/error/cap tách biệt).
enum WidgetDataStatus {
  loading,
  ready,
  empty,
  queryTooLarge,
  unavailable,
  error,
}

/// Dữ liệu hiển thị cho một widget `CHART` đã gom theo khóa truy vấn lịch sử.
final class DashboardChartRuntime {
  /// Giữ series lịch sử hoặc trạng thái lỗi riêng của widget CHART mà không ảnh hưởng sibling.
  /// Input
  /// Param: status — trạng thái tải lịch sử của riêng widget này.
  /// Param: series — dữ liệu chuỗi thời gian khi tải thành công.
  /// Param: errorMessage — thông báo lỗi an toàn (ví dụ vượt giới hạn 1000 điểm).
  const DashboardChartRuntime({
    required this.status,
    this.series,
    this.errorMessage,
  });

  final WidgetDataStatus status;
  final TelemetryHistorySeries? series;
  final String? errorMessage;
}

/// Ranh giới repository sản phẩm cho màn danh sách và runtime dashboard (020/021/042/043).
abstract interface class DashboardRepository {
  /// Tải danh sách dashboard thuộc owner hiện tại qua `GET /api/v1/dashboards`.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: cursor — cursor trang tiếp theo nếu phân trang.
  /// Output: trang DashboardListPage đã kiểm schema.
  Future<DashboardListPage> listDashboards(
    String workspaceId, {
    String? cursor,
  });

  /// Tải và phân tích cấu hình dashboard qua `GET /api/v1/dashboards/{id}` bằng parser 021-A.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: dashboardId — UUID dashboard cần đọc.
  /// Output: DashboardReadResult (DashboardDetail hợp lệ hoặc DashboardReadOnly fallback).
  Future<DashboardReadResult> getDashboard(
    String workspaceId,
    String dashboardId,
  );

  /// Đọc thông tin thiết bị và latest snapshot đã dedupe (chờ hợp đồng 010 latest/presence chốt).
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: deviceId — UUID thiết bị cần đọc.
  /// Output: DashboardDeviceRuntime hoặc authorized=false khi 404.
  Future<DashboardDeviceRuntime> getDeviceRuntime(
    String workspaceId,
    String deviceId,
  );

  /// Khởi tạo hoặc đồng bộ lại snapshot cho một actuator theo ranh giới FEAT-TN-016–019.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: deviceId — UUID thiết bị.
  /// Param: actuatorKey — khóa actuator cần đọc trạng thái lệnh.
  /// Output: ActuatorCommandSnapshot hiện tại.
  Future<ActuatorCommandSnapshot> getActuatorSnapshot(
    String workspaceId,
    String deviceId,
    String actuatorKey,
  );
}
