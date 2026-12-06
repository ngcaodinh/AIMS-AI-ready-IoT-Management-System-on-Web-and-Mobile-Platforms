import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../../ui/nexa_status_badge.dart';
import '../../commands/data/command_models.dart';
import '../../telemetry/data/telemetry_history_models.dart';
import '../data/dashboard_detail.dart';
import '../data/dashboard_runtime_models.dart';

/// Thẻ hiển thị widget khi binding mất quyền hoặc không còn khả dụng tại runtime (không tự xóa cấu hình).
class DashboardUnavailableWidgetCard extends StatelessWidget {
  /// Tạo thẻ khóa an toàn chỉ cho widget bị mất quyền, giữ nguyên các widget anh em hợp lệ.
  /// Input
  /// Param: widget — định nghĩa widget từ DashboardDTO đã lưu.
  const DashboardUnavailableWidgetCard({super.key, required this.widget});

  final DashboardWidget widget;

  /// Dựng thẻ cảnh báo trung tính/lỗi không tiết lộ metadata của thiết bị ngoài quyền.
  /// Input
  /// Param: context — theme hiện hành.
  /// Output: thẻ thông báo widget tạm không khả dụng.
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return NexaSurfaceCard(
      accentColor: scheme.error,
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: NexaStatusBadge(
                  label: 'Không khả dụng',
                  tone: NexaStatusTone.danger,
                  icon: Icons.block_outlined,
                ),
              ),
              Text(
                widget.type.name.toUpperCase(),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            'Thiết bị hoặc luồng dữ liệu không khả dụng',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 6),
          Text(
            'Cấu hình đã lưu vẫn được giữ nguyên. Liên hệ quản trị viên workspace hoặc cập nhật lại dashboard trên Web.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}

/// Widget 1/6: `VALUE` hiển thị số 0, null, missing, quality, timeBasis và nút mở lịch sử.
class DashboardValueWidgetCard extends StatelessWidget {
  /// Tạo thẻ VALUE bảo toàn literal cho NUMBER/STRING/ENUM/BOOLEAN và phân biệt 0 với null/missing.
  /// Input
  /// Param: widget — cấu hình widget VALUE.
  /// Param: runtime — thông tin thiết bị và latest snapshot nếu có.
  /// Param: onOpenHistory — mở màn hình lịch sử & CSV cho stream này.
  const DashboardValueWidgetCard({
    super.key,
    required this.widget,
    required this.runtime,
    this.onOpenHistory,
  });

  final DashboardWidget widget;
  final DashboardDeviceRuntime? runtime;
  final VoidCallback? onOpenHistory;

  /// Dựng thẻ VALUE với đầy đủ unit, quality, provenance đồng hồ và hành động xem lịch sử.
  /// Input
  /// Param: context — theme hiện hành.
  /// Output: thẻ VALUE đồng bộ ngữ nghĩa FEAT-TN-010/014/021.
  @override
  Widget build(BuildContext context) {
    final streamKey = widget.binding.stream ?? '';
    final descriptor = runtime?.streams[streamKey];
    final reading = runtime?.latestByStream[streamKey];
    final valueText = _formatLatestValue(reading);
    final unit = descriptor?.unit;
    return NexaSurfaceCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _WidgetHeaderRow(
            title: streamKey,
            subtitle: runtime?.deviceName ?? 'Thiết bị',
            typeLabel: 'VALUE',
            icon: Icons.sensors_rounded,
          ),
          const SizedBox(height: 14),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Flexible(
                child: Text(
                  valueText,
                  style: Theme.of(context).textTheme.headlineMedium?.copyWith(
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              if (unit != null &&
                  unit.isNotEmpty &&
                  reading != null &&
                  reading.value != null) ...[
                const SizedBox(width: 8),
                Text(unit, style: Theme.of(context).textTheme.titleSmall),
              ],
            ],
          ),
          const SizedBox(height: 12),
          _TelemetryMetadataRow(reading: reading),
          if (onOpenHistory != null) ...[
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                key: ValueKey('widget-history-${widget.id}'),
                onPressed: onOpenHistory,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 48),
                ),
                icon: const Icon(Icons.timeline_rounded, size: 18),
                label: const Text('Lịch sử & CSV'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Widget 2/6: `GAUGE` vẽ cung đo nguyên bản, giữ nguyên giá trị thực khi vượt ngưỡng min/max.
class DashboardGaugeWidgetCard extends StatelessWidget {
  /// Tạo thẻ GAUGE từ config `DashboardGaugeConfig` hoặc fallback bounds đã pin.
  /// Input
  /// Param: widget — cấu hình widget GAUGE.
  /// Param: runtime — thông tin thiết bị và latest snapshot.
  /// Param: onOpenHistory — mở màn hình lịch sử cho stream NUMBER này.
  const DashboardGaugeWidgetCard({
    super.key,
    required this.widget,
    required this.runtime,
    this.onOpenHistory,
  });

  final DashboardWidget widget;
  final DashboardDeviceRuntime? runtime;
  final VoidCallback? onOpenHistory;

  /// Dựng cung tròn custom paint kèm nhãn ngoài khoảng khi vượt min/max; null/missing không vẽ 0.
  /// Input
  /// Param: context — theme hiện hành.
  /// Output: thẻ GAUGE rõ ràng, giữ số đo thực khi out-of-range.
  @override
  Widget build(BuildContext context) {
    final streamKey = widget.binding.stream ?? '';
    final descriptor = runtime?.streams[streamKey];
    final reading = runtime?.latestByStream[streamKey];
    final gaugeConfig = widget.config;
    final num minVal = gaugeConfig is DashboardGaugeConfig
        ? gaugeConfig.min
        : (descriptor?.min ?? 0);
    final num maxVal = gaugeConfig is DashboardGaugeConfig
        ? gaugeConfig.max
        : (descriptor?.max ?? 100);
    final rawNum = reading?.value is num ? reading!.value! as num : null;
    final outOfRange = rawNum != null && (rawNum < minVal || rawNum > maxVal);
    final double? fraction = rawNum == null || maxVal <= minVal
        ? null
        : ((rawNum - minVal) / (maxVal - minVal)).clamp(0.0, 1.0);
    final scheme = Theme.of(context).colorScheme;
    final tokens = NexaAuthTokens.of(context);

    return NexaSurfaceCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _WidgetHeaderRow(
            title: streamKey,
            subtitle: runtime?.deviceName ?? 'Thiết bị',
            typeLabel: 'GAUGE',
            icon: Icons.speed_rounded,
          ),
          const SizedBox(height: 14),
          Center(
            child: SizedBox(
              width: 196,
              height: 118,
              child: CustomPaint(
                painter: _GaugeArcPainter(
                  fraction: fraction,
                  trackColor: tokens.line,
                  fillColor: outOfRange ? scheme.error : scheme.primary,
                ),
                child: Align(
                  alignment: const Alignment(0, .55),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _formatLatestValue(reading),
                        style: Theme.of(context).textTheme.headlineMedium
                            ?.copyWith(
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                      ),
                      if (descriptor?.unit != null &&
                          descriptor!.unit!.isNotEmpty)
                        Text(
                          descriptor.unit!,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Min: $minVal',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              Text(
                'Max: $maxVal',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
          if (outOfRange) ...[
            const SizedBox(height: 10),
            NexaStatusBadge(
              label: 'Ngoài khoảng ($minVal .. $maxVal)',
              tone: NexaStatusTone.danger,
              icon: Icons.warning_amber_rounded,
            ),
          ],
          const SizedBox(height: 12),
          _TelemetryMetadataRow(reading: reading),
          if (onOpenHistory != null) ...[
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                key: ValueKey('widget-history-${widget.id}'),
                onPressed: onOpenHistory,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 48),
                ),
                icon: const Icon(Icons.timeline_rounded, size: 18),
                label: const Text('Lịch sử'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Widget 3/6: `STATUS` phân tách rạch ròi nhánh PRESENCE (không stream) và nhánh STREAM.
class DashboardStatusWidgetCard extends StatelessWidget {
  /// Tạo thẻ STATUS giữ nguyên phân biệt ONLINE/OFFLINE/UNKNOWN và BOOLEAN/ENUM stream.
  /// Input
  /// Param: widget — cấu hình widget STATUS.
  /// Param: runtime — runtime thiết bị kèm connectivity/maintenance/lastSeen và latestByStream.
  const DashboardStatusWidgetCard({
    super.key,
    required this.widget,
    required this.runtime,
  });

  final DashboardWidget widget;
  final DashboardDeviceRuntime? runtime;

  /// Dựng trạng thái dùng icon + chữ (không bao giờ dùng màu đơn độc).
  /// Input
  /// Param: context — theme hiện hành.
  /// Output: thẻ STATUS chuẩn cho cả hai nhánh config.
  @override
  Widget build(BuildContext context) {
    final config = widget.config;
    final isPresence =
        config is DashboardStatusConfig &&
        config.source == DashboardStatusSource.presence;
    if (isPresence) {
      final connectivity =
          runtime?.connectivity ?? DeviceConnectivityState.unknown;
      final (label, tone, icon) = switch (connectivity) {
        DeviceConnectivityState.online => (
          'Trực tuyến (ONLINE)',
          NexaStatusTone.success,
          Icons.wifi_rounded,
        ),
        DeviceConnectivityState.offline => (
          'Ngoại tuyến (OFFLINE)',
          NexaStatusTone.danger,
          Icons.wifi_off_rounded,
        ),
        DeviceConnectivityState.unknown => (
          'Chưa rõ kết nối (UNKNOWN)',
          NexaStatusTone.warning,
          Icons.help_outline_rounded,
        ),
      };
      return NexaSurfaceCard(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _WidgetHeaderRow(
              title: 'Trạng thái kết nối',
              subtitle: runtime?.deviceName ?? 'Thiết bị',
              typeLabel: 'STATUS · PRESENCE',
              icon: Icons.router_outlined,
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                NexaStatusBadge(label: label, tone: tone, icon: icon),
                if (runtime?.maintenance == DeviceMaintenanceState.ota)
                  const NexaStatusBadge(
                    label: 'Bảo trì OTA',
                    tone: NexaStatusTone.warning,
                    icon: Icons.system_update_outlined,
                  ),
              ],
            ),
            const SizedBox(height: 10),
            Text(
              'Lần thấy cuối: ${formatNexaTimestamp(runtime?.lastSeen, includeUtc: true)}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      );
    }

    final streamKey = widget.binding.stream ?? '';
    final reading = runtime?.latestByStream[streamKey];
    final (label, tone, icon) = _formatStatusReading(reading);
    return NexaSurfaceCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _WidgetHeaderRow(
            title: streamKey,
            subtitle: runtime?.deviceName ?? 'Thiết bị',
            typeLabel: 'STATUS · STREAM',
            icon: Icons.toggle_on_outlined,
          ),
          const SizedBox(height: 14),
          NexaStatusBadge(label: label, tone: tone, icon: icon),
          const SizedBox(height: 12),
          _TelemetryMetadataRow(reading: reading),
        ],
      ),
    );
  }
}

/// Widget 4/6: `SWITCH` tách bạch requested/pending với reported; khóa khi null/stale/offline/OTA.
class DashboardSwitchWidgetCard extends StatelessWidget {
  /// Tạo thẻ SWITCH nhận trạng thái lệnh dùng chung từ ngoài widget.
  /// Input
  /// Param: widget — cấu hình widget SWITCH.
  /// Param: runtime — thông tin thiết bị và điều kiện phần cứng.
  /// Param: actuator — snapshot lệnh dùng chung theo `(deviceId, actuatorKey)`.
  /// Param: syncReady — true chỉ khi màn hình đã đồng bộ sau subscribe ACK.
  /// Param: onToggle — gửi SET_VALUE boolean tường minh khi toàn bộ guard đạt.
  /// Param: onOpenCommandDetail — mở màn chi tiết lệnh & đối soát UNKNOWN.
  const DashboardSwitchWidgetCard({
    super.key,
    required this.widget,
    required this.runtime,
    required this.actuator,
    required this.syncReady,
    this.onToggle,
    this.onOpenCommandDetail,
  });

  final DashboardWidget widget;
  final DashboardDeviceRuntime? runtime;
  final ActuatorCommandSnapshot? actuator;
  final bool syncReady;
  final Future<void> Function(bool nextValue)? onToggle;
  final VoidCallback? onOpenCommandDetail;

  /// Dựng công tắc không đổi trạng thái reported lạc quan; chỉ bật khi biết giá trị thật và đủ guard.
  /// Input
  /// Param: context — theme hiện hành.
  /// Output: thẻ SWITCH có trạng thái reported, pending/unknown và nút xem chi tiết lệnh.
  @override
  Widget build(BuildContext context) {
    final streamKey = widget.binding.stream ?? '';
    final reading = runtime?.latestByStream[streamKey];
    final Object? reported = actuator?.reportedValue ?? reading?.value;
    final bool? boolReported = reported is bool ? reported : null;
    final bool stale = reading?.isStale ?? false;
    final blockReason = _resolveSwitchBlockReason(
      syncReady: syncReady,
      runtime: runtime,
      actuator: actuator,
      streamKey: streamKey,
      boolReported: boolReported,
      stale: stale,
    );
    final enabled = blockReason == null && onToggle != null;

    return NexaSurfaceCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _WidgetHeaderRow(
            title: streamKey,
            subtitle: runtime?.deviceName ?? 'Thiết bị',
            typeLabel: 'SWITCH',
            icon: Icons.power_settings_new_rounded,
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Trạng thái đã xác nhận (Reported)',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      boolReported == null
                          ? 'Chưa rõ trạng thái'
                          : boolReported
                          ? 'Đang BẬT (true)'
                          : 'Đang TẮT (false)',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ],
                ),
              ),
              Switch(
                key: ValueKey('switch-control-${widget.id}'),
                value: boolReported ?? false,
                onChanged: enabled ? (nextValue) => onToggle!(nextValue) : null,
              ),
            ],
          ),
          if (blockReason != null) ...[
            const SizedBox(height: 10),
            NexaStatusBadge(
              label: blockReason,
              tone: NexaStatusTone.warning,
              icon: Icons.lock_outline_rounded,
            ),
          ],
          if (actuator?.activeCommand != null ||
              actuator?.pendingDescriptor != null) ...[
            const SizedBox(height: 12),
            _CommandInlineSummary(
              actuator: actuator!,
              widgetId: widget.id,
              onOpenDetail: onOpenCommandDetail,
            ),
          ],
        ],
      ),
    );
  }
}

/// Widget 5/6: `BUTTON` gửi literal cố định sau hộp thoại xác nhận tự hủy khi ngữ cảnh đổi.
class DashboardButtonWidgetCard extends StatelessWidget {
  /// Tạo thẻ BUTTON cho literal `DashboardButtonConfig.value`.
  /// Input
  /// Param: widget — cấu hình widget BUTTON.
  /// Param: runtime — thông tin thiết bị và các điều kiện runtime.
  /// Param: actuator — snapshot lệnh dùng chung theo `(deviceId, actuatorKey)`.
  /// Param: syncReady — true chỉ khi màn hình đã đồng bộ sau subscribe ACK.
  /// Param: generation — thế hệ hiện tại dùng vô hiệu dialog nếu scope/revision đổi.
  /// Param: revision — revision hiện tại của DashboardDTO.
  /// Param: onConfirmCommand — callback gửi SET_VALUE sau khi người dùng xác nhận trên hộp thoại.
  /// Param: onOpenCommandDetail — mở màn hình chi tiết/đối soát lệnh.
  const DashboardButtonWidgetCard({
    super.key,
    required this.widget,
    required this.runtime,
    required this.actuator,
    required this.syncReady,
    required this.generation,
    required this.revision,
    this.onConfirmCommand,
    this.onOpenCommandDetail,
  });

  final DashboardWidget widget;
  final DashboardDeviceRuntime? runtime;
  final ActuatorCommandSnapshot? actuator;
  final bool syncReady;
  final int generation;
  final int revision;
  final Future<void> Function(Object literalValue)? onConfirmCommand;
  final VoidCallback? onOpenCommandDetail;

  /// Dựng thẻ BUTTON hiển thị rõ thiết bị, khóa actuator và giá trị cố định trước khi xác nhận.
  /// Input
  /// Param: context — theme hiện hành.
  /// Output: thẻ BUTTON có target 48dp+ và dialog tự hủy khi binding/revision đổi.
  @override
  Widget build(BuildContext context) {
    final config = widget.config;
    final literal = config is DashboardButtonConfig ? config.value : null;
    final streamKey = widget.binding.stream ?? '';
    final blockReason = _resolveControlBlockReason(
      syncReady: syncReady,
      runtime: runtime,
      actuator: actuator,
      streamKey: streamKey,
    );
    final enabled =
        blockReason == null && literal != null && onConfirmCommand != null;

    return NexaSurfaceCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _WidgetHeaderRow(
            title: '$streamKey → $literal',
            subtitle: runtime?.deviceName ?? 'Thiết bị',
            typeLabel: 'BUTTON · SET_VALUE',
            icon: Icons.smart_button_rounded,
          ),
          const SizedBox(height: 12),
          Text(
            'Giá trị đã xác nhận gần nhất: ${actuator?.reportedValue ?? 'Chưa có'}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            key: ValueKey('button-control-${widget.id}'),
            onPressed: enabled
                ? () => _openConfirmationDialog(context, streamKey, literal)
                : null,
            style: FilledButton.styleFrom(
              minimumSize: const Size(double.infinity, 48),
              shape: const StadiumBorder(),
            ),
            icon: const Icon(Icons.play_arrow_rounded),
            label: Text('Gửi SET_VALUE ($literal)'),
          ),
          if (blockReason != null) ...[
            const SizedBox(height: 10),
            NexaStatusBadge(
              label: blockReason,
              tone: NexaStatusTone.warning,
              icon: Icons.lock_outline_rounded,
            ),
          ],
          if (actuator?.activeCommand != null ||
              actuator?.pendingDescriptor != null) ...[
            const SizedBox(height: 12),
            _CommandInlineSummary(
              actuator: actuator!,
              widgetId: widget.id,
              onOpenDetail: onOpenCommandDetail,
            ),
          ],
        ],
      ),
    );
  }

