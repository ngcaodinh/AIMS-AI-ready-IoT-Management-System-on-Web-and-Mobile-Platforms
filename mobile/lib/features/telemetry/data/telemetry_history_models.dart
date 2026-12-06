/// Chất lượng mẫu telemetry theo hợp đồng v0.1.2 (FEAT-TN-012/014).
enum TelemetryQuality { good, nullValue, serverTime }

/// Nguồn đồng hồ của thời điểm hiệu lực; không được suy diễn chỉ từ quality.
enum TelemetryTimeBasis { device, server }

/// Độ phân giải truy vấn lịch sử FEAT-TN-014.
enum TelemetryResolution {
  raw('RAW', 'Dữ liệu gốc (RAW)'),
  minute('MINUTE', 'Theo phút'),
  hour('HOUR', 'Theo giờ');

  /// Gán mã wire và nhãn hiển thị tiếng Việt cố định.
  const TelemetryResolution(this.wireValue, this.label);

  final String wireValue;
  final String label;
}

/// Phép tổng hợp số học cho bucket MINUTE/HOUR; bị cấm khi resolution là RAW hoặc stream không phải NUMBER.
enum TelemetryAggregate {
  min('min', 'Tối thiểu (min)'),
  max('max', 'Tối đa (max)'),
  avg('avg', 'Trung bình (avg)'),
  count('count', 'Số mẫu (count)');

  /// Gán tên wire và nhãn giải thích phép tính.
  const TelemetryAggregate(this.wireValue, this.label);

  final String wireValue;
  final String label;
}

/// Mốc thời gian định sẵn dùng đồng bộ trên Web và Android theo FEAT-TN-014 §16.
enum TelemetryHistoryPreset {
  oneHour(Duration(hours: 1), '1 giờ'),
  twentyFourHours(Duration(hours: 24), '24 giờ'),
  sevenDays(Duration(days: 7), '7 ngày');

  /// Gán khoảng thời gian UTC và nhãn nút chọn.
  const TelemetryHistoryPreset(this.duration, this.label);

  final Duration duration;
  final String label;
}

/// Kiểu dữ liệu của stream từ pinned template FEAT-TN-005/010 để UI khóa aggregate sai kiểu.
enum TelemetryStreamValueType { number, boolean, stringValue, enumValue }

/// Mô tả một stream đã pin thuộc thiết bị để chọn lịch sử và xuất CSV.
final class TelemetryStreamDescriptor {
  /// Giữ key và metadata tối thiểu từ pinned snapshot, không chứa secret.
  /// Input
  /// Param: key — định danh stream bất biến trong templateVersion.
  /// Param: valueType — kiểu dữ liệu quy định quyền dùng aggregate số học.
  /// Param: unit — đơn vị đo gốc của stream, null nếu không có.
  /// Param: min — cận dưới hiển thị/thang đo từ templateSnapshot nếu có.
  /// Param: max — cận trên hiển thị/thang đo từ templateSnapshot nếu có.
  /// Param: writable — true khi direction là WRITE hoặc READ_WRITE (dùng cho guard actuator).
  const TelemetryStreamDescriptor({
    required this.key,
    required this.valueType,
    this.unit,
    this.min,
    this.max,
    this.writable = true,
  });

  final String key;
  final TelemetryStreamValueType valueType;
  final String? unit;
  final num? min;
  final num? max;
  final bool writable;

  /// Output: chỉ stream NUMBER mới hợp lệ với min/max/avg/count theo FEAT-TN-014.
  bool get supportsNumericAggregate =>
      valueType == TelemetryStreamValueType.number;
}

/// Khoảng thời gian nửa mở UTC `[from, to)` theo hợp đồng v0.1.2.
final class TelemetryRange {
  /// Giữ nguyên chuỗi UTC RFC3339 từ wire để đồng bộ đối chiếu giữa Web và Android.
  /// Input
  /// Param: from — mốc bắt đầu bao gồm (inclusive).
  /// Param: to — mốc kết thúc loại trừ (exclusive).
  const TelemetryRange({required this.from, required this.to});

  final String from;
  final String to;
}

