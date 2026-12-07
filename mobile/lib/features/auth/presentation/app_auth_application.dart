import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/validation/uuid_validation.dart';
import '../../../ui/nexa_auth_theme.dart';
import '../../devices/presentation/device_detail_screen.dart';
import '../../notifications/data/notification_models.dart';
import '../../push/data/push_platform_adapter.dart';
import '../../workspaces/presentation/workspace_create_form.dart';
import '../../workspaces/presentation/workspace_selection_screen.dart';
import '../../workspaces/presentation/workspace_selection_state.dart';
import '../data/app_auth_failure.dart';
import '../data/app_session_state.dart';
import 'app_auth_coordinator.dart';
import 'login_screen.dart';
import 'login_view_state.dart';
import 'password_change_screen.dart';
import 'password_change_state.dart';

/// Host nghiệp vụ sở hữu coordinator suốt lifetime, không dùng preview hoặc route làm quyền.
class AppAuthApplication extends StatefulWidget {
  /// Nhận coordinator do composition tạo đúng một lần.
  /// Input
  /// Param: coordinator — chủ presentation lifetime, không bearer/password.
  /// Param: onOpenDashboards — callback tùy chọn mở luồng dashboard khi workspace đã xác minh.
  /// Param: workspaceBuilder — dựng luồng dashboard trong workspace hiện hành.
  /// Param: batch3Builder — dựng cài đặt, hộp thư và push trong phiên đã xác minh.
  /// Param: batch3HostBuilder — dựng `Batch3HostScope` đầy đủ hỗ trợ cold/warm deep link, global profile và switch workspace.
  /// Param: pushPlatform — cổng lắng nghe thông báo chạm từ nền tảng Android ngay cả trước khi đăng nhập.
  /// Param: rulesBuilder — callback tùy chọn dựng trình soạn thảo RuleDraft (FEAT-TN-023-G).
  const AppAuthApplication({
    super.key,
    required this.coordinator,
    this.onOpenDashboards,
    this.workspaceBuilder,
    this.batch3Builder,
    this.batch3HostBuilder,
    this.pushPlatform,
    this.rulesBuilder,
  });
  final AppAuthCoordinator coordinator;
  final void Function(BuildContext context, AppSessionState session)?
  onOpenDashboards;
  final Widget Function(AppSessionState session, VoidCallback close)?
  workspaceBuilder;
  final Widget Function(AppSessionState state, VoidCallback close)?
  batch3Builder;
  final Widget Function(
    AppSessionState state,
    Map<Object?, Object?>? pendingPushTap,
    bool rejectedPushTap,
    VoidCallback onConsumedPushTap,
    VoidCallback? onOpenRules,
    VoidCallback close,
  )?
  batch3HostBuilder;
  final PushPlatformMessagingPort? pushPlatform;
  final Widget Function(AppSessionState session, VoidCallback close)?
  rulesBuilder;

  /// Output: host lifecycle/theming, không tái tạo repository khi rebuild.
  @override
  State<AppAuthApplication> createState() => _AppAuthApplicationState();
}

/// Định danh duy nhất của panel đang mở trong workspace đã xác minh.
enum _WorkspacePanel { dashboards, rules, batch3 }