  /// Mở dialog xác nhận giữ bản sao device/stream/value/revision và đóng nếu ngữ cảnh đổi.
  /// Input
  /// Param: context — BuildContext hiện hành để showDialog.
  /// Param: streamKey — khóa actuator cần xác nhận.
  /// Param: literalValue — giá trị cố định của nút.
  void _openConfirmationDialog(
    BuildContext context,
    String streamKey,
    Object literalValue,
  ) {
    final snapshotGeneration = generation;
    final snapshotRevision = revision;
    final snapshotBinding = widget.binding;
    showDialog<void>(
      context: context,
      builder:
          /// Dựng dialog xác nhận tường minh cho một lệnh SET_VALUE cố định.
          (dialogContext) => AlertDialog(
            title: const Text('Xác nhận gửi lệnh điều khiển'),
            content: Text(
              'Thiết bị: ${runtime?.deviceName ?? snapshotBinding.deviceId}\n'
              'Khóa điều khiển: $streamKey\n'
              'Giá trị sẽ gửi: $literalValue\n'
              'Cấu hình revision: $snapshotRevision',
            ),
            actions: [
              TextButton(
                onPressed:
                    /// Đóng hộp thoại xác nhận mà không phát lệnh điều khiển.
                    () => Navigator.of(dialogContext).pop(),
                child: const Text('Hủy'),
              ),
              FilledButton(
                key: ValueKey('button-confirm-${widget.id}'),
                onPressed:
                    /// Đối chiếu lại generation/revision/binding trước khi phát lệnh để tránh gửi nhầm cấu hình cũ.
                    () {
                      Navigator.of(dialogContext).pop();
                      // Chỉ gửi nếu generation và cấu hình tại frame gọi chưa bị thay thế.
                      if (generation == snapshotGeneration &&
                          revision == snapshotRevision &&
                          widget.binding == snapshotBinding &&
                          onConfirmCommand != null) {
                        onConfirmCommand!(literalValue);
                      }
                    },
                child: const Text('Xác nhận gửi'),
              ),
            ],
          ),
    );
  }
}

