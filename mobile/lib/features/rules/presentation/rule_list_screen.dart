import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../../ui/nexa_status_badge.dart';
import '../data/rule_draft_models.dart';
import 'rule_editor_controller.dart';
import 'rule_ui_helpers.dart';

/// Màn danh sách Rule thuộc quyền sở hữu của người dùng hiện tại (`GET /api/v1/rules`).
class RuleListScreen extends StatelessWidget {
  /// Hiển thị danh sách owner-only, banner trạng thái trung thực và nút tạo mới draft.
  /// Input
  /// Param: controller — controller sở hữu danh sách và thao tác tải.
  /// Param: workspaceName — tên workspace hiện tại.
  /// Param: onBack — quay lại màn tóm tắt workspace.
  /// Param: onToggleTheme — chuyển giao diện sáng/tối tùy chọn.
  const RuleListScreen({
    super.key,
    required this.controller,
    required this.workspaceName,
    required this.onBack,
    this.onToggleTheme,
  });

  final RuleEditorController controller;
  final String workspaceName;
  final VoidCallback onBack;
  final VoidCallback? onToggleTheme;

  /// Dựng màn danh sách có nền aurora, header, banner lỗi/empty/loading và phân trang cursor.
  /// Input
  /// Param: context — theme và ràng buộc kích thước hiện tại.
  /// Output: màn hình danh sách Rule nhất quán với `DashboardListScreen`.
  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final items = controller.items;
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
                leading: IconButton(
                  key: const ValueKey('rule-list-back'),
                  tooltip: 'Quay lại workspace',
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  onPressed: onBack,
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
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: ListView.builder(
                      key: ValueKey('rule-list-${controller.workspaceId}'),
                      padding: const EdgeInsets.fromLTRB(24, 12, 24, 32),
                      itemCount: items.length + 2,
                      itemBuilder: (context, index) {
                        if (index == 0) return _buildHeader(context);
                        if (index == items.length + 1) {
                          return _buildFooter(context);
                        }
                        return _buildRuleCard(context, items[index - 1]);
                      },
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  /// Dựng tiêu đề, nút tạo Rule draft mới và banner trạng thái tải/lỗi/rỗng.
  Widget _buildHeader(BuildContext context) {
    final theme = Theme.of(context);
    final tokens = NexaAuthTokens.of(context);
    final banner = _buildPhaseBanner();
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
                    Icons.rule_folder_outlined,
                    color: nexaActionInk,
                    size: 24,
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(child: NexaEyebrow(text: workspaceName.toUpperCase())),
            ],
          ),
          const SizedBox(height: 18),
          NexaGradientHeading(
            text: 'Quy tắc tự động (Rule Draft)',
            style: theme.textTheme.headlineMedium,
          ),
          const SizedBox(height: 8),
          Text(
            'Chỉ hiển thị các Rule thuộc quyền sở hữu của bạn. Sửa bản nháp luôn dùng If-Match aggregate revision và không làm gián đoạn phiên bản đang chạy.',
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: 16),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.icon(
              key: const ValueKey('rule-list-create'),
              onPressed: controller.startNewRule,
              style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
              icon: const Icon(Icons.add_rounded),
              label: const Text('Tạo Rule nháp mới'),
            ),
          ),
          if (banner != null) ...[const SizedBox(height: 16), banner],
        ],
      ),
    );
  }

  /// Ánh xạ `RuleListPhase` sang `NexaInlineBanner` trung thực và nút thử lại phù hợp.
  Widget? _buildPhaseBanner() {
    switch (controller.listPhase) {
      case RuleListPhase.loading:
        return const NexaInlineBanner(
          title: 'Đang tải danh sách Rule',
          description:
              'Hệ thống đang xác minh quyền owner trong workspace hiện tại.',
          tone: NexaStatusTone.warning,
          icon: Icons.sync_rounded,
        );
      case RuleListPhase.offline:
        return NexaInlineBanner(
          title: 'Không có kết nối mạng',
          description:
              controller.listError ??
              'Không thể tải hoặc lưu bản nháp khi mất kết nối.',
          tone: NexaStatusTone.warning,
          icon: Icons.wifi_off_rounded,
          actionLabel: 'Thử tải lại',
          onAction: () => controller.loadRules(),
        );
      case RuleListPhase.authRequired:
        return const NexaInlineBanner(
          title: 'Phiên đăng nhập đã hết hiệu lực',
          description:
              'Dữ liệu bản nháp cũ đã được dọn khỏi bộ nhớ. Vui lòng xác thực lại.',
          tone: NexaStatusTone.danger,
          icon: Icons.lock_outline_rounded,
        );
      case RuleListPhase.permissionDenied:
        return const NexaInlineBanner(
          title: 'Không có quyền truy cập Rule',
          description:
              'Quyền thành viên trong workspace này có thể đã thay đổi.',
          tone: NexaStatusTone.danger,
          icon: Icons.gpp_maybe_outlined,
        );
      case RuleListPhase.staleCursor:
        return NexaInlineBanner(
          title: 'Con trỏ phân trang đã hết hiệu lực',
          description:
              'Ngữ cảnh hoặc dữ liệu đã thay đổi. Hãy tải lại từ trang đầu.',
          tone: NexaStatusTone.warning,
          icon: Icons.restart_alt_rounded,
          actionLabel: 'Tải lại từ đầu',
          onAction: () => controller.loadRules(),
        );
      case RuleListPhase.error:
        return NexaInlineBanner(
          title: 'Chưa thể tải danh sách Rule',
          description:
              controller.listError ??
              'Đã xảy ra sự cố kết nối hoặc máy chủ. Vui lòng thử lại.',
          tone: NexaStatusTone.danger,
          icon: Icons.error_outline_rounded,
          actionLabel: 'Thử lại',
          onAction: () => controller.loadRules(),
        );
      case RuleListPhase.ready when controller.isConfirmedEmpty:
        return const NexaInlineBanner(
          title: 'Chưa có Rule nào thuộc quyền sở hữu của bạn',
          description:
              'Nhấn "Tạo Rule nháp mới" để khởi tạo Rule ở trạng thái DRAFT (schemaVersion 1).',
          tone: NexaStatusTone.neutral,
          icon: Icons.inbox_outlined,
        );
      case RuleListPhase.loadingMore:
      case RuleListPhase.ready:
        return null;
    }
  }

  /// Dựng một thẻ tóm tắt `RuleSummary` giữ trọn metadata con trỏ phiên bản ở chế độ chỉ đọc.
  Widget _buildRuleCard(BuildContext context, RuleSummary item) {
    final scheme = Theme.of(context).colorScheme;
    final tokens = NexaAuthTokens.of(context);
    return Padding(
      key: ValueKey('rule-item-${item.id}'),
      padding: const EdgeInsets.only(bottom: 12),
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          boxShadow: tokens.shadow,
        ),
        child: OutlinedButton(
          onPressed: () => controller.openRuleDraft(item.id),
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
                          label: item.status.wireValue,
                          tone: getRuleStatusTone(item.status),
                          icon: Icons.flag_outlined,
                        ),
                        NexaStatusBadge(
                          label:
                              'Rev ${item.revision} · Draft v${item.draftRevision}',
                          tone: NexaStatusTone.info,
                          icon: Icons.layers_outlined,
                        ),
                        if (item.activeVersionId != null)
                          NexaStatusBadge(
                            label:
                                'Active ${item.activeVersionId!.substring(0, 8)}',
                            tone: NexaStatusTone.success,
                            icon: Icons.bolt_rounded,
                          ),
                        if (item.publishedVersionId != null)
                          NexaStatusBadge(
                            label:
                                'Pub ${item.publishedVersionId!.substring(0, 8)}',
                            tone: NexaStatusTone.neutral,
                            icon: Icons.bookmark_outline_rounded,
                          ),
                        if (item.nextRunAt != null)
                          NexaStatusBadge(
                            label:
                                'Next ${formatNexaTimestamp(item.nextRunAt, includeUtc: true)}',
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

  /// Dựng footer chứa nút Tải thêm khi còn cursor và nút Tải lại danh sách.
  Widget _buildFooter(BuildContext context) {
    final loadingMore = controller.listPhase == RuleListPhase.loadingMore;
    final canRefresh = controller.listPhase != RuleListPhase.loading;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (loadingMore)
            const Padding(
              padding: EdgeInsets.only(bottom: 12),
              child: Center(child: CircularProgressIndicator()),
            ),
          if (controller.hasMore &&
              controller.listPhase == RuleListPhase.ready) ...[
            OutlinedButton.icon(
              key: const ValueKey('rule-list-load-more'),
              onPressed: () => controller.loadRules(more: true),
              style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
              icon: const Icon(Icons.expand_more_rounded),
              label: const Text('Tải thêm Rule'),
            ),
            const SizedBox(height: 12),
          ],
          OutlinedButton.icon(
            key: const ValueKey('rule-list-refresh'),
            onPressed: canRefresh ? () => controller.loadRules() : null,
            style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('Tải lại danh sách'),
          ),
        ],
      ),
    );
  }
}