/// Bộ đếm phân loại chất lượng điểm trong một bucket tổng hợp.
final class TelemetryQualityCounts {
  /// Lưu đủ ba bộ đếm bắt buộc để UI không coi dữ liệu mixed là GOOD.
  /// Input
  /// Param: good — số điểm có đồng hồ thiết bị tin cậy và giá trị hợp lệ.
  /// Param: nullCount — số điểm NULL thật.
  /// Param: serverTime — số điểm dùng giờ server do thiết bị chưa đồng bộ clock.
  const TelemetryQualityCounts({
    required this.good,
    required this.nullCount,
    required this.serverTime,
  });

  final int good;
  final int nullCount;
  final int serverTime;
}

/// Điểm dữ liệu thô (RAW) giữ nguyên phân biệt 0, null và provenance thời gian.
final class TelemetryRawPoint {
  /// Tạo bản ghi bất biến cho một point RAW từ GET telemetry.
  /// Input
  /// Param: pointId — UUID duy nhất của point đã commit.
  /// Param: effectiveAt — mốc thời gian sắp xếp/hiển thị chuẩn (DEVICE hoặc SERVER).
  /// Param: observedAt — thời gian do thiết bị gửi, có thể null với SERVER_TIME.
  /// Param: receivedAt — thời gian server nhận gói tin lần đầu.
  /// Param: value — giá trị gốc (num, bool, String hoặc null); 0 được giữ nguyên.
  /// Param: quality — phân loại chất lượng GOOD/NULL/SERVER_TIME.
  /// Param: timeBasis — nguồn đồng hồ DEVICE hoặc SERVER.
  const TelemetryRawPoint({
    required this.pointId,
    required this.effectiveAt,
    required this.observedAt,
    required this.receivedAt,
    required this.value,
    required this.quality,
    required this.timeBasis,
  });

  final String pointId;
  final String effectiveAt;
  final String? observedAt;
  final String receivedAt;
  final Object? value;
  final TelemetryQuality quality;
  final TelemetryTimeBasis timeBasis;
}

/// Bucket tổng hợp theo phút/giờ, tách bạch nullCount và gap=true.
final class TelemetryAggregateBucket {
  /// Tạo bản ghi bất biến cho một bucket từ GET telemetry.
  /// Input
  /// Param: bucketStart — đầu bucket UTC.
  /// Param: bucketEnd — cuối bucket UTC.
  /// Param: value — kết quả phép aggregate đang chọn; null nếu không có mẫu số học.
  /// Param: min — giá trị nhỏ nhất trên các mẫu số hợp lệ.
  /// Param: max — giá trị lớn nhất trên các mẫu số hợp lệ.
  /// Param: avg — trung bình cộng trên các mẫu số hợp lệ.
  /// Param: count — số điểm số học non-null (kể cả 0).
  /// Param: nullCount — số điểm NULL thật trong bucket.
  /// Param: gap — chỉ true khi count + nullCount == 0.
  /// Param: qualityCounts — phân rã số lượng theo GOOD/NULL/SERVER_TIME.
  /// Param: partial — true nếu bucket đầu/cuối bị cắt bởi range hoặc retention.
  const TelemetryAggregateBucket({
    required this.bucketStart,
    required this.bucketEnd,
    required this.value,
    required this.min,
    required this.max,
    required this.avg,
    required this.count,
    required this.nullCount,
    required this.gap,
    required this.qualityCounts,
    required this.partial,
  });

  final String bucketStart;
  final String bucketEnd;
  final num? value;
  final num? min;
  final num? max;
  final num? avg;
  final int count;
  final int nullCount;
  final bool gap;
  final TelemetryQualityCounts qualityCounts;
  final bool partial;
}