class _AppAuthApplicationState extends State<AppAuthApplication>
    with WidgetsBindingObserver {
  int? _workspaceCreateEpoch;
  ThemeMode _themeMode = ThemeMode.system;
  ({int epoch, _WorkspacePanel target})? _workspacePanel;
  ({String account, String workspace, _WorkspacePanel target})? _resumeSubflow;
  int? _globalBatch3SessionGen;
  ({String account, int sessionGen})? _resumeBatch3;
  bool _isBackgrounded = false;
  bool _isResumingAuth = false;
  String? _wasAuthenticatedUserId;
  Map<Object?, Object?>? _pendingPushTapData;
  bool _pendingPushRejectedToInbox = false;
  StreamSubscription<Map<Object?, Object?>>? _pushTapSubscription;

  /// Đóng panel về summary mà không giữ route chứa dữ liệu workspace.
  void _closeWorkspacePanel() {
    setState(() {
      _workspacePanel = null;
      _resumeSubflow = null;
    });
  }

  /// Đóng giao diện Batch 3 hub toàn cục để quay lại picker/summary hiện hành.
  void _closeBatch3Host() {
    setState(() {
      _globalBatch3SessionGen = null;
      _resumeBatch3 = null;
      _workspacePanel = null;
    });
  }

  /// Xóa hint tap push khỏi RAM ngay sau khi `Batch3HostScope` đã tiếp nhận (không gọi `setState` đồng bộ trong build).
  void _clearConsumedPushTap() {
    _pendingPushTapData = null;
    _pendingPushRejectedToInbox = false;
  }

  /// Output: một coordinator duy nhất được composition truyền vào lifetime hiện tại.
  AppAuthCoordinator get _coordinator => widget.coordinator;

  /// Đọc lifecycle đã có trước bootstrap để mount trong background không mở protected state.
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _coordinator.addListener(_onCoordinatorChanged);
    _pushTapSubscription = widget.pushPlatform?.notificationTaps.listen(
      _handleIncomingPushTap,
    );
    if (widget.pushPlatform != null) {
      unawaited(_consumeColdStartPushTap());
    }
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      _isBackgrounded = true;
      _coordinator.suspend();
    } else {
      unawaited(_coordinator.initialize());
    }
  }

  /// Đọc một lần payload push cold-start từ lớp nền tảng Android khi ứng dụng vừa khởi động (`FEAT-TN-047`).
  Future<void> _consumeColdStartPushTap() async {
    final port = widget.pushPlatform;
    if (port == null || !mounted) return;
    final raw = await port.consumePendingNotificationTap();
    if (!mounted || raw == null) return;
    _handleIncomingPushTap(raw);
  }

  /// Kiểm tra hợp lệ payload push trước khi giữ tối đa 1 hint trong RAM hoặc fallback an toàn về hộp thư.
  /// Input
  /// Param: raw — map data thô nhận từ Android/FCM Intent hoặc tap warm-start.
  void _handleIncomingPushTap(Map<Object?, Object?> raw) {
    if (!mounted) return;
    final state = _coordinator.session;
    final page = _coordinator.page;
    final epoch = _coordinator.generation;
    // Nếu Batch3HostScope đang mount và nhận stream trực tiếp thì không giữ trùng thêm ở host.
    if (_shouldRenderBatch3Host(state, page, epoch)) {
      return;
    }
    final hint = PushNotificationDataHint.tryParseFcmDataMap(raw);
    setState(() {
      if (hint == null) {
        _pendingPushTapData = null;
        _pendingPushRejectedToInbox = true;
      } else {
        // Chỉ giữ 4 trường định danh đã lọc allowlist trong RAM, không giữ text hay URL.
        _pendingPushTapData = <Object?, Object?>{
          'schemaVersion': hint.schemaVersion,
          'notificationId': hint.notificationId,
          'workspaceId': hint.workspaceId,
          'routeType': hint.routeType.wireValue,
        };
        _pendingPushRejectedToInbox = false;
      }
      if (widget.batch3HostBuilder != null &&
          !_isBackgrounded &&
          !_isResumingAuth &&
          state.phase == AppSessionPhase.full &&
          state.profile != null &&
          (page == AppAuthPage.workspaces || page == AppAuthPage.summary)) {
        _globalBatch3SessionGen = state.sessionGeneration;
        _workspacePanel = null;
      }
    });
  }

  /// Đồng bộ trạng thái phiên và tự động mở Batch 3 sau khi hoàn tất đăng nhập từ cold-start tap.
  void _onCoordinatorChanged() {
    final state = _coordinator.session;
    final page = _coordinator.page;
    final profile = state.profile;
    if (state.phase == AppSessionPhase.full && profile != null) {
      _wasAuthenticatedUserId = profile.userId;
      if ((_pendingPushTapData != null || _pendingPushRejectedToInbox) &&
          widget.batch3HostBuilder != null &&
          !_isBackgrounded &&
          !_isResumingAuth &&
          (page == AppAuthPage.workspaces || page == AppAuthPage.summary)) {
        _globalBatch3SessionGen = state.sessionGeneration;
        _workspacePanel = null;
      }
    } else if (_wasAuthenticatedUserId != null &&
        (page == AppAuthPage.login ||
            state.phase == AppSessionPhase.signedOut ||
            _coordinator.logoutPending)) {
      // Logout hoặc mất phiên sau khi đã từng đăng nhập: xóa sạch hint push pending và trạng thái Batch 3 cũ.
      _pendingPushTapData = null;
      _pendingPushRejectedToInbox = false;
      _globalBatch3SessionGen = null;
      _resumeBatch3 = null;
      _wasAuthenticatedUserId = null;
    } else if (page == AppAuthPage.login) {
      _globalBatch3SessionGen = null;
      _resumeBatch3 = null;
    }
  }

  /// Không cho thay repository qua rebuild để bypass unknown/quarantine của lifetime cũ.
  /// Input
  /// Param: oldWidget — coordinator host trước update, phải cùng instance hiện tại.
  @override
  void didUpdateWidget(AppAuthApplication oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.coordinator, _coordinator))
      throw StateError('AUTH_LIFETIME_CHANGED');
  }

  /// Native Future vẫn drain trong coordinator sau khi widget bị gỡ, không tự logout stable session.
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _coordinator.removeListener(_onCoordinatorChanged);
    unawaited(_pushTapSubscription?.cancel());
    _coordinator.dispose();
    super.dispose();
  }

  /// Mọi non-resumed khóa ngay; foreground luôn recheck server trước trả nội dung.
  /// Input
  /// Param: state — event lifecycle từ Flutter binding, không metadata xác thực.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _isBackgrounded = false;
      unawaited(_resumeWorkspace());
    } else {
      _isBackgrounded = true;
      final session = _coordinator.session;
      final panel = _workspacePanel;
      if (_globalBatch3SessionGen != null &&
          _globalBatch3SessionGen == session.sessionGeneration &&
          session.profile != null) {
        _resumeBatch3 = (
          account: session.profile!.userId,
          sessionGen: session.sessionGeneration,
        );
        _globalBatch3SessionGen = null;
      } else if (panel != null &&
          panel.epoch == _coordinator.generation &&
          panel.target != _WorkspacePanel.batch3 &&
          session.profile != null &&
          session.selectedWorkspace != null) {
        _resumeSubflow = (
          account: session.profile!.userId,
          workspace: session.selectedWorkspace!.id,
          target: panel.target,
        );
      }
      _coordinator.suspend();
    }
  }

  /// Recheck phiên và workspace trước khi mở lại luồng dashboard, rule hoặc Batch 3 khi quay lại foreground.
  Future<void> _resumeWorkspace() async {
    final previous = _resumeSubflow;
    final previousBatch3 = _resumeBatch3;
    _isResumingAuth = true;
    await _coordinator.resume();
    _isResumingAuth = false;
    if (!mounted ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    if (previousBatch3 != null && _resumeBatch3 == previousBatch3) {
      _resumeBatch3 = null;
      final currentSession = _coordinator.session;
      final currentPage = _coordinator.page;
      if (currentSession.phase == AppSessionPhase.full &&
          currentSession.profile?.userId == previousBatch3.account &&
          currentSession.sessionGeneration == previousBatch3.sessionGen &&
          (currentPage == AppAuthPage.workspaces ||
              currentPage == AppAuthPage.summary)) {
        setState(() {
          _globalBatch3SessionGen = previousBatch3.sessionGen;
          _workspacePanel = null;
        });
        return;
      }
    }
    if (previous == null || _resumeSubflow != previous) return;
    _resumeSubflow = null;
    if (_coordinator.session.profile?.userId != previous.account ||
        _coordinator.page != AppAuthPage.workspaces)
      return;
    await _coordinator.recheckDashboardWorkspace(
      previous.workspace,
      accountId: previous.account,
    );
    if (!mounted ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
        _coordinator.page != AppAuthPage.summary ||
        _coordinator.session.profile?.userId != previous.account ||
        _coordinator.session.selectedWorkspace?.id != previous.workspace)
      return;
    setState(() {
      _workspacePanel = (
        epoch: _coordinator.generation,
        target: previous.target,
      );
    });
  }

  /// Kiểm tra an toàn xem có được phép giữ `Batch3HostScope` đang mở (kể cả trong lúc chuyển workspace A->B) hay không.
  /// Input
  /// Param: state — snapshot phiên hiện hành.
  /// Param: page — route hiện tại do coordinator quyết định.
  /// Param: epoch — generation giao diện hiện tại.
  /// Output: true khi hợp lệ để render `Batch3HostScope`.
  bool _shouldRenderBatch3Host(
    AppSessionState state,
    AppAuthPage page,
    int epoch,
  ) {
    if (widget.batch3HostBuilder == null) return false;
    if (_globalBatch3SessionGen != state.sessionGeneration) return false;
    if (_isBackgrounded || _isResumingAuth) return false;
    if (_coordinator.logoutPending || _coordinator.retryAfterSeconds > 0) {
      return false;
    }
    if (_workspaceCreateEpoch == epoch) return false;
    if (state.profile == null) return false;
    if (page == AppAuthPage.workspaces || page == AppAuthPage.summary) {
      return true;
    }
    // Giữ scope sống qua pha checking tạm thời khi deep link đổi workspace A -> B trên cùng phiên.
    return page == AppAuthPage.loading &&
        state.phase == AppSessionPhase.checking &&
        state.failure == null;
  }

  /// Đổi sáng/tối trong RAM theo Nexa, không thay session hoặc giữ cấu hình account.
  void _toggleTheme() => setState(
    /// Dùng brightness platform chỉ làm mặc định thị giác; không đọc biến môi trường hệ thống.
    () {
      final dark =
          _themeMode == ThemeMode.dark ||
          (_themeMode == ThemeMode.system &&
              WidgetsBinding.instance.platformDispatcher.platformBrightness ==
                  Brightness.dark);
      _themeMode = dark ? ThemeMode.light : ThemeMode.dark;
    },
  );

  /// Dựng theme dùng chung với home/login; ListenableBuilder chỉ render current snapshot.
  /// Input
  /// Param: context — root widget context, không account authority.
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Nexa IoT',
    debugShowCheckedModeBanner: false,
    theme: nexaAuthTheme(Brightness.light),
    darkTheme: nexaAuthTheme(Brightness.dark),
    themeMode: _themeMode,
    home: ListenableBuilder(listenable: _coordinator, builder: _buildPage),
  );

  /// Chụp epoch vào callback tại render; không lấy epoch mới khi event của frame cũ thực thi.
  /// Input
  /// Param: context — theme/semantics của route hiện tại.
  /// Param: child — child cố định của ListenableBuilder không dùng ở host động này.
  /// Output: một màn duy nhất, không giữ protected widgets trong animation hoặc history.
  Widget _buildPage(BuildContext context, Widget? child) {
    final epoch = _coordinator.generation;
    final page = _coordinator.page;
    final state = _coordinator.session;
    if (_workspaceCreateEpoch == epoch &&
        _coordinator.canCreateWorkspace(epoch)) {
      return WorkspaceCreateForm(
        key: ValueKey('workspace-create:$epoch'),
        onCancel: _closeWorkspaceCreate,

        /// Đóng form trước POST để lifecycle/logout không giữ bản nháp cũ.
        onSubmit: (name, description, timezone) {
          _closeWorkspaceCreate();
          return _coordinator.createWorkspace(
            name,
            description,
            timezone,
            expectedGeneration: epoch,
          );
        },
      );
    }
    if (_shouldRenderBatch3Host(state, page, epoch)) {
      final VoidCallback? onOpenRules =
          widget.rulesBuilder != null && state.selectedWorkspace != null
          ? () {
              setState(() {
                _globalBatch3SessionGen = null;
                _resumeBatch3 = null;
                _workspacePanel = (
                  epoch: _coordinator.generation,
                  target: _WorkspacePanel.rules,
                );
              });
            }
          : null;
      return PopScope<Object?>(
        canPop: false,
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop) _closeBatch3Host();
        },
        child: widget.batch3HostBuilder!(
          state,
          _pendingPushTapData,
          _pendingPushRejectedToInbox,
          _clearConsumedPushTap,
          onOpenRules,
          _closeBatch3Host,
        ),
      );
    }
    final panel = _workspacePanel;
    if (page == AppAuthPage.summary && panel != null && panel.epoch == epoch) {
      final builder = switch (panel.target) {
        _WorkspacePanel.dashboards => widget.workspaceBuilder,
        _WorkspacePanel.rules => widget.rulesBuilder,
        _WorkspacePanel.batch3 => widget.batch3Builder,
      };
      if (builder != null) return builder(state, _closeWorkspacePanel);
    }
    // Phân nhánh recovery của thao tác đăng xuất từ trạng thái pending của coordinator để giữ ngữ cảnh qua recover/resume và outbox khôi phục.
    final logoutRequested = _coordinator.logoutPending;
    final canReturn =
        page == AppAuthPage.summary ||
        page == AppAuthPage.deviceDetail ||
        (page == AppAuthPage.password && state.phase == AppSessionPhase.full);
    final seconds = _coordinator.retryAfterSeconds;
    final key = ValueKey('${page.name}:$epoch');
    final Future<void> Function() recover =
        /// Đối soát riêng, không replay input hoặc nhận epoch mới cho callback cũ.
        () => _coordinator.recover(expectedGeneration: epoch);
    final Future<void> Function() logout =
        /// Repository tự kiểm known token/server proof và native delete ACK.
        () => _coordinator.logout(expectedGeneration: epoch);
    final Future<void> Function() refresh =
        /// Back/refresh luôn tải lại server, không mở selection cache.
        () => _coordinator.refreshWorkspaces(expectedGeneration: epoch);
    final VoidCallback back =
        /// Native/visible back: từ deviceDetail về summary; từ summary/full password về danh sách workspace.
        () {
          if (page == AppAuthPage.deviceDetail) {
            _coordinator.closeDeviceDetail(expectedGeneration: epoch);
          } else {
            unawaited(refresh());
          }
        };
    Widget screen;
    if (seconds > 0) {
      screen = AuthStatusScreen(
        key: const ValueKey('app-cooldown'),
        title: 'Thử lại sau $seconds giây',
        description: 'Đã có nhiều yêu cầu. Hãy chờ rồi chủ động thử lại.',
        waiting: true,
        onToggleTheme: _toggleTheme,
        actions: [
          if (_coordinator.canLogout)
            _action('cooldown-logout', 'Đăng xuất', logout),
        ],
      );
    } else {
      screen = switch (page) {
        AppAuthPage.loading => AuthStatusScreen(
          key: const ValueKey('app-loading'),
          title: 'Đang xác minh phiên',
          description: 'Vui lòng chờ trong giây lát.',
          loading: true,
          onToggleTheme: _toggleTheme,
        ),
        AppAuthPage.login => LoginScreen(
          key: key,
          state: _loginState(),
          onSubmit:
              /// Input
              /// Param: email — input gốc từ form, backend chuẩn hóa.
              /// Param: password — secret một lần, không lưu ở host.
              (email, password) => _coordinator.login(
                email,
                password,
                expectedGeneration: epoch,
              ),
          onRecover: recover,
          onToggleTheme: _toggleTheme,
        ),
        AppAuthPage.password => PasswordChangeScreen(
          key: key,
          state: _passwordState(),
          onSubmit:
              /// Input
              /// Param: currentPassword — secret cũ, không trim/replay.
              /// Param: newPassword — secret mới do shared policy kiểm ở form/server.
              (currentPassword, newPassword) => _coordinator.changePassword(
                currentPassword,
                newPassword,
                expectedGeneration: epoch,
              ),
          onRecover: recover,
          onLeave: logout,
          onBack: canReturn ? back : null,
          onToggleTheme: _toggleTheme,
        ),
        AppAuthPage.workspaces => WorkspaceSelectionScreen(
          key: key,
          state: _workspaceState(),
          createMessage: _workspaceCreateMessage(),
          onCreate: _coordinator.canCreateWorkspace(epoch)
              /// Chỉ mở form cùng epoch xác nhận rỗng, không giữ route qua logout.
              ? () async {
                  if (_coordinator.canCreateWorkspace(epoch)) {
                    setState(() => _workspaceCreateEpoch = epoch);
                  }
                }
              : null,
          onSelect:
              /// Input
              /// Param: option — row của frame hiện tại, coordinator/repository kiểm lại trước server detail.
              (option) => _coordinator.selectWorkspace(
                option,
                expectedGeneration: epoch,
              ),
          onRefresh: refresh,
          onLoadMore:
              /// Cursor private ở repository, không chuyển vào widget hoặc URL navigation.
              () => _coordinator.loadMore(expectedGeneration: epoch),
          onLogout: _coordinator.canLogout ? logout : null,
          onChangePassword:
              /// Chỉ full mới có route picker, epoch vẫn được kiểm lại lúc bấm.
              () => _coordinator.openPassword(expectedGeneration: epoch),
          onOpenPreferences: widget.batch3HostBuilder != null
              /// Cho phép user chưa có hoặc chưa chọn workspace vào Cài đặt múi giờ cá nhân (`RC-PREF-001`).
              ? () {
                  if (_coordinator.generation != epoch) return;
                  setState(() {
                    _globalBatch3SessionGen = state.sessionGeneration;
                    _workspacePanel = null;
                  });
                }
              : null,
          onToggleTheme: _toggleTheme,
        ),
        AppAuthPage.summary => AuthStatusScreen(
          key: const ValueKey('session-summary'),
          title: 'Đã kết nối workspace',
          description: 'Phiên và quyền truy cập workspace đã được xác minh.',
          onToggleTheme: _toggleTheme,
          details: [
            _buildSessionSummaryCard(
              context,
              email: state.profile!.email,
              workspaceName: _workspaceName(state.selectedWorkspace!.name),
              isAdmin: state.selectedWorkspace!.role == 'ADMIN',
            ),
            const SizedBox(height: 16),
            _DeviceUuidLookupCard(
              key: ValueKey(
                'device-lookup:${state.selectedWorkspace!.id}:${_coordinator.contextGeneration}',
              ),
              onOpenDevice:
                  /// Mở màn chi tiết thiết bị theo UUID trong đúng ngữ cảnh `epoch` hiện tại.
                  /// Input
                  /// Param: deviceId — UUID 36 ký tự người dùng nhập.
                  (deviceId) => _coordinator.openDeviceDetail(
                    deviceId,
                    expectedGeneration: epoch,
                  ),
            ),
          ],
          actions: [
            if (widget.onOpenDashboards != null ||
                widget.workspaceBuilder != null)
              FilledButton(
                key: const ValueKey('session-dashboards'),
                onPressed:
                    /// Chỉ mở khi host cấp capability dashboard và workspace hiện hành đã xác minh.
                    () {
                      if (_coordinator.generation != epoch) return;
                      if (widget.workspaceBuilder != null) {
                        setState(
                          () => _workspacePanel = (
                            epoch: epoch,
                            target: _WorkspacePanel.dashboards,
                          ),
                        );
                      } else {
                        widget.onOpenDashboards!(context, state);
                      }
                    },
                style: FilledButton.styleFrom(
                  minimumSize: const Size(48, 48),
                  shape: const StadiumBorder(),
                ),
                child: const Text('Mở Dashboard'),
              ),
            if (widget.rulesBuilder != null)
              FilledButton.tonal(
                key: const ValueKey('session-rules'),
                onPressed:
                    /// Chỉ mở trình soạn RuleDraft khi ngữ cảnh auth/workspace còn đúng epoch hiện hành.
                    () {
                      if (_coordinator.generation != epoch) return;
                      setState(() {
                        _workspacePanel = (
                          epoch: epoch,
                          target: _WorkspacePanel.rules,
                        );
                      });
                    },
                style: FilledButton.styleFrom(
                  minimumSize: const Size(48, 48),
                  shape: const StadiumBorder(),
                ),
                child: const Text('Quy tắc tự động (Rule Draft)'),
              ),
            for (final option in _switchableWorkspaces(state))
              _action(
                'summary-switch-${option.id}',
                'Chuyển sang ${option.name}',
                () => _coordinator.selectWorkspace(
                  option,
                  expectedGeneration: epoch,
                ),
              ),
            _action('session-back', 'Đổi workspace', refresh),
            if (widget.batch3HostBuilder != null ||
                widget.batch3Builder != null)
              FilledButton.tonal(
                key: const ValueKey('session-batch3'),
                onPressed:
                    /// Chỉ mở cài đặt và hộp thư khi callback còn thuộc phiên hiện hành.
                    () {
                      if (_coordinator.generation != epoch) return;
                      if (widget.batch3HostBuilder != null) {
                        setState(() {
                          _globalBatch3SessionGen = state.sessionGeneration;
                          _workspacePanel = null;
                        });
                      } else {
                        setState(
                          () => _workspacePanel = (
                            epoch: epoch,
                            target: _WorkspacePanel.batch3,
                          ),
                        );
                      }
                    },
                style: FilledButton.styleFrom(
                  minimumSize: const Size(48, 48),
                  shape: const StadiumBorder(),
                ),
                child: const Text('Cài đặt, Hộp thư & Push'),
              ),
            OutlinedButton(
              key: const ValueKey('session-password'),
              onPressed:
                  /// Mở form riêng; không gửi mutation từ nút navigation.
                  () => _coordinator.openPassword(expectedGeneration: epoch),
              style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
              child: const Text('Đổi mật khẩu'),
            ),
            if (_coordinator.canLogout)
              _action('session-logout', 'Đăng xuất', logout),
          ],
        ),
        AppAuthPage.deviceDetail => DeviceDetailScreen(
          key: ValueKey(
            'device-detail:${state.selectedWorkspace!.id}:${_coordinator.contextGeneration}',
          ),
          state: _coordinator.deviceDetail,
          workspaceName: _workspaceName(state.selectedWorkspace!.name),
          workspaceRoleLabel: state.selectedWorkspace!.role == 'ADMIN'
              ? 'Quản trị viên'
              : 'Thành viên',
          workspaceOperational: state.selectedWorkspace!.isOperational,
          switchableWorkspaces: _switchableWorkspaces(state),
          onBack:
              /// Đóng màn thiết bị và ngắt socket WS nhưng vẫn giữ workspace đang chọn.
              () => _coordinator.closeDeviceDetail(expectedGeneration: epoch),
          onRefresh:
              /// Tải lại snapshot thiết bị từ server cho đúng ngữ cảnh hiện hành.
              () => _coordinator.openDeviceDetail(
                _coordinator.deviceDetail.deviceId ?? '',
                expectedGeneration: epoch,
                bypassCache: true,
              ),
          onReconnectRealtime:
              /// Kết nối lại kênh realtime bằng ticket mới cho đúng `contextGeneration`.
              () => _coordinator.reconnectDeviceRealtime(
                expectedGeneration: epoch,
              ),
          onSwitchWorkspace:
              /// Chuyển trực tiếp sang workspace khác, tăng `contextGeneration` và hủy cache cũ.
              (option) => _coordinator.selectWorkspace(
                option,
                expectedGeneration: epoch,
              ),
          onChangeWorkspace: refresh,
          onLogout: _coordinator.canLogout ? logout : null,
          onToggleTheme: _toggleTheme,
        ),
        AppAuthPage.recovery => AuthStatusScreen(
          key: const ValueKey('app-recovery'),
          title: state.phase == AppSessionPhase.storageFailure
              ? (logoutRequested
                    ? 'Chưa thể hoàn tất đăng xuất'
                    : 'Chưa thể bảo vệ phiên')
              : state.phase == AppSessionPhase.offline
              ? (logoutRequested
                    ? 'Không có kết nối khi đăng xuất'
                    : 'Không có kết nối')
              : (logoutRequested
                    ? 'Cần xác minh đăng xuất'
                    : 'Cần xác minh trạng thái'),
          description: state.phase == AppSessionPhase.storageFailure
              ? (logoutRequested
                    ? 'Chưa xác nhận kết quả đăng xuất vì chưa thể ghi hoặc dọn phiên an toàn trên thiết bị. Kiểm tra đăng xuất trước khi tiếp tục.'
                    : 'Chưa thể đọc hoặc dọn phiên an toàn trên thiết bị. Kiểm tra trạng thái trước khi tiếp tục.')
              : state.phase == AppSessionPhase.offline
              ? (logoutRequested
                    ? 'Chưa xác nhận kết quả đăng xuất do mất kết nối. Kiểm tra kết nối rồi chủ động kiểm tra lại trạng thái đăng xuất.'
                    : 'Kiểm tra kết nối rồi chủ động kiểm tra lại trạng thái phiên.')
              : (logoutRequested
                    ? 'Chưa xác nhận kết quả đăng xuất. Kiểm tra đăng xuất hoặc thực hiện đăng xuất phiên hiện tại trước khi tiếp tục.'
                    : 'Chưa xác nhận kết quả yêu cầu. Kiểm tra trạng thái hoặc đăng xuất phiên hiện tại trước khi tiếp tục.'),
          error: state.phase == AppSessionPhase.storageFailure,
          waiting: state.phase != AppSessionPhase.storageFailure,
          onToggleTheme: _toggleTheme,
          actions: [
            _action(
              'app-recover',
              logoutRequested ? 'Kiểm tra đăng xuất' : 'Kiểm tra trạng thái',
              recover,
            ),
            if (_coordinator.canLogout)
              _action('recovery-logout', 'Đăng xuất', logout),
          ],
        ),
      };
    }
    return PopScope<Object?>(
      canPop:
          !canReturn &&
          page != AppAuthPage.loading &&
          page != AppAuthPage.recovery,
      onPopInvokedWithResult:
          /// Input
          /// Param: didPop — Navigator đã xử lý pop, không phát thêm action khi true.
          /// Param: result — kết quả route không dùng làm authority hoặc credential.
          (didPop, result) {
            if (!didPop && canReturn) back();
          },
      child: screen,
    );
  }

  /// Map chỉ lỗi login; failure của operation khác không biến thành credential rejection.
  /// Output: copy cố định của form,429 được countdown card xử lý riêng.
  LoginViewState _loginState() {
    if (_coordinator.intent != AppAuthIntent.login) return LoginViewState.ready;
    return switch (_coordinator.session.failure?.kind) {
      AppAuthFailureKind.invalidCredentials ||
      AppAuthFailureKind.validation => LoginViewState.rejected,
      AppAuthFailureKind.networkUnavailable =>
        LoginViewState.networkUnavailable,
      AppAuthFailureKind.permissionDenied => LoginViewState.permissionDenied,
      AppAuthFailureKind.conflict => LoginViewState.conflict,
      _ => LoginViewState.ready,
    };
  }

  /// Known password errors giữ đúng scope; unknown đã route recovery bởi repository.
  /// Output: phase có recover riêng khi chưa được phép gửi mutation mới.
  PasswordChangeState _passwordState() {
    if (_coordinator.intent != AppAuthIntent.password)
      return PasswordChangeState.ready;
    return switch (_coordinator.session.failure?.kind) {
      AppAuthFailureKind.invalidCredentials ||
      AppAuthFailureKind.validation => PasswordChangeState.rejected,
      AppAuthFailureKind.networkUnavailable =>
        PasswordChangeState.networkUnavailable,
      AppAuthFailureKind.permissionDenied =>
        PasswordChangeState.permissionDenied,
      AppAuthFailureKind.conflict => PasswordChangeState.conflict,
      AppAuthFailureKind.unavailable => PasswordChangeState.serviceUnavailable,
      _ => PasswordChangeState.ready,
    };
  }

  /// DTO đã validate trở thành plain presentation rows; error không bị giả thành confirmed empty.
  /// Output: immutable snapshot chỉ có label/id/revision, không bearer/cursor.
  WorkspaceSelectionState _workspaceState() {
    final state = _coordinator.session;
    final canRetryCreate =
        _coordinator.intent == AppAuthIntent.createWorkspace &&
        _coordinator.canCreateWorkspace(_coordinator.generation);
    final phase = switch (state.failure?.kind) {
      _ when canRetryCreate => WorkspaceSelectionPhase.ready,
      AppAuthFailureKind.permissionDenied ||
      AppAuthFailureKind.resourceNotFound =>
        WorkspaceSelectionPhase.permissionDenied,
      AppAuthFailureKind.conflict ||
      AppAuthFailureKind.cursorInvalid => WorkspaceSelectionPhase.stale,
      null =>
        state.workspacesLoaded
            ? WorkspaceSelectionPhase.ready
            : WorkspaceSelectionPhase.loading,
      _ => WorkspaceSelectionPhase.error,
    };
    return WorkspaceSelectionState(
      phase: phase,
      options: [
        for (final item in state.workspaces)
          WorkspaceOption(
            id: item.id,
            name: _workspaceName(item.name),
            role: item.role == 'ADMIN'
                ? WorkspaceRole.admin
                : WorkspaceRole.user,
            revision: item.revision,
            status: WorkspaceStatus.active,
          ),
      ],
      hasMore: state.nextWorkspaceCursor != null,
    );
  }

  /// Xóa bản nháp khỏi màn auth khi hủy hoặc trước khi gửi intent.
  void _closeWorkspaceCreate() => setState(() => _workspaceCreateEpoch = null);

  /// Output: chỉ thông báo an toàn của create, không hiển thị payload lỗi server.
  String? _workspaceCreateMessage() {
    if (_coordinator.intent != AppAuthIntent.createWorkspace) return null;
    return switch (_coordinator.session.failure?.kind) {
      null => null,
      AppAuthFailureKind.validation => 'Dữ liệu tạo workspace không hợp lệ. Kiểm tra tên, mô tả và múi giờ IANA.',
      AppAuthFailureKind.workspaceCreateQuota =>
        'Bạn đã đạt giới hạn số workspace được tạo.',
      AppAuthFailureKind.workspaceCreateConflict =>
        'Yêu cầu tạo bị xung đột. Hãy tải lại danh sách để kiểm tra.',
      AppAuthFailureKind.resourceNotFound =>
        'Không còn quyền đọc kết quả. Hãy tải lại danh sách.',
      AppAuthFailureKind.permissionDenied || AppAuthFailureKind.conflict =>
        'Không thể tạo workspace với phiên hiện tại.',
      _ => 'Chưa xác định kết quả tạo. Hãy tải lại danh sách hoặc thử lại với đúng dữ liệu đã nhập.',
    };
  }

  /// Lấy danh sách workspace ACTIVE khác workspace hiện hành để chuyển nhanh trên UI.
  /// Input
  /// Param: state — snapshot phiên chứa danh sách summary đã tải từ `GET /workspaces`.
  /// Output: danh sách `WorkspaceOption` khác workspace đang chọn.
  List<WorkspaceOption> _switchableWorkspaces(AppSessionState state) {
    final currentId = state.selectedWorkspace?.id.toLowerCase();
    return [
      for (final item in state.workspaces)
        if (item.id.toLowerCase() != currentId && item.status == 'ACTIVE')
          WorkspaceOption(
            id: item.id,
            name: _workspaceName(item.name),
            role: item.role == 'ADMIN'
                ? WorkspaceRole.admin
                : WorkspaceRole.user,
            revision: item.revision,
            status: WorkspaceStatus.active,
          ),
    ];
  }

  /// Tên trống từ schema tương thích cần fallback plain text, không sửa identity hoặc dữ liệu server.
  /// Input
  /// Param: name — tên untrusted đã là string, không HTML.
  /// Output: giữ nguyên tên có nội dung, fallback khi chỉ whitespace.
  String _workspaceName(String name) =>
      name.trim().isEmpty ? 'Workspace chưa đặt tên' : name;

  /// Dựng bảng thông tin phiên đã kết nối đồng bộ với .auth-session-summary trên Web.
  /// Input
  /// Param: context — theme hiện tại để đọc token bề mặt và chữ.
  /// Param: email — địa chỉ tài khoản đã xác thực từ profile.
  /// Param: workspaceName — tên workspace đã chuẩn hóa fallback.
  /// Param: isAdmin — true nếu vai trò trong workspace là ADMIN.
  /// Output: thẻ tóm tắt phiên giữ nguyên các Text node đơn lẻ phục vụ kiểm thử E2E/widget.
  Widget _buildSessionSummaryCard(
    BuildContext context, {
    required String email,
    required String workspaceName,
    required bool isAdmin,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final tokens = NexaAuthTokens.of(context);
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: tokens.surfaceAlt.withValues(alpha: .88),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: tokens.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ExcludeSemantics(
                child: Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: colors.primaryContainer,
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Icon(
                    Icons.workspaces_outlined,
                    size: 20,
                    color: colors.onPrimaryContainer,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'WORKSPACE ĐANG KẾT NỐI',
                      style: TextStyle(
                        color: colors.onSurfaceVariant,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 1.0,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(workspaceName, style: theme.textTheme.titleLarge),
                  ],
                ),
              ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 14),
            child: Divider(height: 1, color: tokens.line),
          ),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 12,
            runSpacing: 8,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ExcludeSemantics(
                    child: Icon(
                      Icons.person_outline_rounded,
                      size: 18,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      email,
                      style: TextStyle(
                        color: colors.onSurface,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: isAdmin ? colors.primaryContainer : colors.surface,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: isAdmin
                        ? colors.primary.withValues(alpha: .32)
                        : tokens.line,
                  ),
                ),
                child: Text(
                  isAdmin ? 'Quản trị viên' : 'Thành viên',
                  style: TextStyle(
                    color: isAdmin
                        ? colors.onPrimaryContainer
                        : colors.onSurfaceVariant,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// Action native48dp; callback đã capture đúng epoch tại nơi gọi.
  /// Input
  /// Param: key — key ổn định để kiểm interaction, không identity account.
  /// Param: label — nhãn tiếng Việt cố định.
  /// Param: operation — intent chủ động riêng, không password retry.
  Widget _action(String key, String label, Future<void> Function() operation) =>
      OutlinedButton(
        key: ValueKey(key),
        onPressed:
            /// Future được coordinator giữ ownership; widget không queue hoặc giữ credential.
            () => unawaited(operation()),
        style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48)),
        child: Text(label),
      );
}

/// Thẻ nhập UUID thiết bị tại workspace đang kết nối để mở `GET /api/v1/devices/{id}`.
class _DeviceUuidLookupCard extends StatefulWidget {
  /// Nhận callback mở thiết bị gắn với đúng epoch hiện tại của coordinator.
  /// Input
  /// Param: onOpenDevice — hành động điều hướng sang màn chi tiết thiết bị theo UUID.
  const _DeviceUuidLookupCard({super.key, required this.onOpenDevice});

  final Future<void> Function(String deviceId) onOpenDevice;

  /// Output: state quản lý `TextEditingController` và thông báo lỗi định dạng UUID tại chỗ.
  @override
  State<_DeviceUuidLookupCard> createState() => _DeviceUuidLookupCardState();
}

class _DeviceUuidLookupCardState extends State<_DeviceUuidLookupCard> {
  final _controller = TextEditingController();
  String? _validationError;

  /// Giải phóng controller khi đổi workspace hoặc rời màn hình.
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// Kiểm tra định dạng UUID 36 ký tự tại client trước khi gọi API `GET /api/v1/devices/{id}`.
  void _submit() {
    final trimmed = _controller.text.trim();
    if (trimmed.length != 36 || !isUuid(trimmed)) {
      setState(
        /// Hiển thị lỗi cục bộ và không gửi HTTP request với UUID sai định dạng.
        () {
          _validationError =
              'UUID thiết bị phải đúng định dạng 36 ký tự (8-4-4-4-12).';
        },
      );
      return;
    }
    setState(
      /// Xóa lỗi cũ trước khi giao quyền mở chi tiết thiết bị cho coordinator.
      () {
        _validationError = null;
      },
    );
    unawaited(widget.onOpenDevice(trimmed));
  }

  /// Dựng ô nhập UUID và nút mở chi tiết đạt chuẩn vùng chạm 48dp.
  /// Input
  /// Param: context — theme hiện tại.
  /// Output: thẻ tra cứu thiết bị gắn chặt ngữ cảnh workspace hiện hành.
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final tokens = NexaAuthTokens.of(context);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: tokens.surfaceAlt.withValues(alpha: .88),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: tokens.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Mở chi tiết thiết bị theo UUID',
            style: Theme.of(context).textTheme.titleMedium
                ?.copyWith(fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          Text(
            'Nhập UUID thiết bị thuộc workspace đang kết nối (Quản trị viên hoặc chủ sở hữu được gán).',
            style: TextStyle(color: colors.onSurfaceVariant, fontSize: 13),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey('device-uuid-input'),
            controller: _controller,
            textInputAction: TextInputAction.done,
            onSubmitted:
                /// Cho phép mở thiết bị ngay bằng phím xác nhận trên bàn phím.
                /// Input
                /// Param: _ — giá trị nhập, hàm tự đọc controller đã trim.
                (_) => _submit(),
            decoration: InputDecoration(
              labelText: 'Device UUID',
              hintText: '00000000-0000-4000-8000-000000000006',
              errorText: _validationError,
              prefixIcon: const Icon(Icons.memory_rounded),
            ),
          ),
          const SizedBox(height: 12),
          FilledButton(
            key: const ValueKey('device-open'),
            onPressed: _submit,
            style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
            child: const Text('Xem chi tiết thiết bị'),
          ),
        ],
      ),
    );
  }
}

