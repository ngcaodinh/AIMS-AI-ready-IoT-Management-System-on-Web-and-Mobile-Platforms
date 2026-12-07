import 'package:flutter/material.dart';

import '../../audit/presentation/audit_log_controller.dart';
import '../../notifications/presentation/notifications_inbox_controller.dart';
import '../../notifications/presentation/notifications_inbox_screen.dart';
import '../../notifications/presentation/push_deep_link_coordinator.dart';
import '../../preferences/presentation/preferences_and_settings_screen.dart';
import '../../preferences/presentation/preferences_controller.dart';
import '../../push/presentation/push_installation_coordinator.dart';
import '../../push/presentation/push_settings_diagnostics_screen.dart';
import '../../rules_parity/presentation/rule_execution_history_screen.dart';
import '../../rules_parity/presentation/rule_parity_controller.dart';
import '../../sync/data/ambiguous_intent_tracker.dart';
import '../../sync/data/sync_fencing_models.dart';
import '../../sync/presentation/resume_sync_coordinator.dart';

/// Màn hình trung tâm Batch 3 (`FEAT-TN-041–048` + `065`) hiển thị banner `SYNCING`/`OFFLINE`/`PARTIAL_SYNC` và 4 tab chức năng.
class Batch3WorkspaceHub extends StatefulWidget {
  /// Khởi tạo hub gắn chặt với ngữ cảnh auth/workspace hiện hành.
  const Batch3WorkspaceHub({
    super.key,
    required this.workspaceName,
    required this.syncCoordinator,
    required this.preferencesController,
    required this.pushCoordinator,
    required this.inboxController,
    required this.deepLinkCoordinator,
    required this.ruleParityController,
    required this.onClose,
    this.auditController,
    this.onToggleTheme,
    this.initialTabIndex = 0,
    this.ambiguousIntents = const [],
    this.onReconcileIntent,
    this.onDismissReconciledIntent,
    this.onOpenRuleEditor,
    this.onRefreshWorkspaceSync,
  });

  final String? workspaceName;
  final ResumeSyncCoordinator syncCoordinator;
  final PreferencesController preferencesController;
  final PushInstallationCoordinator pushCoordinator;
  final NotificationsInboxController? inboxController;
  final PushDeepLinkCoordinator deepLinkCoordinator;
  final RuleParityController? ruleParityController;
  final AuditLogController? auditController;
  final VoidCallback onClose;
  final VoidCallback? onToggleTheme;
  final int initialTabIndex;
  final List<AmbiguousIntentDescriptor> ambiguousIntents;
  final Future<void> Function(AmbiguousIntentDescriptor descriptor)?
  onReconcileIntent;
  final Future<void> Function(AmbiguousIntentDescriptor descriptor)?
  onDismissReconciledIntent;
  final VoidCallback? onOpenRuleEditor;
  final VoidCallback? onRefreshWorkspaceSync;

  @override
  State<Batch3WorkspaceHub> createState() => _Batch3WorkspaceHubState();
}

class _Batch3WorkspaceHubState extends State<Batch3WorkspaceHub> {
  late int _tabIndex = widget.initialTabIndex;
  int _lastObservedNavGen = 0;

  @override
  void initState() {
    super.initState();
    _lastObservedNavGen = widget.deepLinkCoordinator.navigationGeneration;
    widget.deepLinkCoordinator.addListener(_onDeepLinkChanged);
  }

