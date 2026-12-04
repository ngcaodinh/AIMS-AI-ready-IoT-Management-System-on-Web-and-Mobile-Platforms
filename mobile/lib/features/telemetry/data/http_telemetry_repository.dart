import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../../../core/validation/batch_wire.dart';
import '../../auth/data/workspace_transport.dart';
import 'telemetry_history_models.dart';

final class HttpTelemetryRepository implements TelemetryRepository {
  /// Dùng transport phiên và thư mục tạm riêng cho các bản xuất của màn hình.
  HttpTelemetryRepository(this._transport, {Directory? tempRoot})
    : _tempRoot = tempRoot;

  final WorkspaceTransport _transport;
  final Directory? _tempRoot;
  final _exports = <String, Directory>{};

  /// Đọc một trang đã phân quyền và so khớp phạm vi với bộ lọc gốc.
  @override
  Future<TelemetryHistorySeries> fetchHistory(
    TelemetryHistoryQuery query,
  ) async {
    try {
      final response = await _transport(
        query.workspaceId,
        WorkspaceRequest(
          ['devices', wireUuid(query.deviceId), 'telemetry'],
          query: {
            ..._filter(
              query.fromUtc,
              query.toUtc,
              [query.stream],
              query.resolution,
              query.aggregate,
            ),
            'limit': '${wireInt(query.limit, min: 1, max: 100)}',
            if (wireCursor(query.cursor) case final cursor?) 'cursor': cursor,
          },
        ),
      );
      final series = parseTelemetryHistory(response.json);
      if (!sameWireId(series.deviceId, query.deviceId) ||
          series.stream != query.stream ||
          series.resolution != query.resolution ||
          (query.aggregate != null && series.aggregate != query.aggregate) ||
          !_sameRange(series.requestedRange, query.fromUtc, query.toUtc) ||
          series.rawItems.length + series.bucketItems.length > query.limit) {
        throw const FormatException('MISMATCHED_HISTORY');
      }
      return series;
    } on WorkspaceFailure catch (error) {
      throw _telemetryFailure(error);
    } on FormatException {
      throw const TelemetryRepositoryException(
        TelemetryFailureKind.validationError,
        'Không thể xác minh dữ liệu lịch sử.',
      );
    }
  }

  /// Chỉ tạo tệp tạm sau khi transport đã nhận đủ nội dung và metadata hợp lệ.
  @override
  Future<CsvExportReceipt> downloadCsv(TelemetryExportRequest request) async {
    Directory? directory;
    try {
      final response = await _transport(
        request.workspaceId,
        WorkspaceRequest(
          ['devices', wireUuid(request.deviceId), 'telemetry', 'export'],
          query: _filter(
            request.fromUtc,
            request.toUtc,
            request.streams,
            request.resolution,
            request.aggregate,
          ),
          csv: true,
        ),
      );
      final receipt = parseCsvHeaders(response.headers);
      final requested = _headerRange(receipt.requestedRange);
      if (!_sameRange(requested, request.fromUtc, request.toUtc)) {
        throw const FormatException('MISMATCHED_CSV_RANGE');
      }
      // UTF-8 không hợp lệ không được đưa sang ứng dụng bên ngoài.
      utf8.decode(response.bytes);
      final root = await _exportDirectory();
      directory = await root.createTemp('nexa-csv-');
      final file = File(
        '${directory.path}${Platform.pathSeparator}${receipt.filename}',
      );
      await file.writeAsBytes(response.bytes, flush: true);
      _exports[file.path] = directory;
      return CsvExportReceipt(
        requestedRange: receipt.requestedRange,
        coverageRange: receipt.coverageRange,
        retentionTruncated: receipt.retentionTruncated,
        rowCount: receipt.rowCount,
        filename: receipt.filename,
        tempFilePath: file.path,
      );
    } on WorkspaceFailure catch (error) {
      throw _telemetryFailure(error);
    } on FormatException {
      throw const TelemetryRepositoryException(
        TelemetryFailureKind.incompleteTransfer,
        'Không thể xác minh tệp CSV.',
      );
    } on Exception {
      if (directory != null) await _deleteExport(directory);
      throw const TelemetryRepositoryException(
        TelemetryFailureKind.incompleteTransfer,
        'Không thể chuẩn bị tệp CSV.',
      );
    }
  }

