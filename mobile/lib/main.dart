import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import 'features/auth/data/app_auth_api.dart';
import 'features/auth/data/app_auth_tls_configuration.dart';
import 'features/auth/data/app_session_repository.dart';
import 'features/auth/data/app_session_state.dart';
import 'features/auth/data/session_token_store.dart';
import 'features/auth/data/workspace_transport.dart';
import 'features/auth/presentation/app_auth_application.dart';
import 'features/auth/presentation/app_auth_coordinator.dart';
import 'features/batch3/data/batch3_capability_gates.dart';
import 'features/batch3/data/batch3_http_transport.dart';
import 'features/batch3/presentation/private_realtime_scope.dart';
import 'features/batch3/presentation/batch3_host_scope.dart';
import 'core/workspace_read_cache.dart';
import 'features/dashboards/presentation/workspace_dashboard_flow.dart';
import 'features/devices/data/device_realtime_client.dart';
import 'features/push/data/android_push_platform_adapter.dart';
import 'features/rules/presentation/workspace_rules_flow.dart';
import 'features/rules_parity/data/http_rule_parity_repository.dart';
import 'features/rules_parity/presentation/rule_parity_controller.dart';
import 'features/sync/data/ambiguous_intent_tracker.dart';
import 'ui/nexa_auth_theme.dart';

/// Khởi tạo binding trước secure storage; main dùng API thật, không chạy preview/mock.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MainApp());
}

class MainApp extends StatefulWidget {
  /**
   * Chốt public config khi build để main dùng API thật; không đọc process environment hoặc file env.
   * Input
   * Param: key — định danh widget lifetime do Flutter sở hữu.
   * Param: apiOrigin — HTTPS origin; mặc định dart-define AUTH_API_BASE_URL.
   * Param: labCertificate — public DER Base64 của lab debug, mặc định AUTH_LAB_CA_CERT; không credential.
   */
  const MainApp({
    super.key,
    this.apiOrigin = const String.fromEnvironment('AUTH_API_BASE_URL'),
    this.labCertificate = const String.fromEnvironment('AUTH_LAB_CA_CERT'),
    this.batch2bLab = const bool.fromEnvironment('BATCH2B_LAB'),
  });
  final String apiOrigin;
  final String labCertificate;
  final bool batch2bLab;

  /// Output: composition giữ một repository/store suốt lifetime.
  @override
  State<MainApp> createState() => _MainAppState();
}

class _MainAppState extends State<MainApp> {
  AppAuthCoordinator? _coordinator;
  AppSessionRepository? _session;
  Uri? _configuredUri;
  HttpClient Function()? _configuredClientFactory;
  AppDeviceRealtimeClient? _realtimeClient;
  AndroidPushPlatformAdapter? _pushPlatformAdapter;
  StreamSubscription<AppSessionState>? _scopeSubscription;
  final _cache = WorkspaceReadCache();
  String? _cacheAccount;
  bool _wasFullSession = false;

  /// Kiểm origin/trust trước repository và storage; lỗi cấu hình không dùng fallback mock hoặc HTTP.
  @override
  void initState() {
    super.initState();
    try {
      final uri = Uri.tryParse(widget.apiOrigin);
      if (uri == null) return;
      final createClient = createAuthHttpClientFactory(
        uri,
        labCertificate: widget.labCertificate,
      );
      final api = HttpAppAuthApi(uri, createClient: createClient);
      final realtimeClient = WebSocketDeviceRealtimeClient(
        uri,
        createClient: createClient,
      );
      _realtimeClient = realtimeClient;
      final session = AppSessionRepository(
        api: api,
        workspaceApi: api,
        passwordApi: api,
        deviceApi: api,
        realtimeClient: realtimeClient,
        tokenStore: const SecureSessionTokenStore(),
      );
      _session = session;
      _configuredUri = uri;
      _configuredClientFactory = createClient;
      _coordinator = AppAuthCoordinator(repository: session);
      _pushPlatformAdapter = AndroidPushPlatformAdapter(
        canAccessToken: () {
          final currentState = _session?.state;
          final currentCoordinator = _coordinator;
          return currentState != null &&
              currentCoordinator != null &&
              currentState.phase == AppSessionPhase.full &&
              !currentCoordinator.logoutPending &&
              currentState.failure == null;
        },
      );
      _scopeSubscription = session.changes.listen(_onSessionStateChanged);
    } on ArgumentError catch (_) {
      // Không đưa URL/cấu hình/exception vào UI; thiếu/sai origin luôn khóa trước storage/network.
      _coordinator = null;
    }
  }

