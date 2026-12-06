import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../../ui/nexa_status_badge.dart';
import '../../dashboards/presentation/dashboard_widgets.dart';
import '../data/telemetry_history_models.dart';
import 'telemetry_history_state.dart';

/// Màn hình Lịch sử Telemetry & Xuất CSV trên Android (FEAT-TN-014 và FEAT-TN-015 Must v3.0).
class TelemetryHistoryScreen extends StatefulWidget {
  /// Nhận state bất biến và callback điều phối từ host; không tự tạo cursor hay CSV giả.
  /// Input
  /// Param: state — snapshot lịch sử, filter, chuỗi điểm/bucket và trạng thái CSV.
  /// Param: onChangeFilter — đổi stream/preset/resolution/aggregate và tải lại từ đầu.
  /// Param: onLoadMore — tải trang tiếp theo bằng cursor giữ ở repository.
  /// Param: onRefresh — tải lại truy vấn hiện tại (hoặc reset khi CURSOR_INVALID).
  /// Param: onToggleExportStream — bật/tắt stream trong danh sách xuất CSV (1..64).
  /// Param: onExportCsv — tải đủ bytes CSV vào tệp tạm rồi mở lưu/chia sẻ OS.
  /// Param: onSavePreparedCsv — mở lưu tệp CSV vào Downloads/tài liệu trên thiết bị.
  /// Param: onSharePreparedCsv — mở trình chia sẻ OS cho tệp CSV đã tải xong.
  /// Param: onBack — quay lại màn trước.
  /// Param: onToggleTheme — đổi sáng/tối ở host.
  const TelemetryHistoryScreen({
    super.key,
    required this.state,
    required this.onChangeFilter,
    this.onLoadMore,
    this.onRefresh,
    this.onToggleExportStream,
    this.onExportCsv,
    this.onSavePreparedCsv,
    this.onSharePreparedCsv,
    this.onBack,
    this.onToggleTheme,
  });

  final TelemetryHistoryState state;
  final Future<void> Function({
    required String stream,
    required TelemetryHistoryPreset preset,
    required TelemetryResolution resolution,
    required TelemetryAggregate? aggregate,
    required int expectedGeneration,
  })
  onChangeFilter;
  final Future<void> Function(int expectedGeneration)? onLoadMore;
  final Future<void> Function(int expectedGeneration)? onRefresh;
  final void Function(String streamKey, int expectedGeneration)?
  onToggleExportStream;
  final Future<void> Function(int expectedGeneration)? onExportCsv;
  final Future<void> Function(int expectedGeneration)? onSavePreparedCsv;
  final Future<void> Function(int expectedGeneration)? onSharePreparedCsv;
  final VoidCallback? onBack;
  final VoidCallback? onToggleTheme;

  /// Tạo state UI giữ tùy chọn hiển thị thêm nhãn UTC gốc (đối chiếu parity Web/App).
  @override
  State<TelemetryHistoryScreen> createState() => _TelemetryHistoryScreenState();
}

class _TelemetryHistoryScreenState extends State<TelemetryHistoryScreen> {
  bool _showUtcCanonical = false;

