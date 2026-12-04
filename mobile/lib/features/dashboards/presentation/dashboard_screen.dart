import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../../ui/nexa_status_badge.dart';
import '../data/dashboard_detail.dart';
import '../data/dashboard_runtime_models.dart';
import 'dashboard_view_state.dart';
import 'dashboard_widgets.dart';

/// Màn hiển thị Dashboard 1 cột theo `mobileOrder` cho Android (FEAT-TN-021 + 010/042/043).
class DashboardScreen extends StatelessWidget {
  /// Nhận toàn bộ state bất biến và callback điều phối từ ViewModel/Repository của host.
  /// Input
  /// Param: state — trạng thái chi tiết dashboard và các runtime thiết bị đã dedupe.
  /// Param: onRefresh — tải lại snapshot theo vòng đời 042.
  /// Param: onBack — quay lại danh sách dashboard.
  /// Param: onToggleTheme — đổi sáng/tối ở host.
  /// Param: onSwitchToggle — gửi SET_VALUE từ widget SWITCH khi toàn bộ guard đạt.
  /// Param: onButtonConfirm — gửi SET_VALUE literal cố định từ widget BUTTON sau xác nhận.
  /// Param: onOpenHistory — mở màn lịch sử & xuất CSV (FEAT-TN-014/015).
  /// Param: onOpenCommandDetail — mở màn chi tiết lệnh & đối soát UNKNOWN (FEAT-TN-016–019).
  const DashboardScreen({
    super.key,
    required this.state,
    this.onRefresh,
    this.onBack,
    this.onToggleTheme,
    this.onSwitchToggle,
    this.onButtonConfirm,
    this.onOpenHistory,
    this.onOpenCommandDetail,
  });

  final DashboardViewState state;
  final Future<void> Function(int expectedGeneration)? onRefresh;
  final VoidCallback? onBack;
  final VoidCallback? onToggleTheme;
  final Future<void> Function(
    DashboardWidget widget,
    bool nextValue,
    int expectedGeneration,
  )?
  onSwitchToggle;
  final Future<void> Function(
    DashboardWidget widget,
    Object literalValue,
    int expectedGeneration,
  )?
  onButtonConfirm;
  final void Function(DashboardWidget widget)? onOpenHistory;
  final void Function(DashboardWidget widget)? onOpenCommandDetail;