  /// Đồng bộ xóa cache và thu hồi trạng thái FCM bridge khi phiên kết thúc hoặc đổi tài khoản.
  void _onSessionStateChanged(AppSessionState state) {
    _updateCacheScope(state);
    _revokePushOnSessionEnd(state);
  }

  /// Tắt FCM auto-init và xóa pending push tap khi phiên đăng xuất hoặc bị thu hồi.
  void _revokePushOnSessionEnd(AppSessionState state) {
    final logoutPending = _coordinator?.logoutPending ?? false;
    if (state.phase == AppSessionPhase.full &&
        state.failure == null &&
        !logoutPending) {
      _wasFullSession = true;
      return;
    }
    if (_wasFullSession &&
        (logoutPending ||
            state.phase == AppSessionPhase.signedOut ||
            state.phase == AppSessionPhase.loggingOut ||
            state.phase == AppSessionPhase.limited)) {
      _wasFullSession = false;
      unawaited(_pushPlatformAdapter?.revokeSessionPushState());
    }
  }

  /// Xóa dữ liệu khi logout, revoke hoặc account thay đổi; giữ partition khi đổi workspace.
  void _updateCacheScope(AppSessionState state) {
    final account = state.profile?.userId.toLowerCase();
    if (state.phase == AppSessionPhase.signedOut ||
        state.phase == AppSessionPhase.loggingOut ||
        state.phase == AppSessionPhase.limited ||
        state.failure != null ||
        (account != null && account != _cacheAccount)) {
      _cache.clear();
    }
    if (account != null) _cacheAccount = account;
  }

  /// Gỡ listener cache khi host bị hủy; AuthApplication quản lý vòng đời phiên.
  @override
  void dispose() {
    unawaited(_scopeSubscription?.cancel());
    unawaited(_pushPlatformAdapter?.dispose());
    _cache.clear();
    super.dispose();
  }

  /// Mở luồng REST và WS scoped theo account và workspace đã được admission.
  Widget _workspaceBuilder(AppSessionState state, VoidCallback close) {
    final workspace = state.selectedWorkspace!;
    return WorkspaceDashboardFlow(
      key: ValueKey(state.generation),
      transport: _session!.requestWorkspace,
      createRealtimeTicket: _session!.createScopedRealtimeTicket,
      realtimeClient: _realtimeClient,
      accountId: state.profile!.userId,
      workspaceId: workspace.id,
      workspaceName: workspace.name,
      isWorkspaceAdmin: workspace.role == 'ADMIN',
      cache: _cache,
      onClose: close,
    );
  }

  /// Tạo transport HTTP Batch 3 dùng chung bearer đang quản lý trong `AppSessionRepository`.
  Batch3Transport _buildBatch3Transport() {
    final session = _session!;
    final uri = _configuredUri!;
    final createClient = _configuredClientFactory!;
    return (request, {isCurrent}) => session.executeBatch3Request(
      (token, req, {isCurrent}) => HttpBatch3Client(
        baseUri: uri,
        tokenProvider: () => token,
        createClient: createClient,
      ).send(req, isCurrent: isCurrent),
      request,
      isCurrent: isCurrent,
    );
  }