  /// Dùng vùng cache private của Android để tệp có thể được native xác minh.
  Future<Directory> _exportDirectory() async {
    if (_tempRoot case final root?) return root;
    if (!Platform.isAndroid) return Directory.systemTemp;
    const platform = MethodChannel('dev.nexa.nexa_iot/batch1');
    final path = await platform.invokeMethod<String>('csvCacheDirectory');
    if (path == null) throw const FileSystemException('CSV_TEMP_UNAVAILABLE');
    return Directory(path);
  }

  /// Chỉ dọn thư mục tạm do repository tạo, không dùng đường dẫn tùy ý.
  Future<void> discardCsv(CsvExportReceipt? receipt) async {
    final directory = _exports.remove(receipt?.tempFilePath);
    if (directory != null) await _deleteExport(directory);
  }

  /// Dọn tệp tạm còn sót khi màn hình đóng hoặc scope bị khóa.
  Future<void> discardExports() async {
    final directories = _exports.values.toList();
    _exports.clear();
    for (final directory in directories) {
      await _deleteExport(directory);
    }
  }
}

/// Chuyển filter đã kiểm thành query, không tự thêm aggregate cho RAW.
Map<String, String> _filter(
  String from,
  String to,
  List<String> streams,
  TelemetryResolution resolution,
  TelemetryAggregate? aggregate,
) {
  _historyRange({'from': from, 'to': to});
  if (streams.isEmpty ||
      streams.length > 64 ||
      streams.toSet().length != streams.length ||
      streams.any((stream) => stream.isEmpty || stream.contains(',')) ||
      (resolution == TelemetryResolution.raw && aggregate != null)) {
    throw const FormatException('INVALID_HISTORY_QUERY');
  }
  return {
    'from': from,
    'to': to,
    'stream': streams.join(','),
    'resolution': resolution.wireValue,
    if (aggregate != null) 'aggregate': aggregate.wireValue,
  };
}

/// Giải mã trang history theo nhánh RAW hoặc bucket của v0.1.2.
TelemetryHistorySeries parseTelemetryHistory(Object? value) {
  final body = wireObject(value, {
    'deviceId',
    'stream',
    'unit',
    'resolution',
    'aggregate',
    'requestedRange',
    'coverageRange',
    'retentionTruncated',
    'snapshotAt',
    'totalItems',
    'items',
    'nextCursor',
  });
  final resolution = wireEnum({
    for (final value in TelemetryResolution.values) value.wireValue: value,
  }, body['resolution']);
  final raw = resolution == TelemetryResolution.raw;
  final aggregate = body['aggregate'];
  if (raw != (aggregate == null))
    throw const FormatException('INVALID_HISTORY_RESOLUTION');
  final items = wireType<List<Object?>>(body['items']);
  final total = wireInt(body['totalItems'], max: 1000);
  if (items.length > 100 || items.length > total)
    throw const FormatException('INVALID_HISTORY_SIZE');
  final stream = wireType<String>(body['stream']);
  if (stream.isEmpty) throw const FormatException('INVALID_STREAM');
  return TelemetryHistorySeries(
    deviceId: wireUuid(body['deviceId']),
    stream: stream,
    unit: wireType<String?>(body['unit']),
    resolution: resolution,
    aggregate: raw
        ? null
        : wireEnum({
            for (final value in TelemetryAggregate.values)
              value.wireValue: value,
          }, aggregate),
    requestedRange: _historyRange(body['requestedRange']),
    coverageRange: body['coverageRange'] == null
        ? null
        : _historyRange(body['coverageRange']),
    retentionTruncated: wireType<bool>(body['retentionTruncated']),
    snapshotAt: wireUtc(body['snapshotAt']),
    totalItems: total,
    rawItems: raw ? List.unmodifiable(items.map(_rawPoint)) : const [],
    bucketItems: raw ? const [] : List.unmodifiable(items.map(_bucket)),
    nextCursor: wireCursor(body['nextCursor']),
  );
}