/// Widget 6/6: `CHART` vẽ chuỗi lịch sử FEAT-TN-014; giữ số 0, ngắt tại null/gap và hiện lỗi giới hạn 1000 điểm.
class DashboardChartWidgetCard extends StatelessWidget {
  /// Tạo thẻ CHART từ cấu hình `DashboardChartConfig` và dữ liệu lịch sử đã gom query.
  /// Input
  /// Param: widget — cấu hình widget CHART.
  /// Param: runtime — thông tin thiết bị.
  /// Param: chartRuntime — trạng thái tải/series/lỗi riêng của widget này.
  /// Param: onOpenHistory — mở màn hình lịch sử & xuất CSV đầy đủ.
  const DashboardChartWidgetCard({
    super.key,
    required this.widget,
    required this.runtime,
    required this.chartRuntime,
    this.onOpenHistory,
  });

  final DashboardWidget widget;
  final DashboardDeviceRuntime? runtime;
  final DashboardChartRuntime? chartRuntime;
  final VoidCallback? onOpenHistory;

  /// Dựng biểu đồ phân biệt điểm 0, điểm null/gap và các trạng thái lỗi/quá giới hạn.
  /// Input
  /// Param: context — theme hiện hành.
  /// Output: thẻ CHART hoàn chỉnh theo FEAT-TN-014/021.
  @override
  Widget build(BuildContext context) {
    final streamKey = widget.binding.stream ?? '';
    final cfg = widget.config is DashboardChartConfig
        ? widget.config! as DashboardChartConfig
        : null;
    final resolution = cfg?.resolution ?? DashboardChartResolution.minute;
    final aggregate = resolution == DashboardChartResolution.raw
        ? null
        : (cfg?.aggregate ?? DashboardChartAggregate.avg);
    final status = chartRuntime?.status ?? WidgetDataStatus.loading;
    final series = chartRuntime?.series;
    final unit =
        series?.unit ??
        (aggregate == DashboardChartAggregate.count
            ? 'count'
            : runtime?.streams[streamKey]?.unit);

    return NexaSurfaceCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _WidgetHeaderRow(
            title: streamKey,
            subtitle: runtime?.deviceName ?? 'Thiết bị',
            typeLabel:
                'CHART · ${resolution.name.toUpperCase()}${aggregate != null ? ' (${aggregate.name})' : ''}',
            icon: Icons.show_chart_rounded,
          ),
          const SizedBox(height: 12),
          if (unit != null && unit.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: NexaStatusBadge(
                label: 'Đơn vị: $unit',
                tone: NexaStatusTone.info,
                icon: Icons.straighten_rounded,
              ),
            ),
          _buildChartBody(context, status, series),
          if (onOpenHistory != null) ...[
            const SizedBox(height: 12),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                key: ValueKey('widget-chart-history-${widget.id}'),
                onPressed: onOpenHistory,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 48),
                ),
                icon: const Icon(Icons.download_outlined, size: 18),
                label: const Text('Xem lịch sử & Xuất CSV'),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// Chọn phần thân phù hợp theo trạng thái loading/empty/queryTooLarge/error/ready.
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: status — trạng thái tải của widget CHART.
  /// Param: series — dữ liệu series khi có.
  /// Output: widget nội dung không bao giờ vẽ 0 giả khi rỗng hoặc lỗi.
  Widget _buildChartBody(
    BuildContext context,
    WidgetDataStatus status,
    TelemetryHistorySeries? series,
  ) {
    switch (status) {
      case WidgetDataStatus.loading:
        return const SizedBox(
          height: 140,
          child: Center(child: CircularProgressIndicator()),
        );
      case WidgetDataStatus.queryTooLarge:
        return const NexaInlineBanner(
          title: 'Vượt giới hạn 1.000 điểm mỗi chuỗi',
          description: 'Không thể cắt ngầm dữ liệu. Hãy thu hẹp khoảng thời gian hoặc đổi độ phân giải trên trình xem lịch sử.',
          tone: NexaStatusTone.warning,
          icon: Icons.data_thresholding_outlined,
        );
      case WidgetDataStatus.unavailable:
        return const NexaInlineBanner(
          title: 'Chuỗi dữ liệu không khả dụng',
          description: 'Không có quyền đọc luồng dữ liệu lịch sử này.',
          tone: NexaStatusTone.danger,
          icon: Icons.block_outlined,
        );
      case WidgetDataStatus.error:
        return NexaInlineBanner(
          title: 'Lỗi tải biểu đồ',
          description:
              chartRuntime?.errorMessage ??
              'Không thể tải dữ liệu lịch sử lúc này.',
          tone: NexaStatusTone.danger,
          icon: Icons.error_outline_rounded,
        );
      case WidgetDataStatus.empty:
        return const NexaInlineBanner(
          title: 'Chưa có dữ liệu trong khoảng đã chọn',
          description: 'Khoảng thời gian này chưa ghi nhận mẫu đo hoặc đã quá hạn lưu trữ 7 ngày.',
          tone: NexaStatusTone.neutral,
          icon: Icons.timeline_rounded,
        );
      case WidgetDataStatus.ready:
        if (series == null || series.isEmpty) {
          return const NexaInlineBanner(
            title: 'Chưa có dữ liệu trong khoảng đã chọn',
            description: 'Không vẽ điểm 0 thay thế cho khoảng trống dữ liệu.',
            tone: NexaStatusTone.neutral,
            icon: Icons.timeline_rounded,
          );
        }
        return TelemetrySeriesChartCanvas(series: series);
    }
  }
}