  /// Dựng màn hình gồm bộ lọc UTC/resolution/aggregate, biểu đồ, danh sách mẫu và khối CSV.
  /// Input
  /// Param: context — theme và kích thước cửa sổ hiện hành.
  /// Output: giao diện cuộn dọc một cột thích ứng font lớn và mọi kích thước màn Android.
  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final series = state.series;
    return Stack(
      fit: StackFit.expand,
      children: [
        const Positioned.fill(
          child: IgnorePointer(
            child: RepaintBoundary(child: NexaAuroraBackdrop()),
          ),
        ),
        Scaffold(
          backgroundColor: Colors.transparent,
          appBar: AppBar(
            automaticallyImplyLeading: false,
            backgroundColor: Colors.transparent,
            surfaceTintColor: Colors.transparent,
            scrolledUnderElevation: 0,
            elevation: 0,
            toolbarHeight: 72,
            leading: widget.onBack != null
                ? IconButton(
                    key: const ValueKey('telemetry-back'),
                    tooltip: 'Quay lại',
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    onPressed: widget.onBack,
                    icon: const Icon(Icons.arrow_back_rounded),
                  )
                : null,
            title: Text(
              'Lịch sử · ${state.deviceName}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            actions: [
              if (widget.onRefresh != null)
                IconButton(
                  key: const ValueKey('telemetry-refresh'),
                  tooltip: 'Tải lại',
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  onPressed:
                      /// Tải lại trang đầu lịch sử theo bộ lọc và generation hiện hành.
                      () => widget.onRefresh!(state.generation),
                  icon: const Icon(Icons.refresh_rounded),
                ),
              if (widget.onToggleTheme != null)
                NexaThemeToggleButton(onPressed: widget.onToggleTheme!),
              const SizedBox(width: 12),
            ],
          ),
          body: SafeArea(
            child: Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: ListView(
                  key: ValueKey('telemetry-history-${state.deviceId}'),
                  padding: const EdgeInsets.fromLTRB(24, 12, 24, 32),
                  children: [
                    _buildFilterCard(context, state),
                    const SizedBox(height: 14),
                    _buildStatusOrSeries(context, state, series),
                    const SizedBox(height: 14),
                    _buildCsvExportCard(context, state),
                    if (series != null && !series.isEmpty) ...[
                      const SizedBox(height: 14),
                      _buildItemsSection(context, state, series),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// Dựng thẻ chọn stream, preset 1h/24h/7d, resolution và aggregate (chỉ bật cho NUMBER + bucket).
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: state — snapshot hiện tại chứa danh sách stream đã pin.
  /// Output: thẻ cấu hình truy vấn bảo toàn invariant hợp đồng 014.
  Widget _buildFilterCard(BuildContext context, TelemetryHistoryState state) {
    final supportsNumeric =
        state.activeStreamDescriptor?.supportsNumericAggregate ?? true;
    final canSelectAggregate =
        supportsNumeric && state.resolution != TelemetryResolution.raw;

    return NexaSurfaceCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  'Bộ lọc truy vấn lịch sử',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              FilterChip(
                key: const ValueKey('telemetry-toggle-utc'),
                label: const Text('Hiện UTC'),
                selected: _showUtcCanonical,
                onSelected:
                    /// Đổi nhãn giờ hiển thị trên client; không bao giờ đổi range UTC đã truy vấn.
                    (selected) => setState(() {
                      _showUtcCanonical = selected;
                    }),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            'Luồng dữ liệu (Stream)',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final stream in state.availableStreams)
                ChoiceChip(
                  key: ValueKey('telemetry-stream-${stream.key}'),
                  label: Text(
                    stream.unit != null
                        ? '${stream.key} (${stream.unit})'
                        : stream.key,
                  ),
                  selected: stream.key == state.selectedStream,
                  onSelected:
                      /// Đổi stream và hạ về RAW nếu stream mới không phải kiểu NUMBER.
                      (selected) {
                        if (!selected) return;
                        final nextRes = stream.supportsNumericAggregate
                            ? state.resolution
                            : TelemetryResolution.raw;
                        final nextAgg = nextRes == TelemetryResolution.raw
                            ? null
                            : (state.aggregate ?? TelemetryAggregate.avg);
                        widget.onChangeFilter(
                          stream: stream.key,
                          preset: state.selectedPreset,
                          resolution: nextRes,
                          aggregate: nextAgg,
                          expectedGeneration: state.generation,
                        );
                      },
                ),
            ],
          ),
          const SizedBox(height: 14),
          Text(
            'Khoảng thời gian UTC',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final preset in TelemetryHistoryPreset.values)
                ChoiceChip(
                  key: ValueKey('telemetry-preset-${preset.name}'),
                  label: Text(preset.label),
                  selected: preset == state.selectedPreset,
                  onSelected:
                      /// Đổi khoảng preset UTC 1h/24h/7d mà không thay đổi semantics dữ liệu.
                      (selected) {
                        if (!selected) return;
                        widget.onChangeFilter(
                          stream: state.selectedStream,
                          preset: preset,
                          resolution: state.resolution,
                          aggregate: state.resolution == TelemetryResolution.raw
                              ? null
                              : state.aggregate,
                          expectedGeneration: state.generation,
                        );
                      },
                ),
            ],
          ),
          const SizedBox(height: 14),
          Text('Độ phân giải', style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final resolution in TelemetryResolution.values)
                ChoiceChip(
                  key: ValueKey('telemetry-resolution-${resolution.wireValue}'),
                  label: Text(resolution.label),
                  selected: resolution == state.resolution,
                  onSelected:
                      (supportsNumeric || resolution == TelemetryResolution.raw)
                      ? (selected) {
                          if (!selected) return;
                          widget.onChangeFilter(
                            stream: state.selectedStream,
                            preset: state.selectedPreset,
                            resolution: resolution,
                            aggregate: resolution == TelemetryResolution.raw
                                ? null
                                : (state.aggregate ?? TelemetryAggregate.avg),
                            expectedGeneration: state.generation,
                          );
                        }
                      : null,
                ),
            ],
          ),
          if (!supportsNumeric) ...[
            const SizedBox(height: 8),
            Text(
              'Stream không phải kiểu NUMBER chỉ hỗ trợ xem dữ liệu gốc (RAW).',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          if (canSelectAggregate) ...[
            const SizedBox(height: 14),
            Text('Phép tổng hợp', style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final aggregate in TelemetryAggregate.values)
                  ChoiceChip(
                    key: ValueKey('telemetry-aggregate-${aggregate.wireValue}'),
                    label: Text(aggregate.label),
                    selected: aggregate == state.aggregate,
                    onSelected:
                        /// Đổi phép tính tổng hợp cho bucket MINUTE/HOUR của stream NUMBER.
                        (selected) {
                          if (!selected) return;
                          widget.onChangeFilter(
                            stream: state.selectedStream,
                            preset: state.selectedPreset,
                            resolution: state.resolution,
                            aggregate: aggregate,
                            expectedGeneration: state.generation,
                          );
                        },
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  /// Dựng vùng biểu đồ hoặc banner lỗi/rỗng/offline đúng chuẩn FEAT-TN-014.
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: state — trạng thái truy vấn hiện tại.
  /// Param: series — dữ liệu series nếu đã nhận từ server.
  /// Output: thẻ hiển thị biểu đồ, phạm vi retention và cảnh báo rõ ràng.
  Widget _buildStatusOrSeries(
    BuildContext context,
    TelemetryHistoryState state,
    TelemetryHistorySeries? series,
  ) {
    switch (state.phase) {
      case TelemetryHistoryPhase.loading:
        return const NexaSurfaceCard(
          padding: EdgeInsets.all(24),
          child: Center(child: CircularProgressIndicator()),
        );
      case TelemetryHistoryPhase.queryTooLarge:
        return const NexaInlineBanner(
          title: 'Truy vấn vượt giới hạn 1.000 điểm hoặc 7 ngày',
          description: 'Hệ thống không tự cắt bớt dữ liệu. Hãy chọn khoảng thời gian ngắn hơn hoặc đổi độ phân giải sang Theo phút / Theo giờ.',
          tone: NexaStatusTone.warning,
          icon: Icons.data_thresholding_outlined,
        );
      case TelemetryHistoryPhase.aggregateUnsupported:
        return const NexaInlineBanner(
          title: 'Không hỗ trợ phép tổng hợp cho kiểu stream này',
          description: 'Chỉ stream kiểu NUMBER mới hỗ trợ min/max/avg/count. Hãy chuyển về độ phân giải RAW.',
          tone: NexaStatusTone.warning,
          icon: Icons.functions_rounded,
        );
      case TelemetryHistoryPhase.cursorInvalid:
        return NexaInlineBanner(
          title: 'Phân trang lịch sử cần tải lại từ đầu',
          description: 'Cursor cũ đã hết hạn hoặc không khớp ngữ cảnh lọc hiện tại. Bấm tải lại để lấy snapshot mới.',
          tone: NexaStatusTone.warning,
          icon: Icons.restart_alt_rounded,
          actionLabel: widget.onRefresh != null ? 'Tải lại từ trang đầu' : null,
          onAction: widget.onRefresh != null
              ? () => widget.onRefresh!(state.generation)
              : null,
        );
      case TelemetryHistoryPhase.notFound:
        return const NexaInlineBanner(
          title: 'Không tìm thấy thiết bị hoặc không còn quyền đọc',
          description: 'Dữ liệu lịch sử đã bị ẩn theo phạm vi quyền hiện tại.',
          tone: NexaStatusTone.danger,
          icon: Icons.search_off_rounded,
        );
      case TelemetryHistoryPhase.unauthorized:
        return const NexaInlineBanner(
          title: 'Phiên hoặc quyền thành viên đã hết hiệu lực',
          description:
              'Vui lòng xác thực lại phiên trước khi đọc tiếp lịch sử.',
          tone: NexaStatusTone.danger,
          icon: Icons.lock_outline_rounded,
        );
      case TelemetryHistoryPhase.offline:
        return NexaInlineBanner(
          title: 'OFFLINE — Dữ liệu lịch sử lưu tạm',
          description:
              'Lưu lúc ${formatNexaTimestamp(state.lastSyncedAt)}. Lịch sử ngoại tuyến chỉ đọc và không dùng làm dữ liệu điều khiển.',
          tone: NexaStatusTone.warning,
          icon: Icons.wifi_off_rounded,
        );
      case TelemetryHistoryPhase.error:
        return NexaInlineBanner(
          title: 'Không tải được dữ liệu lịch sử',
          description: state.errorMessage ?? 'Đã xảy ra lỗi mạng hoặc máy chủ.',
          tone: NexaStatusTone.danger,
          icon: Icons.error_outline_rounded,
          actionLabel: widget.onRefresh != null ? 'Thử lại' : null,
          onAction: widget.onRefresh != null
              ? () => widget.onRefresh!(state.generation)
              : null,
        );
      case TelemetryHistoryPhase.loadingMore:
      case TelemetryHistoryPhase.ready:
        if (series == null) {
          return const SizedBox.shrink();
        }
        return NexaSurfaceCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Chuỗi dữ liệu · ${series.stream}',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  NexaStatusBadge(
                    label:
                        'Yêu cầu: ${formatNexaTimestamp(series.requestedRange.from, includeUtc: _showUtcCanonical)} → ${formatNexaTimestamp(series.requestedRange.to, includeUtc: _showUtcCanonical)}',
                    tone: NexaStatusTone.neutral,
                    icon: Icons.date_range_rounded,
                  ),
                  if (series.coverageRange == null)
                    const NexaStatusBadge(
                      label:
                          'Ngoài phạm vi lưu trữ 7 ngày (coverageRange: none)',
                      tone: NexaStatusTone.warning,
                      icon: Icons.history_toggle_off_rounded,
                    )
                  else if (series.retentionTruncated)
                    NexaStatusBadge(
                      label:
                          'Phạm vi đọc được: ${formatNexaTimestamp(series.coverageRange!.from, includeUtc: _showUtcCanonical)} → ${formatNexaTimestamp(series.coverageRange!.to, includeUtc: _showUtcCanonical)}',
                      tone: NexaStatusTone.warning,
                      icon: Icons.content_cut_rounded,
                    ),
                ],
              ),
              const SizedBox(height: 12),
              if (series.isEmpty)
                const NexaInlineBanner(
                  title: 'Không có điểm dữ liệu nào',
                  description: 'Hệ thống giữ nguyên trạng thái trống thay vì vẽ giá trị 0 giả.',
                  tone: NexaStatusTone.neutral,
                  icon: Icons.timeline_rounded,
                )
              else
                TelemetrySeriesChartCanvas(series: series),
            ],
          ),
        );
    }
  }

