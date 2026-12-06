import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/workspace_read_cache.dart';
import '../../dashboards/data/dashboard_runtime_models.dart';
import '../data/http_telemetry_repository.dart';
import '../data/telemetry_history_models.dart';
import 'telemetry_history_screen.dart';
import 'telemetry_history_state.dart';

final class ScopedTelemetryHistory extends StatefulWidget {
  /// Mở history của binding thuộc device đã recheck trong dashboard hiện hành.
  const ScopedTelemetryHistory({
    super.key,
    required this.repository,
    required this.workspaceId,
    required this.accountId,
    required this.device,
    required this.initialStream,
    required this.cache,
    required this.onBack,
    this.onToggleTheme,
    this.externalRefreshNonce = 0,
  });
  final HttpTelemetryRepository repository;
  final String workspaceId;
  final String accountId;
  final DashboardDeviceRuntime device;
  final String initialStream;
  final WorkspaceReadCache cache;
  final VoidCallback onBack;
  final VoidCallback? onToggleTheme;
  final int externalRefreshNonce;

  /// Giữ filter, cursor và CSV trong vòng đời màn history.
  @override
  State<ScopedTelemetryHistory> createState() => _ScopedTelemetryHistoryState();
}

final class _ScopedTelemetryHistoryState extends State<ScopedTelemetryHistory> {
  static const _channel = MethodChannel('dev.nexa.nexa_iot/batch1');
  late String _stream = widget.initialStream;
  late final _selectedExports = <String>{_stream};
  final _cursors = <String>{};
  var _preset = TelemetryHistoryPreset.oneHour;
  var _resolution = TelemetryResolution.raw;
  TelemetryAggregate? _aggregate;
  TelemetryRange? _range;
  TelemetryHistorySeries? _series;
  var _phase = TelemetryHistoryPhase.loading;
  var _export = CsvExportPhase.idle;
  CsvExportReceipt? _receipt;
  String? _syncedAt;
  String? _error;
  String? _exportError;
  bool _saving = false;
  int _generation = 0;

