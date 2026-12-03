import '../data/telemetry_history_models.dart';

/// Trạng thái tải lịch sử telemetry của một thiết bị theo FEAT-TN-014.
enum TelemetryHistoryPhase {
  loading,
  ready,
  loadingMore,
  queryTooLarge,
  aggregateUnsupported,
  cursorInvalid,
  notFound,
  unauthorized,
  offline,
  error,
}

/// Snapshot trình bày bất biến cho màn hình Lịch sử & Xuất CSV (FEAT-TN-014/015).
final class TelemetryHistoryState {
  /// Chụp toàn bộ filter, dữ liệu chuỗi, trạng thái CSV và generation hiện tại.
  /// Input
  /// Param: generation — thế hệ context; mọi callback từ workspace/device cũ bị từ chối.
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: deviceId — UUID thiết bị đang xem.
  /// Param: deviceName — tên thiết bị plain text.
  /// Param: availableStreams — danh sách stream từ pinned templateSnapshot.
  /// Param: selectedStream — stream đang truy vấn lịch sử.
  /// Param: selectedPreset — preset UTC 1h/24h/7d đang chọn.
  /// Param: resolution — RAW/MINUTE/HOUR.
  /// Param: aggregate — phép tổng hợp cho bucket (luôn null khi RAW).
  /// Param: phase — trạng thái tải/lỗi/rỗng của chuỗi lịch sử.
  /// Param: series — dữ liệu chuỗi thời gian đã tải, null khi chưa có hoặc bị thu hồi quyền.
  /// Param: exportStreams — các stream được chọn để xuất CSV (1..64).
  /// Param: exportPhase — trạng thái tải/lưu/chia sẻ CSV theo FEAT-TN-015.
  /// Param: exportReceipt — thông tin header và tệp tạm của lần export gần nhất.
  /// Param: exportErrorMessage — thông điệp lỗi xuất CSV an toàn nếu có.
  /// Param: errorMessage — thông điệp lỗi tải lịch sử an toàn nếu có.
  /// Param: lastSyncedAt — mốc đồng bộ gần nhất khi xem cache offline read-only.
  TelemetryHistoryState({
    required this.generation,
    required this.workspaceId,
    required this.deviceId,
    required this.deviceName,
    required List<TelemetryStreamDescriptor> availableStreams,
    required this.selectedStream,
    required this.selectedPreset,
    required this.resolution,
    this.aggregate,
    required this.phase,
    this.series,
    List<String>? exportStreams,
    this.exportPhase = CsvExportPhase.idle,
    this.exportReceipt,
    this.exportErrorMessage,
    this.errorMessage,
    this.lastSyncedAt,
  }) : availableStreams = List.unmodifiable(availableStreams),
       exportStreams = List.unmodifiable(exportStreams ?? [selectedStream]);

  final int generation;
  final String workspaceId;
  final String deviceId;
  final String deviceName;
  final List<TelemetryStreamDescriptor> availableStreams;
  final String selectedStream;
  final TelemetryHistoryPreset selectedPreset;
  final TelemetryResolution resolution;
  final TelemetryAggregate? aggregate;
  final TelemetryHistoryPhase phase;
  final TelemetryHistorySeries? series;
  final List<String> exportStreams;
  final CsvExportPhase exportPhase;
  final CsvExportReceipt? exportReceipt;
  final String? exportErrorMessage;
  final String? errorMessage;
  final String? lastSyncedAt;

  /// Output: tìm mô tả của stream đang chọn để kiểm hỗ trợ aggregate số học.
  TelemetryStreamDescriptor? get activeStreamDescriptor {
    for (final stream in availableStreams) {
      if (stream.key == selectedStream) return stream;
    }
    return null;
  }

  /// Output: còn trang kế tiếp trong giới hạn 1000 điểm khi có nextCursor hợp lệ.
  bool get hasMore => series?.nextCursor != null;

  /// Output: chỉ cho phép xuất CSV khi đang có kết nối và có ít nhất 1 stream (tối đa 64).
  bool get canExportCsv =>
      phase != TelemetryHistoryPhase.offline &&
      phase != TelemetryHistoryPhase.unauthorized &&
      phase != TelemetryHistoryPhase.notFound &&
      exportPhase != CsvExportPhase.preparing &&
      exportStreams.isNotEmpty &&
      exportStreams.length <= 64;
}