/// Vùng vẽ biểu đồ chuỗi thời gian dùng chung cho widget CHART và màn lịch sử FEAT-TN-014.
class TelemetrySeriesChartCanvas extends StatelessWidget {
  /// Vẽ điểm đo RAW hoặc bucket tổng hợp; tự ngắt đường tại điểm null và bucket gap=true.
  /// Input
  /// Param: series — dữ liệu TelemetryHistorySeries đã kiểm schema.
  const TelemetrySeriesChartCanvas({super.key, required this.series});

  final TelemetryHistorySeries series;

  /// Dựng canvas vẽ biểu đồ kèm chú thích 0 / null / SERVER_TIME và mốc đầu/cuối.
  /// Input
  /// Param: context — theme hiện hành.
  /// Output: widget biểu đồ cao cố định, không phụ thuộc thư viện bên ngoài.
  @override
  Widget build(BuildContext context) {
    final samples = _extractPlotSamples(series);
    final scheme = Theme.of(context).colorScheme;
    final tokens = NexaAuthTokens.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          height: 156,
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 10),
          decoration: BoxDecoration(
            color: tokens.surfaceAlt,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: tokens.line),
          ),
          child: CustomPaint(
            painter: _TelemetryLineChartPainter(
              samples: samples,
              lineColor: scheme.primary,
              serverTimeColor: scheme.tertiary,
              gridColor: tokens.line,
              labelColor: scheme.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            NexaStatusBadge(
              label: '${series.totalItems} mục',
              tone: NexaStatusTone.neutral,
              icon: Icons.dataset_outlined,
            ),
            if (series.retentionTruncated)
              const NexaStatusBadge(
                label: 'Giới hạn 7 ngày',
                tone: NexaStatusTone.warning,
                icon: Icons.history_toggle_off_rounded,
              ),
          ],
        ),
      ],
    );
  }
}