  /// Dựng màn dashboard 1 cột theo `mobileOrder`, hoặc fallback an toàn khi schema không hỗ trợ.
  /// Input
  /// Param: context — theme và kích thước hiện hành.
  /// Output: màn hình có thanh trạng thái sync/offline và danh sách widget ổn định theo id.
  @override
  Widget build(BuildContext context) {
    final result = state.readResult;
    final title = result is DashboardDetail ? result.name : 'Dashboard';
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
            leading: onBack != null
                ? IconButton(
                    key: const ValueKey('dashboard-back'),
                    tooltip: 'Quay lại danh sách dashboard',
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    onPressed: onBack,
                    icon: const Icon(Icons.arrow_back_rounded),
                  )
                : null,
            title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
            actions: [
              if (onRefresh != null)
                IconButton(
                  key: const ValueKey('dashboard-refresh'),
                  tooltip: 'Đồng bộ lại',
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  onPressed:
                      /// Đồng bộ lại snapshot hiện tại theo generation của màn hình.
                      () => onRefresh!(state.generation),
                  icon: const Icon(Icons.refresh_rounded),
                ),
              if (onToggleTheme != null)
                NexaThemeToggleButton(onPressed: onToggleTheme!),
              const SizedBox(width: 12),
            ],
          ),
          body: SafeArea(
            child: Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: _buildBody(context, result),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// Chọn nhánh hiển thị tương ứng kết quả parser 021-A và trạng thái đồng bộ.
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: result — DashboardDetail hoặc DashboardReadOnly hoặc null khi đang tải.
  /// Output: danh sách cuộn 1 cột hoặc màn fallback không có control.
  Widget _buildBody(BuildContext context, DashboardReadResult? result) {
    final banner = _buildSyncBanner();
    if (result is DashboardReadOnly) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 32),
        children: [
          if (banner != null) ...[banner, const SizedBox(height: 16)],
          NexaInlineBanner(
            key: const ValueKey('dashboard-fallback-readonly'),
            title: result.reason == DashboardFallbackReason.unsupportedSchema
                ? 'Cấu hình chưa được hỗ trợ'
                : 'Cấu hình dashboard không hợp lệ',
            description:
                result.reason == DashboardFallbackReason.unsupportedSchema
                ? 'Phiên bản cấu hình mới hơn ứng dụng hiện tại. Vui lòng cập nhật ứng dụng; toàn bộ điều khiển được khóa để đảm bảo an toàn.'
                : 'Cấu hình không đạt kiểm tra schema v1. Ứng dụng không đoán thứ tự hoặc gửi lệnh điều khiển từ cấu hình lỗi.',
            tone: NexaStatusTone.danger,
            icon: Icons.warning_amber_rounded,
          ),
        ],
      );
    }

    if (result is! DashboardDetail) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 32),
        children: [
          if (banner != null) ...[banner, const SizedBox(height: 16)],
          if (state.syncPhase == DashboardSyncPhase.loading ||
              state.syncPhase == DashboardSyncPhase.syncing)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 48),
              child: Center(child: CircularProgressIndicator()),
            ),
        ],
      );
    }

    final widgets = result.widgets;
    return ListView.builder(
      key: ValueKey('dashboard-widgets-${result.id}'),
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 32),
      itemCount: widgets.length + 1,
      itemBuilder:
          /// Dựng phần đầu thông tin revision/banner và từng widget theo thứ tự mobileOrder.
          /// Input
          /// Param: context — theme hiện hành.
          /// Param: index — 0 cho header + banner, 1..n cho từng widget đã sort theo mobileOrder.
          (context, index) {
            if (index == 0) {
              return Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        NexaStatusBadge(
                          label: state.workspaceName,
                          tone: NexaStatusTone.info,
                          icon: Icons.workspaces_outlined,
                        ),
                        NexaStatusBadge(
                          label:
                              'Schema v${result.schemaVersion} · Rev ${result.revision}',
                          tone: NexaStatusTone.neutral,
                          icon: Icons.layers_outlined,
                        ),
                        NexaStatusBadge(
                          label: state.realtimeConnected
                              ? 'Realtime đã đồng bộ'
                              : 'Realtime chưa sẵn sàng',
                          tone: state.realtimeConnected
                              ? NexaStatusTone.success
                              : NexaStatusTone.warning,
                          icon: state.realtimeConnected
                              ? Icons.bolt_rounded
                              : Icons.sync_disabled_rounded,
                        ),
                      ],
                    ),
                    if (banner != null) ...[const SizedBox(height: 12), banner],
                    if (widgets.isEmpty) ...[
                      const SizedBox(height: 16),
                      const NexaInlineBanner(
                        title: 'Dashboard chưa có widget',
                        description: 'Hãy thêm widget trên trình thiết kế Web (FEAT-TN-020) rồi đồng bộ lại.',
                        tone: NexaStatusTone.neutral,
                        icon: Icons.widgets_outlined,
                      ),
                    ],
                  ],
                ),
              );
            }
            final widgetItem = widgets[index - 1];
            return Padding(
              key: ValueKey('dashboard-widget-${widgetItem.id}'),
              padding: const EdgeInsets.only(bottom: 14),
              child: _buildWidgetCard(widgetItem, result.revision),
            );
          },
    );
  }

  /// Tạo banner tổng thể cho trạng thái SYNCING, OFFLINE, WS mất kết nối hoặc lỗi quyền.
  /// Output: NexaInlineBanner tương ứng hoặc null khi READY bình thường.
  Widget? _buildSyncBanner() {
    switch (state.syncPhase) {
      case DashboardSyncPhase.loading:
      case DashboardSyncPhase.syncing:
        return const NexaInlineBanner(
          title: 'SYNCING — Đang đồng bộ snapshot & quyền mới nhất',
          description: 'Các nút điều khiển được khóa tạm thời cho tới khi hoàn tất xác thực và nhận ACK realtime.',
          tone: NexaStatusTone.warning,
          icon: Icons.sync_rounded,
        );
      case DashboardSyncPhase.partialSync:
        return const NexaInlineBanner(
          title: 'Đồng bộ một phần',
          description: 'Một số thành phần chưa đồng bộ xong; điều khiển liên quan vẫn bị khóa để bảo đảm an toàn.',
          tone: NexaStatusTone.warning,
          icon: Icons.warning_amber_rounded,
        );
      case DashboardSyncPhase.offline:
        return NexaInlineBanner(
          title: 'OFFLINE — Chỉ đọc dữ liệu lưu tạm',
          description:
              'Dữ liệu lưu lúc ${formatNexaTimestamp(state.lastSyncedAt)}. Không xếp hàng lệnh điều khiển khi mất mạng.',
          tone: NexaStatusTone.warning,
          icon: Icons.wifi_off_rounded,
          actionLabel: onRefresh != null ? 'Kiểm tra kết nối' : null,
          onAction: onRefresh != null
              ? () => onRefresh!(state.generation)
              : null,
        );
      case DashboardSyncPhase.realtimeDisconnected:
        return NexaInlineBanner(
          title: 'Mất kết nối realtime — Đã khóa điều khiển',
          description: 'Bạn vẫn có thể xem snapshot REST đã tải nhưng cần kết nối lại WebSocket trước khi điều khiển.',
          tone: NexaStatusTone.warning,
          icon: Icons.portable_wifi_off_rounded,
          actionLabel: onRefresh != null ? 'Kết nối lại' : null,
          onAction: onRefresh != null
              ? () => onRefresh!(state.generation)
              : null,
        );
      case DashboardSyncPhase.authRequired:
        return const NexaInlineBanner(
          title: 'Phiên hoặc quyền truy cập đã thay đổi',
          description:
              'Vui lòng xác thực lại phiên hoặc kiểm tra lại workspace.',
          tone: NexaStatusTone.danger,
          icon: Icons.lock_outline_rounded,
        );
      case DashboardSyncPhase.notFound:
        return const NexaInlineBanner(
          title: 'Không tìm thấy dashboard',
          description: 'Dashboard có thể đã bị xóa hoặc bạn không còn quyền sở hữu trong workspace này.',
          tone: NexaStatusTone.danger,
          icon: Icons.search_off_rounded,
        );
      case DashboardSyncPhase.error:
        return NexaInlineBanner(
          title: 'Lỗi tải dashboard',
          description:
              state.errorMessage ?? 'Không thể tải cấu hình dashboard lúc này.',
          tone: NexaStatusTone.danger,
          icon: Icons.error_outline_rounded,
          actionLabel: onRefresh != null ? 'Thử lại' : null,
          onAction: onRefresh != null
              ? () => onRefresh!(state.generation)
              : null,
        );
      case DashboardSyncPhase.ready:
        return null;
    }
  }

  /// Chọn thẻ native tương ứng từng loại trong 6 widget; binding mất quyền khóa cục bộ.
  /// Input
  /// Param: item — widget đã kiểm schema v1 và sắp xếp theo mobileOrder.
  /// Param: dashboardRevision — revision hiện tại của DashboardDTO.
  /// Output: widget thẻ tương ứng với đầy đủ ranh giới an toàn.
  Widget _buildWidgetCard(DashboardWidget item, int dashboardRevision) {
    final runtime = state.deviceFor(item.binding.deviceId);
    final unavailable =
        item.bindingAvailability(state.deniedBindings) ==
            DashboardBindingAvailability.unavailable ||
        (runtime != null && !runtime.authorized);
    if (unavailable) {
      return DashboardUnavailableWidgetCard(widget: item);
    }
    final streamKey = item.binding.stream ?? '';
    final actuator = streamKey.isEmpty
        ? null
        : state.actuatorFor(item.binding.deviceId, streamKey);

    switch (item.type) {
      case DashboardWidgetType.value:
        return DashboardValueWidgetCard(
          widget: item,
          runtime: runtime,
          onOpenHistory: onOpenHistory != null
              ? () => onOpenHistory!(item)
              : null,
        );
      case DashboardWidgetType.gauge:
        return DashboardGaugeWidgetCard(
          widget: item,
          runtime: runtime,
          onOpenHistory: onOpenHistory != null
              ? () => onOpenHistory!(item)
              : null,
        );
      case DashboardWidgetType.status:
        return DashboardStatusWidgetCard(widget: item, runtime: runtime);
      case DashboardWidgetType.switchControl:
        return DashboardSwitchWidgetCard(
          widget: item,
          runtime: runtime,
          actuator: actuator,
          syncReady: state.isControlSyncReady,
          onToggle: onSwitchToggle != null
              ? (nextValue) =>
                    onSwitchToggle!(item, nextValue, state.generation)
              : null,
          onOpenCommandDetail: onOpenCommandDetail != null
              ? () => onOpenCommandDetail!(item)
              : null,
        );
      case DashboardWidgetType.button:
        return DashboardButtonWidgetCard(
          widget: item,
          runtime: runtime,
          actuator: actuator,
          syncReady: state.isControlSyncReady,
          generation: state.generation,
          revision: dashboardRevision,
          onConfirmCommand: onButtonConfirm != null
              ? (literalValue) =>
                    onButtonConfirm!(item, literalValue, state.generation)
              : null,
          onOpenCommandDetail: onOpenCommandDetail != null
              ? () => onOpenCommandDetail!(item)
              : null,
        );
      case DashboardWidgetType.chart:
        return DashboardChartWidgetCard(
          widget: item,
          runtime: runtime,
          chartRuntime: state.chartsByWidgetId[item.id],
          onOpenHistory: onOpenHistory != null
              ? () => onOpenHistory!(item)
              : null,
        );
    }
  }
}