/// Đọc hai mốc UTC có thứ tự; coverage vắng được xử lý tại envelope.
TelemetryRange _historyRange(Object? value) {
  final pair = wireObject(value, {'from', 'to'});
  final from = wireUtc(pair['from']);
  final to = wireUtc(pair['to']);
  if (!DateTime.parse(from).isBefore(DateTime.parse(to))) {
    throw const FormatException('INVALID_HISTORY_RANGE');
  }
  return TelemetryRange(from: from, to: to);
}

/// So thời điểm tương đương khi provider chuẩn hóa số chữ số thập phân.
bool _sameRange(TelemetryRange range, String from, String to) =>
    DateTime.parse(range.from) == DateTime.parse(from) &&
    DateTime.parse(range.to) == DateTime.parse(to);

/// Giữ null và provenance độc lập, tránh biến NULL hoặc SERVER_TIME thành GOOD.
TelemetryRawPoint _rawPoint(Object? value) {
  final point = wireObject(value, {
    'pointId',
    'effectiveAt',
    'observedAt',
    'receivedAt',
    'value',
    'quality',
    'timeBasis',
  });
  final quality = wireEnum({
    'GOOD': TelemetryQuality.good,
    'NULL': TelemetryQuality.nullValue,
    'SERVER_TIME': TelemetryQuality.serverTime,
  }, point['quality']);
  final basis = wireEnum({
    'DEVICE': TelemetryTimeBasis.device,
    'SERVER': TelemetryTimeBasis.server,
  }, point['timeBasis']);
  final sample = point['value'];
  if ((sample == null) != (quality == TelemetryQuality.nullValue) ||
      (quality == TelemetryQuality.good &&
          basis != TelemetryTimeBasis.device) ||
      (quality == TelemetryQuality.serverTime &&
          basis != TelemetryTimeBasis.server)) {
    throw const FormatException('INVALID_SAMPLE_PROVENANCE');
  }
  return TelemetryRawPoint(
    pointId: wireUuid(point['pointId']),
    effectiveAt: wireUtc(point['effectiveAt']),
    observedAt: wireOptionalUtc(point['observedAt']),
    receivedAt: wireUtc(point['receivedAt']),
    value: sample == null ? null : wireScalar(sample),
    quality: quality,
    timeBasis: basis,
  );
}

/// Đọc bucket gồm gap, null và partial, không nội suy giá trị vắng.
TelemetryAggregateBucket _bucket(Object? value) {
  final item = wireObject(value, {
    'bucketStart',
    'bucketEnd',
    'value',
    'min',
    'max',
    'avg',
    'count',
    'nullCount',
    'gap',
    'qualityCounts',
    'partial',
  });
  final counts = wireObject(item['qualityCounts'], {
    'GOOD',
    'NULL',
    'SERVER_TIME',
  });
  return TelemetryAggregateBucket(
    bucketStart: wireUtc(item['bucketStart']),
    bucketEnd: wireUtc(item['bucketEnd']),
    value: wireOptionalNumber(item['value']),
    min: wireOptionalNumber(item['min']),
    max: wireOptionalNumber(item['max']),
    avg: wireOptionalNumber(item['avg']),
    count: wireInt(item['count']),
    nullCount: wireInt(item['nullCount']),
    gap: wireType<bool>(item['gap']),
    partial: wireType<bool>(item['partial']),
    qualityCounts: TelemetryQualityCounts(
      good: wireInt(counts['GOOD']),
      nullCount: wireInt(counts['NULL']),
      serverTime: wireInt(counts['SERVER_TIME']),
    ),
  );
}

