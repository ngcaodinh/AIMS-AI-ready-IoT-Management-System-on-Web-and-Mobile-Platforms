import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../../ui/nexa_status_badge.dart';
import '../data/dashboard_list_item.dart';
import 'dashboard_list_state.dart';

/// Màn danh sách dashboard cá nhân theo scope workspace hiện hành (FEAT-TN-020/021).
class DashboardListScreen extends StatefulWidget {
  /// Nhận snapshot thuần túy từ host; không tự lưu token hay gọi HTTP trực tiếp.
  /// Input
  /// Param: state — trạng thái danh sách bất biến gắn generation hiện tại.
  /// Param: onSelectDashboard — mở chi tiết dashboard đã chọn sau kiểm generation.
  /// Param: onRefresh — tải lại trang đầu bằng session và workspace hiện hành.
  /// Param: onLoadMore — tải trang tiếp theo qua cursor giữ ở repository.
  /// Param: onBackToWorkspaces — quay lại bộ chọn workspace.
  /// Param: onToggleTheme — chuyển đổi giao diện sáng/tối.
  const DashboardListScreen({
    super.key,
    required this.state,
    required this.onSelectDashboard,
    this.onRefresh,
    this.onLoadMore,
    this.onBackToWorkspaces,
    this.onToggleTheme,
  });

  final DashboardListState state;
  final Future<void> Function(DashboardListItem item, int expectedGeneration)
  onSelectDashboard;
  final Future<void> Function(int expectedGeneration)? onRefresh;
  final Future<void> Function(int expectedGeneration)? onLoadMore;
  final VoidCallback? onBackToWorkspaces;
  final VoidCallback? onToggleTheme;

  /// Tạo controller trạng thái bận cục bộ để chống bấm đúp khi điều hướng.
  @override
  State<DashboardListScreen> createState() => _DashboardListScreenState();
}

class _DashboardListScreenState extends State<DashboardListScreen> {
  bool _working = false;

  /// Thực thi một thao tác async gắn chặt với generation tại thời điểm render.
  /// Input
  /// Param: action — hàm bất đồng bộ do host cung cấp.
  Future<void> _runGuarded(Future<void> Function()? action) async {
    if (!mounted || _working || action == null) return;
    setState(
      /// Khóa đồng bộ ngay trong frame hiện tại để tránh gửi hai thao tác trùng.
      () {
        _working = true;
      },
    );
    try {
      await action();
    } finally {
      if (mounted) {
        setState(
          /// Chỉ mở lại nút khi widget còn gắn trên cây hiện tại.
          () {
            _working = false;
          },
        );
      }
    }
  }