/// Kết quả chuẩn hóa của `GET /api/v1/devices/{id}/telemetry` theo schema v0.1.2.
final class TelemetryHistorySeries {
  /// Gom dữ liệu series và metadata retention/cursor cho chart và màn lịch sử.
  /// Input
  /// Param: deviceId — UUID thiết bị đã kiểm phạm vi.
  /// Param: stream — khóa stream được truy vấn.
  /// Param: unit — đơn vị hiển thị (hoặc literal 'count' khi aggregate=count).
  /// Param: resolution — độ phân giải thực tế của phản hồi.
  /// Param: aggregate — phép tổng hợp với bucket, null khi RAW.
  /// Param: requestedRange — khoảng UTC người dùng yêu cầu.
  /// Param: coverageRange — phần giao với retention 7 ngày, null nếu ngoài toàn bộ retention.
  /// Param: retentionTruncated — true nếu một phần hoặc toàn bộ range vượt quá retention.
  /// Param: snapshotAt — thời điểm server đọc dữ liệu.
  /// Param: totalItems — tổng số item toàn chuỗi (giới hạn tối đa 1000).
  /// Param: rawItems — danh sách điểm RAW khi resolution là RAW.
  /// Param: bucketItems — danh sách bucket khi resolution là MINUTE/HOUR.
  /// Param: nextCursor — cursor trang kế tiếp, null khi đã hết trang.
  const TelemetryHistorySeries({
    required this.deviceId,
    required this.stream,
    required this.unit,
    required this.resolution,
    required this.aggregate,
    required this.requestedRange,
    required this.coverageRange,
    required this.retentionTruncated,
    required this.snapshotAt,
    required this.totalItems,
    this.rawItems = const [],
    this.bucketItems = const [],
    this.nextCursor,
  });

  final String deviceId;
  final String stream;
  final String? unit;
  final TelemetryResolution resolution;
  final TelemetryAggregate? aggregate;
  final TelemetryRange requestedRange;
  final TelemetryRange? coverageRange;
  final bool retentionTruncated;
  final String snapshotAt;
  final int totalItems;
  final List<TelemetryRawPoint> rawItems;
  final List<TelemetryAggregateBucket> bucketItems;
  final String? nextCursor;

  /// Output: true khi không còn điểm nào hoặc toàn bộ range nằm ngoài retention.
  bool get isEmpty => rawItems.isEmpty && bucketItems.isEmpty;
}

/// Bộ tham số truy vấn gửi qua ranh giới repository lịch sử.
final class TelemetryHistoryQuery {
  /// Tạo yêu cầu truy vấn hợp lệ theo hợp đồng FEAT-TN-014.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành dùng cho header X-Workspace-Id.
  /// Param: deviceId — UUID thiết bị cần đọc.
  /// Param: stream — một stream key duy nhất.
  /// Param: fromUtc — mốc bắt đầu UTC RFC3339.
  /// Param: toUtc — mốc kết thúc UTC RFC3339.
  /// Param: resolution — RAW/MINUTE/HOUR.
  /// Param: aggregate — bắt buộc null nếu resolution là RAW.
  /// Param: cursor — cursor trang tiếp theo cùng filter/scope, nếu có.
  /// Param: limit — kích thước trang 1..100, mặc định 20.
  const TelemetryHistoryQuery({
    required this.workspaceId,
    required this.deviceId,
    required this.stream,
    required this.fromUtc,
    required this.toUtc,
    this.resolution = TelemetryResolution.raw,
    this.aggregate,
    this.cursor,
    this.limit = 20,
  });

  final String workspaceId;
  final String deviceId;
  final String stream;
  final String fromUtc;
  final String toUtc;
  final TelemetryResolution resolution;
  final TelemetryAggregate? aggregate;
  final String? cursor;
  final int limit;
}

/// Bộ tham số xuất CSV đồng bộ qua `GET /api/v1/devices/{id}/telemetry/export` (FEAT-TN-015).
final class TelemetryExportRequest {
  /// Tạo yêu cầu export tối đa 64 stream keys và tối đa 10.000 dòng do server preflight.
  /// Input
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: deviceId — UUID thiết bị nguồn.
  /// Param: streams — danh sách 1..64 stream keys duy nhất.
  /// Param: fromUtc — mốc bắt đầu UTC.
  /// Param: toUtc — mốc kết thúc UTC.
  /// Param: resolution — RAW/MINUTE/HOUR.
  /// Param: aggregate — chỉ hợp lệ khi resolution là MINUTE/HOUR và mọi stream đều NUMBER.
  const TelemetryExportRequest({
    required this.workspaceId,
    required this.deviceId,
    required this.streams,
    required this.fromUtc,
    required this.toUtc,
    this.resolution = TelemetryResolution.raw,
    this.aggregate,
  });

  final String workspaceId;
  final String deviceId;
  final List<String> streams;
  final String fromUtc;
  final String toUtc;
  final TelemetryResolution resolution;
  final TelemetryAggregate? aggregate;
}

/// Trạng thái trung thực của quy trình tải và lưu/chia sẻ CSV trên Android theo FEAT-TN-015 §8.3.
enum CsvExportPhase {
  idle,
  preparing,
  downloadedToAppTemp,
  sharedOrSaved,
  zeroRows,
  queryTooLarge,
  scopeDenied,
  incomplete,
  failed,
}

