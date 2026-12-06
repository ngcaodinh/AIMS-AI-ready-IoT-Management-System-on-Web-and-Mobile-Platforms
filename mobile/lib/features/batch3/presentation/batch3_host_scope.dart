import 'package:flutter/material.dart';

import '../../audit/data/http_audit_repository.dart';
import '../../audit/presentation/audit_log_controller.dart';
import '../../auth/data/app_session_state.dart';
import '../../notifications/data/http_notifications_repository.dart';
import '../../notifications/data/notification_models.dart';
import '../../notifications/presentation/notifications_inbox_controller.dart';
import '../../notifications/presentation/push_deep_link_coordinator.dart';
import '../../preferences/data/http_preferences_repository.dart';
import '../../preferences/presentation/preferences_controller.dart';
import '../../push/data/http_push_repository.dart';
import '../../push/data/push_installation_store.dart';
import '../../push/data/push_platform_adapter.dart';
import '../../push/presentation/push_installation_coordinator.dart';
import '../../rules_parity/data/http_rule_parity_repository.dart';
import '../../rules_parity/presentation/rule_parity_controller.dart';
import '../../sync/data/ambiguous_intent_tracker.dart';
import '../../sync/data/sync_fencing_models.dart';
import '../../sync/presentation/resume_sync_coordinator.dart';
import '../data/batch3_capability_gates.dart';
import '../data/batch3_http_transport.dart';
import 'batch3_workspace_hub.dart';

/// Host gắn vòng đời các controller Batch 3 theo đúng `sessionGeneration` và `contextGeneration` của `AppSessionState`.
class Batch3HostScope extends StatefulWidget {
  /// Khởi tạo scope điều phối các màn hình Batch 3 (`FEAT-TN-041–048` + `065`).
  /// Input
  /// Param: sessionState — snapshot phiên full đã xác thực.
  /// Param: transport — transport gắn bearer trong `AppSessionRepository`.
  /// Param: capabilities — bảng cổng năng lực backend hiện hành.
  /// Param: onClose — đóng hub quay về màn hình trước đó.
  /// Param: onToggleTheme — chuyển giao diện sáng/tối tùy chọn.
  const Batch3HostScope({
    super.key,
    required this.sessionState,
    required this.transport,
    required this.onClose,
    this.capabilities = const Batch3CapabilityRegistry(),
    this.onToggleTheme,
  });

  final AppSessionState sessionState;
  final Batch3Transport transport;
  final Batch3CapabilityRegistry capabilities;
  final VoidCallback onClose;
  final VoidCallback? onToggleTheme;

  @override
  State<Batch3HostScope> createState() => _Batch3HostScopeState();
}

class _Batch3HostScopeState extends State<Batch3HostScope> {
  late final ScopedReadOnlyCache _readCache = ScopedReadOnlyCache();
  late final ResumeSyncCoordinator _syncCoordinator = ResumeSyncCoordinator(
    readCache: _readCache,
  );
  late final AmbiguousIntentTracker _intentTracker = AmbiguousIntentTracker(
    store: const SecureAmbiguousIntentStore(),
  );
  late final HttpPreferencesRepository _prefRepo = HttpPreferencesRepository(
    transport: widget.transport,
    capabilities: widget.capabilities,
  );
  late final HttpPushRepository _pushRepo = HttpPushRepository(
    transport: widget.transport,
    capabilities: widget.capabilities,
  );
  late final HttpNotificationsRepository _notifRepo =
      HttpNotificationsRepository(
        transport: widget.transport,
        capabilities: widget.capabilities,
      );
  late final HttpRuleParityRepository _ruleParityRepo =
      HttpRuleParityRepository(
        transport: widget.transport,
        capabilities: widget.capabilities,
      );
  late final HttpAuditRepository _auditRepo = HttpAuditRepository(
    transport: widget.transport,
    capabilities: widget.capabilities,
  );

  late final PreferencesController _preferencesController;
  late final PushInstallationCoordinator _pushCoordinator;
  late final PushDeepLinkCoordinator _deepLinkCoordinator;
  NotificationsInboxController? _inboxController;
  RuleParityController? _ruleParityController;
  AuditLogController? _auditController;