  /// Dựng hub Batch 3 đầy đủ giữ sống controller qua `didUpdateWidget` khi deep link chuyển workspace A -> B.
  /// Input
  /// Param: state — trạng thái phiên full hiện tại.
  /// Param: pendingPushTap — dữ liệu tap cold/warm start chờ xử lý từ host (chỉ 4 trường đã lọc).
  /// Param: rejectedPushTap — true nếu payload push bị từ chối cần rơi về Hộp thư.
  /// Param: onConsumedPushTap — callback thông báo host đã tiếp nhận hint pending.
  /// Param: onOpenRules — callback mở màn hình soạn thảo Rule 5 bước nếu workspace đã sẵn sàng.
  /// Param: close — callback đóng hub quay về picker hoặc summary.
  /// Output: `Batch3HostScope` định danh theo `sessionGeneration` và `userId`.
  Widget _batch3HostBuilder(
    AppSessionState state,
    Map<Object?, Object?>? pendingPushTap,
    bool rejectedPushTap,
    VoidCallback onConsumedPushTap,
    VoidCallback? onOpenRules,
    VoidCallback close,
  ) {
    final coordinator = _coordinator!;
    return Batch3HostScope(
      key: ValueKey(
        'batch3:${state.sessionGeneration}:${state.profile?.userId}',
      ),
      sessionState: state,
      transport: _buildBatch3Transport(),
      capabilities: widget.batch2bLab
          ? Batch3CapabilityRegistry.batch2bLab
          : Batch3CapabilityRegistry.batch3ProviderDefaults,
      realtimeClient: widget.batch2bLab ? _realtimeClient : null,
      createRealtimeTicket: _session!.createScopedRealtimeTicket,
      pushPlatform: _pushPlatformAdapter,
      verifySessionAndWorkspace: (workspaceId) =>
          coordinator.verifyBatch3SessionAndWorkspace(workspaceId: workspaceId),
      hasActiveMembership: coordinator.hasActiveWorkspaceAcrossPages,
      switchWorkspace: coordinator.selectWorkspaceAcrossPages,
      onProfileApplied: (displayTimezone, revision) =>
          coordinator.updateLocalProfilePreference(
            displayTimezone: displayTimezone,
            preferencesRevision: revision,
          ),
      onOpenRuleEditor: onOpenRules,
      initialPushTap: pendingPushTap,
      initialPushRejectedToInbox: rejectedPushTap,
      onConsumedInitialPushTap: onConsumedPushTap,
      onClose: close,
    );
  }

  /// Dựng hub Batch 3 gắn chặt với bearer trong `AppSessionRepository` và state hiện hành.
  /// Input
  /// Param: state — trạng thái phiên full hiện tại.
  /// Param: close — callback quay lại màn tóm tắt workspace.
  /// Output: `Batch3HostScope` cô lập theo `state.generation`.
  Widget _batch3Builder(AppSessionState state, VoidCallback close) =>
      Batch3HostScope(
        key: ValueKey('batch3:${state.generation}'),
        sessionState: state,
        transport: _buildBatch3Transport(),
        capabilities: widget.batch2bLab
            ? Batch3CapabilityRegistry.batch2bLab
            : Batch3CapabilityRegistry.batch3ProviderDefaults,
        realtimeClient: widget.batch2bLab ? _realtimeClient : null,
        createRealtimeTicket: _session!.createScopedRealtimeTicket,
        pushPlatform: _pushPlatformAdapter,
        onClose: close,
      );

  /// Mở luồng RuleDraft owner-only theo đúng account và workspace đã được admission, gắn `RuleParityController`.
  /// Input
  /// Param: state — trạng thái phiên đầy đủ đã chọn workspace.
  /// Param: close — callback quay lại màn tóm tắt workspace.
  /// Output: `_ScopedRulesParityHost` gắn chặt `state.generation`.
  Widget _rulesBuilder(AppSessionState state, VoidCallback close) {
    final session = _session!;
    final uri = _configuredUri!;
    final createClient = _configuredClientFactory!;
    final workspace = state.selectedWorkspace!;
    return _ScopedRulesParityHost(
      key: ValueKey('rules:${state.generation}'),
      sessionState: state,
      transport: _session!.requestWorkspace,
      batch3Transport: (request, {isCurrent}) => session.executeBatch3Request(
        (token, req, {isCurrent}) => HttpBatch3Client(
          baseUri: uri,
          tokenProvider: () => token,
          createClient: createClient,
        ).send(req, isCurrent: isCurrent),
        request,
        isCurrent: isCurrent,
      ),
      isWorkspaceAdmin: workspace.role == 'ADMIN',
      realtimeClient: widget.batch2bLab ? _realtimeClient : null,
      createRealtimeTicket: session.createScopedRealtimeTicket,
      onClose: close,
    );
  }

  /// Hiển thị App thật hoặc blocking config page; host chịu dispose/drain coordinator khi bị gỡ.
  /// Input
  /// Param: context — theme/constraints của root, không auth authority.
  @override
  Widget build(BuildContext context) {
    final coordinator = _coordinator;
    if (coordinator != null) {
      return AppAuthApplication(
        coordinator: coordinator,
        workspaceBuilder: _workspaceBuilder,
        batch3Builder: _batch3Builder,
        batch3HostBuilder: _batch3HostBuilder,
        pushPlatform: _pushPlatformAdapter,
        rulesBuilder: _rulesBuilder,
      );
    }
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: nexaAuthTheme(Brightness.light),
      darkTheme: nexaAuthTheme(Brightness.dark),
      home: const AuthStatusScreen(
        key: ValueKey('app-configuration'),
        title: 'Ứng dụng chưa sẵn sàng',
        description: 'Chưa thể kết nối máy chủ. Liên hệ quản trị viên để cấu hình ứng dụng.',
        error: true,
      ),
    );
  }
}