  @override
  void didUpdateWidget(Batch3WorkspaceHub oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.deepLinkCoordinator, widget.deepLinkCoordinator)) {
      oldWidget.deepLinkCoordinator.removeListener(_onDeepLinkChanged);
      _lastObservedNavGen = widget.deepLinkCoordinator.navigationGeneration;
      widget.deepLinkCoordinator.addListener(_onDeepLinkChanged);
    }
    if (widget.initialTabIndex != oldWidget.initialTabIndex) {
      _tabIndex = widget.initialTabIndex;
    }
  }

  @override
  void dispose() {
    widget.deepLinkCoordinator.removeListener(_onDeepLinkChanged);
    super.dispose();
  }

  /// Tự động chuyển sang tab Hộp thư (`MB-15`) khi có thao tác chạm thông báo mới.
  void _onDeepLinkChanged() {
    final dl = widget.deepLinkCoordinator;
    if (dl.navigationGeneration != _lastObservedNavGen &&
        dl.phase != DeepLinkPhase.idle) {
      _lastObservedNavGen = dl.navigationGeneration;
      if (mounted && _tabIndex != 2) {
        setState(() => _tabIndex = 2);
      }
    }
  }

  /// Dựng các tab và che nội dung workspace khi chu kỳ hiện hành chưa xác nhận quyền.
  @override
  Widget build(BuildContext context) {
    final hasWorkspace =
        widget.workspaceName != null &&
        widget.inboxController != null &&
        widget.ruleParityController != null;
    final effectiveIndex = hasWorkspace ? _tabIndex : 0;

    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) widget.onClose();
      },
      child: Scaffold(
        appBar: AppBar(
          leading: IconButton(
            key: const ValueKey('batch3-hub-back'),
            tooltip: 'Quay lại',
            icon: const Icon(Icons.arrow_back),
            onPressed: widget.onClose,
          ),
          title: Text(
            hasWorkspace
                ? 'Cài đặt, Hộp thư & Push · ${widget.workspaceName}'
                : 'Tùy chọn cá nhân (Múi giờ)',
          ),
          actions: [
            if (widget.onRefreshWorkspaceSync != null)
              IconButton(
                key: const ValueKey('batch3-hub-refresh-sync'),
                tooltip: 'Đồng bộ lại phiên và dữ liệu',
                icon: const Icon(Icons.sync_rounded),
                onPressed: widget.onRefreshWorkspaceSync,
              ),
            if (widget.onToggleTheme != null)
              IconButton(
                tooltip: 'Đổi giao diện sáng/tối',
                icon: const Icon(Icons.brightness_6_outlined),
                onPressed: widget.onToggleTheme,
              ),
          ],
        ),
        body: Column(
          children: [
            ListenableBuilder(
              listenable: widget.deepLinkCoordinator,
              builder: (context, _) {
                final fgHint = widget.deepLinkCoordinator.foregroundBannerHint;
                if (fgHint == null) return const SizedBox.shrink();
                return Container(
                  key: const ValueKey('batch3-foreground-push-banner'),
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  color: Theme.of(context).colorScheme.primaryContainer,
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Có cập nhật mới từ hệ thống IoT (nhấn Xem để mở).',
                        ),
                      ),
                      TextButton(
                        key: const ValueKey('batch3-foreground-push-view'),
                        onPressed: () {
                          final data = widget.deepLinkCoordinator
                              .consumeForegroundBannerData();
                          if (data != null) {
                            widget.deepLinkCoordinator.onNotificationTapped(
                              data,
                            );
                          }
                        },
                        child: const Text('Xem'),
                      ),
                      IconButton(
                        key: const ValueKey('batch3-foreground-push-dismiss'),
                        tooltip: 'Đóng thông báo',
                        icon: const Icon(Icons.close, size: 18),
                        onPressed:
                            widget.deepLinkCoordinator.dismissForegroundBanner,
                      ),
                    ],
                  ),
                );
              },
            ),
            ListenableBuilder(
              listenable: widget.syncCoordinator,
              builder: (context, _) {
                final snap = widget.syncCoordinator.snapshot;
                if (snap.phase == AppSyncPhase.ready &&
                    snap.realtimeConnected) {
                  return const SizedBox.shrink();
                }
                final isError =
                    snap.phase == AppSyncPhase.offline ||
                    snap.phase == AppSyncPhase.authRequired;
                return Container(
                  key: const ValueKey('batch3-sync-banner'),
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
                  color: isError
                      ? Theme.of(context).colorScheme.errorContainer
                      : Theme.of(context).colorScheme.tertiaryContainer,
                  child: Text(
                    snap.statusMessage ??
                        'Trạng thái đồng bộ: ${snap.phase.name}${snap.lastSyncedAtUtc != null ? ' (đồng bộ: ${snap.lastSyncedAtUtc})' : ''}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                );
              },
            ),
            Expanded(
              child: ListenableBuilder(
                listenable: Listenable.merge([
                  widget.syncCoordinator,
                  widget.preferencesController,
                ]),

                /// Chỉ gắn tab workspace sau khi kiểm tra quyền và tải snapshot hiện hành.
                builder: (context, _) {
                  final phase = widget.syncCoordinator.snapshot.phase;
                  if (hasWorkspace &&
                      phase != AppSyncPhase.ready &&
                      phase != AppSyncPhase.partialSync) {
                    return const SizedBox.shrink();
                  }
                  final displayTimezone =
                      widget.preferencesController.activeDisplayTimezone;
                  return switch (effectiveIndex) {
                    0 => PreferencesAndSettingsScreen(
                      controller: widget.preferencesController,
                      workspaceName: widget.workspaceName,
                      auditController: widget.auditController,
                    ),
                    1 => PushSettingsDiagnosticsScreen(
                      pushCoordinator: widget.pushCoordinator,
                      preferencesController: widget.preferencesController,
                      workspaceName: widget.workspaceName ?? '',
                    ),
                    2 => NotificationsInboxScreen(
                      inboxController: widget.inboxController!,
                      deepLinkCoordinator: widget.deepLinkCoordinator,
                      displayTimezone: displayTimezone,
                    ),
                    _ => RuleExecutionHistoryScreen(
                      controller: widget.ruleParityController!,
                      displayTimezone: displayTimezone,
                      ambiguousIntents: widget.ambiguousIntents,
                      onReconcileIntent: widget.onReconcileIntent,
                      onDismissReconciledIntent: widget.onDismissReconciledIntent,
                      onOpenRuleEditor: widget.onOpenRuleEditor,
                    ),
                  };
                },
              ),
            ),
          ],
        ),
        bottomNavigationBar: hasWorkspace
            ? NavigationBar(
                selectedIndex: effectiveIndex,
                onDestinationSelected: (index) =>
                    setState(() => _tabIndex = index),
                destinations: const [
                  NavigationDestination(
                    icon: Icon(Icons.schedule_outlined),
                    label: 'Múi giờ & WS',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.notifications_active_outlined),
                    label: 'Push',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.inbox_outlined),
                    label: 'Hộp thư',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.history_outlined),
                    label: 'Rule Parity',
                  ),
                ],
              )
            : null,
      ),
    );
  }
}