/// Phần đầu chung cho cả 6 thẻ widget trên Dashboard Android.
class _WidgetHeaderRow extends StatelessWidget {
  /// Tạo tiêu đề rõ tên stream/mục tiêu, tên thiết bị và nhãn loại widget.
  /// Input
  /// Param: title — tiêu đề chính (stream key hoặc nhãn trạng thái).
  /// Param: subtitle — tên thiết bị đích.
  /// Param: typeLabel — mã loại widget theo contract.
  /// Param: icon — biểu tượng trực quan của widget.
  const _WidgetHeaderRow({
    required this.title,
    required this.subtitle,
    required this.typeLabel,
    required this.icon,
  });

  final String title;
  final String subtitle;
  final String typeLabel;
  final IconData icon;

  /// Dựng hàng tiêu đề chống tràn chữ ngang khi text scale lớn.
  /// Input
  /// Param: context — theme hiện hành.
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ExcludeSemantics(
          child: Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: scheme.primaryContainer,
              borderRadius: BorderRadius.circular(11),
            ),
            child: Icon(icon, size: 20, color: scheme.onPrimaryContainer),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                typeLabel,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.0,
                  color: scheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 2),
              Text(title, style: Theme.of(context).textTheme.titleSmall),
              Text(subtitle, style: Theme.of(context).textTheme.bodySmall),
            ],
          ),
        ),
      ],
    );
  }
}