/// Host gắn vòng đời `RuleParityController` cho `WorkspaceRulesFlow` theo đúng `state.generation`.
final class _ScopedRulesParityHost extends StatefulWidget {
  /// Khởi tạo host điều phối `RuleParityController` và `WorkspaceRulesFlow` theo scope hiện hành.
  const _ScopedRulesParityHost({
    super.key,
    required this.sessionState,
    required this.transport,
    required this.batch3Transport,
    required this.isWorkspaceAdmin,
    required this.realtimeClient,
    required this.createRealtimeTicket,
    required this.onClose,
  });

  final AppSessionState sessionState;
  final WorkspaceTransport transport;
  final Batch3Transport batch3Transport;
  final AppDeviceRealtimeClient? realtimeClient;
  final Future<RealtimeTicketResponse> Function(String) createRealtimeTicket;
  final bool isWorkspaceAdmin;
  final VoidCallback onClose;

  /// Tạo state giữ `RuleParityController` gắn theo `sessionGeneration` và `contextGeneration`.
  @override
  State<_ScopedRulesParityHost> createState() => _ScopedRulesParityHostState();
}

final class _ScopedRulesParityHostState extends State<_ScopedRulesParityHost> {
  late final RuleParityController _parityController;

  /// Khởi tạo `RuleParityController` và gắn `SecureAmbiguousIntentStore` cho RunNow an toàn.
  @override
  void initState() {
    super.initState();
    final profile = widget.sessionState.profile!;
    final workspace = widget.sessionState.selectedWorkspace!;
    _parityController = RuleParityController(
      repository: HttpRuleParityRepository(
        transport: widget.batch3Transport,
        capabilities: widget.realtimeClient == null
            ? const Batch3CapabilityRegistry()
            : Batch3CapabilityRegistry.batch2bLab,
      ),
      accountId: profile.userId,
      workspaceId: workspace.id,
      sessionGeneration: widget.sessionState.sessionGeneration,
      contextGeneration: widget.sessionState.contextGeneration,
      intentTracker: AmbiguousIntentTracker(
        store: const SecureAmbiguousIntentStore(),
      ),
    );
  }

  /// Đồng bộ lại scope của `RuleParityController` nếu `sessionState` đổi mà widget được tái sử dụng.
  @override
  void didUpdateWidget(_ScopedRulesParityHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    final profile = widget.sessionState.profile;
    final workspace = widget.sessionState.selectedWorkspace;
    if (profile != null && workspace != null) {
      _parityController.updateScope(
        accountId: profile.userId,
        workspaceId: workspace.id,
        sessionGeneration: widget.sessionState.sessionGeneration,
        contextGeneration: widget.sessionState.contextGeneration,
      );
    }
  }

  /// Giải phóng `RuleParityController` khi thoát luồng Rule.
  @override
  void dispose() {
    _parityController.dispose();
    super.dispose();
  }

  /// Dựng `WorkspaceRulesFlow` kèm cấu hình Admin và `RuleParityController`.
  @override
  Widget build(BuildContext context) {
    final profile = widget.sessionState.profile!;
    final workspace = widget.sessionState.selectedWorkspace!;
    final child = WorkspaceRulesFlow(
      transport: widget.transport,
      accountId: profile.userId,
      workspaceId: workspace.id,
      workspaceName: workspace.name,
      displayTimezone: profile.displayTimezone,
      isWorkspaceAdmin: widget.isWorkspaceAdmin,
      parityController: _parityController,
      onClose: widget.onClose,
    );
    final client = widget.realtimeClient;
    if (client == null) return child;
    return PrivateRealtimeScope(
      workspaceId: workspace.id,
      contextGeneration: widget.sessionState.contextGeneration,
      client: client,
      createTicket: widget.createRealtimeTicket,
      changes: _parityController,
      resources: _parityController.executionRealtimeResources,
      refresh: _parityController.refreshHistory,
      clearAccess: _parityController.clearHistoryAccess,
      child: child,
    );
  }
}