  /// Dựng khối Xuất CSV (FEAT-TN-015 Android Must v3.0) phân biệt tải tạm với lưu/chia sẻ OS.
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: state — trạng thái chọn stream và tiến trình xuất CSV.
  /// Output: thẻ điều khiển xuất CSV trung thực, không bao giờ giả lập hoàn tất khi đứt mạng.
  Widget _buildCsvExportCard(
    BuildContext context,
    TelemetryHistoryState state,
  ) {
    final receipt = state.exportReceipt;
    return NexaSurfaceCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Xuất dữ liệu CSV (tối đa 10.000 dòng)',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 6),
          Text(
            'Dữ liệu giữ nguyên số 0, NULL, múi giờ UTC, UTF-8 BOM và chống công thức bảng tính.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final stream in state.availableStreams)
                FilterChip(
                  key: ValueKey('csv-stream-${stream.key}'),
                  label: Text(stream.key),
                  selected: state.exportStreams.contains(stream.key),
                  onSelected: widget.onToggleExportStream != null
                      ? (_) => widget.onToggleExportStream!(
                          stream.key,
                          state.generation,
                        )
                      : null,
                ),
            ],
          ),
          const SizedBox(height: 12),
          if (state.exportPhase != CsvExportPhase.idle) ...[
            _buildCsvStatusBanner(state, receipt),
            const SizedBox(height: 12),
          ],
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              FilledButton.icon(
                key: const ValueKey('telemetry-export-csv'),
                onPressed: state.canExportCsv && widget.onExportCsv != null
                    ? () => widget.onExportCsv!(state.generation)
                    : null,
                style: FilledButton.styleFrom(
                  minimumSize: const Size(48, 48),
                  shape: const StadiumBorder(),
                ),
                icon: const Icon(Icons.download_rounded),
                label: Text(
                  state.exportPhase == CsvExportPhase.preparing
                      ? 'Đang chuẩn bị CSV...'
                      : 'Tải CSV (${state.exportStreams.length} stream)',
                ),
              ),
              if ((state.exportPhase == CsvExportPhase.downloadedToAppTemp ||
                      state.exportPhase == CsvExportPhase.zeroRows) &&
                  receipt != null &&
                  widget.onSavePreparedCsv != null)
                OutlinedButton.icon(
                  key: const ValueKey('telemetry-save-csv'),
                  onPressed:
                      /// Lưu tệp CSV đã tải đủ bytes vào Downloads hoặc trình lưu tài liệu OS.
                      () => widget.onSavePreparedCsv!(state.generation),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 48),
                  ),
                  icon: const Icon(Icons.save_alt_outlined),
                  label: const Text('Lưu vào thiết bị'),
                ),
              if ((state.exportPhase == CsvExportPhase.downloadedToAppTemp ||
                      state.exportPhase == CsvExportPhase.zeroRows) &&
                  receipt != null &&
                  widget.onSharePreparedCsv != null)
                OutlinedButton.icon(
                  key: const ValueKey('telemetry-share-csv'),
                  onPressed:
                      /// Mở hộp thoại chia sẻ hệ điều hành cho tệp CSV đã tải đủ bytes.
                      () => widget.onSharePreparedCsv!(state.generation),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 48),
                  ),
                  icon: const Icon(Icons.share_outlined),
                  label: const Text('Chia sẻ CSV'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// Ánh xạ trạng thái export CSV sang thông báo trung thực theo FEAT-TN-015 §8.3.
  /// Input
  /// Param: state — snapshot chứa exportPhase và exportErrorMessage.
  /// Param: receipt — biên nhận header từ server nếu đã tải xong.
  /// Output: NexaInlineBanner phản ánh đúng ranh giới tải tạm / OS share / 0 rows / quá 10.000 dòng.
  Widget _buildCsvStatusBanner(
    TelemetryHistoryState state,
    CsvExportReceipt? receipt,
  ) {
    switch (state.exportPhase) {
      case CsvExportPhase.idle:
        return const SizedBox.shrink();
      case CsvExportPhase.preparing:
        return const NexaInlineBanner(
          title: 'Đang chuẩn bị tệp CSV trên máy chủ',
          description: 'Máy chủ đang kiểm tra quyền, giới hạn 10.000 dòng và tải đủ bytes vào bộ nhớ tạm của ứng dụng.',
          tone: NexaStatusTone.info,
          icon: Icons.downloading_rounded,
        );
      case CsvExportPhase.downloadedToAppTemp:
        return NexaInlineBanner(
          title: 'Đã tải CSV vào bộ nhớ tạm (${receipt?.rowCount ?? 0} dòng)',
          description:
              'Tệp ${receipt?.filename ?? ''} đã sẵn sàng. Bấm "Lưu vào thiết bị" hoặc "Chia sẻ CSV" trên Android.',
          tone: NexaStatusTone.info,
          icon: Icons.file_present_rounded,
        );
      case CsvExportPhase.sharedOrSaved:
        return NexaInlineBanner(
          title: 'Đã mở trình lưu / chia sẻ (${receipt?.rowCount ?? 0} dòng)',
          description:
              'Tệp ${receipt?.filename ?? ''} đã được chuyển tới hộp thoại chia sẻ/lưu của Android.',
          tone: NexaStatusTone.success,
          icon: Icons.check_circle_outline_rounded,
        );
      case CsvExportPhase.zeroRows:
        return NexaInlineBanner(
          title: 'Xuất thành công 0 dòng dữ liệu',
          description:
              'Tệp ${receipt?.filename ?? ''} chỉ chứa dòng tiêu đề cột CSV; không có dữ liệu giả được chèn vào.',
          tone: NexaStatusTone.neutral,
          icon: Icons.description_outlined,
        );
      case CsvExportPhase.queryTooLarge:
        return const NexaInlineBanner(
          title: 'Vượt giới hạn 10.000 dòng xuất CSV',
          description: 'Không xuất tệp thiếu dòng. Hãy thu hẹp khoảng thời gian hoặc giảm số lượng stream.',
          tone: NexaStatusTone.warning,
          icon: Icons.warning_amber_rounded,
        );
      case CsvExportPhase.scopeDenied:
        return const NexaInlineBanner(
          title: 'Không đủ quyền xuất CSV',
          description: 'Phiên hiện tại không có quyền xuất dữ liệu CSV cho thiết bị này.',
          tone: NexaStatusTone.danger,
          icon: Icons.gpp_bad_outlined,
        );
      case CsvExportPhase.incomplete:
        return const NexaInlineBanner(
          title: 'Tải CSV bị gián đoạn trước khi đủ dữ liệu',
          description: 'Kết nối bị ngắt giữa chừng; tệp tạm chưa hoàn chỉnh đã bị hủy và không được tính là báo cáo hoàn tất.',
          tone: NexaStatusTone.danger,
          icon: Icons.portable_wifi_off_rounded,
        );
      case CsvExportPhase.failed:
        return NexaInlineBanner(
          title: 'Xuất CSV thất bại',
          description:
              state.exportErrorMessage ??
              'Không thể hoàn tất xuất CSV. Vui lòng thử lại sau.',
          tone: NexaStatusTone.danger,
          icon: Icons.error_outline_rounded,
        );
    }
  }

  /// Dựng danh sách từng điểm RAW hoặc bucket tổng hợp kèm nút Tải thêm (cursor pagination).
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: state — trạng thái chứa hasMore và generation.
  /// Param: series — dữ liệu chuỗi đã tải.
  /// Output: thẻ danh sách chi tiết phân biệt 0, NULL và gap.
  Widget _buildItemsSection(
    BuildContext context,
    TelemetryHistoryState state,
    TelemetryHistorySeries series,
  ) {
    final isRaw = series.resolution == TelemetryResolution.raw;
    return NexaSurfaceCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            isRaw ? 'Chi tiết điểm đo (RAW)' : 'Chi tiết các bucket tổng hợp',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 12),
          if (isRaw)
            for (final point in series.rawItems)
              _buildRawPointRow(context, point, series.unit)
          else
            for (final bucket in series.bucketItems)
              _buildBucketRow(context, bucket, series.unit),
          if (state.phase == TelemetryHistoryPhase.loadingMore)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Center(child: CircularProgressIndicator()),
            ),
          if (state.hasMore &&
              state.phase == TelemetryHistoryPhase.ready &&
              widget.onLoadMore != null)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: OutlinedButton.icon(
                key: const ValueKey('telemetry-load-more'),
                onPressed:
                    /// Tải trang điểm đo kế tiếp bằng cursor opaque tại repository.
                    () => widget.onLoadMore!(state.generation),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 48),
                ),
                icon: const Icon(Icons.expand_more_rounded),
                label: const Text('Tải thêm điểm dữ liệu'),
              ),
            ),
        ],
      ),
    );
  }

  /// Hiển thị một dòng RAW giữ nguyên giá trị 0, NULL, chất lượng và timeBasis.
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: point — điểm đo RAW đã kiểm schema.
  /// Param: unit — đơn vị đo của stream nếu có.
  /// Output: hàng tóm tắt một điểm đo không làm mất giá trị 0 hoặc null.
  Widget _buildRawPointRow(
    BuildContext context,
    TelemetryRawPoint point,
    String? unit,
  ) {
    final tokens = NexaAuthTokens.of(context);
    final valueText = point.value == null
        ? 'NULL'
        : (unit != null && unit.isNotEmpty
              ? '${point.value} $unit'
              : '${point.value}');
    final (qualityText, tone) = switch (point.quality) {
      TelemetryQuality.good => ('GOOD', NexaStatusTone.success),
      TelemetryQuality.serverTime => ('SERVER_TIME', NexaStatusTone.warning),
      TelemetryQuality.nullValue => ('NULL', NexaStatusTone.neutral),
    };
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tokens.surfaceAlt,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: tokens.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  valueText,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              NexaStatusBadge(
                label:
                    '$qualityText · ${point.timeBasis == TelemetryTimeBasis.device ? 'DEVICE' : 'SERVER'}',
                tone: tone,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Hiệu lực: ${formatNexaTimestamp(point.effectiveAt, includeUtc: _showUtcCanonical)}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }

  /// Hiển thị một bucket tổng hợp phân biệt gap=true (không mẫu) với bucket chỉ chứa NULL.
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: bucket — bucket tổng hợp theo phút/giờ.
  /// Param: unit — đơn vị đo hoặc literal 'count'.
  /// Output: hàng bucket có min/max/avg/count/nullCount/qualityCounts rõ ràng.
  Widget _buildBucketRow(
    BuildContext context,
    TelemetryAggregateBucket bucket,
    String? unit,
  ) {
    final tokens = NexaAuthTokens.of(context);
    final valueText = bucket.gap
        ? 'Khoảng trống (gap)'
        : bucket.value == null
        ? 'Chỉ có NULL'
        : (unit != null && unit.isNotEmpty
              ? '${bucket.value} $unit'
              : '${bucket.value}');
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tokens.surfaceAlt,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: tokens.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  valueText,
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              if (bucket.partial)
                const NexaStatusBadge(
                  label: 'Partial',
                  tone: NexaStatusTone.warning,
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '${formatNexaTimestamp(bucket.bucketStart, includeUtc: _showUtcCanonical)} → ${formatNexaTimestamp(bucket.bucketEnd, includeUtc: _showUtcCanonical)}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 4),
          Text(
            'count: ${bucket.count} · nullCount: ${bucket.nullCount} · '
            'GOOD: ${bucket.qualityCounts.good}, NULL: ${bucket.qualityCounts.nullCount}, SERVER_TIME: ${bucket.qualityCounts.serverTime}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}