/// Hàng hiển thị quality, timeBasis, freshness (>15s) và effectiveAt cho VALUE/GAUGE/STATUS.
class _TelemetryMetadataRow extends StatelessWidget {
  /// Tạo hàng metadata trung thực về nguồn đồng hồ và chất lượng điểm đo.
  /// Input
  /// Param: reading — mẫu mới nhất, null nếu stream chưa từng nhận dữ liệu.
  const _TelemetryMetadataRow({required this.reading});

  final LatestStreamReading? reading;

  /// Dựng các badge metadata cho reading hoặc nhãn chưa có dữ liệu.
  /// Input
  /// Param: context — theme hiện hành.
  @override
  Widget build(BuildContext context) {
    final current = reading;
    if (current == null) {
      return const NexaStatusBadge(
        label: 'Chưa có mẫu đo',
        tone: NexaStatusTone.neutral,
        icon: Icons.hourglass_empty_rounded,
      );
    }
    final (qualityLabel, qualityTone) = switch (current.quality) {
      TelemetryQuality.good => ('GOOD', NexaStatusTone.success),
      TelemetryQuality.serverTime => ('SERVER_TIME', NexaStatusTone.warning),
      TelemetryQuality.nullValue => ('NULL', NexaStatusTone.neutral),
    };
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      children: [
        NexaStatusBadge(
          label:
              '$qualityLabel · ${current.timeBasis == TelemetryTimeBasis.device ? 'DEVICE' : 'SERVER'}',
          tone: qualityTone,
          icon: Icons.verified_outlined,
        ),
        if (current.isStale)
          const NexaStatusBadge(
            label: 'Dữ liệu cũ (>15s)',
            tone: NexaStatusTone.warning,
            icon: Icons.schedule_rounded,
          ),
        NexaStatusBadge(
          label: formatNexaTimestamp(current.effectiveAt, includeUtc: true),
          tone: NexaStatusTone.neutral,
          icon: Icons.access_time_rounded,
        ),
      ],
    );
  }
}

/// Khối tóm tắt lệnh dùng chung hiển thị trên SWITCH/BUTTON khi đang pending/unknown/terminal.
class _CommandInlineSummary extends StatelessWidget {
  /// Hiển thị requested value, trạng thái server (PENDING/UNKNOWN/SUCCEEDED/FAILED) và nút đối soát.
  /// Input
  /// Param: actuator — snapshot hợp nhất theo actuator.
  /// Param: widgetId — id widget dùng để gắn ValueKey ổn định cho nút chi tiết.
  /// Param: onOpenDetail — callback mở màn chi tiết lệnh FEAT-TN-016–019.
  const _CommandInlineSummary({
    required this.actuator,
    required this.widgetId,
    this.onOpenDetail,
  });

  final ActuatorCommandSnapshot actuator;
  final String widgetId;
  final VoidCallback? onOpenDetail;

