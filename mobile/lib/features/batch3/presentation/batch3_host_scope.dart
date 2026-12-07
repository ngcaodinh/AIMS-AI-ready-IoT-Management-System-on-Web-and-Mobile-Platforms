import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../devices/data/device_realtime_client.dart';
import 'private_realtime_scope.dart';

import '../../audit/data/http_audit_repository.dart';
import '../../audit/presentation/audit_log_controller.dart';
import '../../auth/data/app_session_state.dart';
import '../../auth/data/full_session_profile.dart';
import '../../notifications/data/http_notifications_repository.dart';
import '../../notifications/data/notification_models.dart';
import '../../notifications/presentation/notifications_inbox_controller.dart';
import '../../notifications/presentation/push_deep_link_coordinator.dart';
import '../../preferences/data/http_preferences_repository.dart';
import '../../preferences/presentation/preferences_controller.dart';
import '../../push/data/android_push_platform_adapter.dart';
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
  /// Param: pushPlatform — adapter nền tảng push Android (tùy chọn; mặc định `AndroidPushPlatformAdapter`).
  /// Param: verifySessionAndWorkspace — callback xác thực lại `GET /me` và membership trên nhiều trang khi resume.
  /// Param: hasActiveMembership — callback kiểm tra membership ACTIVE cho `workspaceId` (kể cả trang 2+).
  /// Param: switchWorkspace — callback chuyển sang workspace đích sau khi deep link xác nhận quyền.
  /// Param: verifyDeviceAccessible — callback kiểm tra quyền đọc `GET /devices/{id}` khi deep link trỏ tới DEVICE.
  /// Param: onProfileApplied — callback đồng bộ múi giờ/revision mới về host sau `PATCH /me/preferences`.
  /// Param: onOpenRuleEditor — callback mở màn hình soạn thảo Rule 5 bước.
  /// Param: initialPushTap — payload tap thông báo chờ từ lúc chưa đăng nhập (chỉ trong RAM, `AT-WF-047-01`).
  /// Param: initialPushRejectedToInbox — true nếu cold-start tap trước đó là payload giả mạo cần rơi về hộp thư an toàn.
  /// Param: onConsumedInitialPushTap — callback báo host đã tiếp nhận `initialPushTap`.
  /// Param: onClose — đóng hub quay về màn hình trước đó.
  /// Param: onToggleTheme — chuyển giao diện sáng/tối tùy chọn.
  const Batch3HostScope({
    super.key,
    required this.sessionState,
    required this.transport,
    required this.onClose,
    this.capabilities = const Batch3CapabilityRegistry(),
    this.realtimeClient,
    this.createRealtimeTicket,
    this.pushPlatform,
    this.verifySessionAndWorkspace,
    this.hasActiveMembership,
    this.switchWorkspace,
    this.verifyDeviceAccessible,
    this.onProfileApplied,
    this.onOpenRuleEditor,
    this.initialPushTap,
    this.initialPushRejectedToInbox = false,
    this.onConsumedInitialPushTap,
    this.onToggleTheme,
  });

  final AppSessionState sessionState;
  final Batch3Transport transport;
  final Batch3CapabilityRegistry capabilities;
  final AppDeviceRealtimeClient? realtimeClient;
  final Future<RealtimeTicketResponse> Function(String)? createRealtimeTicket;
  final PushPlatformAdapter? pushPlatform;
  final Future<FullSessionProfile?> Function(String? workspaceId)?
  verifySessionAndWorkspace;
  final Future<bool> Function(String workspaceId)? hasActiveMembership;
  final Future<bool> Function(String workspaceId)? switchWorkspace;
  final Future<void> Function(
    String workspaceId,
    String deviceId,
    bool Function() isCurrent,
  )?
  verifyDeviceAccessible;
  final void Function(String displayTimezone, int revision)? onProfileApplied;
  final VoidCallback? onOpenRuleEditor;
  final Map<Object?, Object?>? initialPushTap;
  final bool initialPushRejectedToInbox;
  final VoidCallback? onConsumedInitialPushTap;
  final VoidCallback onClose;
  final VoidCallback? onToggleTheme;

  @override
  State<Batch3HostScope> createState() => _Batch3HostScopeState();
}

