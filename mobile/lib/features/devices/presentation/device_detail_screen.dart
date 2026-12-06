import 'dart:async';

import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../commands/data/command_models.dart';
import '../../dashboards/data/dashboard_runtime_models.dart';
import '../../dashboards/presentation/dashboard_view_state.dart';
import '../../telemetry/data/telemetry_history_models.dart';
import '../../workspaces/presentation/workspace_selection_state.dart';
import '../data/device_detail_snapshot.dart';
import '../data/device_realtime_client.dart';
import 'device_detail_state.dart';

/// Màn hình chi tiết thiết bị theo quyền (`FEAT-TN-010`) và ngữ cảnh workspace (`FEAT-TN-067`).
class DeviceDetailScreen extends StatelessWidget {
  /// Khởi tạo màn hình thuần presentation từ snapshot đã được repository xác thực.
  /// Input
  /// Param: state — trạng thái chi tiết thiết bị gắn `contextGeneration` hiện hành.
  /// Param: workspaceName — tên workspace đang hoạt động để người dùng nhận diện ngữ cảnh.
  /// Param: workspaceRoleLabel — vai trò hiển thị (`Quản trị viên` hoặc `Thành viên`).
  /// Param: workspaceOperational — true khi workspace và membership đều `ACTIVE`.
  /// Param: switchableWorkspaces — danh sách workspace ACTIVE khác để chuyển nhanh tại chỗ.
  /// Param: onBack — quay lại màn tóm tắt workspace hiện tại.
  /// Param: onRefresh — tải lại `GET /api/v1/devices/{id}` bỏ qua cache RAM.
  /// Param: onReconnectRealtime — xin ticket mới và nối lại WebSocket cho ngữ cảnh hiện hành.
  /// Param: onSwitchWorkspace — chuyển thẳng sang workspace khác (tăng `contextGeneration` và xóa cache cũ).
  /// Param: onChangeWorkspace — quay về màn chọn workspace.
  /// Param: onLogout — đăng xuất phiên hiện tại nếu khả dụng.
  /// Param: onToggleTheme — đổi sáng/tối không ảnh hưởng trạng thái phiên.
  const DeviceDetailScreen({
    super.key,
    required this.state,
    required this.workspaceName,
    required this.workspaceRoleLabel,
    required this.workspaceOperational,
    this.switchableWorkspaces = const [],
    required this.onBack,
    required this.onRefresh,
    required this.onReconnectRealtime,
    required this.onSwitchWorkspace,
    required this.onChangeWorkspace,
    this.onLogout,
    this.onToggleTheme,
    this.commandApiAvailable = false,
    this.presenceControlBlockReason,
    this.latestReadings = const {},
    this.actuatorSnapshots = const {},
    this.onOpenStreamHistory,
    this.onSendCommand,
    this.onOpenCommandDetail,
  });

  final DeviceDetailState state;
  final String workspaceName;
  final String workspaceRoleLabel;
  final bool workspaceOperational;
  final List<WorkspaceOption> switchableWorkspaces;
  final VoidCallback onBack;
  final Future<void> Function() onRefresh;
  final Future<void> Function() onReconnectRealtime;
  final Future<void> Function(WorkspaceOption option) onSwitchWorkspace;
  final Future<void> Function() onChangeWorkspace;
  final Future<void> Function()? onLogout;
  final VoidCallback? onToggleTheme;
  final bool commandApiAvailable;
  final String? presenceControlBlockReason;
  final Map<String, LatestStreamReading> latestReadings;
  final Map<String, ActuatorCommandSnapshot> actuatorSnapshots;
  final void Function(PinnedTemplateStream stream)? onOpenStreamHistory;
  final Future<void> Function(DeviceCapabilityCommand cap)? onSendCommand;
  final void Function(DeviceCapabilityCommand cap)? onOpenCommandDetail;