  /// Dựng thẻ tóm tắt phân biệt SUBMISSION_UNCERTAIN với outcome UNKNOWN của server.
  /// Input
  /// Param: context — theme hiện hành.
  @override
  Widget build(BuildContext context) {
    final descriptor = actuator.pendingDescriptor;
    final cmd = actuator.activeCommand;
    final tokens = NexaAuthTokens.of(context);
    final (
      String label,
      NexaStatusTone tone,
      IconData icon,
    ) = descriptor != null && descriptor.submissionUncertain && cmd == null
        ? (
            'Chưa xác định việc tiếp nhận (mất phản hồi)',
            NexaStatusTone.warning,
            Icons.sync_problem_rounded,
          )
        : switch (cmd?.outcome) {
            CommandOutcome.pending => (
              'Đang chờ thực thi (${cmd!.state.name.toUpperCase()}) · Yêu cầu: ${cmd.requestedValue}',
              NexaStatusTone.warning,
              Icons.hourglass_top_rounded,
            ),
            CommandOutcome.succeeded => (
              'Đã xác nhận đọc lại · Yêu cầu: ${cmd!.requestedValue}',
              NexaStatusTone.success,
              Icons.check_circle_outline_rounded,
            ),
            CommandOutcome.failed => (
              'Thất bại (${cmd!.resultCode ?? cmd.state.name.toUpperCase()})',
              NexaStatusTone.danger,
              Icons.error_outline_rounded,
            ),
            CommandOutcome.unknown => (
              'Chưa xác định kết quả (TIMED_OUT / UNKNOWN)',
              NexaStatusTone.warning,
              Icons.help_outline_rounded,
            ),
            null => (
              'Chờ đồng bộ lệnh',
              NexaStatusTone.neutral,
              Icons.info_outline_rounded,
            ),
          };
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: tokens.surfaceAlt,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: tokens.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          NexaStatusBadge(label: label, tone: tone, icon: icon),
          if (onOpenDetail != null) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                key: ValueKey('widget-command-$widgetId'),
                onPressed: onOpenDetail,
                style: TextButton.styleFrom(minimumSize: const Size(48, 48)),
                icon: const Icon(Icons.fact_check_outlined, size: 18),
                label: const Text('Chi tiết & đối soát lệnh'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Định dạng chuỗi hiển thị bảo toàn số 0 và phân biệt null với missing.
/// Input
/// Param: reading — điểm mới nhất của stream.
/// Output: '0' nếu giá trị là 0, 'NULL' nếu point null, 'Chưa có dữ liệu' nếu missing.
String _formatLatestValue(LatestStreamReading? reading) {
  if (reading == null) return 'Chưa có dữ liệu';
  final value = reading.value;
  if (value == null) return 'NULL';
  return '$value';
}

/// Định dạng badge cho nhánh STATUS STREAM (BOOLEAN/ENUM).
/// Input
/// Param: reading — điểm mới nhất của stream.
/// Output: cặp nhãn, sắc thái và icon cho widget STATUS.
(String, NexaStatusTone, IconData) _formatStatusReading(
  LatestStreamReading? reading,
) {
  if (reading == null) {
    return (
      'Chưa có dữ liệu',
      NexaStatusTone.neutral,
      Icons.hourglass_empty_rounded,
    );
  }
  final value = reading.value;
  if (value == null) {
    return (
      'NULL (không có giá trị)',
      NexaStatusTone.neutral,
      Icons.remove_circle_outline,
    );
  }
  if (value is bool) {
    return value
        ? ('BẬT (true)', NexaStatusTone.success, Icons.check_circle_outline)
        : ('TẮT (false)', NexaStatusTone.neutral, Icons.power_off_outlined);
  }
  return ('$value', NexaStatusTone.info, Icons.label_outline_rounded);
}

/// Kiểm tra đầy đủ điều kiện khóa cho widget SWITCH (bao gồm cấm toggle khi null/stale).
/// Input
/// Param: syncReady — trạng thái đồng bộ sau ACK của màn dashboard.
/// Param: runtime — runtime thiết bị chứa lifecycle/connectivity/maintenance/clock.
/// Param: actuator — trạng thái lệnh chung theo actuator.
/// Param: boolReported — giá trị boolean đã xác nhận hiện tại nếu có.
/// Param: stale — dữ liệu stream hiện tại đã quá hạn 15s hay chưa.
/// Output: lý do khóa rõ ràng hoặc null nếu SWITCH được phép thao tác.
String? _resolveSwitchBlockReason({
  required bool syncReady,
  required DashboardDeviceRuntime? runtime,
  required ActuatorCommandSnapshot? actuator,
  String? streamKey,
  required bool? boolReported,
  required bool stale,
}) {
  final baseReason = _resolveControlBlockReason(
    syncReady: syncReady,
    runtime: runtime,
    actuator: actuator,
    streamKey: streamKey,
  );
  if (baseReason != null) return baseReason;
  if (boolReported == null || stale) {
    return 'Khóa chuyển mạch vì trạng thái hiện tại chưa xác nhận hoặc đã cũ';
  }
  return null;
}

/// Kiểm tra điều kiện chung cho nút điều khiển (021-B / 010 / 016 / 042 / 043).
/// Input
/// Param: syncReady — đã hoàn tất đồng bộ snapshot sau WS subscribe ACK.
/// Param: runtime — runtime thiết bị từ FEAT-TN-010.
/// Param: actuator — snapshot lệnh hiện hành từ FEAT-TN-016–019.
/// Param: streamKey — khóa stream mục tiêu để kiểm tra quyền ghi (WRITE/READ_WRITE).
/// Output: lý do khóa điều khiển hoặc null khi sẵn sàng.
String? _resolveControlBlockReason({
  required bool syncReady,
  required DashboardDeviceRuntime? runtime,
  required ActuatorCommandSnapshot? actuator,
  String? streamKey,
}) {
  if (!syncReady) return 'Đang đồng bộ hoặc mất realtime — tạm khóa điều khiển';
  if (runtime == null) return 'Chưa tải xong trạng thái thiết bị';
  final deviceBlock = runtime.controlBlockReason;
  if (deviceBlock != null) return deviceBlock;
  if (streamKey != null && !runtime.isStreamWritable(streamKey)) {
    return 'Stream "$streamKey" chỉ cho phép đọc (READ), không thể gửi lệnh';
  }
  if (actuator?.hasInFlightOrUncertain ?? false) {
    return 'Actuator đang có lệnh chờ xử lý';
  }
  return null;
}

/// Dữ liệu điểm nội bộ phục vụ vẽ cung GAUGE bằng CustomPainter.
class _GaugeArcPainter extends CustomPainter {
  /// Tạo painter cung đo bán nguyệt không phụ thuộc gói chart ngoài.
  /// Input
  /// Param: fraction — tỷ lệ [0..1] đã kẹp để vẽ cung, null nếu giá trị null/missing.
  /// Param: trackColor — màu nền cung đo.
  /// Param: fillColor — màu cung giá trị (primary hoặc error khi ngoài khoảng).
  const _GaugeArcPainter({
    required this.fraction,
    required this.trackColor,
    required this.fillColor,
  });

  final double? fraction;
  final Color trackColor;
  final Color fillColor;

  /// Vẽ cung nền và cung giá trị theo tỷ lệ thực; null không vẽ vạch 0 giả.
  /// Input
  /// Param: canvas — bề mặt vẽ.
  /// Param: size — kích thước khung vẽ.
  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height - 14);
    final radius = math.min(size.width / 2 - 14, size.height - 24);
    if (radius <= 0) return;
    final rect = Rect.fromCircle(center: center, radius: radius);
    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 12
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect, math.pi, math.pi, false, trackPaint);
    final current = fraction;
    if (current == null) return;
    final fillPaint = Paint()
      ..color = fillColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 12
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect, math.pi, math.pi * current, false, fillPaint);
  }

  /// Vẽ lại khi tỷ lệ hoặc màu đổi.
  /// Input
  /// Param: oldDelegate — painter của frame trước.
  @override
  bool shouldRepaint(_GaugeArcPainter oldDelegate) =>
      oldDelegate.fraction != fraction ||
      oldDelegate.trackColor != trackColor ||
      oldDelegate.fillColor != fillColor;
}