/// Shell nghiệp vụ cho bootstrap/recovery/summary/config; cuộn cả header để chữ lớn không che control.
class AuthStatusScreen extends StatelessWidget {
  /// Nhận copy an toàn và actions đã admission; không nhận exception/payload/token.
  /// Input
  /// Param: title — tiêu đề có semantics heading.
  /// Param: description — hướng xử lý rõ ràng cho trạng thái.
  /// Param: loading — progress chờ server/ACK, không giả thành success.
  /// Param: waiting — màu amber cho unknown/cooldown.
  /// Param: error — error surface+ink cùng token login.
  /// Param: details — thông tin scalar đã được repository admission.
  /// Param: actions — controls có label và target48dp.
  /// Param: onToggleTheme — đổi thị giác ở host, null khi startup chưa có host.
  const AuthStatusScreen({
    super.key,
    required this.title,
    required this.description,
    this.loading = false,
    this.waiting = false,
    this.error = false,
    this.details = const [],
    this.actions = const [],
    this.onToggleTheme,
  });
  final String title;
  final String description;
  final bool loading;
  final bool waiting;
  final bool error;
  final List<Widget> details;
  final List<Widget> actions;
  final VoidCallback? onToggleTheme;

  /// Dựng card max640dp trên nền aurora Nexa, dùng safe scroll thay fixed-height hero, hỗ trợ200%text/ngang.
  /// Input
  /// Param: context — theme hiện tại và tùy chọn giảm chuyển động.
  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final badgeBackground = error
        ? colors.errorContainer
        : waiting
        ? colors.tertiaryContainer
        : colors.primaryContainer;
    final badgeForeground = error
        ? colors.onErrorContainer
        : waiting
        ? colors.onTertiaryContainer
        : colors.onPrimaryContainer;
    final topAccent = error
        ? colors.error
        : waiting
        ? colors.tertiary
        : null;
    final titleColor = error
        ? colors.onErrorContainer
        : waiting
        ? colors.onTertiaryContainer
        : colors.onSurface;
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
          body: SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 640),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          const Expanded(child: NexaBrand()),
                          if (onToggleTheme != null)
                            NexaThemeToggleButton(onPressed: onToggleTheme!),
                        ],
                      ),
                      const SizedBox(height: 24),
                      NexaSurfaceCard(
                        accentColor: topAccent,
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                if (loading &&
                                    !MediaQuery.disableAnimationsOf(context))
                                  Container(
                                    width: 48,
                                    height: 48,
                                    padding: const EdgeInsets.all(12),
                                    decoration: BoxDecoration(
                                      color: badgeBackground,
                                      borderRadius: BorderRadius.circular(14),
                                    ),
                                    child: const CircularProgressIndicator(
                                      strokeWidth: 2.6,
                                      semanticsLabel: 'Đang xác minh phiên',
                                    ),
                                  )
                                else
                                  ExcludeSemantics(
                                    child: Container(
                                      width: 48,
                                      height: 48,
                                      decoration: BoxDecoration(
                                        color: badgeBackground,
                                        borderRadius: BorderRadius.circular(14),
                                      ),
                                      child: Icon(
                                        error
                                            ? Icons.error_outline_rounded
                                            : waiting
                                            ? Icons.schedule_rounded
                                            : loading
                                            ? Icons.hourglass_empty_rounded
                                            : Icons.verified_user_outlined,
                                        color: badgeForeground,
                                        size: 24,
                                      ),
                                    ),
                                  ),
                                const SizedBox(width: 14),
                                const Expanded(child: NexaEyebrow()),
                              ],
                            ),
                            const SizedBox(height: 18),
                            if (error || waiting)
                              Semantics(
                                header: true,
                                liveRegion: !loading,
                                child: Text(
                                  title,
                                  style: Theme.of(context)
                                      .textTheme
                                      .headlineMedium
                                      ?.copyWith(color: titleColor),
                                ),
                              )
                            else
                              NexaGradientHeading(
                                text: title,
                                liveRegion: !loading,
                                style: Theme.of(context)
                                    .textTheme
                                    .headlineMedium,
                              ),
                            const SizedBox(height: 10),
                            Text(
                              description,
                              style: TextStyle(
                                color: colors.onSurfaceVariant,
                                fontSize: 16,
                                height: 1.5,
                              ),
                            ),
                            if (details.isNotEmpty) ...[
                              const SizedBox(height: 20),
                              ...details,
                            ],
                            for (final action in actions) ...[
                              const SizedBox(height: 14),
                              action,
                            ],
                          ],
                        ),
                      ),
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
}