class _Batch3HostScopeState extends State<Batch3HostScope>
    with WidgetsBindingObserver {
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
  AndroidPushPlatformAdapter? _ownedPushPlatform;
  late final PushPlatformAdapter _effectivePushPlatform;
  StreamSubscription<String>? _tokenRefreshSub;
  StreamSubscription<Map<Object?, Object?>>? _foregroundMsgSub;
  StreamSubscription<Map<Object?, Object?>>? _tapSub;
  bool _intentsLoaded = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final state = widget.sessionState;
    final profile = state.profile!;
    final workspace = state.selectedWorkspace;

    _effectivePushPlatform =
        widget.pushPlatform ??
        (_ownedPushPlatform = AndroidPushPlatformAdapter(
          canAccessToken: () =>
              mounted && widget.sessionState.phase == AppSessionPhase.full,
        ));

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
      isProfileOnline: () => _syncCoordinator.canMutateGlobalProfile,
      onProfileApplied: widget.onProfileApplied,
    );

    _pushCoordinator = PushInstallationCoordinator(
      repository: _pushRepo,
      store: const SecurePushInstallationStore(),
      platform: _effectivePushPlatform,
      accountId: profile.userId,
      sessionGeneration: state.sessionGeneration,
      workspaceId: workspace?.id,
      isWorkspaceAdmin: workspace?.role == 'ADMIN',
      contextGeneration: state.contextGeneration,
      isOnline: () => _syncCoordinator.canMutate,
      fetchPushTestStatus: (wsId, notificationId, isCurrent) async {
        final dto = await _notifRepo.getNotification(
          wsId,
          notificationId,
          isCurrent: isCurrent,
        );
        return dto.pushTestStatus;
      },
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
        } else if (target.type == NotificationTargetType.device) {
          if (widget.verifyDeviceAccessible != null) {
            await widget.verifyDeviceAccessible!(
              workspaceId,
              target.id,
              isCurrent,
            );
          } else {
            await widget.transport(
              Batch3HttpRequest(
                method: 'GET',
                pathSegments: ['devices', target.id],
                workspaceId: workspaceId,
                expectedStatuses: const {200},
              ),
              isCurrent: isCurrent,
            );
          }
        }
      },
      hasActiveMembership: (workspaceId) async {
        if (widget.hasActiveMembership != null) {
          return widget.hasActiveMembership!(workspaceId);
        }
        return widget.sessionState.workspaces.any(
          (w) =>
              w.id.toLowerCase() == workspaceId.toLowerCase() &&
              w.status == 'ACTIVE',
        );
      },
      switchWorkspace: (workspaceId) async {
        final activeId = widget.sessionState.selectedWorkspace?.id;
        if (activeId != null &&
            activeId.toLowerCase() == workspaceId.toLowerCase()) {
          return true;
        }
        if (widget.switchWorkspace != null) {
          return widget.switchWorkspace!(workspaceId);
        }
        return false;
      },
    );
    _deepLinkCoordinator.updateAuthAndWorkspace(
      accountId: profile.userId,
      sessionGeneration: state.sessionGeneration,
      activeWorkspaceId: workspace?.id,
      contextGeneration: state.contextGeneration,
    );

    _syncWorkspaceControllers(state);
    _wireMessagingListeners();

    unawaited(_initializeScopeLifecycle(profile.userId));
  }

  /// Kết nối các controller scoped workspace (`inbox`, `ruleParity`) theo lựa chọn workspace hiện tại.
  void _syncWorkspaceControllers(AppSessionState state) {
    final profile = state.profile;
    final workspace = state.selectedWorkspace;
    if (profile == null || workspace == null) {
      _inboxController?.dispose();
      _inboxController = null;
      _ruleParityController?.dispose();
      _ruleParityController = null;
      _auditController?.dispose();
      _auditController = null;
      return;
    }
    if (_inboxController == null) {
      _inboxController = NotificationsInboxController(
        repository: _notifRepo,
        accountId: profile.userId,
        workspaceId: workspace.id,
        sessionGeneration: state.sessionGeneration,
        contextGeneration: state.contextGeneration,
        isOnline: () => _syncCoordinator.canMutate,
      );
    } else {
      _inboxController!.updateScope(
        accountId: profile.userId,
        workspaceId: workspace.id,
        sessionGeneration: state.sessionGeneration,
        contextGeneration: state.contextGeneration,
      );
    }
    if (_ruleParityController == null) {
      _ruleParityController = RuleParityController(
        repository: _ruleParityRepo,
        accountId: profile.userId,
        workspaceId: workspace.id,
        sessionGeneration: state.sessionGeneration,
        contextGeneration: state.contextGeneration,
        intentTracker: _intentTracker,
        isOnline: () => _syncCoordinator.canMutate,
      );
    } else {
      _ruleParityController!.updateScope(
        accountId: profile.userId,
        workspaceId: workspace.id,
        sessionGeneration: state.sessionGeneration,
        contextGeneration: state.contextGeneration,
      );
    }
    final audit = _auditController;
    if (audit == null) {
      _auditController = AuditLogController(
        repository: _auditRepo,
        accountId: profile.userId,
        workspaceId: workspace.id,
        isWorkspaceAdmin: workspace.role == 'ADMIN',
        sessionGeneration: state.sessionGeneration,
        contextGeneration: state.contextGeneration,
      );
    } else {
      audit.updateScope(
        accountId: profile.userId,
        workspaceId: workspace.id,
        isWorkspaceAdmin: workspace.role == 'ADMIN',
        sessionGeneration: state.sessionGeneration,
        contextGeneration: state.contextGeneration,
      );
    }
  }

  /// Đăng ký lắng nghe token refresh, foreground banner và tap từ bridge Android gốc.
  void _wireMessagingListeners() {
    final port = _effectivePushPlatform;
    if (port is PushPlatformMessagingPort) {
      _tokenRefreshSub = port.tokenRefreshes.listen((token) {
        unawaited(_pushCoordinator.onTokenRefreshed(token));
      });
      _foregroundMsgSub = port.foregroundMessages.listen((data) {
        _deepLinkCoordinator.onMessageReceived(data);
      });
      _tapSub = port.notificationTaps.listen((data) {
        unawaited(_deepLinkCoordinator.onNotificationTapped(data));
      });
    }
  }

  /// Khởi động sync `GET /me` + membership, push registration, restored intents và pending deep link tap.
  Future<void> _initializeScopeLifecycle(String accountId) async {
    try {
      await _intentTracker.restoreAndPrune(accountId);
      if (mounted) {
        setState(() => _intentsLoaded = true);
      }
    } on MissingPluginException {
      // Môi trường unit/widget test không gắn secure storage plugin thật.
    } catch (_) {}

    await _runSync(forceNewEpoch: true);
    if (!mounted) return;
    await _pushCoordinator.syncOnResume();
    if (!mounted) return;

    if (widget.initialPushTap != null) {
      final tap = widget.initialPushTap!;
      widget.onConsumedInitialPushTap?.call();
      await _deepLinkCoordinator.onNotificationTapped(tap);
      return;
    }
    if (widget.initialPushRejectedToInbox) {
      widget.onConsumedInitialPushTap?.call();
      await _deepLinkCoordinator.onNotificationTapped(const {});
      return;
    }

    final port = _effectivePushPlatform;
    if (port is PushPlatformMessagingPort) {
      final initialTap = await port.consumePendingNotificationTap();
      if (mounted && initialTap != null) {
        await _deepLinkCoordinator.onNotificationTapped(initialTap);
      }
    }
  }

  /// Khóa điều khiển ngay khi rời foreground và bắt đầu `SYNCING` -> verify -> snapshot khi quay lại (`FEAT-TN-042`).
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _deepLinkCoordinator.setForegroundState(true);
      unawaited(_runSync(forceNewEpoch: true));
      unawaited(_pushCoordinator.syncOnResume());
    } else {
      _deepLinkCoordinator.setForegroundState(false);
      _syncCoordinator.enterBackground();
    }
  }

  /// Kiểm tra phiên và quyền workspace rồi đồng bộ từng mục, chuyển lỗi đọc cho bộ điều phối retry.
  /// Input
  /// Param: forceNewEpoch — bắt đầu chu kỳ mới và bỏ kết quả từ chu kỳ trước.
  Future<void> _runSync({bool forceNewEpoch = false}) async {
    final state = widget.sessionState;
    final profile = state.profile;
    if (profile == null) return;
    final workspace = state.selectedWorkspace;

    await _syncCoordinator.synchronize(
      accountId: profile.userId,
      workspaceId: workspace?.id,
      sessionGeneration: state.sessionGeneration,
      contextGeneration: state.contextGeneration,
      forceNewEpoch: forceNewEpoch,
      verifySessionAndMembership: (isCurrent) async {
        if (widget.verifySessionAndWorkspace != null) {
          final latest = await widget.verifySessionAndWorkspace!(workspace?.id);
          if (!isCurrent()) return false;
          if (latest == null && workspace != null) return false;
          if (latest != null) {
            _preferencesController.updateScope(
              accountId: latest.userId,
              sessionGeneration: state.sessionGeneration,
              displayTimezone: latest.displayTimezone,
              preferencesRevision: latest.preferencesRevision,
              workspaceId: workspace?.id,
              workspaceRole: workspace?.role,
              contextGeneration: state.contextGeneration,
            );
          }
          return true;
        }
        if (widget.capabilities.isReady(Batch3CapabilityId.getProfile)) {
          final me = await _prefRepo.getProfile(isCurrent: isCurrent);
          if (!isCurrent()) return false;
          _preferencesController.updateScope(
            accountId: me.userId,
            sessionGeneration: state.sessionGeneration,
            displayTimezone: me.displayTimezone,
            preferencesRevision: me.preferencesRevision,
            workspaceId: workspace?.id,
            workspaceRole: workspace?.role,
            contextGeneration: state.contextGeneration,
          );
        }
        if (workspace != null && widget.hasActiveMembership != null) {
          return widget.hasActiveMembership!(workspace.id);
        }
        return true;
      },
      panelTasks: {
        if (workspace != null &&
            widget.capabilities.isReady(
              Batch3CapabilityId.workspacePushPreference,
            ))
          'workspacePush':
              /// Chuyển lỗi đọc tùy chọn push cho chu kỳ đồng bộ hiện tại.
              (_) => _preferencesController.loadWorkspacePushPreference(
                reportFailure: true,
              ),
        if (workspace != null &&
            widget.capabilities.isReady(Batch3CapabilityId.notificationsInbox))
          'inbox':
              /// Tải hộp thư từ trang đầu và chuyển lỗi đọc cho bộ điều phối.
              (_) => _inboxController!.loadNotifications(reportFailure: true),
        if (workspace != null &&
            workspace.role == 'ADMIN' &&
            widget.capabilities.isReady(
              Batch3CapabilityId.adminPushDiagnostics,
            ))
          'pushDiagnostics':
              /// Chuyển lỗi đọc chẩn đoán Admin cho chu kỳ đồng bộ hiện tại.
              (_) => _pushCoordinator.loadAdminDiagnostics(reportFailure: true),
      },
    );
  }

  /// Đối soát chỉ đọc (`GET /commands/{id}` hoặc `GET /executions/{id}`) cho descriptor chưa rõ kết quả (`FEAT-TN-043`).
  Future<void> _reconcileIntent(AmbiguousIntentDescriptor descriptor) async {
    final opId = descriptor.serverOperationId;
    if (opId == null) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Chưa có mã định danh server (mất phản hồi 202); hãy tải lại lịch sử hoặc dùng lookup 016/018 trên thiết bị.',
            ),
          ),
        );
      }
      return;
    }
    try {
      if (descriptor.kind == AmbiguousIntentKind.command) {
        final res = await widget.transport(
          Batch3HttpRequest(
            method: 'GET',
            pathSegments: ['commands', opId],
            workspaceId: descriptor.workspaceId,
            expectedStatuses: const {200},
          ),
        );
        final json = res.json;
        if (json is Map<String, dynamic>) {
          await _intentTracker.reconcile(
            accountId: descriptor.accountId,
            workspaceId: descriptor.workspaceId,
            idempotencyKey: descriptor.idempotencyKey,
            serverOperationId: opId,
            serverState: (json['outcome'] ?? json['state'])?.toString(),
            revision: (json['revision'] as int?) ?? 1,
          );
        }
      } else if (widget.capabilities.isReady(
        Batch3CapabilityId.ruleExecutions,
      )) {
        final detail = await _ruleParityRepo.getExecutionDetail(
          descriptor.workspaceId,
          opId,
        );
        await _intentTracker.reconcile(
          accountId: descriptor.accountId,
          workspaceId: descriptor.workspaceId,
          idempotencyKey: descriptor.idempotencyKey,
          serverOperationId: detail.id,
          serverState: detail.status.wireValue,
          revision: descriptor.serverRevision + 1,
        );
      }
      if (mounted) setState(() {});
    } on Batch3ApiException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
    }
  }

  /// Xóa một descriptor đã hoàn tất đối soát khỏi danh sách theo dõi cục bộ.
  Future<void> _dismissReconciledIntent(
    AmbiguousIntentDescriptor descriptor,
  ) async {
    await _intentTracker.dismissReconciled(
      descriptor.accountId,
      descriptor.workspaceId,
      descriptor.idempotencyKey,
    );
    if (mounted) setState(() {});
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
    _syncWorkspaceControllers(state);

    if (oldWidget.sessionState.selectedWorkspace?.id != workspace?.id ||
        oldWidget.sessionState.contextGeneration != state.contextGeneration) {
      unawaited(_runSync(forceNewEpoch: true));
    }
    if (widget.initialPushTap != null &&
        widget.initialPushTap != oldWidget.initialPushTap) {
      final tap = widget.initialPushTap!;
      widget.onConsumedInitialPushTap?.call();
      unawaited(_deepLinkCoordinator.onNotificationTapped(tap));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_tokenRefreshSub?.cancel());
    unawaited(_foregroundMsgSub?.cancel());
    unawaited(_tapSub?.cancel());
    unawaited(_ownedPushPlatform?.dispose());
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
    final profile = widget.sessionState.profile;
    final workspace = widget.sessionState.selectedWorkspace;
    final scopedIntents =
        (_intentsLoaded && profile != null && workspace != null)
        ? _intentTracker.itemsForScope(profile.userId, workspace.id)
        : const <AmbiguousIntentDescriptor>[];

    final hub = Batch3WorkspaceHub(
      workspaceName: workspace?.name,
      syncCoordinator: _syncCoordinator,
      preferencesController: _preferencesController,
      pushCoordinator: _pushCoordinator,
      inboxController: _inboxController,
      deepLinkCoordinator: _deepLinkCoordinator,
      ruleParityController: _ruleParityController,
      auditController: _auditController,
      ambiguousIntents: scopedIntents,
      onReconcileIntent: _reconcileIntent,
      onDismissReconciledIntent: _dismissReconciledIntent,
      onOpenRuleEditor: widget.onOpenRuleEditor,
      onRefreshWorkspaceSync: () => _runSync(forceNewEpoch: true),
      initialTabIndex:
          (widget.initialPushTap != null ||
                  widget.initialPushRejectedToInbox ||
                  _deepLinkCoordinator.phase != DeepLinkPhase.idle) &&
              workspace != null
          ? 2
          : 0,
      onClose: widget.onClose,
      onToggleTheme: widget.onToggleTheme,
    );
    final client = widget.realtimeClient;
    final createTicket = widget.createRealtimeTicket;
    final inbox = _inboxController;
    final history = _ruleParityController;
    if (client == null ||
        createTicket == null ||
        workspace == null ||
        inbox == null ||
        history == null)
      return hub;
    return ListenableBuilder(
      listenable: _syncCoordinator,
      builder: (context, child) {
        final phase = _syncCoordinator.snapshot.phase;
        final ready =
            phase == AppSyncPhase.ready || phase == AppSyncPhase.partialSync;
        return PrivateRealtimeScope(
          workspaceId: workspace.id,
          enabled: ready,
          contextGeneration: widget.sessionState.contextGeneration,
          client: client,
          createTicket: createTicket,
          changes: inbox,
          resources: inbox.realtimeResources,
          refresh: inbox.refreshRealtime,
          clearAccess: () {
            inbox.clearRealtimeAccess();
            _deepLinkCoordinator.closeDetailOrCancel();
          },
          child: PrivateRealtimeScope(
            workspaceId: workspace.id,
            enabled: ready,
            contextGeneration: widget.sessionState.contextGeneration,
            client: client,
            createTicket: createTicket,
            changes: history,
            resources: history.executionRealtimeResources,
            refresh: history.refreshHistory,
            clearAccess: history.clearHistoryAccess,
            child: hub,
          ),
        );
      },
    );
  }
}