typedef _PlotSample = ({double? yValue, bool isServerTime, bool isGap});

/// Chuyển chuỗi RAW hoặc bucket sang điểm vẽ, bảo toàn null và gap để ngắt nét đúng chuẩn FEAT-TN-014.
/// Input
/// Param: series — dữ liệu lịch sử RAW hoặc MINUTE/HOUR.
/// Output: danh sách mẫu có cờ ngắt đường tại điểm null/gap.
List<_PlotSample> _extractPlotSamples(TelemetryHistorySeries series) {
  if (series.resolution == TelemetryResolution.raw) {
    return [
      for (final point in series.rawItems)
        (
          yValue: point.value is num ? (point.value! as num).toDouble() : null,
          isServerTime: point.quality == TelemetryQuality.serverTime,
          isGap: point.value == null,
        ),
    ];
  }
  return [
    for (final bucket in series.bucketItems)
      (
        yValue: bucket.value?.toDouble(),
        isServerTime: bucket.qualityCounts.serverTime > 0,
        isGap: bucket.gap || bucket.value == null,
      ),
  ];
}

/// Painter vẽ đường nối ngắt quãng tại điểm null/gap và giữ nguyên số 0 trên trục tung.
class _TelemetryLineChartPainter extends CustomPainter {
  /// Khởi tạo painter biểu đồ chuỗi thời gian với bộ màu theme hiện tại.
  /// Input
  /// Param: samples — các mẫu đã tách null/gap.
  /// Param: lineColor — màu đường nối và điểm GOOD.
  /// Param: serverTimeColor — màu đánh dấu điểm SERVER_TIME.
  /// Param: gridColor — màu lưới ngang và trục 0.
  /// Param: labelColor — màu nhãn cận trên/dưới trục tung.
  const _TelemetryLineChartPainter({
    required this.samples,
    required this.lineColor,
    required this.serverTimeColor,
    required this.gridColor,
    required this.labelColor,
  });

  final List<_PlotSample> samples;
  final Color lineColor;
  final Color serverTimeColor;
  final Color gridColor;
  final Color labelColor;

  /// Vẽ lưới tham chiếu, các đoạn đường liên tục giữa những điểm hợp lệ và dấu chấm từng mẫu.
  /// Input
  /// Param: canvas — bề mặt vẽ.
  /// Param: size — kích thước vùng vẽ.
  @override
  void paint(Canvas canvas, Size size) {
    final numericValues = [
      for (final s in samples)
        if (s.yValue != null && s.yValue!.isFinite) s.yValue!,
    ];
    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 1;
    canvas.drawLine(
      Offset(0, size.height - 16),
      Offset(size.width, size.height - 16),
      gridPaint,
    );
    if (numericValues.isEmpty || samples.isEmpty) return;

    double minY = numericValues.reduce(math.min);
    double maxY = numericValues.reduce(math.max);
    if (minY == maxY) {
      // Mở biên tối thiểu quanh giá trị phẳng (ví dụ toàn số 0) để vẽ trục dễ nhìn.
      minY -= 1;
      maxY += 1;
    }

    final plotHeight = size.height - 28;
    final plotWidth = size.width - 12;
    if (plotHeight <= 0 || plotWidth <= 0) return;

    final linePaint = Paint()
      ..color = lineColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    Path? activeSegment;
    for (int i = 0; i < samples.length; i++) {
      final sample = samples[i];
      final x = samples.length == 1
          ? plotWidth / 2 + 6
          : 6 + (i / (samples.length - 1)) * plotWidth;
      if (sample.isGap || sample.yValue == null) {
        if (activeSegment != null) {
          canvas.drawPath(activeSegment, linePaint);
          activeSegment = null;
        }
        continue;
      }
      final norm = (sample.yValue! - minY) / (maxY - minY);
      final y = 6 + (1 - norm) * plotHeight;
      if (activeSegment == null) {
        activeSegment = Path()..moveTo(x, y);
      } else {
        activeSegment.lineTo(x, y);
      }
      final dotPaint = Paint()
        ..color = sample.isServerTime ? serverTimeColor : lineColor
        ..style = PaintingStyle.fill;
      canvas.drawCircle(Offset(x, y), 3.4, dotPaint);
    }
    if (activeSegment != null) {
      canvas.drawPath(activeSegment, linePaint);
    }
  }

  /// Chỉ vẽ lại khi danh sách mẫu hoặc màu đổi.
  /// Input
  /// Param: oldDelegate — painter khung trước.
  @override
  bool shouldRepaint(_TelemetryLineChartPainter oldDelegate) =>
      oldDelegate.samples != samples ||
      oldDelegate.lineColor != lineColor ||
      oldDelegate.serverTimeColor != serverTimeColor ||
      oldDelegate.gridColor != gridColor;
}