  /// Lấy trang đầu sau khi đã có metadata stream được pin.
  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  /// Tải lại series hiện hành khi WebSocket nhận `telemetry.stored` hoặc hoàn tất đồng bộ hậu ACK.
  @override
  void didUpdateWidget(covariant ScopedTelemetryHistory oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.externalRefreshNonce != oldWidget.externalRefreshNonce) {
      unawaited(_load());
    }
  }

  /// Dọn tệp đã tạo khi đóng; kết quả tải tới muộn tự dọn theo generation.
  @override
  void dispose() {
    _generation++;
    unawaited(widget.repository.discardCsv(_receipt));
    super.dispose();
  }

  /// Chỉ áp dụng kết quả thuộc filter và màn hình hiện hành.
  bool _current(int generation) => mounted && generation == _generation;

  /// Lấy trang sử dụng cùng UTC range cho cursor; refresh bắt đầu snapshot mới.
  Future<void> _load({bool more = false}) async {
    if (more &&
        (_phase != TelemetryHistoryPhase.ready || _series?.nextCursor == null))
      return;
    final generation = ++_generation;
    final previous = _series;
    if (!more) {
      final now = DateTime.now().toUtc();
      _range = TelemetryRange(
        from: now.subtract(_preset.duration).toIso8601String(),
        to: now.toIso8601String(),
      );
      _cursors.clear();
      unawaited(widget.repository.discardCsv(_receipt));
      _receipt = null;
      _export = CsvExportPhase.idle;
      _exportError = null;
    }
    final range = _range!;
    final key = (
      account: widget.accountId.toLowerCase(),
      workspace: widget.workspaceId.toLowerCase(),
      resource: (
        widget.device.deviceId.toLowerCase(),
        _stream,
        _preset,
        _resolution,
        _aggregate,
      ),
    );
    setState(() {
      _phase = more
          ? TelemetryHistoryPhase.loadingMore
          : TelemetryHistoryPhase.loading;
      if (!more) _series = null;
      _error = null;
    });
    try {
      final page = await widget.repository.fetchHistory(
        TelemetryHistoryQuery(
          workspaceId: widget.workspaceId,
          deviceId: widget.device.deviceId,
          stream: _stream,
          fromUtc: range.from,
          toUtc: range.to,
          resolution: _resolution,
          aggregate: _aggregate,
          cursor: more ? previous?.nextCursor : null,
          limit: 100,
        ),
      );
      if (!_current(generation)) return;
      final result = more ? appendTelemetryPage(previous!, page) : page;
      if (result.nextCursor case final cursor?) {
        if (!_cursors.add(cursor)) {
          throw const TelemetryRepositoryException(
            TelemetryFailureKind.cursorInvalid,
            'Cursor không hợp lệ.',
          );
        }
      }
      widget.cache.put(key, result);
      setState(() {
        _series = result;
        _phase = TelemetryHistoryPhase.ready;
        _syncedAt = DateTime.now().toUtc().toIso8601String();
      });
    } catch (error) {
      if (!_current(generation)) return;
      final kind = error is TelemetryRepositoryException ? error.kind : null;
      final phase = switch (kind) {
        TelemetryFailureKind.queryTooLarge =>
          TelemetryHistoryPhase.queryTooLarge,
        TelemetryFailureKind.aggregateUnsupported =>
          TelemetryHistoryPhase.aggregateUnsupported,
        TelemetryFailureKind.cursorInvalid =>
          TelemetryHistoryPhase.cursorInvalid,
        TelemetryFailureKind.resourceNotFound => TelemetryHistoryPhase.notFound,
        TelemetryFailureKind.unauthorized ||
        TelemetryFailureKind.scopeRequired =>
          TelemetryHistoryPhase.unauthorized,
        TelemetryFailureKind.networkUnavailable =>
          TelemetryHistoryPhase.offline,
        _ => TelemetryHistoryPhase.error,
      };
      if (phase == TelemetryHistoryPhase.unauthorized ||
          phase == TelemetryHistoryPhase.notFound) {
        widget.cache.remove(key);
        unawaited(widget.repository.discardCsv(_receipt));
        _receipt = null;
        _export = CsvExportPhase.idle;
      }
      final cached = phase == TelemetryHistoryPhase.offline
          ? widget.cache.get<TelemetryHistorySeries>(key)
          : null;
      setState(() {
        _phase = phase;
        _series = cached?.value;
        _syncedAt = cached?.syncedAt;
        _error = error is TelemetryRepositoryException ? error.message : null;
      });
    }
  }

  /// Áp dụng filter chỉ từ generation của frame chứa thao tác.
  Future<void> _changeFilter({
    required String stream,
    required TelemetryHistoryPreset preset,
    required TelemetryResolution resolution,
    required TelemetryAggregate? aggregate,
    required int expectedGeneration,
  }) async {
    if (!_current(expectedGeneration) || _saving) return;
    final descriptor = widget.device.streams[stream];
    if (descriptor == null ||
        (resolution != TelemetryResolution.raw &&
            !descriptor.supportsNumericAggregate))
      return;
    _stream = stream;
    _preset = preset;
    _resolution = resolution;
    _aggregate = resolution == TelemetryResolution.raw ? null : aggregate;
    _selectedExports
      ..clear()
      ..add(stream);
    await _load();
  }

  /// Giữ lựa chọn CSV trong danh sách stream đã kiểm, độc lập với cursor.
  void _toggleExport(String key, int generation) {
    if (!_current(generation) ||
        _saving ||
        _export == CsvExportPhase.preparing ||
        !widget.device.streams.containsKey(key))
      return;
    setState(() {
      if (!_selectedExports.remove(key)) _selectedExports.add(key);
      unawaited(widget.repository.discardCsv(_receipt));
      _receipt = null;
      _export = CsvExportPhase.idle;
    });
  }

  /// Tải CSV hoàn chỉnh vào vùng tạm, không báo đã lưu trước xác nhận Android.
  Future<void> _download(int generation) async {
    if (!_current(generation) ||
        _saving ||
        _export == CsvExportPhase.preparing ||
        _selectedExports.isEmpty ||
        _phase == TelemetryHistoryPhase.loading ||
        _phase == TelemetryHistoryPhase.loadingMore ||
        _phase == TelemetryHistoryPhase.offline ||
        _phase == TelemetryHistoryPhase.unauthorized ||
        _phase == TelemetryHistoryPhase.notFound)
      return;
    final range = _range!;
    final previous = _receipt;
    setState(() {
      _export = CsvExportPhase.preparing;
      _receipt = null;
      _exportError = null;
    });
    try {
      await widget.repository.discardCsv(previous);
      if (!_current(generation)) return;
      final receipt = await widget.repository.downloadCsv(
        TelemetryExportRequest(
          workspaceId: widget.workspaceId,
          deviceId: widget.device.deviceId,
          streams: _selectedExports.toList(),
          fromUtc: range.from,
          toUtc: range.to,
          resolution: _resolution,
          aggregate: _aggregate,
        ),
      );
      if (!_current(generation)) {
        await widget.repository.discardCsv(receipt);
        return;
      }
      if (!_current(generation)) return;
      setState(() {
        _receipt = receipt;
        _export = receipt.rowCount == 0
            ? CsvExportPhase.zeroRows
            : CsvExportPhase.downloadedToAppTemp;
      });
    } catch (error) {
      if (!_current(generation)) return;
      final kind = error is TelemetryRepositoryException ? error.kind : null;
      setState(() {
        _export = switch (kind) {
          TelemetryFailureKind.queryTooLarge => CsvExportPhase.queryTooLarge,
          TelemetryFailureKind.unauthorized ||
          TelemetryFailureKind.scopeRequired ||
          TelemetryFailureKind.resourceNotFound => CsvExportPhase.scopeDenied,
          TelemetryFailureKind.incompleteTransfer => CsvExportPhase.incomplete,
          _ => CsvExportPhase.failed,
        };
        _exportError = 'Không thể chuẩn bị tệp CSV.';
      });
    }
  }

  /// Chuyển tệp CSV tạm qua MethodChannel (`saveCsv` hoặc `shareCsv`), giữ metadata sau khi xong.
  Future<void> _dispatchPreparedCsv(
    int generation, {
    required String method,
    required String failureMessage,
  }) async {
    final receipt = _receipt;
    if (!_current(generation) ||
        _saving ||
        receipt == null ||
        receipt.tempFilePath == null)
      return;
    _saving = true;
    try {
      final completed = await _channel.invokeMethod<bool>(method, {
        'path': receipt.tempFilePath,
        'filename': receipt.filename,
      });
      if (!_current(generation)) {
        await widget.repository.discardCsv(receipt);
        return;
      }
      if (completed == true) {
        await widget.repository.discardCsv(receipt);
        if (!_current(generation)) return;
        setState(() {
          _receipt = CsvExportReceipt(
            requestedRange: receipt.requestedRange,
            coverageRange: receipt.coverageRange,
            retentionTruncated: receipt.retentionTruncated,
            rowCount: receipt.rowCount,
            filename: receipt.filename,
          );
          _export = CsvExportPhase.sharedOrSaved;
        });
      }
    } on Exception {
      await widget.repository.discardCsv(receipt);
      if (!_current(generation)) return;
      setState(() {
        _receipt = null;
        _export = CsvExportPhase.failed;
        _exportError = failureMessage;
      });
    } finally {
      _saving = false;
    }
  }

  /// Lưu vào Downloads; chỉ báo thành công sau khi Android công bố tệp hoàn chỉnh.
  Future<void> _save(int generation) => _dispatchPreparedCsv(
    generation,
    method: 'saveCsv',
    failureMessage: 'Không thể lưu tệp CSV trên thiết bị này.',
  );

  /// Tạo bản sao cache hợp lệ và mở hộp thoại chia sẻ hệ điều hành Android.
  Future<void> _share(int generation) => _dispatchPreparedCsv(
    generation,
    method: 'shareCsv',
    failureMessage: 'Không thể chia sẻ tệp CSV trên thiết bị này.',
  );

  /// Chiếu snapshot và callback có fence xuống UI history đã bàn giao.
  @override
  Widget build(BuildContext context) => TelemetryHistoryScreen(
    state: TelemetryHistoryState(
      generation: _generation,
      workspaceId: widget.workspaceId,
      deviceId: widget.device.deviceId,
      deviceName: widget.device.deviceName,
      availableStreams: widget.device.streams.values.toList(),
      selectedStream: _stream,
      selectedPreset: _preset,
      resolution: _resolution,
      aggregate: _aggregate,
      phase: _phase,
      series: _series,
      exportStreams: _selectedExports.toList(),
      exportPhase: _export,
      exportReceipt: _receipt,
      exportErrorMessage: _exportError,
      errorMessage: _error,
      lastSyncedAt: _syncedAt,
    ),
    onChangeFilter: _changeFilter,
    onBack: widget.onBack,
    onToggleTheme: widget.onToggleTheme,
    onToggleExportStream: _toggleExport,
    onExportCsv: _download,
    onSavePreparedCsv: _save,
    onSharePreparedCsv: _share,

    /// Tải mới range khi người dùng chủ động refresh.
    onRefresh: (generation) async {
      if (_current(generation) && !_saving) await _load();
    },

    /// Giữ nguyên range và filter khi phân trang.
    onLoadMore: (generation) async {
      if (_current(generation) && !_saving) await _load(more: true);
    },
  );
}