/// Siêu dữ liệu phản hồi từ header CSV v0.1.2 và tệp tạm nội bộ trên thiết bị.
final class CsvExportReceipt {
  /// Ghi nhận kết quả thật từ header HTTP và thao tác OS save/share, không bịa hoàn tất.
  /// Input
  /// Param: requestedRange — giá trị header X-Export-Requested-Range.
  /// Param: coverageRange — giá trị header X-Export-Coverage-Range (có thể 'none').
  /// Param: retentionTruncated — cờ cắt retention từ server.
  /// Param: rowCount — số dòng dữ liệu (0..10000), không tính header CSV.
  /// Param: filename — tên file an toàn do server sinh (telemetry-{uuid}-{ts}.csv).
  /// Param: tempFilePath — đường dẫn tệp tạm phân vùng theo account/workspace trước khi OS xử lý.
  const CsvExportReceipt({
    required this.requestedRange,
    required this.coverageRange,
    required this.retentionTruncated,
    required this.rowCount,
    required this.filename,
    this.tempFilePath,
  });

  final String requestedRange;
  final String coverageRange;
  final bool retentionTruncated;
  final int rowCount;
  final String filename;
  final String? tempFilePath;
}

/// Các lỗi nghiệp vụ đã chuẩn hóa từ contract Telemetry/CSV (014/015).
enum TelemetryFailureKind {
  validationError,
  queryTooLarge,
  aggregateUnsupported,
  cursorInvalid,
  scopeRequired,
  resourceNotFound,
  unauthorized,
  networkUnavailable,
  incompleteTransfer,
  platformUnavailable,
}

/// Ngoại lệ typed giúp UI hiển thị gợi ý thu hẹp range, reset cursor hoặc xử lý mất quyền.
final class TelemetryRepositoryException implements Exception {
  /// Tạo lỗi đã khử thông tin nhạy cảm cho presentation layer.
  /// Input
  /// Param: kind — mã phân loại lỗi khớp contract 014/015.
  /// Param: message — thông điệp tiếng Việt an toàn để hiển thị cho người dùng.
  const TelemetryRepositoryException(this.kind, this.message);

  final TelemetryFailureKind kind;
  final String message;
}

/// Ranh giới repository sản phẩm cho lịch sử telemetry và xuất CSV (Codex nối logic HTTP thật).
abstract interface class TelemetryRepository {
  /// Tải một trang lịch sử RAW hoặc bucket tổng hợp theo context workspace hiện tại.
  /// Input
  /// Param: query — tham số lọc UTC và cursor nếu phân trang tiếp.
  /// Output: DTO TelemetryHistorySeries đã kiểm schema v0.1.2.
  Future<TelemetryHistorySeries> fetchHistory(TelemetryHistoryQuery query);

  /// Tải đủ bytes CSV về tệp tạm phân vùng và chuẩn bị chia sẻ/lưu qua OS.
  /// Input
  /// Param: request — tham số export hợp lệ theo FEAT-TN-015.
  /// Output: biên nhận header và đường dẫn tệp tạm nội bộ khi nhận đủ body.
  Future<CsvExportReceipt> downloadCsv(TelemetryExportRequest request);
}

/// Cầu nối nền tảng Android để lưu hoặc chia sẻ tệp CSV tạm an toàn (chưa có plugin ở pubspec.yaml).
abstract interface class CsvPlatformSharePort {
  /// Mở hộp thoại lưu hoặc chia sẻ hệ điều hành cho tệp CSV đã tải đủ bytes.
  /// Input
  /// Param: receipt — biên nhận chứa filename và đường dẫn tệp tạm nội bộ.
  /// Output: true nếu người dùng hoàn tất mở share/save qua OS, false nếu hủy.
  Future<bool> shareOrSaveCsv(CsvExportReceipt receipt);

  /// Dọn tệp tạm nội bộ khi hủy, thất bại, đổi workspace hoặc đăng xuất theo FEAT-TN-015 §8.3.
  /// Input
  /// Param: workspaceId — nếu null thì dọn toàn bộ tệp tạm của tài khoản hiện tại.
  Future<void> cleanupTempExports({String? workspaceId});
}