/// Kiểm metadata export và chỉ cho basename CSV an toàn đi vào filesystem.
CsvExportReceipt parseCsvHeaders(Map<String, String> headers) {
  final requested = wireType<String>(headers['x-export-requested-range']);
  final coverage = wireType<String>(headers['x-export-coverage-range']);
  _headerRange(requested);
  if (coverage != 'none') _headerRange(coverage);
  final truncated = wireEnum({
    'true': true,
    'false': false,
  }, headers['x-export-retention-truncated']);
  final rowText = wireType<String>(headers['x-export-row-count']);
  final match = RegExp(r'^(?:0|[1-9][0-9]{0,3}|10000)$').firstMatch(rowText);
  final disposition = headers['content-disposition'] ?? '';
  final filename = RegExp(
    r'^attachment;\s*filename="?([A-Za-z0-9][A-Za-z0-9_.-]{0,127}\.csv)"?$',
    caseSensitive: false,
  ).firstMatch(disposition);
  if (match?.end != rowText.length ||
      filename?.end != disposition.length ||
      headers['x-content-type-options']?.toLowerCase() != 'nosniff') {
    throw const FormatException('INVALID_CSV_METADATA');
  }
  return CsvExportReceipt(
    requestedRange: requested,
    coverageRange: coverage,
    retentionTruncated: truncated,
    rowCount: int.parse(rowText),
    filename: filename!.group(1)!,
  );
}

/// Đọc dạng from/to của range header.
TelemetryRange _headerRange(String value) {
  final parts = value.split('/');
  if (parts.length != 2) throw const FormatException('INVALID_CSV_RANGE');
  return _historyRange({'from': parts.first, 'to': parts.last});
}

/// Chuẩn hóa lỗi server thành trạng thái UI, không dùng message thô.
TelemetryRepositoryException _telemetryFailure(WorkspaceFailure error) =>
    TelemetryRepositoryException(switch ((error.status, error.code)) {
      (422, 'QUERY_TOO_LARGE') => TelemetryFailureKind.queryTooLarge,
      (422, 'AGGREGATE_UNSUPPORTED') =>
        TelemetryFailureKind.aggregateUnsupported,
      (400, 'CURSOR_INVALID') => TelemetryFailureKind.cursorInvalid,
      (401, _) || (_, 'CONTEXT_CHANGED') => TelemetryFailureKind.unauthorized,
      (403, _) => TelemetryFailureKind.scopeRequired,
      (404, _) => TelemetryFailureKind.resourceNotFound,
      (503, _) ||
      (_, 'NETWORK_UNAVAILABLE') => TelemetryFailureKind.networkUnavailable,
      (_, 'INCOMPLETE_TRANSFER') => TelemetryFailureKind.incompleteTransfer,
      _ => TelemetryFailureKind.validationError,
    }, 'Không thể hoàn tất yêu cầu dữ liệu.');

/// Xóa bản tạm private khi hủy hoặc rời màn, kể cả khi OS đã dọn trước.
Future<void> _deleteExport(Directory directory) async {
  try {
    await directory.delete(recursive: true);
  } on FileSystemException {
    if (await directory.exists()) rethrow;
  }
}

/// Nối trang cùng snapshot; từ chối cursor lặp dữ liệu hoặc vượt cap.
TelemetryHistorySeries appendTelemetryPage(
  TelemetryHistorySeries current,
  TelemetryHistorySeries page,
) {
  final raw = [...current.rawItems, ...page.rawItems];
  final buckets = [...current.bucketItems, ...page.bucketItems];
  if (current.deviceId != page.deviceId ||
      current.stream != page.stream ||
      current.resolution != page.resolution ||
      current.aggregate != page.aggregate ||
      current.totalItems != page.totalItems ||
      current.snapshotAt != page.snapshotAt ||
      current.retentionTruncated != page.retentionTruncated ||
      current.coverageRange?.from != page.coverageRange?.from ||
      current.coverageRange?.to != page.coverageRange?.to ||
      raw.length + buckets.length > page.totalItems ||
      {for (final point in raw) point.pointId}.length != raw.length ||
      {for (final bucket in buckets) bucket.bucketStart}.length !=
          buckets.length) {
    throw const FormatException('MISMATCHED_HISTORY_PAGE');
  }
  return TelemetryHistorySeries(
    deviceId: page.deviceId,
    stream: page.stream,
    unit: page.unit,
    resolution: page.resolution,
    aggregate: page.aggregate,
    requestedRange: page.requestedRange,
    coverageRange: page.coverageRange,
    retentionTruncated: page.retentionTruncated,
    snapshotAt: page.snapshotAt,
    totalItems: page.totalItems,
    rawItems: List.unmodifiable(raw),
    bucketItems: List.unmodifiable(buckets),
    nextCursor: page.nextCursor,
  );
}