  /// Dựng bố cục responsive hỗ trợ textScale 2.0, màn hình ngang và vùng chạm tối thiểu 48dp.
  /// Input
  /// Param: context — theme và MediaQuery hiện tại.
  /// Output: màn hình chi tiết thiết bị với các trạng thái loading/error/ready trung thực.
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final compactAppBar =
        MediaQuery.sizeOf(context).height < 260 ||
        MediaQuery.viewInsetsOf(context).bottom > 180;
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
          appBar: compactAppBar
              ? null
              : AppBar(
                  automaticallyImplyLeading: false,
                  backgroundColor: Colors.transparent,
                  surfaceTintColor: Colors.transparent,
                  scrolledUnderElevation: 0,
                  elevation: 0,
                  toolbarHeight: 72,
                  leading: IconButton(
                    key: const ValueKey('device-back'),
                    tooltip: 'Quay lại workspace',
                    onPressed: onBack,
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    icon: const Icon(Icons.arrow_back_rounded),
                  ),
                  title: const NexaBrand(),
                  actions: [
                    if (onToggleTheme != null)
                      NexaThemeToggleButton(onPressed: onToggleTheme!),
                    const SizedBox(width: 12),
                  ],
                ),
          body: SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _contextBanner(context, colors, compactAppBar),
                      const SizedBox(height: 16),
                      _bodyContent(context, colors),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// Hiển thị thanh ngữ cảnh workspace hiện hành, `contextGeneration` và nút chuyển workspace nhanh.
  /// Input
  /// Param: context — BuildContext hiện tại để đọc token bề mặt.
  /// Param: colors — ColorScheme của theme đang chọn.
  /// Param: showBackButton — hiện nút quay lại khi AppBar ẩn trên màn ngang bàn phím cao.
  /// Output: thẻ ngữ cảnh workspace luôn gắn chặt dữ liệu đang xem.
  Widget _contextBanner(
    BuildContext context,
    ColorScheme colors,
    bool showBackButton,
  ) {
    final tokens = NexaAuthTokens.of(context);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: tokens.surfaceAlt.withValues(alpha: .9),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: tokens.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 10,
            runSpacing: 8,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (showBackButton) ...[
                    IconButton(
                      key: const ValueKey('device-back-inline'),
                      tooltip: 'Quay lại workspace',
                      onPressed: onBack,
                      constraints: const BoxConstraints(
                        minWidth: 48,
                        minHeight: 48,
                      ),
                      icon: const Icon(Icons.arrow_back_rounded),
                    ),
                    const SizedBox(width: 4),
                  ],
                  Flexible(
                    child: Text(
                      workspaceName,
                      style: Theme.of(context).textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  _pill(
                    context,
                    workspaceRoleLabel,
                    background: colors.primaryContainer,
                    foreground: colors.onPrimaryContainer,
                  ),
                  _pill(
                    context,
                    'Ngữ cảnh #${state.contextGeneration}',
                    background: colors.surface,
                    foreground: colors.onSurfaceVariant,
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              OutlinedButton.icon(
                key: const ValueKey('device-change-workspace'),
                onPressed:
                    /// Chuyển về picker và xóa ngữ cảnh thiết bị cũ.
                    () => unawaited(onChangeWorkspace()),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 48),
                ),
                icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                label: const Text('Đổi workspace'),
              ),
              for (final option in switchableWorkspaces)
                OutlinedButton(
                  key: ValueKey('device-switch-workspace-${option.id}'),
                  onPressed:
                      /// Chuyển thẳng sang workspace khác; tăng `contextGeneration` và hủy request cũ.
                      () => unawaited(onSwitchWorkspace(option)),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 48),
                  ),
                  child: Text('Sang ${option.name}'),
                ),
              if (onLogout != null)
                OutlinedButton(
                  key: const ValueKey('device-logout'),
                  onPressed:
                      /// Thu hồi phiên hiện tại và dọn toàn bộ cache thiết bị.
                      () => unawaited(onLogout!()),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 48),
                  ),
                  child: const Text('Đăng xuất'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// Chọn nội dung chính theo phase nạp dữ liệu, lỗi hoặc chi tiết thiết bị đã xác thực.
  /// Input
  /// Param: context — theme và cấu hình giảm chuyển động.
  /// Param: colors — bảng màu Material hiện hành.
  /// Output: widget hiển thị đúng trạng thái hiện tại.
  Widget _bodyContent(BuildContext context, ColorScheme colors) {
    if (state.phase == DeviceDetailPhase.loading ||
        state.phase == DeviceDetailPhase.idle) {
      return NexaSurfaceCard(
        key: const ValueKey('device-detail-loading'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                if (!MediaQuery.disableAnimationsOf(context))
                  const SizedBox(
                    width: 24,
                    height: 24,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.5,
                      semanticsLabel: 'Đang tải chi tiết thiết bị',
                    ),
                  )
                else
                  Icon(Icons.hourglass_empty_rounded, color: colors.primary),
                const SizedBox(width: 12),
                const Expanded(child: NexaEyebrow(text: 'CHI TIẾT THIẾT BỊ')),
              ],
            ),
            const SizedBox(height: 14),
            const NexaGradientHeading(
              text: 'Đang tải chi tiết thiết bị',
              style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            Text(
              'Hệ thống đang xác minh quyền truy cập và bản chiếu template đã pin.',
              style: TextStyle(color: colors.onSurfaceVariant, height: 1.5),
            ),
          ],
        ),
      );
    }

    final detail = state.detail;
    if (state.phase != DeviceDetailPhase.ready || detail == null) {
      return NexaSurfaceCard(
        key: const ValueKey('device-detail-error'),
        accentColor: colors.error,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const NexaEyebrow(text: 'TRẠNG THÁI THIẾT BỊ'),
            const SizedBox(height: 12),
            Semantics(
              header: true,
              liveRegion: true,
              child: Text(
                state.errorTitle ?? 'Không thể tải thiết bị',
                style: Theme.of(context).textTheme.headlineSmall
                    ?.copyWith(color: colors.error),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              state.errorDescription ??
                  'Không thể đọc thông tin thiết bị trong workspace hiện tại.',
              style: TextStyle(color: colors.onSurfaceVariant, height: 1.5),
            ),
            const SizedBox(height: 18),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                if (state.deviceId != null &&
                    state.phase != DeviceDetailPhase.validationError)
                  FilledButton(
                    key: const ValueKey('device-refresh'),
                    onPressed:
                        /// Tải lại snapshot từ máy chủ theo đúng workspace hiện hành.
                        () => unawaited(onRefresh()),
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                    child: const Text('Thử lại'),
                  ),
                OutlinedButton(
                  key: const ValueKey('device-error-back'),
                  onPressed: onBack,
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 48),
                  ),
                  child: const Text('Quay lại'),
                ),
              ],
            ),
          ],
        ),
      );
    }

    final controlState = evaluateDeviceControlEligibility(
      detail,
      workspaceOperational: workspaceOperational,
      realtimeAuthenticated:
          state.realtimePhase == RealtimeConnectionPhase.authenticated &&
          !state.isPresenceStale &&
          !state.isCachedSnapshot,
      commandApiAvailable: commandApiAvailable,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (detail.maintenance == DeviceMaintenance.ota) ...[
          const _DeviceNoticeBanner(
            key: ValueKey('device-ota-banner'),
            message: 'Thiết bị đang bảo trì OTA — mọi thao tác điều khiển đang bị khóa.',
          ),
          const SizedBox(height: 12),
        ],
        if (detail.isLastSeenStale || state.isPresenceStale) ...[
          _DeviceNoticeBanner(
            key: const ValueKey('device-stale-banner'),
            message: state.isPresenceStale
                ? 'Dữ liệu trạng thái đang ở trạng thái cũ do chưa đồng bộ lại được từ máy chủ.'
                : 'Thời điểm hoạt động gần nhất đã quá 15 giây so với thời điểm đọc snapshot.',
          ),
          const SizedBox(height: 12),
        ],
        _realtimeCard(context, colors),
        const SizedBox(height: 14),
        _overviewCard(context, colors, detail),
        const SizedBox(height: 14),
        _pinnedTemplateCard(context, colors, detail),
        const SizedBox(height: 14),
        _controlsCard(context, colors, detail, controlState),
      ],
    );
  }

  /// Hiển thị trạng thái kết nối WebSocket realtime và nút kết nối lại thủ công.
  /// Input
  /// Param: context — BuildContext hiện tại.
  /// Param: colors — ColorScheme hiện hành.
  /// Output: thẻ trạng thái realtime.
  Widget _realtimeCard(BuildContext context, ColorScheme colors) {
    final isAuthenticated =
        state.realtimePhase == RealtimeConnectionPhase.authenticated;
    final isFailed = state.realtimePhase == RealtimeConnectionPhase.failed;
    final accent = isAuthenticated
        ? colors.primary
        : isFailed
        ? colors.error
        : colors.tertiary;
    return NexaSurfaceCard(
      key: const ValueKey('device-realtime-status'),
      accentColor: accent,
      padding: const EdgeInsets.all(18),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 12,
        runSpacing: 10,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                state.realtimePhase.label,
                style: Theme.of(context).textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w700),
              ),
              if (state.isCachedSnapshot) ...[
                const SizedBox(height: 6),
                KeyedSubtree(
                  key: const ValueKey('device-cached-snapshot-banner'),
                  child: _pill(
                    context,
                    'Bản lưu tạm ngoại tuyến',
                    background: colors.tertiaryContainer,
                    foreground: colors.onTertiaryContainer,
                  ),
                ),
              ],
              const SizedBox(height: 4),
              Text(
                state.isCachedSnapshot
                    ? 'Đang hiển thị bản lưu tạm ngoại tuyến; chưa kiểm chứng lại quyền từ máy chủ nên luôn khóa điều khiển.'
                    : isAuthenticated
                    ? 'Kênh realtime gắn chặt phiên và workspace hiện tại.'
                    : 'Chỉ hiển thị snapshot đã đọc; nút điều khiển luôn giữ khóa khi chưa đồng bộ realtime.',
                style: TextStyle(color: colors.onSurfaceVariant, fontSize: 13),
              ),
              if (state.lastRealtimeEventAt != null) ...[
                const SizedBox(height: 4),
                Text(
                  'Sự kiện WS gần nhất: ${state.lastRealtimeEventAt!.toUtc().toIso8601String()} (rev ${state.lastPresenceRevision ?? '-'})',
                  style: TextStyle(
                    color: colors.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
              ],
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                key: const ValueKey('device-refresh'),
                onPressed:
                    /// Tải lại snapshot thiết bị từ server.
                    () => unawaited(onRefresh()),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 48),
                ),
                icon: const Icon(Icons.refresh_rounded, size: 18),
                label: const Text('Làm mới'),
              ),
              if (!isAuthenticated &&
                  state.realtimePhase != RealtimeConnectionPhase.connecting)
                OutlinedButton(
                  key: const ValueKey('device-realtime-reconnect'),
                  onPressed:
                      /// Xin ticket single-use mới và kết nối lại WS cho `contextGeneration` hiện tại.
                      () => unawaited(onReconnectRealtime()),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 48),
                  ),
                  child: const Text('Kết nối lại WS'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// Hiển thị metadata bất biến, lifecycle, connectivity, credentialStatus, firmware và timestamps.
  /// Input
  /// Param: context — BuildContext hiện tại.
  /// Param: colors — ColorScheme hiện hành.
  /// Param: detail — DTO thiết bị đã kiểm schema và pin.
  /// Output: thẻ tổng quan thiết bị không chứa secret.
  Widget _overviewCard(
    BuildContext context,
    ColorScheme colors,
    DeviceDetailSnapshot detail,
  ) {
    return NexaSurfaceCard(
      key: const ValueKey('device-overview-card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const NexaEyebrow(text: 'THÔNG TIN THIẾT BỊ'),
          const SizedBox(height: 10),
          NexaGradientHeading(
            text: detail.name,
            style: Theme.of(context).textTheme.headlineSmall,
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _pill(
                context,
                detail.lifecycle.label,
                background: detail.lifecycle == DeviceLifecycle.active
                    ? colors.primaryContainer
                    : colors.surfaceContainerHighest,
                foreground: detail.lifecycle == DeviceLifecycle.active
                    ? colors.onPrimaryContainer
                    : colors.onSurfaceVariant,
              ),
              _pill(
                context,
                detail.connectivity.label,
                background: detail.connectivity == DeviceConnectivity.online
                    ? colors.primaryContainer
                    : colors.tertiaryContainer,
                foreground: detail.connectivity == DeviceConnectivity.online
                    ? colors.onPrimaryContainer
                    : colors.onTertiaryContainer,
              ),
              _pill(
                context,
                'Credential: ${detail.credentialStatus.label}',
                background: colors.surfaceContainerHighest,
                foreground: colors.onSurfaceVariant,
              ),
              _pill(
                context,
                'Bảo trì: ${detail.maintenance.label}',
                background: detail.maintenance == DeviceMaintenance.ota
                    ? colors.tertiaryContainer
                    : colors.surfaceContainerHighest,
                foreground: detail.maintenance == DeviceMaintenance.ota
                    ? colors.onTertiaryContainer
                    : colors.onSurfaceVariant,
              ),
            ],
          ),
          const SizedBox(height: 16),
          _metadataRow(context, 'Serial', detail.serial),
          _metadataRow(context, 'Model', detail.model),
          _metadataRow(context, 'Device ID', detail.id),
          _metadataRow(context, 'Owner ID', detail.ownerId),
          _metadataRow(context, 'Phòng', detail.room ?? 'Chưa gán phòng'),
          _metadataRow(
            context,
            'Nhãn',
            detail.tags.isEmpty ? 'Không có' : detail.tags.join(', '),
          ),
          _metadataRow(context, 'Revision cấu hình', '${detail.revision}'),
          _metadataRow(
            context,
            'Firmware',
            detail.firmwareVersion ?? 'Chưa báo cáo',
          ),
          if (detail.firmwareDigest != null)
            _metadataRow(context, 'Firmware digest', detail.firmwareDigest!),
          if (detail.hardwareRevision != null)
            _metadataRow(context, 'Phần cứng', detail.hardwareRevision!),
          _metadataRow(
            context,
            'Last seen (UTC)',
            detail.lastSeen?.toUtc().toIso8601String() ?? 'Chưa ghi nhận',
          ),
          _metadataRow(
            context,
            'Snapshot at (UTC)',
            detail.snapshotAt.toUtc().toIso8601String(),
          ),
        ],
      ),
    );
  }

  /// Hiển thị bản chiếu template bất biến (`templateSnapshot`) cùng danh sách stream đã pin.
  /// Input
  /// Param: context — BuildContext hiện tại.
  /// Param: colors — ColorScheme hiện hành.
  /// Param: detail — DTO chứa `templateSnapshot`.
  /// Output: thẻ schema đã pin và thông báo trung thực về dữ liệu telemetry mới nhất.
  Widget _pinnedTemplateCard(
    BuildContext context,
    ColorScheme colors,
    DeviceDetailSnapshot detail,
  ) {
    final tokens = NexaAuthTokens.of(context);
    final pin = detail.templateSnapshot;
    return NexaSurfaceCard(
      key: const ValueKey('device-streams-card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const NexaEyebrow(text: 'TEMPLATE ĐÃ PIN (IMMUTABLE)'),
          const SizedBox(height: 10),
          _metadataRow(context, 'Template version ID', pin.id),
          _metadataRow(context, 'Schema version', 'v${pin.schemaVersion}'),
          _metadataRow(context, 'Model pin', pin.model),
          const SizedBox(height: 12),
          if (latestReadings.isEmpty)
            Container(
              key: const ValueKey('device-telemetry-empty'),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: tokens.surfaceAlt,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: tokens.line),
              ),
              child: Text(
                onOpenStreamHistory != null
                    ? 'Chưa có dữ liệu telemetry mới nhất trong 24 giờ qua. Không suy giá trị mặc định thành dữ liệu thực.'
                    : 'Chưa có dữ liệu telemetry mới nhất (endpoint telemetry/latest chưa kích hoạt trong bản dựng hiện tại). Không suy giá trị mặc định thành dữ liệu thực.',
                style: TextStyle(color: colors.onSurfaceVariant, fontSize: 13),
              ),
            )
          else
            Column(
              key: const ValueKey('device-telemetry-latest'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final entry in latestReadings.entries)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Text(
                      '${entry.key}: ${entry.value.value ?? 'NULL'}'
                      '${pin.streams.where((s) => s.key == entry.key).firstOrNull?.unit != null ? ' ${pin.streams.firstWhere((s) => s.key == entry.key).unit}' : ''}'
                      ' (${entry.value.timeBasis == TelemetryTimeBasis.server ? 'SERVER_TIME' : 'DEVICE'})',
                      style: TextStyle(
                        color: entry.value.isStale
                            ? colors.error
                            : colors.onSurface,
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
              ],
            ),
          const SizedBox(height: 14),
          Text(
            'Streams (${pin.streams.length})',
            style: Theme.of(context).textTheme.titleMedium
                ?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 8),
          for (final stream in pin.streams)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: colors.surface,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: tokens.line),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          stream.key,
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ),
                      if (onOpenStreamHistory != null)
                        OutlinedButton.icon(
                          key: ValueKey('device-stream-history-${stream.key}'),
                          onPressed: () => onOpenStreamHistory!(stream),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(48, 48),
                          ),
                          icon: const Icon(Icons.timeline_rounded, size: 18),
                          label: const Text('Lịch sử & CSV'),
                        ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${stream.type.name.toUpperCase()} • ${stream.channelKind.name.toUpperCase()} • ${stream.direction.name.toUpperCase()}${stream.unit != null ? ' • ${stream.unit}' : ''}',
                    style: TextStyle(
                      color: colors.onSurfaceVariant,
                      fontSize: 13,
                    ),
                  ),
                  if (stream.min != null || stream.max != null)
                    Text(
                      'Giới hạn: ${stream.min ?? '-'} .. ${stream.max ?? '-'}',
                      style: TextStyle(
                        color: colors.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  if (stream.enumValues != null)
                    Text(
                      'Giá trị hợp lệ: ${stream.enumValues!.join(', ')}',
                      style: TextStyle(
                        color: colors.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  if (stream.defaultValue != null)
                    Text(
                      'Mặc định cấu hình (không phải giá trị đo): ${stream.defaultValue}',
                      style: TextStyle(
                        color: colors.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// Hiển thị danh sách capability và trạng thái nút điều khiển luôn tuân thủ runtime/sync guard.
  /// Input
  /// Param: context — BuildContext hiện tại.
  /// Param: colors — ColorScheme hiện hành.
  /// Param: detail — DTO chứa `capabilities`.
  /// Param: controlState — kết quả đánh giá điều kiện điều khiển từ `evaluateDeviceControlEligibility`.
  /// Output: thẻ điều khiển khóa trung thực khi có bất kỳ điều kiện nào chưa thỏa.
  Widget _controlsCard(
    BuildContext context,
    ColorScheme colors,
    DeviceDetailSnapshot detail,
    DeviceControlState controlState,
  ) {
    final tokens = NexaAuthTokens.of(context);
    return NexaSurfaceCard(
      key: const ValueKey('device-controls-card'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const NexaEyebrow(text: 'KHẢ NĂNG ĐIỀU KHIỂN'),
          const SizedBox(height: 10),
          Container(
            key: const ValueKey('device-control-guard-message'),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: colors.surfaceContainerHighest.withValues(alpha: .5),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: tokens.line),
            ),
            child: Text(
              controlState.canSendCommand && presenceControlBlockReason != null
                  ? presenceControlBlockReason!
                  : controlState.message,
              style: TextStyle(color: colors.onSurface, height: 1.4),
            ),
          ),
          const SizedBox(height: 12),
          if (detail.capabilities.isEmpty)
            Text(
              'Thiết bị không khai báo lệnh điều khiển nào.',
              style: TextStyle(color: colors.onSurfaceVariant),
            )
          else
            for (final cap in detail.capabilities) ...[
              Builder(
                /// Đánh giá guard khả năng ghi và lệnh đang chờ cho từng capability.
                builder: (context) {
                  final matchingStream = detail.templateSnapshot.streams
                      .where((s) => s.key == cap.stream)
                      .firstOrNull;
                  final writable =
                      matchingStream != null &&
                      matchingStream.direction != TemplateStreamDirection.read;
                  final snapshot =
                      actuatorSnapshots[actuatorSnapshotKey(
                        detail.id,
                        cap.stream,
                      )];
                  final inFlight = snapshot?.hasInFlightOrUncertain ?? false;
                  final canDispatch =
                      controlState.canSendCommand &&
                      presenceControlBlockReason == null &&
                      writable &&
                      !inFlight &&
                      onSendCommand != null;
                  final cmd = snapshot?.activeCommand;
                  return Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 12,
                          runSpacing: 8,
                          children: [
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '${cap.type} → ${cap.stream}',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                                Text(
                                  'Giá trị an toàn: ${cap.safeValue}',
                                  style: TextStyle(
                                    color: colors.onSurfaceVariant,
                                    fontSize: 13,
                                  ),
                                ),
                              ],
                            ),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (onOpenCommandDetail != null &&
                                    (cmd != null ||
                                        snapshot?.pendingDescriptor != null))
                                  Padding(
                                    padding: const EdgeInsets.only(right: 8),
                                    child: OutlinedButton(
                                      key: ValueKey(
                                        'device-command-detail-${cap.stream}',
                                      ),
                                      onPressed: () =>
                                          onOpenCommandDetail!(cap),
                                      style: OutlinedButton.styleFrom(
                                        minimumSize: const Size(48, 48),
                                      ),
                                      child: const Text('Chi tiết lệnh'),
                                    ),
                                  ),
                                FilledButton(
                                  key: ValueKey('device-control-${cap.stream}'),
                                  // Giữ null khi bị chặn để không gửi lệnh giả hoặc vượt rào runtime/OTA/OFFLINE/589.
                                  onPressed: canDispatch
                                      ? () => onSendCommand!(cap)
                                      : null,
                                  style: FilledButton.styleFrom(
                                    minimumSize: const Size(48, 48),
                                  ),
                                  child: const Text('Gửi lệnh'),
                                ),
                              ],
                            ),
                          ],
                        ),
                        if (cmd != null) ...[
                          const SizedBox(height: 6),
                          Text(
                            'Yêu cầu: ${cmd.requestedValue} • Trạng thái: ${cmd.resolutionStatus.name}'
                            '${cmd.reported?[cap.stream] != null ? ' • Đã xác nhận: ${cmd.reported![cap.stream]}' : ''}',
                            style: TextStyle(
                              color: colors.onSurfaceVariant,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ],
                    ),
                  );
                },
              ),
            ],
        ],
      ),
    );
  }

  /// Dựng một dòng nhãn-giá trị dễ đọc trên cả màn hẹp lẫn chữ phóng đại 200%.
  /// Input
  /// Param: context — BuildContext hiện tại.
  /// Param: label — tên thuộc tính cố định.
  /// Param: value — giá trị scalar đã xác thực, render plain text.
  /// Output: hàng thông tin co giãn an toàn.
  Widget _metadataRow(BuildContext context, String label, String value) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Wrap(
        spacing: 8,
        runSpacing: 2,
        children: [
          Text(
            '$label:',
            style: TextStyle(
              color: colors.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
          SelectableText(value),
        ],
      ),
    );
  }

  /// Dựng chip trạng thái bo tròn dễ đọc trên cả Light và Dark mode.
  /// Input
  /// Param: context — BuildContext hiện tại.
  /// Param: text — nội dung ngắn của chip.
  /// Param: background — màu nền chip.
  /// Param: foreground — màu chữ chip.
  /// Output: widget chip bất biến.
  Widget _pill(
    BuildContext context,
    String text, {
    required Color background,
    required Color foreground,
  }) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    decoration: BoxDecoration(
      color: background,
      borderRadius: BorderRadius.circular(999),
    ),
    child: Text(
      text,
      style: TextStyle(
        color: foreground,
        fontSize: 12,
        fontWeight: FontWeight.w700,
      ),
    ),
  );
}

/// Banner cảnh báo trạng thái bảo trì OTA hoặc dữ liệu stale theo palette Nexa.
class _DeviceNoticeBanner extends StatelessWidget {
  /// Tạo banner thông báo cảnh báo có icon ngữ nghĩa và độ tương phản đạt chuẩn.
  /// Input
  /// Param: key — khóa nhận diện phục vụ kiểm thử widget.
  /// Param: message — thông điệp cảnh báo cố định.
  const _DeviceNoticeBanner({super.key, required this.message});

  final String message;

  /// Dựng banner cảnh báo co giãn theo kích thước chữ người dùng.
  /// Input
  /// Param: context — theme hiện hành cung cấp tertiaryContainer và onTertiaryContainer.
  /// Output: hộp thông báo cảnh báo an toàn.
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.tertiaryContainer,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: colors.tertiary.withValues(alpha: .35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ExcludeSemantics(
            child: Icon(
              Icons.warning_amber_rounded,
              color: colors.onTertiaryContainer,
              size: 20,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                color: colors.onTertiaryContainer,
                fontWeight: FontWeight.w600,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