  /// Dựng giao diện danh sách đồng bộ với WorkspaceSelectionScreen và nền aurora Nexa.
  /// Input
  /// Param: context — theme và kích thước cửa sổ hiện hành.
  /// Output: màn hình có AppBar, banner trạng thái, danh sách thẻ và phân trang 48dp+.
  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final items = state.items;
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
            leading: widget.onBackToWorkspaces != null
                ? IconButton(
                    key: const ValueKey('dashboard-list-back'),
                    tooltip: 'Đổi workspace',
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    onPressed: _working ? null : widget.onBackToWorkspaces,
                    icon: const Icon(Icons.arrow_back_rounded),
                  )
                : null,
            title: const NexaBrand(),
            actions: [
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
                child: ListView.builder(
                  key: ValueKey('dashboard-list-${state.workspaceId}'),
                  padding: const EdgeInsets.fromLTRB(24, 12, 24, 32),
                  itemCount: items.length + 2,
                  itemBuilder:
                      /// Dựng header, từng thẻ dashboard hoặc footer phân trang theo index.
                      /// Input
                      /// Param: context — ngữ cảnh theme hiện tại.
                      /// Param: index — 0 cho header, 1..n cho item, cuối cùng là footer.
                      (context, index) {
                        if (index == 0) return _buildHeader(context, state);
                        if (index == items.length + 1) {
                          return _buildFooter(context, state);
                        }
                        return _buildDashboardCard(
                          context,
                          items[index - 1],
                          state.generation,
                        );
                      },
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// Hiển thị tiêu đề, ngữ cảnh workspace và banner đồng bộ/lỗi/offline nếu có.
  /// Input
  /// Param: context — theme hiện tại.
  /// Param: state — snapshot danh sách dashboard.
  /// Output: phần đầu danh sách gọn gàng, cuộn được khi text scale lớn.
  Widget _buildHeader(BuildContext context, DashboardListState state) {
    final theme = Theme.of(context);
    final tokens = NexaAuthTokens.of(context);
    final banner = _buildPhaseBanner(state);
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              ExcludeSemantics(
                child: Container(
                  width: 48,
                  height: 48,
                  decoration: BoxDecoration(
                    gradient: nexaActionGradient,
                    borderRadius: BorderRadius.circular(14),
                    boxShadow: tokens.glow,
                  ),
                  child: const Icon(
                    Icons.dashboard_outlined,
                    color: nexaActionInk,
                    size: 24,
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: NexaEyebrow(text: state.workspaceName.toUpperCase()),
              ),
            ],
          ),
          const SizedBox(height: 18),
          NexaGradientHeading(
            text: 'Dashboard của bạn',
            style: theme.textTheme.headlineMedium,
          ),
          const SizedBox(height: 8),
          Text(
            'Chỉ hiển thị các dashboard thuộc quyền sở hữu của bạn trong workspace này.',
            style: theme.textTheme.bodyMedium,
          ),
          if (banner != null) ...[const SizedBox(height: 16), banner],
        ],
      ),
    );
  }

  /// Ánh xạ trạng thái danh sách sang banner ngữ nghĩa trung thực.
  /// Input
  /// Param: state — trạng thái danh sách hiện tại.
  /// Output: widget NexaInlineBanner hoặc null khi danh sách ready bình thường.
  Widget? _buildPhaseBanner(DashboardListState state) {
    switch (state.phase) {
      case DashboardListPhase.loading:
        return const NexaInlineBanner(
          title: 'Đang tải danh sách dashboard',
          description: 'Hệ thống đang xác minh quyền workspace và tải cấu hình mới nhất.',
          tone: NexaStatusTone.warning,
          icon: Icons.sync_rounded,
        );
      case DashboardListPhase.offline:
        return NexaInlineBanner(
          title: 'OFFLINE — Đang xem dữ liệu lưu tạm',
          description:
              'Dữ liệu lưu lúc ${formatNexaTimestamp(state.lastSyncedAt)}. Mọi thao tác điều khiển sẽ bị khóa cho tới khi đồng bộ lại.',
          tone: NexaStatusTone.warning,
          icon: Icons.wifi_off_rounded,
          actionLabel: widget.onRefresh != null ? 'Thử đồng bộ lại' : null,
          onAction: widget.onRefresh != null
              ? () => _runGuarded(() => widget.onRefresh!(state.generation))
              : null,
        );
      case DashboardListPhase.authRequired:
        return const NexaInlineBanner(
          title: 'Phiên đăng nhập cần xác thực lại',
          description: 'Không thể tiếp tục dùng danh sách cũ. Vui lòng đăng nhập lại hoặc chọn lại workspace.',
          tone: NexaStatusTone.danger,
          icon: Icons.lock_outline_rounded,
        );
      case DashboardListPhase.permissionDenied:
        return const NexaInlineBanner(
          title: 'Không có quyền truy cập dashboard',
          description:
              'Quyền thành viên trong workspace này có thể đã thay đổi.',
          tone: NexaStatusTone.danger,
          icon: Icons.gpp_maybe_outlined,
        );
      case DashboardListPhase.staleCursor:
        return NexaInlineBanner(
          title: 'Danh sách phân trang đã hết hiệu lực',
          description: 'Ngữ cảnh hoặc dữ liệu đã thay đổi. Tải lại từ trang đầu để tiếp tục.',
          tone: NexaStatusTone.warning,
          icon: Icons.restart_alt_rounded,
          actionLabel: widget.onRefresh != null ? 'Tải lại từ đầu' : null,
          onAction: widget.onRefresh != null
              ? () => _runGuarded(() => widget.onRefresh!(state.generation))
              : null,
        );
      case DashboardListPhase.error:
        return NexaInlineBanner(
          title: 'Chưa thể tải danh sách dashboard',
          description:
              state.statusMessage ??
              'Đã xảy ra sự cố kết nối hoặc máy chủ. Vui lòng thử lại.',
          tone: NexaStatusTone.danger,
          icon: Icons.error_outline_rounded,
          actionLabel: widget.onRefresh != null ? 'Tải lại' : null,
          onAction: widget.onRefresh != null
              ? () => _runGuarded(() => widget.onRefresh!(state.generation))
              : null,
        );
      case DashboardListPhase.ready when state.isConfirmedEmpty:
        return const NexaInlineBanner(
          title: 'Chưa có dashboard nào',
          description: 'Hãy tạo dashboard trên trình duyệt Web (FEAT-TN-020) để hiển thị và điều khiển tại đây.',
          tone: NexaStatusTone.neutral,
          icon: Icons.dashboard_customize_outlined,
        );
      case DashboardListPhase.loadingMore:
      case DashboardListPhase.ready:
        return null;
    }
  }

  /// Dựng một thẻ dashboard có kích thước chạm chuẩn 48dp+, giữ plain text không diễn giải HTML.
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: item — thông tin DashboardListItem đã kiểm schema v0.1.2.
  /// Param: generation — thế hệ context để chống callback cũ sau chuyển workspace.
  /// Output: nút thẻ bấm được để mở chi tiết dashboard.
  Widget _buildDashboardCard(
    BuildContext context,
    DashboardListItem item,
    int generation,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final tokens = NexaAuthTokens.of(context);
    return Padding(
      key: ValueKey('dashboard-item-${item.id}'),
      padding: const EdgeInsets.only(bottom: 12),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          boxShadow: tokens.shadow,
        ),
        child: OutlinedButton(
          onPressed: _working
              ? null
              :
                /// Đưa dashboard được chọn kèm generation hiện hành về host để tải detail.
                () => _runGuarded(
                  () => widget.onSelectDashboard(item, generation),
                ),
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(double.infinity, 48),
            padding: const EdgeInsets.all(16),
            backgroundColor: scheme.surface.withValues(alpha: .94),
            foregroundColor: scheme.onSurface,
            side: BorderSide(color: tokens.line, width: 1.5),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.name,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: scheme.onSurface,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        NexaStatusBadge(
                          label:
                              'v${item.schemaVersion} · Rev ${item.revision}',
                          tone: NexaStatusTone.info,
                          icon: Icons.layers_outlined,
                        ),
                        NexaStatusBadge(
                          label: formatNexaTimestamp(item.updatedAt),
                          tone: NexaStatusTone.neutral,
                          icon: Icons.schedule_rounded,
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 12),
              ExcludeSemantics(
                child: Icon(Icons.chevron_right_rounded, color: scheme.primary),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Dựng footer chứa nút Tải thêm (khi còn cursor) và nút Tải lại danh sách.
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: state — snapshot danh sách hiện tại.
  /// Output: cụm nút 48dp ở cuối danh sách cuộn.
  Widget _buildFooter(BuildContext context, DashboardListState state) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (state.phase == DashboardListPhase.loadingMore)
            const Padding(
              padding: EdgeInsets.only(bottom: 12),
              child: Center(child: CircularProgressIndicator()),
            ),
          if (state.hasMore && state.phase == DashboardListPhase.ready) ...[
            OutlinedButton.icon(
              key: const ValueKey('dashboard-list-load-more'),
              onPressed: !_working && widget.onLoadMore != null
                  ? () =>
                        _runGuarded(() => widget.onLoadMore!(state.generation))
                  : null,
              style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
              icon: const Icon(Icons.expand_more_rounded),
              label: const Text('Tải thêm dashboard'),
            ),
            const SizedBox(height: 12),
          ],
          OutlinedButton.icon(
            key: const ValueKey('dashboard-list-refresh'),
            onPressed: !_working && state.canRefresh && widget.onRefresh != null
                ? () => _runGuarded(() => widget.onRefresh!(state.generation))
                : null,
            style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('Tải lại danh sách'),
          ),
        ],
      ),
    );
  }
}