  @override
  void initState() {
    super.initState();
    final state = widget.sessionState;
    final profile = state.profile!;
    final workspace = state.selectedWorkspace;

    _preferencesController = PreferencesController(
      repository: _prefRepo,
      accountId: profile.userId,
      sessionGeneration: state.sessionGeneration,
      initialDisplayTimezone: profile.displayTimezone,
      initialPreferencesRevision: profile.preferencesRevision,
      workspaceId: workspace?.id,
      workspaceRole: workspace?.role,
      contextGeneration: state.contextGeneration,
      isOnline: () => _syncCoordinator.canMutate,
    );

    _pushCoordinator = PushInstallationCoordinator(
      repository: _pushRepo,
      store: const SecurePushInstallationStore(),
      platform: const UnavailablePushPlatformAdapter(),
      accountId: profile.userId,
      sessionGeneration: state.sessionGeneration,
      workspaceId: workspace?.id,
      isWorkspaceAdmin: workspace?.role == 'ADMIN',
      contextGeneration: state.contextGeneration,
      isOnline: () => _syncCoordinator.canMutate,
    );

    _deepLinkCoordinator = PushDeepLinkCoordinator(
      repository: _notifRepo,
      verifyTargetAccessible: (workspaceId, target, isCurrent) async {
        if (target.type == NotificationTargetType.event) {
          await _notifRepo.getEvent(
            workspaceId,
            target.id,
            isCurrent: isCurrent,
          );
        } else if (target.type == NotificationTargetType.execution) {
          await _ruleParityRepo.getExecutionDetail(
            workspaceId,
            target.id,
            isCurrent: isCurrent,
          );
        }
      },
      hasActiveMembership: (workspaceId) async => widget.sessionState.workspaces
          .any((w) => w.id.toLowerCase() == workspaceId.toLowerCase()),
      switchWorkspace: (workspaceId) async =>
          workspace?.id.toLowerCase() == workspaceId.toLowerCase(),
    );

    if (workspace != null) {
      _inboxController = NotificationsInboxController(
        repository: _notifRepo,
        accountId: profile.userId,
        workspaceId: workspace.id,
        sessionGeneration: state.sessionGeneration,
        contextGeneration: state.contextGeneration,
        isOnline: () => _syncCoordinator.canMutate,
      );
      _ruleParityController = RuleParityController(
        repository: _ruleParityRepo,
        accountId: profile.userId,
        workspaceId: workspace.id,
        sessionGeneration: state.sessionGeneration,
        contextGeneration: state.contextGeneration,
        intentTracker: _intentTracker,
        isOnline: () => _syncCoordinator.canMutate,
      );
      _auditController = AuditLogController(
        repository: _auditRepo,
        accountId: profile.userId,
        workspaceId: workspace.id,
        isWorkspaceAdmin: workspace.role == 'ADMIN',
        sessionGeneration: state.sessionGeneration,
        contextGeneration: state.contextGeneration,
      );
    }

    // Mở chế độ đọc/hiển thị sau khi session full đã xác thực ở tầng AppSessionRepository.
    _readCache.revealAfterReauth(profile.userId, workspaceId: workspace?.id);
    _syncCoordinator.synchronize(
      accountId: profile.userId,
      workspaceId: workspace?.id,
      sessionGeneration: state.sessionGeneration,
      contextGeneration: state.contextGeneration,
      verifySessionAndMembership: (_) async => true,
    );
    _pushCoordinator.syncOnResume();
    _intentTracker.restoreAndPrune(profile.userId);
  }

  @override
  void didUpdateWidget(Batch3HostScope oldWidget) {
    super.didUpdateWidget(oldWidget);
    final state = widget.sessionState;
    final profile = state.profile!;
    final workspace = state.selectedWorkspace;

    _preferencesController.updateScope(
      accountId: profile.userId,
      sessionGeneration: state.sessionGeneration,
      displayTimezone: profile.displayTimezone,
      preferencesRevision: profile.preferencesRevision,
      workspaceId: workspace?.id,
      workspaceRole: workspace?.role,
      contextGeneration: state.contextGeneration,
    );
    _pushCoordinator.updateContext(
      accountId: profile.userId,
      sessionGeneration: state.sessionGeneration,
      workspaceId: workspace?.id,
      isWorkspaceAdmin: workspace?.role == 'ADMIN',
      contextGeneration: state.contextGeneration,
    );
    _deepLinkCoordinator.updateAuthAndWorkspace(
      accountId: profile.userId,
      sessionGeneration: state.sessionGeneration,
      activeWorkspaceId: workspace?.id,
      contextGeneration: state.contextGeneration,
    );
    if (workspace != null) {
      _inboxController?.updateScope(
        accountId: profile.userId,
        workspaceId: workspace.id,
        sessionGeneration: state.sessionGeneration,
        contextGeneration: state.contextGeneration,
      );
      _ruleParityController?.updateScope(
        accountId: profile.userId,
        workspaceId: workspace.id,
        sessionGeneration: state.sessionGeneration,
        contextGeneration: state.contextGeneration,
      );
      _auditController?.updateScope(
        accountId: profile.userId,
        workspaceId: workspace.id,
        isWorkspaceAdmin: workspace.role == 'ADMIN',
        sessionGeneration: state.sessionGeneration,
        contextGeneration: state.contextGeneration,
      );
    }
  }

  @override
  void dispose() {
    _preferencesController.dispose();
    _pushCoordinator.dispose();
    _deepLinkCoordinator.dispose();
    _inboxController?.dispose();
    _ruleParityController?.dispose();
    _auditController?.dispose();
    _syncCoordinator.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Batch3WorkspaceHub(
      workspaceName: widget.sessionState.selectedWorkspace?.name,
      syncCoordinator: _syncCoordinator,
      preferencesController: _preferencesController,
      pushCoordinator: _pushCoordinator,
      inboxController: _inboxController,
      deepLinkCoordinator: _deepLinkCoordinator,
      ruleParityController: _ruleParityController,
      auditController: _auditController,
      onClose: widget.onClose,
      onToggleTheme: widget.onToggleTheme,
    );
  }
}
