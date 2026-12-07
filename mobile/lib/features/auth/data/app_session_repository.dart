import 'dart:async';
import 'dart:math';

import '../../../core/validation/uuid_validation.dart';
import '../../batch3/data/batch3_http_transport.dart';
import '../../devices/data/device_detail_snapshot.dart';
import '../../devices/data/device_realtime_client.dart';
import '../../devices/presentation/device_detail_state.dart';
import '../../workspaces/data/available_workspace_page.dart';
import '../../workspaces/data/workspace_access_detail.dart';
import '../../workspaces/data/workspace_create_intent_store.dart';
import 'app_auth_api.dart';
import 'app_auth_failure.dart';
import 'app_login_response.dart';
import 'app_session_state.dart';
import 'full_session_profile.dart';
import 'session_token_store.dart';
import 'workspace_transport.dart';

/// Sở hữu một store suốt app lifetime; chỉ admission sau ACK và server, không cache password.
final class AppSessionRepository {
  /// Nhận dependency đã có để kiểm transition bằng fake, không thêm package hoặc lưu password.
  /// Input
  /// Param: api — transport Android thuộc origin cố định.
  /// Param: tokenStore — own auth key, một repository sở hữu suốt app lifetime.
  /// Param: now — giờ UTC kiểm expiry DTO; mặc định clock hệ thống, test có thể điều khiển.
  /// Param: retryTimerFactory — bộ lập lịch retry; production dùng Timer, test có thể cấp clock giả.
  /// Param: workspaceApi — capability thật chỉ khi composition đã nối; không tự mock thành công.
  /// Param: passwordApi — capability password riêng để limited không có workspace API mặc định.
  /// Param: deviceApi — capability đọc chi tiết thiết bị và xin ticket realtime theo workspace.
  /// Param: realtimeClient — client WebSocket dùng chung TLS factory cho kênh realtime.
  AppSessionRepository({
    required AppAuthApi api,
    required SessionTokenStore tokenStore,
    DateTime Function()? now,
    Timer Function(Duration, void Function())? retryTimerFactory,
    AppWorkspaceApi? workspaceApi,
    AppPasswordApi? passwordApi,
    AppDeviceApi? deviceApi,
    AppDeviceRealtimeClient? realtimeClient,
  }) : _api = api,
       _store = tokenStore,
       _now = now ?? DateTime.now,
       _retryTimerFactory = retryTimerFactory ?? _createLogoutRetryTimer,
       _workspaceApi = workspaceApi,
       _passwordApi = passwordApi,
       _deviceApi = deviceApi,
       _realtimeClient = realtimeClient;

  final AppAuthApi _api;
  final SessionTokenStore _store;
  final DateTime Function() _now;
  final Timer Function(Duration, void Function()) _retryTimerFactory;
  final AppWorkspaceApi? _workspaceApi;
  final AppPasswordApi? _passwordApi;
  final AppDeviceApi? _deviceApi;
  final AppDeviceRealtimeClient? _realtimeClient;
  final _events = StreamController<AppSessionState>.broadcast();
  final _deviceEvents = StreamController<DeviceDetailState>.broadcast();
  AppSessionState _state = AppSessionState(
    phase: AppSessionPhase.checking,
    generation: 0,
  );
  DeviceDetailState _deviceState = const DeviceDetailState.idle();
  int _generation = 0;
  int _sessionGeneration = 0;
  int _contextGeneration = 0;
  int _deviceRequestCounter = 0;
  int _realtimeAttemptCounter = 0;
  int _deviceOpSequence = 0;
  int? _displayedDetailAuthorizedSequence;
  int _presenceInvalidationVersion = 0;
  bool _presenceRefetchInFlight = false;
  int? _activePresenceRefetchAttemptId;
  int _presenceBackoffAttempts = 0;
  bool _presenceBackoffExhausted = false;
  static const Duration _deviceCacheTtl = Duration(minutes: 15);
  static const int _maxDeviceCacheEntries = 32;
  static const int _maxPresenceRefetchRounds = 3;
  static const int _maxPresenceBackoffAttempts = 3;

  final _monotonicClock = Stopwatch()..start();
  final _deviceCache = <String, _CachedDeviceEntry>{};
  final _deniedWorkspaceMinSequence = <String, int>{};
  final _deniedDeviceMinSequence = <String, int>{};
  Timer? _deviceCacheExpiryTimer;
  Timer? _presenceRetryTimer;
  AppRealtimeHandle? _realtimeHandle;
  StreamSubscription<AppRealtimeSocketEvent>? _realtimeSubscription;
  String? _token;
  (String, String)? _identity;
  String? _orphanToken;
  bool _quarantined = false;
  bool _suspended = false;
  bool _disposed = false;
  bool _logoutPending = false;
  bool _logoutServerResolved = false;
  bool _passwordPending = false;
  int? _pendingPasswordChangeSessionGeneration;
  int? _terminalRevokedSessionGeneration;
  DateTime? _sessionExpiresAt;
  Timer? _logoutRetryTimer;
  final _workspaceCursors = <String>{};
  int _workspacePageCount = 0;
  int? _requestedResumeGeneration;
  Future<void>? _active;
  Future<void>? _resumeFuture;
  Future<void>? _disposeFuture;

  /// Output: trạng thái hiện tại không chứa bearer.
  AppSessionState get state => _state;

  /// Chỉ gửi REST từ phiên full và workspace đã được chọn qua server.
  /// Input
  /// Param: workspaceId — scope của màn hình đã mở.
  /// Param: request — tác vụ Batch 1 đã được adapter tạo.
  /// Output: phản hồi của đúng generation; bearer không rời data layer.
  Future<WorkspaceResponse> requestWorkspace(
    String workspaceId,
    WorkspaceRequest request,
  ) async {
    final snapshot = _state;
    final api = _api;
    if (api is! HttpAppAuthApi ||
        !_canUseCapabilities ||
        snapshot.phase != AppSessionPhase.full ||
        snapshot.selectedWorkspace?.id.toLowerCase() !=
            workspaceId.toLowerCase()) {
      throw const WorkspaceFailure('CONTEXT_CHANGED');
    }
    try {
      final response = await api.requestWorkspace(
        _token!,
        workspaceId,
        request,

        /// Chặn request chưa gửi nếu auth hoặc workspace đổi trong lúc mở socket.
        isCurrent: () => identical(snapshot, _state) && _canUseCapabilities,
      );
      if (!identical(snapshot, _state) || !_canUseCapabilities) {
        throw const WorkspaceFailure('CONTEXT_CHANGED');
      }
      return response;
    } on WorkspaceFailure catch (failure) {
      if (!identical(snapshot, _state) || !_canUseCapabilities) {
        throw const WorkspaceFailure('CONTEXT_CHANGED');
      }
      if (failure.status == 401 || failure.code == 'PASSWORD_CHANGE_REQUIRED') {
        // Khóa scope cũ trước khi bất kỳ request song song nào được render.
        final generation = ++_generation;
        await _workspaceFailure(
          generation,
          AppAuthFailure(switch (failure.code) {
            'PASSWORD_CHANGE_REQUIRED' =>
              AppAuthFailureKind.passwordChangeRequired,
            _ => AppAuthFailureKind.sessionExpired,
          }),
          snapshot.profile,
        );
      }
      rethrow;
    }
  }

  /// Cấp ticket WebSocket một lần cho đúng workspace đang chọn mà không để lộ bearer ra khỏi repository.
  /// Input
  /// Param: workspaceId — UUID workspace đang hoạt động.
  /// Output: `RealtimeTicketResponse` chứa ticket 64 hex dùng cho frame TEXT đầu tiên.
  /// Errors: `WorkspaceFailure('CONTEXT_CHANGED')` khi ngữ cảnh đổi hoặc `AppAuthFailure` khi phiên lỗi.
  Future<RealtimeTicketResponse> createScopedRealtimeTicket(
    String workspaceId,
  ) async {
    final snapshot = _state;
    final api = _deviceApi;
    final token = _token;
    if (api == null ||
        token == null ||
        !_canUseCapabilities ||
        snapshot.phase != AppSessionPhase.full ||
        snapshot.selectedWorkspace?.id.toLowerCase() !=
            workspaceId.toLowerCase()) {
      throw const WorkspaceFailure('CONTEXT_CHANGED');
    }
    try {
      final ticket = await api.createRealtimeTicket(token, workspaceId);
      if (!identical(snapshot, _state) || !_canUseCapabilities) {
        throw const WorkspaceFailure('CONTEXT_CHANGED');
      }
      return ticket;
    } on AppAuthFailure catch (failure) {
      if (!identical(snapshot, _state) || !_canUseCapabilities) {
        throw const WorkspaceFailure('CONTEXT_CHANGED');
      }
      if (failure.kind == AppAuthFailureKind.sessionExpired ||
          failure.kind == AppAuthFailureKind.passwordChangeRequired) {
        final generation = ++_generation;
        await _workspaceFailure(generation, failure, snapshot.profile);
      }
      rethrow;
    }
  }

  /// Output: stream thay đổi; consumer luôn đối chiếu generation với state hiện tại.
  Stream<AppSessionState> get changes => _events.stream.where(
    /// Loại event xếp hàng trước suspend/dispose hoặc state mới; tránh giao profile stale cho UI.
    /// Input
    /// Param: snapshot — event bất biến đã được enqueue, không nhất thiết còn hiện hành.
    /// Output: chỉ snapshot hiện tại được chuyển tiếp tới từng subscriber.
    (snapshot) => !_disposed && identical(snapshot, _state),
  );

  /// Output: snapshot chi tiết thiết bị hiện tại gắn với `contextGeneration` đang hoạt động.
  DeviceDetailState get deviceState => _deviceState;

  /// Output: stream cập nhật chi tiết thiết bị đã lọc stale `contextGeneration`.
  Stream<DeviceDetailState> get deviceChanges => _deviceEvents.stream.where(
    /// Chỉ phát tiếp snapshot thiết bị khớp trạng thái hiện hành để chặn callback cũ.
    /// Input
    /// Param: snapshot — bản ghi trạng thái chi tiết thiết bị vừa phát sinh.
    /// Output: true khi repository chưa dispose và snapshot là bản mới nhất.
    (snapshot) => !_disposed && identical(snapshot, _deviceState),
  );

  /// Output: thế hệ phiên đăng nhập hiện hành (tăng khi login/logout/expire).
  int get sessionGeneration => _sessionGeneration;

  /// Output: thế hệ ngữ cảnh workspace hiện hành (tăng trước mọi chuyển/xóa workspace).
  int get contextGeneration => _contextGeneration;

  /// Output: true khi intent đang giữ ownership; không queue password cho thao tác trùng.
  bool get busy => _active != null || _resumeFuture != null;

  /// Output: true khi repository đang giữ intent đăng xuất chờ hoàn tất trên máy chủ hoặc thiết bị.
  bool get logoutPending => _logoutPending;

  /// Output: chỉ cho phát logout khi private token/lifecycle/intent cho phép; không chứng minh server đã revoke.
  bool get canLogout =>
      _canStart &&
      (!_quarantined || _logoutPending || _passwordPending) &&
      _token != null;

  /// Chỉ signedOut được gửi login mới sau clear ACK.
  /// Input
  /// Param: email — input nguyên bản gửi API, identity được đối chiếu sau response.
  /// Param: password — chỉ dùng cho một API call, không cache/replay.
  Future<void> login(String email, String password) {
    if (!_canStart ||
        _quarantined ||
        _state.phase != AppSessionPhase.signedOut) {
      return Future<void>.value();
    }
    return _start(
      AppSessionPhase.submitting,

      /// Gắn input với đúng intent, không xếp hàng hoặc tự phát lại credential.
      /// Input
      /// Param: generation — ownership đã giữ trước khi publish submitting.
      (generation) => _login(generation, email, password),
    );
  }

  /// Đối soát outbox trước token active; chỉ hỏi profile khi không còn revoke intent.
  Future<void> restore() {
    if (!_canStart) return Future<void>.value();
    return _start(
      AppSessionPhase.checking,

      /// Đọc lại intent tồn tại trước khi kiểm session để khởi động retry có giới hạn.
      /// Input
      /// Param: generation — phiên restore hiện hành được phép cập nhật state.
      (generation) => _restore(generation, beginLogoutRetryCycle: true),
    );
  }

  /// Recovery chủ động ưu tiên gửi logout outbox; không phát lại login/password.
  Future<void> recover() {
    if (!_canStart) return Future<void>.value();
    return _start(
      AppSessionPhase.checking,

      /// Đọc outbox trước active session; recovery không mở lại account khi còn revoke intent.
      /// Input
      /// Param: generation — intent recovery chủ động của người dùng.
      (generation) => _restore(
        generation,
        preserveLogoutIntent: false,
        beginLogoutRetryCycle: true,
      ),
    );
  }

  /// Bắt đầu logout bằng secure tombstone trước active delete để restart không admission account cũ.
  Future<void> logout() {
    if (!canLogout) {
      return Future<void>.value();
    }
    return _start(AppSessionPhase.loggingOut, _logout);
  }

  /// Tải list ACTIVE bằng bearer private, khóa protected data khi chờ server và giữ generation.
  /// Input
  /// Param: loadMore — true chỉ khi trang hiện tại có cursor, không auto replay page.
  Future<void> loadWorkspaces({bool loadMore = false}) {
    if (!_canUseCapabilities ||
        _state.phase != AppSessionPhase.full ||
        (loadMore &&
            (!_state.workspacesLoaded || _state.nextWorkspaceCursor == null))) {
      return Future<void>.value();
    }
    final previous = _state;
    final token = _token!;
    if (!loadMore) {
      // Quay lại/tải lại danh sách workspace phải tăng contextGeneration và dọn sạch dữ liệu thiết bị cũ trước teardown.
      _advanceContextAndPurgeDeviceState();
      _workspaceCursors.clear();
      _workspacePageCount = 0;
    }
    return _start(
      AppSessionPhase.checking,

      /// Tích lũy page immutable, không dùng JSON serialization ngược hoặc tự chọn summary.
      /// Input
      /// Param: generation — ownership của list request, stale result không được publish.
      (generation) async {
        try {
          if (_workspaceApi == null || _workspacePageCount >= 100)
            throw _protocolFailure;
          final page = await _workspaceApi.listWorkspaces(
            token,
            cursor: loadMore ? previous.nextWorkspaceCursor : null,
          );
          if (!_isCurrent(generation) ||
              _pendingPasswordChangeSessionGeneration == _sessionGeneration) {
            return;
          }
          final items = <AvailableWorkspaceSummary>[
            if (loadMore) ...previous.workspaces,
            ...page.items,
          ];
          final identities = <String>{};
          for (final item in items) {
            if (!identities.add(item.id.toLowerCase())) throw _protocolFailure;
          }
          // Memory/page budget là UI resource bound, không giả đây là quota server hoặc end-of-list.
          if (items.length > 1000 ||
              (page.nextCursor != null &&
                  !_workspaceCursors.add(page.nextCursor!)))
            throw _protocolFailure;
          _workspacePageCount++;
          _publish(
            generation,
            AppSessionPhase.full,
            profile: previous.profile,
            workspaces: items,
            nextWorkspaceCursor: page.nextCursor,
            workspacesLoaded: true,
          );
        } on AppAuthFailure catch (failure) {
          await _workspaceFailure(generation, failure, previous.profile);
        }
      },
    );
  }

  /// Output: chỉ phiên full với danh sách cuối đã xác nhận rỗng mới được tạo.
  bool get canCreateWorkspace =>
      _api is AppWorkspaceCreateApi &&
      _workspaceApi != null &&
      _canUseCapabilities &&
      _terminalRevokedSessionGeneration != _sessionGeneration &&
      _state.phase == AppSessionPhase.full &&
      _state.profile != null &&
      _state.selectedWorkspace == null &&
      _state.workspacesLoaded &&
      _state.workspaces.isEmpty &&
      _state.nextWorkspaceCursor == null;

  /// Gửi create của account hiện hành, không dùng kết quả POST làm quyền chọn.
  /// Input
  /// Param: name — tên workspace mới.
  /// Param: description — mô tả tùy chọn.
  /// Param: timezone — IANA timezone do người dùng gửi, server xác thực.
  /// Output: ID receipt của đúng intent để đối chiếu qua GET, hoặc null.
  Future<String?> createWorkspace(
    String name,
    String description,
    String timezone,
  ) async {
    final api = _api;
    if (api is! AppWorkspaceCreateApi || !canCreateWorkspace) return null;
    final profile = _state.profile!;
    final token = _token!;
    final sessionEpoch = _sessionGeneration;
    final contextEpoch = _contextGeneration;
    final body = <String, Object?>{
      'name': name,
      if (description.isNotEmpty) 'description': description,
      'defaultTimezone': timezone,
    };
    const intents = WorkspaceCreateIntentStore();
    String? createdId;
    await _start(
      AppSessionPhase.checking,

      /// Giữ ownership xuyên suốt storage ACK và POST; không gửi lại tự động.
      (generation) async {
        /// Kiểm lifecycle và các fence của phiên trước send hoặc ingest.
        bool isCurrent() =>
            _isCurrent(generation) &&
            sessionEpoch == _sessionGeneration &&
            contextEpoch == _contextGeneration &&
            _terminalRevokedSessionGeneration != sessionEpoch &&
            !_logoutPending &&
            !_passwordPending &&
            !_quarantined &&
            _pendingPasswordChangeSessionGeneration != _sessionGeneration;
        try {
          final key = await intents.prepare(profile.userId, body, _now());
          if (!isCurrent()) return;
          final receipt = await (api as AppWorkspaceCreateApi).createWorkspace(
            token,
            body,
            key,
            isCurrent: isCurrent,
          );
          if (!isCurrent()) return;
          if (receipt.creatorId.toLowerCase() != profile.userId.toLowerCase() ||
              !receipt.isOperational ||
              receipt.role != 'ADMIN') {
            throw const AppAuthFailure(
              AppAuthFailureKind.protocol,
              outcomeUnknown: true,
            );
          }
          await intents.clear(profile.userId);
          if (!isCurrent()) return;
          createdId = receipt.id;
          _publish(generation, AppSessionPhase.full, profile: profile);
        } on AppAuthFailure catch (failure) {
          if (!_isCurrent(generation) ||
              _terminalRevokedSessionGeneration == sessionEpoch)
            return;
          if (!isCurrent() ||
              failure.kind == AppAuthFailureKind.sessionExpired ||
              failure.kind == AppAuthFailureKind.passwordChangeRequired ||
              failure.kind == AppAuthFailureKind.permissionDenied ||
              failure.kind == AppAuthFailureKind.conflict) {
            await _workspaceFailure(generation, failure, profile);
            return;
          }
          var feedback = failure;
          if (failure.kind == AppAuthFailureKind.validation ||
              failure.kind == AppAuthFailureKind.workspaceCreateQuota) {
            try {
              await intents.clear(profile.userId);
            } catch (_) {
              // Lỗi xóa descriptor không đổi trạng thái xác thực hay cho phép POST mù.
              feedback = const AppAuthFailure(
                AppAuthFailureKind.workspaceCreatePending,
              );
            }
          }
          if (!isCurrent()) return;
          _publish(
            generation,
            AppSessionPhase.full,
            profile: profile,
            workspacesLoaded: true,
            failure: feedback,
          );
        } catch (_) {
          if (!isCurrent()) return;
          // Không gửi lại nếu descriptor lỗi; chỉ cho phép đối soát hoặc thử tay.
          _publish(
            generation,
            AppSessionPhase.full,
            profile: profile,
            workspacesLoaded: true,
            failure: const AppAuthFailure(
              AppAuthFailureKind.workspaceCreatePending,
            ),
          );
        }
      },
    );
    return createdId;
  }

  /// Chỉ recheck lựa chọn thuộc page đã tải; id/role client không thay server membership guard.
  /// Input
  /// Param: id — UUID của summary đã tải, vẫn cần server detail guard.
  Future<void> selectWorkspace(String id) {
    if (!_canUseCapabilities ||
        _state.phase != AppSessionPhase.full ||
        !_state.workspaces.any(
          /// Input
          /// Param: item — summary đã tải, so identity case-insensitive không tự cấp quyền.
          /// Output: true khi id caller thuộc page hiện hành, vẫn cần server detail.
          (item) => item.id.toLowerCase() == id.toLowerCase(),
        ))
      return Future<void>.value();
    final previous = _state;
    final token = _token!;
    // FEAT-TN-067 §8.3: tăng contextGeneration đồng bộ trước teardown, đóng WS cũ và xóa sạch state/cache cũ.
    _advanceContextAndPurgeDeviceState();
    final targetContextGeneration = _contextGeneration;
    final targetSessionGeneration = _sessionGeneration;
    return _start(
      AppSessionPhase.checking,

      /// Chỉ operational detail đúng identity được chuyển tới selected snapshot sau ACK server.
      /// Input
      /// Param: generation — selection intent, bị invalidated ngay khi lifecycle thay đổi.
      (generation) async {
        try {
          if (_workspaceApi == null) throw _protocolFailure;
          final selected = await _workspaceApi.getWorkspace(token, id);
          // Kiểm cả generation thao tác lẫn session/contextGeneration để chặn response A muộn sau A->B->A.
          if (!_isCurrent(generation) ||
              targetContextGeneration != _contextGeneration ||
              targetSessionGeneration != _sessionGeneration ||
              _pendingPasswordChangeSessionGeneration == _sessionGeneration) {
            return;
          }
          if (selected.id.toLowerCase() != id.toLowerCase())
            throw _protocolFailure;
          if (!selected.isOperational)
            throw const AppAuthFailure(AppAuthFailureKind.permissionDenied);
          _publish(
            generation,
            AppSessionPhase.full,
            profile: previous.profile,
            workspaces: previous.workspaces,
            nextWorkspaceCursor: previous.nextWorkspaceCursor,
            workspacesLoaded: previous.workspacesLoaded,
            selectedWorkspace: selected,
          );
        } on AppAuthFailure catch (failure) {
          await _workspaceFailure(generation, failure, previous.profile);
        }
      },
    );
  }

  /// Đọc chi tiết thiết bị theo UUID trong workspace đang chọn và kết nối realtime theo `contextGeneration`.
  /// Input
  /// Param: deviceId — UUID thiết bị cần xem (Admin hoặc User sở hữu).
  /// Param: bypassCache — true khi người dùng chủ động làm mới để luôn gọi server.
  Future<void> openDeviceDetail(
    String deviceId, {
    bool bypassCache = false,
  }) async {
    final workspace = _state.selectedWorkspace;
    final identity = _identity;
    final token = _token;
    if (_disposed ||
        _suspended ||
        _quarantined ||
        _logoutPending ||
        _passwordPending ||
        _pendingPasswordChangeSessionGeneration == _sessionGeneration ||
        token == null ||
        identity == null ||
        _state.phase != AppSessionPhase.full ||
        workspace == null ||
        !workspace.isOperational) {
      return;
    }

    final contextGen = _contextGeneration;
    final sessionGen = _sessionGeneration;
    final accountId = identity.$1;
    final requestId = ++_deviceRequestCounter;
    final opSeq = ++_deviceOpSequence;
    _realtimeAttemptCounter++;
    _cancelPresenceRetryTimer();
    _presenceBackoffAttempts = 0;
    _presenceBackoffExhausted = false;
    _presenceInvalidationVersion = 0;
    _presenceRefetchInFlight = false;
    _activePresenceRefetchAttemptId = null;
    unawaited(_closeRealtimeHandle());

    if (deviceId.length != 36 || !isUuid(deviceId)) {
      _publishDeviceState(
        DeviceDetailState(
          contextGeneration: contextGen,
          workspaceId: workspace.id,
          deviceId: deviceId,
          phase: DeviceDetailPhase.validationError,
        ),
      );
      return;
    }

    final cacheKey = _deviceCacheKey(
      accountId: accountId,
      workspace: workspace,
      deviceId: deviceId,
    );
    // PR29-008: Dọn mọi DTO đã quá hạn TTL 15 phút ngay khi đọc để không tích tụ dữ liệu cũ trong RAM.
    _evictExpiredDeviceCache(_now().toUtc());
    final fallbackEntry = !bypassCache ? _deviceCache[cacheKey] : null;

    if (_deviceApi == null) {
      if (fallbackEntry != null) {
        // Cập nhật thứ tự LRU khi trả bản lưu tạm hợp lệ nhưng vẫn giữ nguyên cachedAt ban đầu.
        _deviceCache.remove(cacheKey);
        _deviceCache[cacheKey] = fallbackEntry;
        _displayedDetailAuthorizedSequence = fallbackEntry.authorizedSequence;
        _publishDeviceState(
          DeviceDetailState(
            contextGeneration: contextGen,
            workspaceId: workspace.id,
            deviceId: deviceId,
            phase: DeviceDetailPhase.ready,
            detail: fallbackEntry.snapshot,
            realtimePhase: RealtimeConnectionPhase.disconnected,
            isCachedSnapshot: true,
          ),
        );
        _scheduleDeviceCacheExpiryForEntry(
          entry: fallbackEntry,
          accountId: accountId,
          sessionGeneration: sessionGen,
          workspaceId: workspace.id,
          contextGeneration: contextGen,
          deviceId: deviceId,
          cacheKey: cacheKey,
        );
        return;
      }
      _publishDeviceState(
        DeviceDetailState(
          contextGeneration: contextGen,
          workspaceId: workspace.id,
          deviceId: deviceId,
          phase: DeviceDetailPhase.unavailable,
        ),
      );
      return;
    }

    _publishDeviceState(
      DeviceDetailState(
        contextGeneration: contextGen,
        workspaceId: workspace.id,
        deviceId: deviceId,
        phase: DeviceDetailPhase.loading,
      ),
    );

    try {
      // PR29-012: Kể cả khi có cache hợp lệ, vẫn phải gọi scoped GET trước khi xác nhận quyền hoặc mở WS realtime.
      final snapshot = await _deviceApi.getDeviceDetail(
        token,
        workspace.id,
        deviceId,
      );
      // FEAT-TN-067 §8.3: nếu contextGeneration/workspace/session đã đổi trong lúc chờ HTTP, hủy kết quả ngay.
      if (!_isDeviceScopeCurrent(
            accountId: accountId,
            sessionGeneration: sessionGen,
            workspaceId: workspace.id,
            contextGeneration: contextGen,
            requestId: requestId,
          ) ||
          opSeq <=
              _latestDenialSequence(
                accountId: accountId,
                workspaceId: workspace.id,
                deviceId: deviceId,
              )) {
        return;
      }
      _putDeviceCacheEntry(
        _deviceCacheKey(
          accountId: accountId,
          workspace: _state.selectedWorkspace!,
          deviceId: deviceId,
        ),
        snapshot,
        authorizedSequence: opSeq,
      );
      _displayedDetailAuthorizedSequence = opSeq;
      _presenceBackoffAttempts = 0;
      _presenceBackoffExhausted = false;
      _publishDeviceState(
        DeviceDetailState(
          contextGeneration: contextGen,
          workspaceId: workspace.id,
          deviceId: deviceId,
          phase: DeviceDetailPhase.ready,
          detail: snapshot,
          realtimePhase: _realtimeClient == null
              ? RealtimeConnectionPhase.disconnected
              : RealtimeConnectionPhase.connecting,
        ),
      );
      if (_realtimeClient != null) {
        await _connectDeviceRealtime(
          accountId: accountId,
          sessionGeneration: sessionGen,
          workspaceId: workspace.id,
          contextGeneration: contextGen,
          deviceId: deviceId,
          token: token,
        );
      }
    } on AppAuthFailure catch (failure) {
      // Khi mất mạng/dịch vụ gián đoạn và chưa bị từ chối quyền, cho phép rơi về bản lưu tạm còn hạn có nhãn rõ ràng.
      if (!bypassCache &&
          (failure.kind == AppAuthFailureKind.networkUnavailable ||
              failure.kind == AppAuthFailureKind.unavailable) &&
          _isDeviceScopeCurrent(
            accountId: accountId,
            sessionGeneration: sessionGen,
            workspaceId: workspace.id,
            contextGeneration: contextGen,
            requestId: requestId,
          ) &&
          _tryPublishCachedOfflineFallback(
            accountId: accountId,
            workspace: _state.selectedWorkspace!,
            contextGeneration: contextGen,
            deviceId: deviceId,
          )) {
        return;
      }
      await _handleDeviceFailure(
        failure: failure,
        accountId: accountId,
        sessionGeneration: sessionGen,
        workspaceId: workspace.id,
        contextGeneration: contextGen,
        requestId: requestId,
        deviceId: deviceId,
        opSequence: opSeq,
      );
    } catch (_) {
      if (!_isDeviceScopeCurrent(
        accountId: accountId,
        sessionGeneration: sessionGen,
        workspaceId: workspace.id,
        contextGeneration: contextGen,
        requestId: requestId,
      )) {
        return;
      }
      _publishDeviceState(
        DeviceDetailState(
          contextGeneration: contextGen,
          workspaceId: workspace.id,
          deviceId: deviceId,
          phase: DeviceDetailPhase.protocolError,
        ),
      );
    }
  }

  /// Đóng kết nối WS và quay về màn workspace đã chọn mà không đổi workspace đang hoạt động.
  void closeDeviceDetail() {
    if (_disposed) return;
    _cancelDeviceCacheExpiryTimer();
    _cancelPresenceRetryTimer();
    _presenceBackoffAttempts = 0;
    _presenceBackoffExhausted = false;
    _presenceInvalidationVersion = 0;
    _presenceRefetchInFlight = false;
    _activePresenceRefetchAttemptId = null;
    _deviceRequestCounter++;
    _realtimeAttemptCounter++;
    _closeRealtimeHandle();
    _publishDeviceState(
      DeviceDetailState.idle(contextGeneration: _contextGeneration),
    );
  }

  /// Kiểm chứng lại quyền truy cập thiết bị bằng HTTP GET rồi mới xin ticket WebSocket mới (`FEAT-TN-010 §17`).
  Future<void> reconnectDeviceRealtime() async {
    final workspace = _state.selectedWorkspace;
    final identity = _identity;
    final token = _token;
    final detail = _deviceState.detail;
    final deviceApi = _deviceApi;
    if (_disposed ||
        _suspended ||
        _quarantined ||
        _logoutPending ||
        _passwordPending ||
        _pendingPasswordChangeSessionGeneration == _sessionGeneration ||
        token == null ||
        identity == null ||
        workspace == null ||
        !workspace.isOperational ||
        detail == null ||
        _deviceState.phase != DeviceDetailPhase.ready ||
        _deviceState.contextGeneration != _contextGeneration) {
      return;
    }
    final contextGen = _contextGeneration;
    final sessionGen = _sessionGeneration;
    final accountId = identity.$1;
    final deviceId = detail.id;
    final requestId = ++_deviceRequestCounter;
    final opSeq = ++_deviceOpSequence;
    _realtimeAttemptCounter++;
    _cancelPresenceRetryTimer();
    _presenceBackoffAttempts = 0;
    _presenceBackoffExhausted = false;
    _presenceInvalidationVersion = 0;
    _presenceRefetchInFlight = false;
    _activePresenceRefetchAttemptId = null;
    unawaited(_closeRealtimeHandle());

    if (deviceApi == null) {
      _publishDeviceState(
        _deviceState.copyWithRealtime(
          realtimePhase: RealtimeConnectionPhase.failed,
        ),
      );
      return;
    }

    _publishDeviceState(
      _deviceState.copyWithRealtime(
        realtimePhase: RealtimeConnectionPhase.connecting,
      ),
    );

    try {
      // PR29-007: Không dùng ticket theo workspace với snapshot cũ khi chưa kiểm chứng lại GET /devices/{id}.
      final refreshed = await deviceApi.getDeviceDetail(
        token,
        workspace.id,
        deviceId,
      );
      if (!_isDeviceScopeCurrent(
            accountId: accountId,
            sessionGeneration: sessionGen,
            workspaceId: workspace.id,
            contextGeneration: contextGen,
            requestId: requestId,
          ) ||
          opSeq <=
              _latestDenialSequence(
                accountId: accountId,
                workspaceId: workspace.id,
                deviceId: deviceId,
              )) {
        return;
      }
      final currentWorkspace = _state.selectedWorkspace!;
      _putDeviceCacheEntry(
        _deviceCacheKey(
          accountId: accountId,
          workspace: currentWorkspace,
          deviceId: deviceId,
        ),
        refreshed,
        authorizedSequence: opSeq,
      );
      _displayedDetailAuthorizedSequence = opSeq;
      _presenceBackoffAttempts = 0;
      _presenceBackoffExhausted = false;
      _publishDeviceState(
        DeviceDetailState(
          contextGeneration: contextGen,
          workspaceId: workspace.id,
          deviceId: deviceId,
          phase: DeviceDetailPhase.ready,
          detail: refreshed,
          realtimePhase: _realtimeClient == null
              ? RealtimeConnectionPhase.disconnected
              : RealtimeConnectionPhase.connecting,
          lastPresenceRevision: _deviceState.lastPresenceRevision,
          lastRealtimeEventAt: _deviceState.lastRealtimeEventAt,
        ),
      );
      if (_realtimeClient == null) {
        return;
      }
      await _connectDeviceRealtime(
        accountId: accountId,
        sessionGeneration: sessionGen,
        workspaceId: workspace.id,
        contextGeneration: contextGen,
        deviceId: deviceId,
        token: token,
      );
    } on AppAuthFailure catch (failure) {
      // PR29-012: Dùng chung TTL 15 phút với reopen; chỉ giữ snapshot offline nếu cache còn hạn, quá hạn phải xóa detail.
      if ((failure.kind == AppAuthFailureKind.networkUnavailable ||
              failure.kind == AppAuthFailureKind.unavailable) &&
          _isDeviceScopeCurrent(
            accountId: accountId,
            sessionGeneration: sessionGen,
            workspaceId: workspace.id,
            contextGeneration: contextGen,
            requestId: requestId,
          )) {
        final activeWorkspace = _state.selectedWorkspace;
        if (activeWorkspace != null &&
            _tryPublishCachedOfflineFallback(
              accountId: accountId,
              workspace: activeWorkspace,
              contextGeneration: contextGen,
              deviceId: deviceId,
              lastPresenceRevision: _deviceState.lastPresenceRevision,
              lastRealtimeEventAt: _deviceState.lastRealtimeEventAt,
            )) {
          return;
        }
      }
      await _handleDeviceFailure(
        failure: failure,
        accountId: accountId,
        sessionGeneration: sessionGen,
        workspaceId: workspace.id,
        contextGeneration: contextGen,
        requestId: requestId,
        deviceId: deviceId,
        opSequence: opSeq,
      );
    } catch (_) {
      if (!_isDeviceScopeCurrent(
        accountId: accountId,
        sessionGeneration: sessionGen,
        workspaceId: workspace.id,
        contextGeneration: contextGen,
        requestId: requestId,
      )) {
        return;
      }
      _publishDeviceState(
        DeviceDetailState(
          contextGeneration: contextGen,
          workspaceId: workspace.id,
          deviceId: deviceId,
          phase: DeviceDetailPhase.protocolError,
        ),
      );
    }
  }

  /// Password mutation thuộc đúng session và không persist/replay secret.
  /// Input
  /// Param: currentPassword — secret nguyên bản của intent.
  /// Param: newPassword — secret mới nguyên bản, không tự nâng limited sau ACK.
  Future<void> changePassword(String currentPassword, String newPassword) {
    if (!_canUseCapabilities ||
        (_state.phase != AppSessionPhase.full &&
            _state.phase != AppSessionPhase.limited)) {
      return Future<void>.value();
    }
    final previous = _state;
    final token = _token!;
    return _start(
      AppSessionPhase.checking,

      /// Gắn password với một intent, xử lý effect sau response trước khi kiểm quyền publish còn hiện hành.
      /// Input
      /// Param: generation — chỉ generation này được publish kết quả, cleanup ACK vẫn phải drain khi stale.
      (generation) async {
        if (_passwordApi == null) {
          _publish(
            generation,
            AppSessionPhase.pending,
            failure: _protocolFailure,
          );
          return;
        }
        _passwordPending = true;
        try {
          await _passwordApi.changePassword(
            token,
            currentPassword,
            newPassword,
          );
          _passwordPending = false;
          _logoutPending = false;
          await _clearQuarantine(generation);
        } on AppAuthFailure catch (failure) {
          if (failure.kind == AppAuthFailureKind.sessionExpired) {
            _passwordPending = false;
            _logoutPending = false;
            await _clearQuarantine(generation);
          } else if (failure.outcomeUnknown) {
            _publish(generation, AppSessionPhase.pending, failure: failure);
          } else {
            _passwordPending = false;
            _publish(
              generation,
              previous.phase,
              profile: previous.profile,
              failure: failure,
            );
          }
        } catch (_) {
          // Raw exception không chứng minh POST chưa commit; latch sống qua resume/recover, không giữ lỗi gốc.
          _publish(
            generation,
            AppSessionPhase.pending,
            failure: _protocolFailure,
          );
        }
      },
    );
  }

  /// Output: chỉ stable admitted session mới được mở capability; unknown/lifecycle/busy không được queue.
  bool get _canUseCapabilities =>
      _canStart &&
      !_quarantined &&
      !_logoutPending &&
      !_passwordPending &&
      _pendingPasswordChangeSessionGeneration != _sessionGeneration &&
      _token != null;

  /// Output: chỉ áp transition toàn phiên sang `limited` khi không có logout, password mutation unknown outcome hay quarantine.
  bool get _hasApplicablePendingPasswordChange =>
      !_disposed &&
      !_suspended &&
      _pendingPasswordChangeSessionGeneration != null &&
      _pendingPasswordChangeSessionGeneration == _sessionGeneration &&
      !_logoutPending &&
      !_passwordPending &&
      !_quarantined;

  /// Chuyển lỗi workspace về auth hoặc reload state, xóa stale selection trước mọi route mới.
  /// Input
  /// Param: generation — ownership request, lỗi tới muộn không thay state hiện hành.
  /// Param: failure — typed error đã redaction, không raw server data.
  /// Param: profile — stable account profile trước workspace request, không workspace permission cache.
  Future<void> _workspaceFailure(
    int generation,
    AppAuthFailure failure,
    FullSessionProfile? profile,
  ) async {
    if (!_isCurrent(generation)) return;
    // PR29-010: Thu hồi phiên 401 mang tính terminal luôn thắng cờ `limited` chờ đổi mật khẩu.
    if (failure.kind == AppAuthFailureKind.sessionExpired ||
        failure.kind == AppAuthFailureKind.invalidCredentials) {
      _pendingPasswordChangeSessionGeneration = null;
      await _clearQuarantine(generation);
      return;
    }
    if (_hasApplicablePendingPasswordChange ||
        failure.kind == AppAuthFailureKind.passwordChangeRequired) {
      _pendingPasswordChangeSessionGeneration = null;
      _advanceContextAndPurgeDeviceState();
      _publish(generation, AppSessionPhase.limited);
      return;
    }
    switch (failure.kind) {
      case AppAuthFailureKind.permissionDenied ||
          AppAuthFailureKind.resourceNotFound ||
          AppAuthFailureKind.conflict ||
          AppAuthFailureKind.cursorInvalid ||
          AppAuthFailureKind.validation:
        _publish(
          generation,
          AppSessionPhase.full,
          profile: profile,
          failure: failure,
        );
      case AppAuthFailureKind.networkUnavailable ||
          AppAuthFailureKind.unavailable:
        _publish(generation, AppSessionPhase.offline, failure: failure);
      default:
        _publish(generation, AppSessionPhase.pending, failure: failure);
    }
  }

  /// Khóa UI ngay, hủy timer retry, đóng WS cũ và giữ ownership của I/O cũ tới khi Future drain.
  void suspend() {
    if (_disposed) return;
    _logoutRetryTimer?.cancel();
    _logoutRetryTimer = null;
    _cancelDeviceCacheExpiryTimer();
    _cancelPresenceRetryTimer();
    _suspended = true;
    _generation++;
    _advanceContextAndPurgeDeviceState();
    _state = AppSessionState(
      phase: AppSessionPhase.checking,
      generation: _generation,
      sessionGeneration: _sessionGeneration,
      contextGeneration: _contextGeneration,
    );
    _events.add(_state);
  }

  /// Chờ intent cũ drain rồi recheck server; không chen write mới qua native Future.
  Future<void> resume() {
    if (_disposed) return Future<void>.value();
    if (_suspended) _requestedResumeGeneration = _generation;
    // Caller thứ hai phải chờ cùng ACK dù resume đầu đã bỏ cờ suspended để bắt đầu /me.
    if (_resumeFuture != null) return _resumeFuture!;
    if (!_suspended) return Future<void>.value();
    return _resumeFuture = _resumeAfterDrain();
  }

  /// Hủy timer, chặn publish muộn, đóng WS, drain I/O rồi đóng stream mà không tự xóa stable session.
  Future<void> dispose() {
    if (_disposeFuture != null) return _disposeFuture!;
    _disposed = true;
    _suspended = true;
    _logoutRetryTimer?.cancel();
    _logoutRetryTimer = null;
    _cancelDeviceCacheExpiryTimer();
    _cancelPresenceRetryTimer();
    _generation++;
    _sessionGeneration++;
    _contextGeneration++;
    _deviceRequestCounter++;
    _realtimeAttemptCounter++;
    _displayedDetailAuthorizedSequence = null;
    _presenceBackoffAttempts = 0;
    _presenceBackoffExhausted = false;
    _presenceInvalidationVersion = 0;
    _presenceRefetchInFlight = false;
    _activePresenceRefetchAttemptId = null;
    _deviceCache.clear();
    _deniedWorkspaceMinSequence.clear();
    _deniedDeviceMinSequence.clear();
    _deviceState = DeviceDetailState.idle(
      contextGeneration: _contextGeneration,
    );
    final realtimeClosing = _closeRealtimeHandle();
    _state = AppSessionState(
      phase: AppSessionPhase.checking,
      generation: _generation,
      sessionGeneration: _sessionGeneration,
      contextGeneration: _contextGeneration,
    );
    return _disposeFuture = _closeAfterDrain(realtimeClosing);
  }

  /// Output: không cho intent mới đi qua intent đang chạy hoặc lifecycle lock.
  bool get _canStart => !_disposed && !_suspended && !busy;

  /// Kiểm ownership ở mỗi async boundary, không giả rằng timeout đã hủy Future gốc.
  /// Input
  /// Param: generation — intent sở hữu network/storage hiện tại.
  /// Output: true khi còn được publish/admit hoặc bắt đầu side effect kế tiếp.
  bool _isCurrent(int generation) =>
      !_disposed && !_suspended && generation == _generation;

  /// Giữ busy trước publish để callback/UI trùng không thể mở thêm intent.
  /// Input
  /// Param: phase — loading state không có profile.
  /// Param: operation — một thao tác sở hữu I/O tới khi Future gốc hoàn tất.
  /// Output: hoàn tất intent; lỗi boundary được đổi thành trạng thái an toàn.
  Future<void> _start(
    AppSessionPhase phase,
    Future<void> Function(int) operation,
  ) {
    final completion = Completer<void>();
    _active = completion.future;
    final generation = ++_generation;
    _publish(generation, phase);
    unawaited(_execute(generation, operation, completion));
    return completion.future;
  }

  /// Drain intent và chỉ thả busy sau mọi cleanup, kể cả khi UI đã suspend/dispose.
  /// Input
  /// Param: generation — ownership của intent đã bắt đầu.
  /// Param: operation — network/store workflow không được chạy đồng thời.
  /// Param: completion — ACK process-local cho caller và resume/dispose chờ drain.
  Future<void> _execute(
    int generation,
    Future<void> Function(int) operation,
    Completer<void> completion,
  ) async {
    try {
      await operation(generation);
      // PR29-006/011: Áp transition `limited` bằng đúng một guard thống nhất (bảo toàn pending/quarantine khi unknown).
      if (_isCurrent(generation) && _hasApplicablePendingPasswordChange) {
        _pendingPasswordChangeSessionGeneration = null;
        _advanceContextAndPurgeDeviceState();
        _publish(generation, AppSessionPhase.limited);
      }
    } catch (_) {
      // Exception ngoài typed boundary không được lộ raw detail hoặc mở lại UI.
      _quarantined = true;
      _publish(generation, AppSessionPhase.pending, failure: _protocolFailure);
    } finally {
      _active = null;
      completion.complete();
    }
  }

  /// Login đúng một lần, lưu ACK rồi mới kiểm bootstrap/identity và admission.
  /// Input
  /// Param: generation — intent login, không được chuyển token sang intent khác.
  /// Param: email — gửi nguyên bản; chỉ normalize ASCII để so identity response.
  /// Param: password — credential tạm của lần gọi API, không lưu vào field.
  Future<void> _login(int generation, String email, String password) async {
    if (!await _deleteKey()) {
      _quarantined = true;
      _publish(generation, AppSessionPhase.storageFailure);
      return;
    }
    if (!_isCurrent(generation)) return;
    AppLoginResponse candidate;
    try {
      candidate = await _api.login(email, password);
    } on AppAuthFailure catch (failure) {
      _quarantined = failure.outcomeUnknown;
      _publish(
        generation,
        failure.outcomeUnknown
            ? AppSessionPhase.pending
            : AppSessionPhase.signedOut,
        failure: failure,
      );
      return;
    } catch (_) {
      _quarantined = true;
      _publish(generation, AppSessionPhase.pending, failure: _protocolFailure);
      return;
    }
    if (!_isCurrent(generation)) {
      await _rejectCandidate(generation, candidate.token);
      return;
    }
    if (_normalizedEmail(email) != candidate.email) {
      await _rejectCandidate(
        generation,
        candidate.token,
        failure: _protocolFailure,
      );
      return;
    }
    if (!candidate.expiresAt.isAfter(_now())) {
      await _rejectCandidate(
        generation,
        candidate.token,
        failure: const AppAuthFailure(AppAuthFailureKind.sessionExpired),
      );
      return;
    }
    try {
      await _store.writeSession(
        StoredSessionCredential(
          token: candidate.token,
          expiresAt: candidate.expiresAt,
        ),
      );
    } catch (_) {
      // Write có thể đã lưu trước mất ACK; không đọc token đó để vượt quarantine.
      await _rejectCandidate(generation, candidate.token, storageFailure: true);
      return;
    }
    if (!_isCurrent(generation)) {
      await _rejectCandidate(generation, candidate.token);
      return;
    }
    FullSessionProfile? profile;
    if (!candidate.limited) {
      try {
        profile = await _api.getProfile(candidate.token);
        if (profile.userId != candidate.userId ||
            profile.email != candidate.email) {
          throw _protocolFailure;
        }
      } on AppAuthFailure catch (failure) {
        await _rejectCandidate(generation, candidate.token, failure: failure);
        return;
      } catch (_) {
        await _rejectCandidate(
          generation,
          candidate.token,
          failure: _protocolFailure,
        );
        return;
      }
    }
    // Kiểm fresh sau write/profile ACK; limited không có /me để phát hiện expiry thay client.
    if (!_isCurrent(generation) || !candidate.expiresAt.isAfter(_now())) {
      await _rejectCandidate(
        generation,
        candidate.token,
        failure: const AppAuthFailure(AppAuthFailureKind.sessionExpired),
      );
      return;
    }
    _token = candidate.token;
    _identity = (candidate.userId, candidate.email);
    _sessionExpiresAt = candidate.expiresAt;
    _pendingPasswordChangeSessionGeneration = null;
    _terminalRevokedSessionGeneration = null;
    _sessionGeneration++;
    _advanceContextAndPurgeDeviceState();
    _publish(
      generation,
      candidate.limited ? AppSessionPhase.limited : AppSessionPhase.full,
      profile: profile,
    );
  }

  /// Restore ưu tiên outbox trước active token để restart không mở lại account đang logout.
  /// Input
  /// Param: generation — intent restore hiện hành.
  /// Param: preserveLogoutIntent — lifecycle không thay action recover/retry logout chủ động.
  /// Param: beginLogoutRetryCycle — startup/resume/recovery mở chu kỳ retry bounded mới.
  Future<void> _restore(
    int generation, {
    bool preserveLogoutIntent = true,
    bool beginLogoutRetryCycle = false,
  }) async {
    PendingLogoutIntent? pendingLogout;
    try {
      pendingLogout = await _store.readLogoutIntent();
    } catch (_) {
      _quarantined = true;
      _publish(generation, AppSessionPhase.storageFailure);
      return;
    }
    if (!_isCurrent(generation)) return;
    if (pendingLogout != null) {
      if (_logoutPending && _logoutServerResolved) {
        // Giữ ACK terminal trong cùng tiến trình để recovery chỉ retry xóa outbox, không gọi revoke lần nữa.
        await _completePendingLogout(generation);
        return;
      }
      _logoutServerResolved = false;
      await _processPendingLogout(
        generation,
        pendingLogout,
        beginRetryCycle: beginLogoutRetryCycle,
      );
      return;
    }
    if (_logoutPending && _logoutServerResolved && _token == null) {
      // Terminal server proof đã có; nếu outbox absent sau lost delete ACK thì có thể mở login an toàn.
      _logoutPending = false;
      _logoutServerResolved = false;
      _passwordPending = false;
      _quarantined = false;
      _publish(generation, AppSessionPhase.signedOut);
      return;
    }
    if (_logoutPending && _token != null) {
      // Write ACK của outbox thất bại/không rõ; giữ token private trong RAM để recovery thử ghi lại.
      await _logout(generation);
      return;
    }
    if (_logoutPending) {
      _quarantined = true;
      _publish(generation, AppSessionPhase.pending, failure: _protocolFailure);
      return;
    }
    // PR29-010: Phiên hiện hành đã nhận 401 terminal (kể cả trước/trong suspend khi POST unknown)
    // phải dọn credential trước khi thử `/me` để resume offline không giữ lại phiên đã bị thu hồi.
    if (_terminalRevokedSessionGeneration == _sessionGeneration) {
      await _clearQuarantine(generation);
      return;
    }
    if (_quarantined) {
      await _clearQuarantine(generation);
      return;
    }
    StoredSessionCredential? stored;
    try {
      stored = await _store.readSession();
    } catch (_) {
      _quarantined = true;
      _publish(generation, AppSessionPhase.storageFailure);
      return;
    }
    if (!_isCurrent(generation)) return;
    if (stored == null &&
        (_logoutPending || _passwordPending) &&
        _token != null) {
      // Key biến mất không chứng minh server revoke; giữ token RAM để user retry đúng logout.
      _quarantined = true;
      _publish(generation, AppSessionPhase.storageFailure);
      return;
    }
    if (stored == null) {
      _token = null;
      _identity = null;
      _sessionExpiresAt = null;
      _logoutPending = false;
      _logoutServerResolved = false;
      _publish(generation, AppSessionPhase.signedOut);
      return;
    }
    final token = stored.token;
    final bearerMatch = _storedBearerPattern.firstMatch(token);
    if (bearerMatch == null || bearerMatch.end != token.length) {
      // Adapter cũ có thể nhận token không-whitespace nhưng sai token68; không khóa vào protocol retry vô hạn.
      _quarantined = true;
      _publish(generation, AppSessionPhase.storageFailure);
      return;
    }
    if (_token != null && token != _token) {
      _quarantined = true;
      _publish(generation, AppSessionPhase.pending, failure: _protocolFailure);
      return;
    }
    _token = token;
    _sessionExpiresAt = stored.expiresAt;
    try {
      final profile = await _api.getProfile(token);
      if (!_isCurrent(generation)) return;
      if (_identity != null && _identity != (profile.userId, profile.email)) {
        _quarantined = true;
        _publish(
          generation,
          AppSessionPhase.pending,
          failure: _protocolFailure,
        );
        return;
      }
      _identity = (profile.userId, profile.email);
      if (!_logoutPending &&
          _terminalRevokedSessionGeneration == _sessionGeneration) {
        await _clearQuarantine(generation);
        return;
      }
      if (_passwordPending || (preserveLogoutIntent && _logoutPending)) {
        // /me200 chỉ chứng minh phiên vẫn sống, không hủy ý định logout chưa rõ kết quả.
        _publish(generation, AppSessionPhase.pending);
        return;
      }
      if (_pendingPasswordChangeSessionGeneration == _sessionGeneration) {
        _pendingPasswordChangeSessionGeneration = null;
        _advanceContextAndPurgeDeviceState();
        _publish(generation, AppSessionPhase.limited);
        return;
      }
      _logoutPending = false;
      _publish(generation, AppSessionPhase.full, profile: profile);
    } on AppAuthFailure catch (failure) {
      if (!_isCurrent(generation)) return;
      switch (failure.kind) {
        case AppAuthFailureKind.passwordChangeRequired:
          if (_passwordPending || (preserveLogoutIntent && _logoutPending)) {
            _publish(generation, AppSessionPhase.pending);
          } else {
            _logoutPending = false;
            _publish(generation, AppSessionPhase.limited);
          }
        case AppAuthFailureKind.sessionExpired:
          _logoutPending = false;
          _passwordPending = false;
          await _clearQuarantine(generation);
        case AppAuthFailureKind.networkUnavailable:
          _publish(generation, AppSessionPhase.offline, failure: failure);
        default:
          _publish(generation, AppSessionPhase.pending, failure: failure);
      }
    }
  }

  /// Ghi tombstone trước khi xóa active credential rồi gửi đúng bearer đã chụp.
  /// Input
  /// Param: generation — intent logout hiện hành, dùng để publish trạng thái không secret.
  /// Side effects: khóa capability, xóa token khỏi RAM sau outbox ACK và bắt đầu revoke.
  Future<void> _logout(int generation) async {
    final token = _token!;
    final intent = PendingLogoutIntent(
      intentId: _newLogoutIntentId(),
      sessionToken: token,
      expiresAt: _sessionExpiresAt,
      attemptCount: 0,
      nextAttemptAt: _now().toUtc(),
    );
    _logoutPending = true;
    _logoutServerResolved = false;
    _quarantined = true;
    _logoutRetryTimer?.cancel();
    _logoutRetryTimer = null;
    // Thu hồi ngay sessionGeneration và đóng WS/cache trước khi ghi outbox bền vững để tránh stall hoặc lỗi write làm hở socket.
    _sessionGeneration++;
    _advanceContextAndPurgeDeviceState();
    try {
      await _store.writeLogoutIntent(intent);
    } catch (_) {
      // Chưa có write ACK thì active key không bị xóa; UI vẫn khóa và recovery giữ token RAM.
      _publish(generation, AppSessionPhase.storageFailure);
      return;
    }
    _token = null;
    _identity = null;
    _sessionExpiresAt = null;
    _passwordPending = false;
    if (!await _deleteKey()) {
      _publish(generation, AppSessionPhase.storageFailure);
      return;
    }
    await _processPendingLogout(generation, intent, activeSessionDeleted: true);
  }

  /// Drain outbox; worker chỉ dùng bearer cho logout nhưng server vẫn coi là credential đầy quyền.
  /// Input
  /// Param: generation — generation sở hữu state và retry timer.
  /// Param: intent — outbox được đọc hoặc ghi ACK; luôn nhắm đúng phiên ban đầu.
  /// Param: beginRetryCycle — true khi startup/resume/recovery bắt đầu quota tự động mới.
  /// Param: activeSessionDeleted — true chỉ sau delete ACK trong logout đang chạy.
  Future<void> _processPendingLogout(
    int generation,
    PendingLogoutIntent intent, {
    bool beginRetryCycle = false,
    bool activeSessionDeleted = false,
  }) async {
    _logoutPending = true;
    _logoutServerResolved = false;
    _passwordPending = false;
    _quarantined = true;
    _token = null;
    _identity = null;
    _sessionExpiresAt = null;
    _logoutRetryTimer?.cancel();
    _logoutRetryTimer = null;
    if (!activeSessionDeleted && !await _deleteKey()) {
      _publish(generation, AppSessionPhase.storageFailure);
      return;
    }
    if (beginRetryCycle && intent.attemptCount != 0) {
      intent = _updatedLogoutIntent(intent, attemptCount: 0);
      try {
        await _store.writeLogoutIntent(intent);
      } catch (_) {
        _publish(generation, AppSessionPhase.storageFailure);
        return;
      }
    }
    final now = _now().toUtc();
    if (intent.nextAttemptAt.isAfter(now)) {
      _publish(generation, AppSessionPhase.pending);
      _scheduleLogoutRetry(generation, intent, now);
      return;
    }
    if (intent.attemptCount >= 5) {
      _publish(generation, AppSessionPhase.pending);
      return;
    }
    final attempt = _updatedLogoutIntent(
      intent,
      attemptCount: intent.attemptCount + 1,
      nextAttemptAt: now,
    );
    try {
      // Ghi quota trước network I/O để process death không làm mất dấu lần gửi đã nhận ownership.
      await _store.writeLogoutIntent(attempt);
    } catch (_) {
      _publish(generation, AppSessionPhase.storageFailure);
      return;
    }
    try {
      await _api.logout(attempt.sessionToken);
      await _completePendingLogout(generation);
    } on AppAuthFailure catch (failure) {
      if (failure.kind == AppAuthFailureKind.sessionExpired) {
        // 401 revoke/expired là terminal cho đúng bearer, kể cả khi server đã commit trước timeout.
        await _completePendingLogout(generation);
        return;
      }
      await _recordLogoutFailure(generation, attempt, failure);
    } catch (_) {
      await _recordLogoutFailure(generation, attempt, _protocolFailure);
    }
  }

  /// Ghi lần thử kế tiếp bền vững và chỉ tự lên lịch lỗi có thể hồi phục.
  /// Input
  /// Param: generation — generation được phép nhận state/timer hiện hành.
  /// Param: intent — attempt đã ghi trước request, không chứa account context khác.
  /// Param: failure — mã lỗi đã loại payload, dùng để chọn Retry-After hoặc full jitter.
  Future<void> _recordLogoutFailure(
    int generation,
    PendingLogoutIntent intent,
    AppAuthFailure failure,
  ) async {
    final retryable =
        failure.kind == AppAuthFailureKind.networkUnavailable ||
        failure.kind == AppAuthFailureKind.unavailable ||
        failure.kind == AppAuthFailureKind.rateLimited ||
        failure.outcomeUnknown;
    final delaySeconds = failure.kind == AppAuthFailureKind.rateLimited
        ? failure.retryAfterSeconds
        : null;
    final waitSeconds = delaySeconds ?? _fullJitterSeconds(intent.attemptCount);
    final now = _now().toUtc();
    final scheduled = _updatedLogoutIntent(
      intent,
      nextAttemptAt: now.add(Duration(seconds: waitSeconds)),
    );
    try {
      await _store.writeLogoutIntent(scheduled);
    } catch (_) {
      _publish(generation, AppSessionPhase.storageFailure, failure: failure);
      return;
    }
    _publish(generation, AppSessionPhase.pending, failure: failure);
    if (retryable && intent.attemptCount < 5) {
      _scheduleLogoutRetry(generation, scheduled, now);
    }
  }

  /// Xóa tombstone sau server terminal; active key đã được xóa trước POST và ACK xác nhận.
  /// Input
  /// Param: generation — logout intent có server resolution terminal.
  Future<void> _completePendingLogout(int generation) async {
    // Server terminal và active-key delete đã ACK; lost outbox delete ACK cần recovery riêng.
    _logoutServerResolved = true;
    try {
      await _store.deleteLogoutIntent();
    } catch (_) {
      _publish(generation, AppSessionPhase.storageFailure);
      return;
    }
    _logoutPending = false;
    _logoutServerResolved = false;
    _passwordPending = false;
    _pendingPasswordChangeSessionGeneration = null;
    _terminalRevokedSessionGeneration = null;
    _quarantined = false;
    _token = null;
    _identity = null;
    _sessionExpiresAt = null;
    _sessionGeneration++;
    _advanceContextAndPurgeDeviceState();
    _logoutRetryTimer?.cancel();
    _logoutRetryTimer = null;
    _publish(generation, AppSessionPhase.signedOut);
  }

  /// Lên lịch retry đúng thời điểm persisted, tối đa năm lần tự động trong một chu kỳ.
  /// Input
  /// Param: generation — generation mà timer không được vượt qua khi callback tới muộn.
  /// Param: intent — retry record đã ghi bền vững.
  /// Param: now — clock hiện tại dùng tính khoảng chờ, không dùng để xóa intent hết hạn.
  void _scheduleLogoutRetry(
    int generation,
    PendingLogoutIntent intent,
    DateTime now,
  ) {
    if (!_isCurrent(generation) || intent.attemptCount >= 5) return;
    _logoutRetryTimer?.cancel();
    final delay = intent.nextAttemptAt.difference(now);
    // Timer được đánh thức theo lát tối đa một ngày, nhưng worker luôn tái kiểm Retry-After trước POST.
    final boundedDelay = delay > const Duration(days: 1)
        ? const Duration(days: 1)
        : delay;
    _logoutRetryTimer = _retryTimerFactory(
      boundedDelay.isNegative ? Duration.zero : boundedDelay,
      _runScheduledLogoutRetry,
    );
  }

  /// Bắt đầu timer retry sau khi intent cũ kết thúc và lifecycle còn ở foreground.
  void _runScheduledLogoutRetry() {
    _logoutRetryTimer = null;
    if (!_canStart || !_logoutPending) return;
    _start(
      AppSessionPhase.pending,

      /// Callback timer đọc lại durable state để không dùng snapshot đã bị thay thế.
      /// Input
      /// Param: generation — generation mới chỉ của worker retry hiện hành.
      (generation) async {
        PendingLogoutIntent? intent;
        try {
          intent = await _store.readLogoutIntent();
        } catch (_) {
          _quarantined = true;
          _publish(generation, AppSessionPhase.storageFailure);
          return;
        }
        if (!_isCurrent(generation)) return;
        if (intent == null) {
          _quarantined = true;
          _publish(generation, AppSessionPhase.storageFailure);
          return;
        }
        await _processPendingLogout(generation, intent);
      },
    );
  }

  /// Tạo thời gian chờ full jitter tăng dần, chặn trần tại 60 giây theo OQ-LOGOUT-003.
  /// Input
  /// Param: attemptCount — lần gửi đã ghi bền vững, bắt đầu từ một.
  /// Output: số giây trong khoảng 1..min(2^(attemptCount-1), 60).
  int _fullJitterSeconds(int attemptCount) {
    final exponent = attemptCount <= 1 ? 0 : attemptCount - 1;
    final ceiling = exponent >= 6 ? 60 : 1 << exponent;
    return Random().nextInt(ceiling) + 1;
  }

  /// Sao chép retry metadata mà vẫn giữ nguyên intent/token/expiry ban đầu.
  /// Input
  /// Param: intent — record hiện hành đã được đọc từ secure outbox.
  /// Param: attemptCount — counter mới nếu bắt đầu chu kỳ hoặc ghi attempt.
  /// Param: nextAttemptAt — thời điểm retry mới; mặc định giữ lịch hiện tại.
  /// Output: record bất biến dùng cho lần ghi secure tiếp theo.
  PendingLogoutIntent _updatedLogoutIntent(
    PendingLogoutIntent intent, {
    int? attemptCount,
    DateTime? nextAttemptAt,
  }) => PendingLogoutIntent(
    intentId: intent.intentId,
    sessionToken: intent.sessionToken,
    expiresAt: intent.expiresAt,
    attemptCount: attemptCount ?? intent.attemptCount,
    nextAttemptAt: nextAttemptAt ?? intent.nextAttemptAt,
  );

  /// Sinh id local duy nhất trong tiến trình mà không cấp authority hoặc chứa account data.
  /// Output: id ASCII hợp lệ cho outbox; bearer không tham gia vào id.
  String _newLogoutIntentId() =>
      'logout-${_now().microsecondsSinceEpoch}-${_generation + 1}';

  /// Candidate thất bại/stale không trở thành stable token dù storage đã ghi thành công.
  /// Input
  /// Param: generation — intent cũ, chỉ dùng để quyết định publish còn hợp lệ.
  /// Param: token — chính candidate cần revoke, không đọc token khác từ store.
  /// Param: failure — lỗi đã khử secret để giải thích vì sao không admission.
  /// Param: storageFailure — true khi write ACK lỗi, không giả rollback.
  Future<void> _rejectCandidate(
    int generation,
    String token, {
    AppAuthFailure? failure,
    bool storageFailure = false,
  }) async {
    _quarantined = true;
    _orphanToken = token;
    final deleted = await _deleteKey();
    await _revokeOrphan();
    if (deleted) _quarantined = false;
    _publish(
      generation,
      storageFailure || !deleted
          ? AppSessionPhase.storageFailure
          : AppSessionPhase.pending,
      failure: failure,
    );
  }

  /// Chỉ delete ACK sau server resolution khi cần mới mở signedOut; không read lại để vượt quarantine.
  /// Input
  /// Param: generation — intent cleanup/recovery/logout đang sở hữu store.
  Future<void> _clearQuarantine(int generation) async {
    // PR29-010: Nếu chính session này đã nhận 401 terminal từ máy chủ, dọn credential thay vì giữ pending;
    // vẫn bảo toàn `_passwordPending` nếu chỉ có POST unknown mà chưa có 401 terminal cùng phiên.
    final terminalRevokedSameSession =
        _terminalRevokedSessionGeneration != null &&
        _terminalRevokedSessionGeneration == _sessionGeneration;
    if ((_logoutPending || (_passwordPending && !terminalRevokedSameSession)) &&
        _token != null) {
      // Không dùng delete ACK thay server204/401 hoặc bỏ token cần retry khi logout còn unknown.
      _publish(generation, AppSessionPhase.pending);
      return;
    }
    _quarantined = true;
    final deleted = await _deleteKey();
    await _revokeOrphan();
    if (!deleted) {
      _publish(generation, AppSessionPhase.storageFailure);
      return;
    }
    _token = null;
    _identity = null;
    _sessionExpiresAt = null;
    _logoutPending = false;
    _logoutServerResolved = false;
    _passwordPending = false;
    _pendingPasswordChangeSessionGeneration = null;
    _terminalRevokedSessionGeneration = null;
    _quarantined = false;
    _sessionGeneration++;
    _advanceContextAndPurgeDeviceState();
    _publish(generation, AppSessionPhase.signedOut);
  }

  /// Xóa active-session key và giữ ownership tới ACK thật, không cho write mới chen vào.
  /// Output: true chỉ khi plugin trả ACK; không giữ exception native hoặc giả deleteAll.
  Future<bool> _deleteKey() async {
    try {
      await _store.deleteSession();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Revoke best effort đúng candidate trong RAM; không tự replay khi response unknown.
  Future<void> _revokeOrphan() async {
    final token = _orphanToken;
    _orphanToken = null;
    if (token == null) return;
    try {
      await _api.logout(token);
    } catch (_) {
      // Local cleanup không chứng minh server revoke; không log token hoặc báo server success.
    }
  }

  /// Chờ native/network intent cũ drain trước khi bỏ lifecycle lock và kiểm server lại.
  /// Input
  /// Side effects: chỉ resume chủ động mới cập nhật generation muốn khôi phục, không tự mở sau suspend.
  Future<void> _resumeAfterDrain() async {
    try {
      while (!_disposed) {
        final requestedGeneration = _requestedResumeGeneration;
        await _active;
        if (_disposed) return;
        if (requestedGeneration != _generation) {
          // Có resume mới thì drain xong chuyển sang generation đó; chỉ suspend thì vẫn khóa.
          if (_requestedResumeGeneration != requestedGeneration) continue;
          return;
        }
        _suspended = false;
        await _start(
          AppSessionPhase.checking,

          /// Resume kiểm server nhưng không tự hủy ý định logout đang pending.
          /// Input
          /// Param: generation — restore mới sau khi intent cũ đã drain.
          (generation) => _restore(
            generation,
            preserveLogoutIntent: true,
            beginLogoutRetryCycle: true,
          ),
        );
        if (_requestedResumeGeneration == requestedGeneration) return;
      }
    } finally {
      _requestedResumeGeneration = null;
      _resumeFuture = null;
    }
  }

  /// Đóng stream và kết nối realtime sau cleanup của intent đã sở hữu, không tự revoke stable session khi app chết.
  /// Input
  /// Param: realtimeClosing — future đóng socket realtime đã khởi phát trước khi drain.
  Future<void> _closeAfterDrain(Future<void> realtimeClosing) async {
    await realtimeClosing;
    await _active;
    await _resumeFuture;
    await _events.close();
    await _deviceEvents.close();
  }

  /// Xin ticket single-use 30s rồi mở WebSocket gắn chặt `contextGeneration` hiện hành.
  /// Input
  /// Param: accountId — UUID account sở hữu phiên.
  /// Param: sessionGeneration — thế hệ phiên đăng nhập lúc mở kết nối.
  /// Param: workspaceId — UUID workspace đích.
  /// Param: contextGeneration — thế hệ ngữ cảnh để bỏ callback/frame cũ sau switch.
  /// Param: deviceId — UUID thiết bị đang hiển thị.
  /// Param: token — bearer thuộc phiên hiện hành.
  Future<void> _connectDeviceRealtime({
    required String accountId,
    required int sessionGeneration,
    required String workspaceId,
    required int contextGeneration,
    required String deviceId,
    required String token,
  }) async {
    final deviceApi = _deviceApi;
    final realtimeClient = _realtimeClient;
    if (deviceApi == null || realtimeClient == null) return;
    final attemptId = ++_realtimeAttemptCounter;
    final opSeq = ++_deviceOpSequence;
    unawaited(_closeRealtimeHandle());
    if (_deviceState.detail != null &&
        _deviceState.contextGeneration == contextGeneration) {
      _publishDeviceState(
        _deviceState.copyWithRealtime(
          realtimePhase: RealtimeConnectionPhase.connecting,
        ),
      );
    }

    RealtimeTicketResponse ticket;
    try {
      ticket = await deviceApi.createRealtimeTicket(token, workspaceId);
    } on AppAuthFailure catch (failure) {
      await _handleRealtimeTicketFailure(
        failure: failure,
        accountId: accountId,
        sessionGeneration: sessionGeneration,
        workspaceId: workspaceId,
        contextGeneration: contextGeneration,
        attemptId: attemptId,
        deviceId: deviceId,
        opSequence: opSeq,
      );
      return;
    } catch (_) {
      if (_isRealtimeScopeCurrent(
            accountId: accountId,
            sessionGeneration: sessionGeneration,
            workspaceId: workspaceId,
            contextGeneration: contextGeneration,
            attemptId: attemptId,
          ) &&
          _deviceState.detail != null) {
        _publishDeviceState(
          _deviceState.copyWithRealtime(
            realtimePhase: RealtimeConnectionPhase.failed,
          ),
        );
      }
      return;
    }

    // Kiểm tra lại ngữ cảnh sau await ticket: nếu user đã đổi workspace, hủy ticket ngay không mở socket.
    if (!_isRealtimeScopeCurrent(
      accountId: accountId,
      sessionGeneration: sessionGeneration,
      workspaceId: workspaceId,
      contextGeneration: contextGeneration,
      attemptId: attemptId,
    )) {
      return;
    }

    final handle = realtimeClient.connect(
      ticket: ticket.ticket,
      workspaceId: workspaceId,
      contextGeneration: contextGeneration,
    );
    _realtimeHandle = handle;
    String? pendingSubscribeRequestId;
    List<RealtimeResourceRef>? pendingResources;
    _realtimeSubscription = handle.events.listen(
      /// Lọc mọi sự kiện WebSocket theo `contextGeneration`, `workspaceId` và `deviceId` hiện hành.
      /// Input
      /// Param: event — sự kiện kết nối hoặc frame sự kiện từ socket.
      (event) {
        if (!_isRealtimeScopeCurrent(
              accountId: accountId,
              sessionGeneration: sessionGeneration,
              workspaceId: workspaceId,
              contextGeneration: contextGeneration,
              attemptId: attemptId,
            ) ||
            event.contextGeneration != _contextGeneration ||
            event.workspaceId.toLowerCase() != workspaceId.toLowerCase()) {
          unawaited(handle.close());
          return;
        }
        switch (event) {
          case AppRealtimeAuthenticatedEvent():
            if (handle is SubscribableRealtimeHandle) {
              final resources = [
                RealtimeResourceRef(
                  resourceType: RealtimeResourceType.device,
                  resourceId: deviceId,
                ),
              ];
              final reqId = createRealtimeRequestId();
              pendingSubscribeRequestId = reqId;
              pendingResources = resources;
              handle.sendText(
                buildRealtimeSubscriptionFrame(
                  action: 'subscribe',
                  requestId: reqId,
                  resources: resources,
                ),
              );
              return;
            }
            if (_deviceApi == null) {
              _publishDeviceState(
                _deviceState.copyWithRealtime(
                  realtimePhase: RealtimeConnectionPhase.authenticated,
                ),
              );
              return;
            }
            // Tương thích các fake socket cũ trong PR29 chưa cài `SubscribableRealtimeHandle`.
            _presenceInvalidationVersion++;
            _publishDeviceState(
              _deviceState.copyWithRealtime(
                realtimePhase: RealtimeConnectionPhase.authenticated,
                isPresenceStale: true,
              ),
            );
            if ((_presenceRefetchInFlight &&
                    _activePresenceRefetchAttemptId == attemptId) ||
                (_presenceRetryTimer?.isActive ?? false) ||
                _presenceBackoffExhausted) {
              return;
            }
            unawaited(
              _runCoalescedPresenceRefetch(
                accountId: accountId,
                sessionGeneration: sessionGeneration,
                workspaceId: workspaceId,
                contextGeneration: contextGeneration,
                attemptId: attemptId,
                deviceId: deviceId,
                token: token,
              ),
            );
          case AppRealtimeControlEvent(
            :final kind,
            :final requestId,
            :final resources,
          ):
            if (kind == RealtimeControlKind.error) {
              if (pendingSubscribeRequestId == null ||
                  requestId == null ||
                  requestId == pendingSubscribeRequestId) {
                pendingSubscribeRequestId = null;
                pendingResources = null;
                _publishDeviceState(
                  _deviceState.copyWithRealtime(
                    realtimePhase: RealtimeConnectionPhase.failed,
                  ),
                );
                unawaited(handle.close());
              }
              return;
            }
            if (kind == RealtimeControlKind.subscribeAck &&
                pendingSubscribeRequestId != null &&
                requestId == pendingSubscribeRequestId &&
                pendingResources != null &&
                haveSameOrderedResources(pendingResources!, resources)) {
              pendingSubscribeRequestId = null;
              pendingResources = null;
              _presenceInvalidationVersion++;
              _publishDeviceState(
                _deviceState.copyWithRealtime(
                  realtimePhase: RealtimeConnectionPhase.authenticated,
                  isPresenceStale: true,
                ),
              );
              if (_deviceApi == null ||
                  (_presenceRefetchInFlight &&
                      _activePresenceRefetchAttemptId == attemptId) ||
                  (_presenceRetryTimer?.isActive ?? false) ||
                  _presenceBackoffExhausted) {
                return;
              }
              unawaited(
                _runCoalescedPresenceRefetch(
                  accountId: accountId,
                  sessionGeneration: sessionGeneration,
                  workspaceId: workspaceId,
                  contextGeneration: contextGeneration,
                  attemptId: attemptId,
                  deviceId: deviceId,
                  token: token,
                ),
              );
            }
          case AppRealtimeInvalidationEvent(:final message):
            if (message is RealtimeDeviceUpdatedMessage &&
                message.resourceId.toLowerCase() == deviceId.toLowerCase()) {
              _presenceInvalidationVersion++;
              _publishDeviceState(
                _deviceState.copyWithRealtime(
                  realtimePhase: RealtimeConnectionPhase.authenticated,
                  lastRealtimeEventAt: message.occurredAt,
                  isPresenceStale: true,
                ),
              );
              if (_deviceApi == null ||
                  (_presenceRefetchInFlight &&
                      _activePresenceRefetchAttemptId == attemptId) ||
                  (_presenceRetryTimer?.isActive ?? false) ||
                  _presenceBackoffExhausted) {
                return;
              }
              unawaited(
                _runCoalescedPresenceRefetch(
                  accountId: accountId,
                  sessionGeneration: sessionGeneration,
                  workspaceId: workspaceId,
                  contextGeneration: contextGeneration,
                  attemptId: attemptId,
                  deviceId: deviceId,
                  token: token,
                ),
              );
            }
          case AppRealtimeFrameEvent(:final frame):
            if (frame.workspaceId.toLowerCase() != workspaceId.toLowerCase() ||
                frame.resourceId.toLowerCase() != deviceId.toLowerCase()) {
              return;
            }
            final previousRev = _deviceState.lastPresenceRevision ?? 0;
            if (frame.revision <= previousRev) {
              // Bỏ qua sự kiện presence trùng revision hoặc cũ hơn để tránh regress/refetch dư thừa.
              return;
            }
            // FEAT-TN-010 §8.5 / IT-DETAIL-005: dùng sự kiện presence làm tín hiệu invalidation theo ngữ cảnh,
            // gộp bounded tối đa 3 vòng GET trên subscription hiện có thay vì mở lại socket mỗi lần.
            _presenceInvalidationVersion++;
            _publishDeviceState(
              _deviceState.copyWithRealtime(
                realtimePhase: RealtimeConnectionPhase.authenticated,
                lastPresenceRevision: frame.revision,
                lastRealtimeEventAt: frame.occurredAt,
                isPresenceStale: true,
              ),
            );
            if ((_presenceRefetchInFlight &&
                    _activePresenceRefetchAttemptId == attemptId) ||
                (_presenceRetryTimer?.isActive ?? false) ||
                _presenceBackoffExhausted) {
              return;
            }
            unawaited(
              _runCoalescedPresenceRefetch(
                accountId: accountId,
                sessionGeneration: sessionGeneration,
                workspaceId: workspaceId,
                contextGeneration: contextGeneration,
                attemptId: attemptId,
                deviceId: deviceId,
                token: token,
              ),
            );
          case AppRealtimeClosedEvent(:final failed, :final closeCode):
            if (identical(_realtimeHandle, handle)) {
              _realtimeHandle = null;
              _realtimeSubscription = null;
            }
            if (closeCode == 1008) {
              // PR29-005: Đóng chính sách 1008 phải che giấu detail, xóa cache workspace ngay và kiểm chứng lại qua HTTP.
              _purgeWorkspaceDeviceCache(
                accountId: accountId,
                workspaceId: workspaceId,
              );
              final revalidateRequestId = ++_deviceRequestCounter;
              _realtimeAttemptCounter++;
              unawaited(_closeRealtimeHandle());
              _publishDeviceState(
                DeviceDetailState(
                  contextGeneration: contextGeneration,
                  workspaceId: workspaceId,
                  deviceId: deviceId,
                  phase: DeviceDetailPhase.loading,
                ),
              );
              unawaited(
                _revalidateAfterPolicyClose(
                  accountId: accountId,
                  sessionGeneration: sessionGeneration,
                  workspaceId: workspaceId,
                  contextGeneration: contextGeneration,
                  requestId: revalidateRequestId,
                  deviceId: deviceId,
                  token: token,
                ),
              );
              return;
            }
            _publishDeviceState(
              _deviceState.copyWithRealtime(
                realtimePhase: failed
                    ? RealtimeConnectionPhase.failed
                    : RealtimeConnectionPhase.disconnected,
              ),
            );
        }
      },
    );
  }

  /// Kiểm chứng lại phiên và quyền thiết bị theo hợp đồng HTTP sau khi WebSocket nhận mã đóng chính sách `1008`.
  /// Input
  /// Param: accountId — UUID tài khoản đã mở kết nối.
  /// Param: sessionGeneration — thế hệ phiên hiện hành.
  /// Param: workspaceId — UUID workspace chứa thiết bị.
  /// Param: contextGeneration — thế hệ ngữ cảnh để bỏ kết quả nếu workspace đổi giữa chừng.
  /// Param: requestId — mã request vừa cấp sau khi che detail để lọc callback muộn.
  /// Param: deviceId — UUID thiết bị cần kiểm chứng lại.
  /// Param: token — bearer thuộc phiên hiện hành.
  Future<void> _revalidateAfterPolicyClose({
    required String accountId,
    required int sessionGeneration,
    required String workspaceId,
    required int contextGeneration,
    required int requestId,
    required String deviceId,
    required String token,
  }) async {
    final opSeq = ++_deviceOpSequence;
    try {
      await _api.getProfile(token);
      if (!_isDeviceScopeCurrent(
        accountId: accountId,
        sessionGeneration: sessionGeneration,
        workspaceId: workspaceId,
        contextGeneration: contextGeneration,
        requestId: requestId,
      )) {
        return;
      }
      final deviceApi = _deviceApi;
      if (deviceApi == null) {
        _publishDeviceState(
          DeviceDetailState(
            contextGeneration: contextGeneration,
            workspaceId: workspaceId,
            deviceId: deviceId,
            phase: DeviceDetailPhase.permissionDenied,
          ),
        );
        return;
      }
      final refreshed = await deviceApi.getDeviceDetail(
        token,
        workspaceId,
        deviceId,
      );
      if (!_isDeviceScopeCurrent(
            accountId: accountId,
            sessionGeneration: sessionGeneration,
            workspaceId: workspaceId,
            contextGeneration: contextGeneration,
            requestId: requestId,
          ) ||
          opSeq <=
              _latestDenialSequence(
                accountId: accountId,
                workspaceId: workspaceId,
                deviceId: deviceId,
              )) {
        return;
      }
      final workspace = _state.selectedWorkspace!;
      _putDeviceCacheEntry(
        _deviceCacheKey(
          accountId: accountId,
          workspace: workspace,
          deviceId: deviceId,
        ),
        refreshed,
        authorizedSequence: opSeq,
      );
      _displayedDetailAuthorizedSequence = opSeq;
      _presenceBackoffAttempts = 0;
      _presenceBackoffExhausted = false;
      _publishDeviceState(
        DeviceDetailState(
          contextGeneration: contextGeneration,
          workspaceId: workspaceId,
          deviceId: deviceId,
          phase: DeviceDetailPhase.ready,
          detail: refreshed,
          realtimePhase: RealtimeConnectionPhase.disconnected,
        ),
      );
    } on AppAuthFailure catch (failure) {
      await _handleDeviceFailure(
        failure: failure,
        accountId: accountId,
        sessionGeneration: sessionGeneration,
        workspaceId: workspaceId,
        contextGeneration: contextGeneration,
        requestId: requestId,
        deviceId: deviceId,
        opSequence: opSeq,
      );
    } catch (_) {
      if (!_isDeviceScopeCurrent(
        accountId: accountId,
        sessionGeneration: sessionGeneration,
        workspaceId: workspaceId,
        contextGeneration: contextGeneration,
        requestId: requestId,
      )) {
        return;
      }
      _publishDeviceState(
        DeviceDetailState(
          contextGeneration: contextGeneration,
          workspaceId: workspaceId,
          deviceId: deviceId,
          phase: DeviceDetailPhase.permissionDenied,
        ),
      );
    }
  }

  /// Xử lý lỗi HTTP từ `GET /api/v1/devices/{id}` với ranh giới session vs workspace `contextGeneration`.
  /// Input
  /// Param: failure — lỗi đã phân loại an toàn.
  /// Param: accountId — UUID account lúc gửi request.
  /// Param: sessionGeneration — thế hệ phiên đăng nhập lúc gửi request.
  /// Param: workspaceId — UUID workspace lúc gửi request.
  /// Param: contextGeneration — thế hệ ngữ cảnh lúc gửi request.
  /// Param: requestId — số thứ tự yêu cầu chi tiết thiết bị.
  /// Param: deviceId — UUID thiết bị đã yêu cầu.
  /// Param: opSequence — thứ tự phát request nhằm vô hiệu hóa cache cũ nhưng không xóa kết quả mới hơn.
  Future<void> _handleDeviceFailure({
    required AppAuthFailure failure,
    required String accountId,
    required int sessionGeneration,
    required String workspaceId,
    required int contextGeneration,
    required int requestId,
    required String deviceId,
    required int opSequence,
  }) async {
    if (_disposed ||
        sessionGeneration != _sessionGeneration ||
        _identity?.$1 != accountId) {
      return;
    }
    // FEAT-TN-067 RC-WSISO-004: 401 hoặc PASSWORD_CHANGE_REQUIRED của session hiện hành vẫn thu hồi/chuyển limited kể cả từ W cũ.
    if (failure.kind == AppAuthFailureKind.sessionExpired ||
        failure.kind == AppAuthFailureKind.invalidCredentials) {
      _pendingPasswordChangeSessionGeneration = null;
      _terminalRevokedSessionGeneration = sessionGeneration;
      if (_suspended) {
        return;
      }
      // Xóa ngay cache và chi tiết thiết bị đang giữ trước khi thu hồi phiên.
      _advanceContextAndPurgeDeviceState();
      await _expireCurrentSession(sessionGeneration);
      return;
    }
    if (_suspended) {
      return;
    }
    if (failure.kind == AppAuthFailureKind.passwordChangeRequired) {
      _advanceContextAndPurgeDeviceState();
      await _requirePasswordChangeCurrentSession(sessionGeneration);
      return;
    }
    // Từ chối 403/404 cùng phiên/ngữ cảnh vẫn phải xóa cache cũ ngay cả khi người dùng vừa đóng màn chi tiết,
    // nhưng giữ nguyên nếu đã có một lượt xác thực thành công mới hơn (`authorizedSequence > opSequence`).
    if (contextGeneration == _contextGeneration) {
      if (failure.kind == AppAuthFailureKind.permissionDenied) {
        _recordWorkspaceDenial(
          accountId: accountId,
          workspaceId: workspaceId,
          opSequence: opSequence,
        );
        _purgeWorkspaceDeviceCache(
          accountId: accountId,
          workspaceId: workspaceId,
          maxAuthorizedSequence: opSequence,
        );
      } else if (failure.kind == AppAuthFailureKind.resourceNotFound) {
        _recordDeviceDenial(
          accountId: accountId,
          workspaceId: workspaceId,
          deviceId: deviceId,
          opSequence: opSequence,
        );
        _purgeDeviceCacheEntry(
          accountId: accountId,
          workspaceId: workspaceId,
          deviceId: deviceId,
          maxAuthorizedSequence: opSequence,
        );
      }
    }
    final displayedAuthSeq = _displayedDetailAuthorizedSequence;
    // PR29-FE-013: 403/404 đồng phạm vi đến khi GET khác đang pending phải che cả detail LIVE lẫn cached
    // nếu bản đang hiển thị được cấp phép trước lệnh bị từ chối; bản mới hơn (`displayedAuthSeq > opSequence`) giữ nguyên.
    final isShowingDeniedDetail =
        (failure.kind == AppAuthFailureKind.permissionDenied ||
            failure.kind == AppAuthFailureKind.resourceNotFound) &&
        contextGeneration == _contextGeneration &&
        _deviceState.phase == DeviceDetailPhase.ready &&
        _deviceState.detail != null &&
        _deviceState.contextGeneration == contextGeneration &&
        _deviceState.workspaceId?.toLowerCase() == workspaceId.toLowerCase() &&
        (failure.kind == AppAuthFailureKind.permissionDenied ||
            _deviceState.deviceId?.toLowerCase() == deviceId.toLowerCase()) &&
        (displayedAuthSeq == null || displayedAuthSeq <= opSequence) &&
        !_hasCachedDeviceEntry(
          accountId: accountId,
          workspace: _state.selectedWorkspace,
          deviceId: _deviceState.deviceId ?? deviceId,
        );
    if (!isShowingDeniedDetail &&
        !_isDeviceScopeCurrent(
          accountId: accountId,
          sessionGeneration: sessionGeneration,
          workspaceId: workspaceId,
          contextGeneration: contextGeneration,
          requestId: requestId,
        )) {
      return;
    }
    if (failure.kind == AppAuthFailureKind.permissionDenied ||
        failure.kind == AppAuthFailureKind.resourceNotFound) {
      _realtimeAttemptCounter++;
      unawaited(_closeRealtimeHandle());
    }
    final phase = switch (failure.kind) {
      AppAuthFailureKind.resourceNotFound => DeviceDetailPhase.notFound,
      AppAuthFailureKind.validation => DeviceDetailPhase.validationError,
      AppAuthFailureKind.permissionDenied ||
      AppAuthFailureKind.conflict => DeviceDetailPhase.permissionDenied,
      AppAuthFailureKind.workspaceRequired =>
        DeviceDetailPhase.workspaceRequired,
      AppAuthFailureKind.unavailable => DeviceDetailPhase.unavailable,
      AppAuthFailureKind.networkUnavailable =>
        DeviceDetailPhase.networkUnavailable,
      _ => DeviceDetailPhase.protocolError,
    };
    _publishDeviceState(
      DeviceDetailState(
        contextGeneration: contextGeneration,
        workspaceId: workspaceId,
        deviceId: deviceId,
        phase: phase,
      ),
    );
  }

  /// Xử lý lỗi xin ticket realtime: 401/limited tác động session hiện hành, 403/404 xóa cache cũ dù đã đóng màn.
  /// Input
  /// Param: failure — lỗi HTTP đã chuẩn hóa từ `POST /api/v1/realtime/tickets`.
  /// Param: accountId — UUID account lúc gọi.
  /// Param: sessionGeneration — thế hệ phiên lúc gọi.
  /// Param: workspaceId — UUID workspace đích.
  /// Param: contextGeneration — thế hệ ngữ cảnh lúc gọi.
  /// Param: attemptId — mã lượt kết nối realtime hiện tại.
  /// Param: deviceId — UUID thiết bị gắn với lượt xin ticket.
  /// Param: opSequence — thứ tự phát request ticket để giữ nguyên cache mới hơn nếu có.
  Future<void> _handleRealtimeTicketFailure({
    required AppAuthFailure failure,
    required String accountId,
    required int sessionGeneration,
    required String workspaceId,
    required int contextGeneration,
    required int attemptId,
    required String deviceId,
    required int opSequence,
  }) async {
    if (_disposed ||
        sessionGeneration != _sessionGeneration ||
        _identity?.$1 != accountId) {
      return;
    }
    if (failure.kind == AppAuthFailureKind.sessionExpired ||
        failure.kind == AppAuthFailureKind.invalidCredentials) {
      _pendingPasswordChangeSessionGeneration = null;
      _terminalRevokedSessionGeneration = sessionGeneration;
      if (_suspended) {
        return;
      }
      _advanceContextAndPurgeDeviceState();
      await _expireCurrentSession(sessionGeneration);
      return;
    }
    if (_suspended) {
      return;
    }
    if (failure.kind == AppAuthFailureKind.passwordChangeRequired) {
      _advanceContextAndPurgeDeviceState();
      await _requirePasswordChangeCurrentSession(sessionGeneration);
      return;
    }
    // 403/404 từ bước cấp ticket realtime đồng nghĩa mất quyền/không còn tài nguyên
    // -> xóa cache cũ cùng phiên/ngữ cảnh ngay cả khi user vừa đóng màn, vẫn giữ cache mới hơn `opSequence`.
    if (contextGeneration == _contextGeneration) {
      if (failure.kind == AppAuthFailureKind.permissionDenied) {
        _recordWorkspaceDenial(
          accountId: accountId,
          workspaceId: workspaceId,
          opSequence: opSequence,
        );
        _purgeWorkspaceDeviceCache(
          accountId: accountId,
          workspaceId: workspaceId,
          maxAuthorizedSequence: opSequence,
        );
      } else if (failure.kind == AppAuthFailureKind.resourceNotFound) {
        _recordDeviceDenial(
          accountId: accountId,
          workspaceId: workspaceId,
          deviceId: deviceId,
          opSequence: opSequence,
        );
        _purgeDeviceCacheEntry(
          accountId: accountId,
          workspaceId: workspaceId,
          deviceId: deviceId,
          maxAuthorizedSequence: opSequence,
        );
      }
    }
    final displayedAuthSeq = _displayedDetailAuthorizedSequence;
    // PR29-FE-013: 403/404 từ bước xin ticket phải che cả detail LIVE lẫn cached nếu bản hiển thị cũ hơn `opSequence`.
    final isShowingDeniedDetail =
        (failure.kind == AppAuthFailureKind.permissionDenied ||
            failure.kind == AppAuthFailureKind.resourceNotFound) &&
        contextGeneration == _contextGeneration &&
        _deviceState.phase == DeviceDetailPhase.ready &&
        _deviceState.detail != null &&
        _deviceState.contextGeneration == contextGeneration &&
        _deviceState.workspaceId?.toLowerCase() == workspaceId.toLowerCase() &&
        (failure.kind == AppAuthFailureKind.permissionDenied ||
            _deviceState.deviceId?.toLowerCase() == deviceId.toLowerCase()) &&
        (displayedAuthSeq == null || displayedAuthSeq <= opSequence) &&
        !_hasCachedDeviceEntry(
          accountId: accountId,
          workspace: _state.selectedWorkspace,
          deviceId: _deviceState.deviceId ?? deviceId,
        );
    final isCurrentScreen = _isRealtimeScopeCurrent(
      accountId: accountId,
      sessionGeneration: sessionGeneration,
      workspaceId: workspaceId,
      contextGeneration: contextGeneration,
      attemptId: attemptId,
    );
    if ((!isCurrentScreen || _deviceState.detail == null) &&
        !isShowingDeniedDetail) {
      return;
    }
    if (failure.kind == AppAuthFailureKind.permissionDenied ||
        failure.kind == AppAuthFailureKind.resourceNotFound) {
      final deniedDeviceId = _deviceState.deviceId ?? deviceId;
      if (isCurrentScreen) {
        _deviceRequestCounter++;
      }
      _realtimeAttemptCounter++;
      unawaited(_closeRealtimeHandle());
      _publishDeviceState(
        DeviceDetailState(
          contextGeneration: contextGeneration,
          workspaceId: workspaceId,
          deviceId: deniedDeviceId,
          phase: failure.kind == AppAuthFailureKind.resourceNotFound
              ? DeviceDetailPhase.notFound
              : DeviceDetailPhase.permissionDenied,
        ),
      );
      return;
    }
    _publishDeviceState(
      _deviceState.copyWithRealtime(
        realtimePhase: RealtimeConnectionPhase.failed,
      ),
    );
  }

  /// Kích hoạt dọn phiên và về trạng thái signedOut/recovery khi phiên hiện tại bị thu hồi/hết hạn.
  /// Input
  /// Param: expectedSessionGeneration — thế hệ phiên phải khớp để không xóa nhầm phiên mới.
  Future<void> _expireCurrentSession(int expectedSessionGeneration) async {
    if (_disposed ||
        _suspended ||
        expectedSessionGeneration != _sessionGeneration) {
      return;
    }
    // Thu hồi 401 thắng bất kỳ transition `limited` đang xếp hàng nào của cùng phiên và mở đường dọn credential kể cả khi POST unknown.
    _pendingPasswordChangeSessionGeneration = null;
    _terminalRevokedSessionGeneration = expectedSessionGeneration;
    if (_canStart) {
      await _start(AppSessionPhase.checking, _clearQuarantine);
      return;
    }
    await _active;
    if (!_disposed &&
        !_suspended &&
        expectedSessionGeneration == _sessionGeneration &&
        _canStart) {
      await _start(AppSessionPhase.checking, _clearQuarantine);
    }
  }

  /// Chuyển phiên hiện tại sang `limited` khi server trả `403 PASSWORD_CHANGE_REQUIRED`.
  /// Input
  /// Param: expectedSessionGeneration — thế hệ phiên phải khớp để tránh áp dụng cho phiên khác.
  Future<void> _requirePasswordChangeCurrentSession(
    int expectedSessionGeneration,
  ) async {
    if (_disposed || expectedSessionGeneration != _sessionGeneration) {
      return;
    }
    // PR29-006: Ghi nhận transition toàn phiên để không bị dropped khi `selectWorkspace` đang giữ `_active`.
    _pendingPasswordChangeSessionGeneration = expectedSessionGeneration;
    _advanceContextAndPurgeDeviceState();
    if (_suspended) {
      return;
    }
    if (_canStart) {
      if (_hasApplicablePendingPasswordChange) {
        await _applyPendingPasswordChange(expectedSessionGeneration);
      }
      return;
    }
    while (!_disposed &&
        !_suspended &&
        expectedSessionGeneration == _sessionGeneration &&
        _pendingPasswordChangeSessionGeneration == expectedSessionGeneration &&
        !_canStart) {
      final inFlight = _active ?? _resumeFuture;
      if (inFlight == null) break;
      await inFlight;
    }
    // PR29-011: Dùng chung guard `_hasApplicablePendingPasswordChange` để không ghi đè `pending`/quarantine sau password mutation unknown.
    if (_hasApplicablePendingPasswordChange &&
        expectedSessionGeneration == _sessionGeneration &&
        _canStart) {
      await _applyPendingPasswordChange(expectedSessionGeneration);
    }
  }

  /// Thực thi chuyển sang `limited` khi lock hoạt động đã nhả và phiên vẫn khớp generation yêu cầu.
  /// Input
  /// Param: expectedSessionGeneration — thế hệ phiên cần áp trạng thái `limited`.
  Future<void> _applyPendingPasswordChange(int expectedSessionGeneration) =>
      _start(
        AppSessionPhase.checking,

        /// Xóa ngữ cảnh workspace cũ và ép màn hình đổi mật khẩu cho đúng phiên hiện tại.
        /// Input
        /// Param: generation — generation thao tác mới trong repository.
        (generation) async {
          if (!_isCurrent(generation) ||
              expectedSessionGeneration != _sessionGeneration ||
              !_hasApplicablePendingPasswordChange) {
            return;
          }
          _pendingPasswordChangeSessionGeneration = null;
          _advanceContextAndPurgeDeviceState();
          _publish(generation, AppSessionPhase.limited);
        },
      );

  /// Thực hiện refetch có gộp tối đa `_maxPresenceRefetchRounds` vòng trên subscription hiện tại khi có sự kiện presence.
  /// Input
  /// Param: accountId — UUID account hiện hành.
  /// Param: sessionGeneration — thế hệ phiên hiện hành.
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: contextGeneration — thế hệ ngữ cảnh hiện hành.
  /// Param: attemptId — mã kết nối WS hiện tại để chặn đóng/tái kết nối dư và lọc kết quả muộn.
  /// Param: deviceId — UUID thiết bị cần đọc lại snapshot mới.
  /// Param: token — bearer thuộc phiên hiện hành.
  Future<void> _runCoalescedPresenceRefetch({
    required String accountId,
    required int sessionGeneration,
    required String workspaceId,
    required int contextGeneration,
    required int attemptId,
    required String deviceId,
    required String token,
  }) async {
    final deviceApi = _deviceApi;
    if (deviceApi == null) return;
    _presenceRefetchInFlight = true;
    _activePresenceRefetchAttemptId = attemptId;
    var rounds = 0;
    try {
      while (rounds < _maxPresenceRefetchRounds) {
        if (!_isRealtimeScopeCurrent(
              accountId: accountId,
              sessionGeneration: sessionGeneration,
              workspaceId: workspaceId,
              contextGeneration: contextGeneration,
              attemptId: attemptId,
            ) ||
            _deviceState.deviceId?.toLowerCase() != deviceId.toLowerCase()) {
          return;
        }
        final targetVersion = _presenceInvalidationVersion;
        final activeScreenRequestId = _deviceRequestCounter;
        rounds++;
        final opSeq = ++_deviceOpSequence;
        try {
          final refreshed = await deviceApi.getDeviceDetail(
            token,
            workspaceId,
            deviceId,
          );
          if (!_isRealtimeScopeCurrent(
                accountId: accountId,
                sessionGeneration: sessionGeneration,
                workspaceId: workspaceId,
                contextGeneration: contextGeneration,
                attemptId: attemptId,
              ) ||
              _deviceState.deviceId?.toLowerCase() != deviceId.toLowerCase() ||
              opSeq <=
                  _latestDenialSequence(
                    accountId: accountId,
                    workspaceId: workspaceId,
                    deviceId: deviceId,
                  )) {
            return;
          }
          final workspace = _state.selectedWorkspace!;
          _putDeviceCacheEntry(
            _deviceCacheKey(
              accountId: accountId,
              workspace: workspace,
              deviceId: deviceId,
            ),
            refreshed,
            authorizedSequence: opSeq,
          );
          _displayedDetailAuthorizedSequence = opSeq;
          final synced = _presenceInvalidationVersion == targetVersion;
          if (!synced && rounds >= _maxPresenceRefetchRounds) {
            _publishDeviceState(
              _deviceState.copyWithRealtime(
                realtimePhase: _deviceState.realtimePhase,
                detail: refreshed,
                isPresenceStale: true,
              ),
            );
            _schedulePresenceDelayedRetry(
              accountId: accountId,
              sessionGeneration: sessionGeneration,
              workspaceId: workspaceId,
              contextGeneration: contextGeneration,
              attemptId: attemptId,
              deviceId: deviceId,
              token: token,
            );
            return;
          }
          if (synced) {
            _cancelPresenceRetryTimer();
            _presenceBackoffAttempts = 0;
            _presenceBackoffExhausted = false;
          }
          // IT-DETAIL-005 / FEAT-TN-010 §8.5: xuất bản snapshot mới kể cả khi config `revision` không đổi;
          // chỉ đánh hết stale khi chưa có invalidation chen vào trong vòng fetch hiện tại.
          _publishDeviceState(
            _deviceState.copyWithRealtime(
              realtimePhase: _deviceState.realtimePhase,
              detail: refreshed,
              isPresenceStale: !synced,
            ),
          );
          if (synced) {
            return;
          }
        } on AppAuthFailure catch (failure) {
          if (failure.kind == AppAuthFailureKind.sessionExpired ||
              failure.kind == AppAuthFailureKind.invalidCredentials ||
              failure.kind == AppAuthFailureKind.passwordChangeRequired ||
              failure.kind == AppAuthFailureKind.permissionDenied ||
              failure.kind == AppAuthFailureKind.resourceNotFound) {
            await _handleDeviceFailure(
              failure: failure,
              accountId: accountId,
              sessionGeneration: sessionGeneration,
              workspaceId: workspaceId,
              contextGeneration: contextGeneration,
              requestId: activeScreenRequestId,
              deviceId: deviceId,
              opSequence: opSeq,
            );
            return;
          }
          if (_isRealtimeScopeCurrent(
                accountId: accountId,
                sessionGeneration: sessionGeneration,
                workspaceId: workspaceId,
                contextGeneration: contextGeneration,
                attemptId: attemptId,
              ) &&
              _deviceState.deviceId?.toLowerCase() == deviceId.toLowerCase()) {
            _publishDeviceState(
              _deviceState.copyWithRealtime(
                realtimePhase: _deviceState.realtimePhase,
                isPresenceStale: true,
              ),
            );
            _schedulePresenceDelayedRetry(
              accountId: accountId,
              sessionGeneration: sessionGeneration,
              workspaceId: workspaceId,
              contextGeneration: contextGeneration,
              attemptId: attemptId,
              deviceId: deviceId,
              token: token,
            );
          }
          return;
        } catch (_) {
          if (_isRealtimeScopeCurrent(
                accountId: accountId,
                sessionGeneration: sessionGeneration,
                workspaceId: workspaceId,
                contextGeneration: contextGeneration,
                attemptId: attemptId,
              ) &&
              _deviceState.deviceId?.toLowerCase() == deviceId.toLowerCase()) {
            _publishDeviceState(
              _deviceState.copyWithRealtime(
                realtimePhase: _deviceState.realtimePhase,
                isPresenceStale: true,
              ),
            );
            _schedulePresenceDelayedRetry(
              accountId: accountId,
              sessionGeneration: sessionGeneration,
              workspaceId: workspaceId,
              contextGeneration: contextGeneration,
              attemptId: attemptId,
              deviceId: deviceId,
              token: token,
            );
          }
          return;
        }
      }
    } finally {
      if (_activePresenceRefetchAttemptId == attemptId) {
        _presenceRefetchInFlight = false;
        _activePresenceRefetchAttemptId = null;
      }
    }
  }

  /// Lập lịch retry có trễ và giới hạn số lần cho refetch presence khi burst lắng xuống hoặc gặp lỗi tạm thời.
  /// Input
  /// Param: accountId — UUID account hiện hành.
  /// Param: sessionGeneration — thế hệ phiên đăng nhập gắn với timer.
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: contextGeneration — thế hệ ngữ cảnh gắn với timer.
  /// Param: attemptId — mã kết nối WS đang hoạt động.
  /// Param: deviceId — UUID thiết bị cần hội tụ lại.
  /// Param: token — bearer của phiên hiện hành.
  void _schedulePresenceDelayedRetry({
    required String accountId,
    required int sessionGeneration,
    required String workspaceId,
    required int contextGeneration,
    required int attemptId,
    required String deviceId,
    required String token,
  }) {
    if (_disposed || _suspended) {
      return;
    }
    if (_presenceBackoffAttempts >= _maxPresenceBackoffAttempts) {
      // Đánh dấu đã cạn ngân sách backoff trên scope stale hiện tại để frame mới không kích lại vòng GET vô hạn.
      _presenceBackoffExhausted = true;
      return;
    }
    if (!_isRealtimeScopeCurrent(
          accountId: accountId,
          sessionGeneration: sessionGeneration,
          workspaceId: workspaceId,
          contextGeneration: contextGeneration,
          attemptId: attemptId,
        ) ||
        _deviceState.deviceId?.toLowerCase() != deviceId.toLowerCase()) {
      return;
    }
    _cancelPresenceRetryTimer();
    final attempt = ++_presenceBackoffAttempts;
    final delay = Duration(seconds: 1 << (attempt - 1));
    _presenceRetryTimer = _retryTimerFactory(
      delay,

      /// Chỉ chạy lại refetch khi toàn bộ scope, session và subscription còn khớp sau khoảng backoff.
      () {
        _presenceRetryTimer = null;
        if (_disposed ||
            _suspended ||
            _quarantined ||
            _logoutPending ||
            _passwordPending ||
            _presenceRefetchInFlight ||
            !_isRealtimeScopeCurrent(
              accountId: accountId,
              sessionGeneration: sessionGeneration,
              workspaceId: workspaceId,
              contextGeneration: contextGeneration,
              attemptId: attemptId,
            ) ||
            _deviceState.deviceId?.toLowerCase() != deviceId.toLowerCase()) {
          return;
        }
        unawaited(
          _runCoalescedPresenceRefetch(
            accountId: accountId,
            sessionGeneration: sessionGeneration,
            workspaceId: workspaceId,
            contextGeneration: contextGeneration,
            attemptId: attemptId,
            deviceId: deviceId,
            token: token,
          ),
        );
      },
    );
  }

  /// Hủy bộ đếm retry có trễ cho refetch presence nếu đang chờ (idempotent).
  void _cancelPresenceRetryTimer() {
    _presenceRetryTimer?.cancel();
    _presenceRetryTimer = null;
  }

  /// Tăng `contextGeneration`, đóng WS cũ và xóa sạch mọi cache/state thiết bị của workspace trước.
  void _advanceContextAndPurgeDeviceState() {
    _cancelDeviceCacheExpiryTimer();
    _cancelPresenceRetryTimer();
    _contextGeneration++;
    _deviceRequestCounter++;
    _realtimeAttemptCounter++;
    _displayedDetailAuthorizedSequence = null;
    _presenceBackoffAttempts = 0;
    _presenceBackoffExhausted = false;
    _presenceInvalidationVersion = 0;
    _presenceRefetchInFlight = false;
    _activePresenceRefetchAttemptId = null;
    _deviceCache.clear();
    _deniedWorkspaceMinSequence.clear();
    _deniedDeviceMinSequence.clear();
    unawaited(_closeRealtimeHandle());
    _publishDeviceState(
      DeviceDetailState.idle(contextGeneration: _contextGeneration),
    );
  }

  /// Đóng đồng thời subscription và socket WebSocket đang giữ (idempotent).
  /// Output: Future hoàn tất đóng transport socket để `dispose` có thể chờ gọn.
  Future<void> _closeRealtimeHandle() async {
    // Gọi cancel trực tiếp trên trường _realtimeSubscription để đảm bảo không rò listener khi switch/dispose.
    await _realtimeSubscription?.cancel();
    _realtimeSubscription = null;
    final handle = _realtimeHandle;
    _realtimeHandle = null;
    await handle?.close();
  }

  /// Tạo khóa bộ nhớ đệm gắn chặt account, workspace, device và cặp authzVersion.
  /// Input
  /// Param: accountId — UUID người dùng đang đăng nhập.
  /// Param: workspace — chi tiết workspace đang hoạt động kèm hai authzVersion.
  /// Param: deviceId — UUID thiết bị.
  /// Output: chuỗi khóa phân tách các ngữ cảnh với nhau.
  String _deviceCacheKey({
    required String accountId,
    required WorkspaceAccessDetail workspace,
    required String deviceId,
  }) =>
      '${accountId.toLowerCase()}|${workspace.id.toLowerCase()}|${deviceId.toLowerCase()}|${workspace.authzVersion}|${workspace.membershipAuthzVersion}';

  /// Thử phát lại snapshot trong cache nếu vẫn còn hạn TTL 15 phút khi máy chủ tạm gián đoạn mạng.
  /// Input
  /// Param: accountId — UUID tài khoản đang đăng nhập.
  /// Param: workspace — workspace đang hoạt động.
  /// Param: contextGeneration — thế hệ ngữ cảnh hiện hành.
  /// Param: deviceId — UUID thiết bị cần đọc.
  /// Param: lastPresenceRevision — revision WS đã ghi nhận trước đó nếu có.
  /// Param: lastRealtimeEventAt — thời điểm sự kiện WS gần nhất nếu có.
  /// Output: true nếu còn bản lưu tạm hợp lệ trong TTL và đã phát trạng thái offline rõ ràng.
  bool _tryPublishCachedOfflineFallback({
    required String accountId,
    required WorkspaceAccessDetail workspace,
    required int contextGeneration,
    required String deviceId,
    int? lastPresenceRevision,
    DateTime? lastRealtimeEventAt,
  }) {
    final cacheKey = _deviceCacheKey(
      accountId: accountId,
      workspace: workspace,
      deviceId: deviceId,
    );
    _evictExpiredDeviceCache(_now().toUtc());
    final stillValid = _deviceCache[cacheKey];
    if (stillValid == null) {
      return false;
    }
    _deviceCache.remove(cacheKey);
    _deviceCache[cacheKey] = stillValid;
    _displayedDetailAuthorizedSequence = stillValid.authorizedSequence;
    _publishDeviceState(
      DeviceDetailState(
        contextGeneration: contextGeneration,
        workspaceId: workspace.id,
        deviceId: deviceId,
        phase: DeviceDetailPhase.ready,
        detail: stillValid.snapshot,
        realtimePhase: RealtimeConnectionPhase.failed,
        lastPresenceRevision: lastPresenceRevision,
        lastRealtimeEventAt: lastRealtimeEventAt,
        isCachedSnapshot: true,
      ),
    );
    _scheduleDeviceCacheExpiryForEntry(
      entry: stillValid,
      accountId: accountId,
      sessionGeneration: _sessionGeneration,
      workspaceId: workspace.id,
      contextGeneration: contextGeneration,
      deviceId: deviceId,
      cacheKey: cacheKey,
    );
    return true;
  }

  /// Xóa mọi bản ghi cache thiết bị đã quá TTL 15 phút để giải phóng DTO cũ khỏi RAM.
  /// Input
  /// Param: nowUtc — thời điểm UTC hiện hành dùng đối chiếu hạn TTL.
  void _evictExpiredDeviceCache(DateTime nowUtc) {
    final monotonicElapsedMs = _monotonicClock.elapsedMilliseconds;
    _deviceCache.removeWhere(
      /// Input
      /// Param: _ — khóa cache thiết bị.
      /// Param: entry — bản ghi cache cần kiểm hạn.
      /// Output: true nếu bản ghi đã vượt quá `_deviceCacheTtl` theo clock hoặc thời gian đơn điệu.
      (_, entry) =>
          nowUtc.isBefore(entry.cachedAt) ||
          nowUtc.difference(entry.cachedAt) > _deviceCacheTtl ||
          (monotonicElapsedMs - entry.cachedElapsedMs) >
              _deviceCacheTtl.inMilliseconds,
    );
  }

  /// Hẹn giờ dọn giao diện `isCachedSnapshot` khi màn hình đang đứng yên vượt quá TTL 15 phút (`FEAT-TN-043`/`067`).
  /// Input
  /// Param: entry — bản ghi cache đang hiển thị ngoại tuyến.
  /// Param: accountId — UUID tài khoản đang sở hữu.
  /// Param: sessionGeneration — thế hệ phiên hiện hành.
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: contextGeneration — thế hệ ngữ cảnh hiện hành.
  /// Param: deviceId — UUID thiết bị đang hiển thị.
  /// Param: cacheKey — khóa cache cần đối chiếu lại khi timer chạy.
  void _scheduleDeviceCacheExpiryForEntry({
    required _CachedDeviceEntry entry,
    required String accountId,
    required int sessionGeneration,
    required String workspaceId,
    required int contextGeneration,
    required String deviceId,
    required String cacheKey,
  }) {
    _cancelDeviceCacheExpiryTimer();
    if (_disposed || _suspended) return;
    final nowUtc = _now().toUtc();
    if (nowUtc.isBefore(entry.cachedAt)) {
      _expireIdleCachedDisplay(
        expectedEntry: entry,
        accountId: accountId,
        sessionGeneration: sessionGeneration,
        workspaceId: workspaceId,
        contextGeneration: contextGeneration,
        deviceId: deviceId,
        cacheKey: cacheKey,
      );
      return;
    }
    final wallElapsed = nowUtc.difference(entry.cachedAt);
    final monoElapsed = Duration(
      milliseconds: _monotonicClock.elapsedMilliseconds - entry.cachedElapsedMs,
    );
    final effectiveElapsed = wallElapsed > monoElapsed
        ? wallElapsed
        : monoElapsed;
    final remaining =
        (_deviceCacheTtl - effectiveElapsed) + const Duration(milliseconds: 1);
    _deviceCacheExpiryTimer = _retryTimerFactory(
      remaining.isNegative ? Duration.zero : remaining,

      /// Kiểm hạn TTL 15 phút khi bộ đếm kết thúc và dọn detail ngoại tuyến nếu đã quá hạn.
      () => _expireIdleCachedDisplay(
        expectedEntry: entry,
        accountId: accountId,
        sessionGeneration: sessionGeneration,
        workspaceId: workspaceId,
        contextGeneration: contextGeneration,
        deviceId: deviceId,
        cacheKey: cacheKey,
      ),
    );
  }

  /// Hủy bộ đếm hết hạn cache chi tiết thiết bị đang chờ (idempotent).
  void _cancelDeviceCacheExpiryTimer() {
    _deviceCacheExpiryTimer?.cancel();
    _deviceCacheExpiryTimer = null;
  }

  /// Xóa bản snapshot ngoại tuyến đang đứng yên trên màn hình ngay khi vượt ngưỡng TTL 15 phút.
  /// Input
  /// Param: expectedEntry — bản ghi cache cụ thể đã gắn deadline để không xóa nhầm bản ghi mới hơn.
  /// Param: accountId — UUID tài khoản khi lập lịch.
  /// Param: sessionGeneration — thế hệ phiên khi lập lịch.
  /// Param: workspaceId — UUID workspace khi lập lịch.
  /// Param: contextGeneration — thế hệ ngữ cảnh khi lập lịch.
  /// Param: deviceId — UUID thiết bị đang hiển thị.
  /// Param: cacheKey — khóa cache gắn với snapshot.
  void _expireIdleCachedDisplay({
    required _CachedDeviceEntry expectedEntry,
    required String accountId,
    required int sessionGeneration,
    required String workspaceId,
    required int contextGeneration,
    required String deviceId,
    required String cacheKey,
  }) {
    _deviceCacheExpiryTimer = null;
    if (_disposed ||
        _suspended ||
        _sessionGeneration != sessionGeneration ||
        _contextGeneration != contextGeneration ||
        _identity?.$1 != accountId ||
        _deviceState.phase != DeviceDetailPhase.ready ||
        !_deviceState.isCachedSnapshot ||
        _deviceState.workspaceId?.toLowerCase() != workspaceId.toLowerCase() ||
        _deviceState.deviceId?.toLowerCase() != deviceId.toLowerCase()) {
      return;
    }
    final currentEntry = _deviceCache[cacheKey];
    if (currentEntry != null && !identical(currentEntry, expectedEntry)) {
      return;
    }
    final nowUtc = _now().toUtc();
    _evictExpiredDeviceCache(nowUtc);
    final remainingEntry = _deviceCache[cacheKey];
    if (remainingEntry != null) {
      if (!identical(remainingEntry, expectedEntry)) {
        return;
      }
      _scheduleDeviceCacheExpiryForEntry(
        entry: remainingEntry,
        accountId: accountId,
        sessionGeneration: sessionGeneration,
        workspaceId: workspaceId,
        contextGeneration: contextGeneration,
        deviceId: deviceId,
        cacheKey: cacheKey,
      );
      return;
    }
    _realtimeAttemptCounter++;
    unawaited(_closeRealtimeHandle());
    _publishDeviceState(
      DeviceDetailState(
        contextGeneration: contextGeneration,
        workspaceId: workspaceId,
        deviceId: deviceId,
        phase: DeviceDetailPhase.networkUnavailable,
      ),
    );
  }

  /// Ghi nhận mốc từ chối workspace (403) để vô hiệu hóa mọi phản hồi đọc cũ còn đang chờ.
  /// Input
  /// Param: accountId — UUID account hiện hành.
  /// Param: workspaceId — UUID workspace bị từ chối.
  /// Param: opSequence — thứ tự phát request nhận 403.
  void _recordWorkspaceDenial({
    required String accountId,
    required String workspaceId,
    required int opSequence,
  }) {
    final key = '${accountId.toLowerCase()}|${workspaceId.toLowerCase()}';
    final previous = _deniedWorkspaceMinSequence[key];
    if (previous == null || opSequence > previous) {
      _deniedWorkspaceMinSequence[key] = opSequence;
    }
  }

  /// Ghi nhận mốc từ chối thiết bị (404) để chặn đọc cũ đưa dữ liệu bị từ chối trở lại RAM.
  /// Input
  /// Param: accountId — UUID account hiện hành.
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: deviceId — UUID thiết bị bị từ chối.
  /// Param: opSequence — thứ tự phát request nhận 404.
  void _recordDeviceDenial({
    required String accountId,
    required String workspaceId,
    required String deviceId,
    required int opSequence,
  }) {
    final key =
        '${accountId.toLowerCase()}|${workspaceId.toLowerCase()}|${deviceId.toLowerCase()}';
    final previous = _deniedDeviceMinSequence[key];
    if (previous == null || opSequence > previous) {
      _deniedDeviceMinSequence[key] = opSequence;
    }
  }

  /// Lấy mốc thứ tự request từ chối mới nhất cho phạm vi workspace/device (0 nếu chưa có).
  /// Input
  /// Param: accountId — UUID account hiện hành.
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: deviceId — UUID thiết bị cần kiểm tra.
  /// Output: số thứ tự `opSequence` cao nhất đã bị 403/404 trong cùng ngữ cảnh.
  int _latestDenialSequence({
    required String accountId,
    required String workspaceId,
    required String deviceId,
  }) {
    final wsSeq =
        _deniedWorkspaceMinSequence['${accountId.toLowerCase()}|${workspaceId.toLowerCase()}'] ??
        0;
    final devSeq =
        _deniedDeviceMinSequence['${accountId.toLowerCase()}|${workspaceId.toLowerCase()}|${deviceId.toLowerCase()}'] ??
        0;
    return wsSeq > devSeq ? wsSeq : devSeq;
  }

  /// Lưu DTO vào cache theo chính sách dọn mục hết hạn và giới hạn tối đa `_maxDeviceCacheEntries` mục.
  /// Input
  /// Param: cacheKey — khóa cache gắn account, workspace, device và cặp authzVersion.
  /// Param: snapshot — snapshot chi tiết thiết bị vừa được máy chủ xác thực.
  /// Param: authorizedSequence — thứ tự request đã được máy chủ cấp phép.
  void _putDeviceCacheEntry(
    String cacheKey,
    DeviceDetailSnapshot snapshot, {
    required int authorizedSequence,
  }) {
    final nowUtc = _now().toUtc();
    _evictExpiredDeviceCache(nowUtc);
    _deviceCache.remove(cacheKey);
    // Giới hạn cứng số lượng mục trong RAM; mục ít dùng/cũ nhất ở đầu LinkedHashMap bị loại trước.
    while (_deviceCache.length >= _maxDeviceCacheEntries) {
      _deviceCache.remove(_deviceCache.keys.first);
    }
    _deviceCache[cacheKey] = _CachedDeviceEntry(
      snapshot: snapshot,
      cachedAt: nowUtc,
      cachedElapsedMs: _monotonicClock.elapsedMilliseconds,
      authorizedSequence: authorizedSequence,
    );
  }

  /// Kiểm tra xem khóa cache của thiết bị hiện có còn tồn tại và còn hạn hay không.
  /// Input
  /// Param: accountId — UUID người dùng.
  /// Param: workspace — workspace hiện hành (nullable khi chuyển ngữ cảnh).
  /// Param: deviceId — UUID thiết bị cần kiểm.
  /// Output: true khi trong cache còn bản ghi hợp lệ.
  bool _hasCachedDeviceEntry({
    required String accountId,
    required WorkspaceAccessDetail? workspace,
    required String deviceId,
  }) {
    if (workspace == null) return false;
    return _deviceCache.containsKey(
      _deviceCacheKey(
        accountId: accountId,
        workspace: workspace,
        deviceId: deviceId,
      ),
    );
  }

  /// Xóa toàn bộ bản ghi cache của một workspace (ví dụ khi 403 từ chối quyền workspace).
  /// Input
  /// Param: accountId — UUID người dùng.
  /// Param: workspaceId — UUID workspace bị từ chối quyền.
  /// Param: maxAuthorizedSequence — nếu có, chỉ xóa các bản ghi có thứ tự `<= maxAuthorizedSequence`.
  void _purgeWorkspaceDeviceCache({
    required String accountId,
    required String workspaceId,
    int? maxAuthorizedSequence,
  }) {
    final prefix = '${accountId.toLowerCase()}|${workspaceId.toLowerCase()}|';
    _deviceCache.removeWhere(
      /// Input
      /// Param: key — khóa cache gộp theo account/workspace/device/version.
      /// Param: entry — giá trị cache tương ứng.
      /// Output: true nếu thuộc account/workspace cần xóa và không mới hơn `maxAuthorizedSequence`.
      (key, entry) =>
          key.startsWith(prefix) &&
          (maxAuthorizedSequence == null ||
              entry.authorizedSequence <= maxAuthorizedSequence),
    );
  }

  /// Xóa bản ghi cache của đúng một thiết bị trên mọi cặp authzVersion (ví dụ khi 404).
  /// Input
  /// Param: accountId — UUID người dùng.
  /// Param: workspaceId — UUID workspace chứa thiết bị.
  /// Param: deviceId — UUID thiết bị cần xóa khỏi cache.
  /// Param: maxAuthorizedSequence — nếu có, chỉ xóa các bản ghi có thứ tự `<= maxAuthorizedSequence`.
  void _purgeDeviceCacheEntry({
    required String accountId,
    required String workspaceId,
    required String deviceId,
    int? maxAuthorizedSequence,
  }) {
    final prefix =
        '${accountId.toLowerCase()}|${workspaceId.toLowerCase()}|${deviceId.toLowerCase()}|';
    _deviceCache.removeWhere(
      /// Input
      /// Param: key — khóa cache gộp theo account/workspace/device/version.
      /// Param: entry — giá trị cache tương ứng.
      /// Output: true nếu khớp đúng thiết bị cần xóa và không mới hơn `maxAuthorizedSequence`.
      (key, entry) =>
          key.startsWith(prefix) &&
          (maxAuthorizedSequence == null ||
              entry.authorizedSequence <= maxAuthorizedSequence),
    );
  }

  /// Kiểm tra toàn bộ tuple ngữ cảnh cho lời gọi HTTP chi tiết thiết bị.
  /// Input
  /// Param: accountId — account lúc gửi request.
  /// Param: sessionGeneration — thế hệ phiên lúc gửi request.
  /// Param: workspaceId — workspace lúc gửi request.
  /// Param: contextGeneration — thế hệ ngữ cảnh lúc gửi request.
  /// Param: requestId — mã request chi tiết thiết bị.
  /// Output: true chỉ khi mọi thành phần vẫn khớp hiện tại và workspace còn operational.
  bool _isDeviceScopeCurrent({
    required String accountId,
    required int sessionGeneration,
    required String workspaceId,
    required int contextGeneration,
    required int requestId,
  }) {
    final selected = _state.selectedWorkspace;
    return !_disposed &&
        !_suspended &&
        !_quarantined &&
        !_logoutPending &&
        !_passwordPending &&
        _pendingPasswordChangeSessionGeneration != _sessionGeneration &&
        _token != null &&
        _identity?.$1 == accountId &&
        _sessionGeneration == sessionGeneration &&
        _contextGeneration == contextGeneration &&
        _deviceRequestCounter == requestId &&
        _state.phase == AppSessionPhase.full &&
        selected != null &&
        selected.isOperational &&
        selected.id.toLowerCase() == workspaceId.toLowerCase();
  }

  /// Kiểm tra toàn bộ tuple ngữ cảnh cho vòng đời kết nối và sự kiện WebSocket.
  /// Input
  /// Param: accountId — account lúc mở kết nối.
  /// Param: sessionGeneration — thế hệ phiên lúc mở kết nối.
  /// Param: workspaceId — workspace lúc mở kết nối.
  /// Param: contextGeneration — thế hệ ngữ cảnh lúc mở kết nối.
  /// Param: attemptId — mã lượt kết nối WS.
  /// Output: true chỉ khi kết nối vẫn thuộc ngữ cảnh hiện tại và chi tiết thiết bị đang mở.
  bool _isRealtimeScopeCurrent({
    required String accountId,
    required int sessionGeneration,
    required String workspaceId,
    required int contextGeneration,
    required int attemptId,
  }) {
    final selected = _state.selectedWorkspace;
    return !_disposed &&
        !_suspended &&
        !_quarantined &&
        !_logoutPending &&
        !_passwordPending &&
        _pendingPasswordChangeSessionGeneration != _sessionGeneration &&
        _token != null &&
        _identity?.$1 == accountId &&
        _sessionGeneration == sessionGeneration &&
        _contextGeneration == contextGeneration &&
        _realtimeAttemptCounter == attemptId &&
        _state.phase == AppSessionPhase.full &&
        selected != null &&
        selected.isOperational &&
        selected.id.toLowerCase() == workspaceId.toLowerCase() &&
        _deviceState.phase == DeviceDetailPhase.ready &&
        !_deviceState.isCachedSnapshot &&
        _deviceState.contextGeneration == contextGeneration;
  }

  /// Phát trạng thái chi tiết thiết bị mới nếu chưa bị dispose.
  /// Input
  /// Param: next — snapshot bất biến mới của chi tiết thiết bị.
  void _publishDeviceState(DeviceDetailState next) {
    if (_disposed) return;
    if (!(next.phase == DeviceDetailPhase.ready && next.isCachedSnapshot)) {
      _cancelDeviceCacheExpiryTimer();
    }
    if (next.phase != DeviceDetailPhase.ready || next.detail == null) {
      _displayedDetailAuthorizedSequence = null;
      _presenceBackoffExhausted = false;
      _cancelPresenceRetryTimer();
    }
    _deviceState = next;
    _deviceEvents.add(_deviceState);
  }

  /// Cập nhật snapshot không secret chỉ khi generation vẫn hiện hành.
  /// Input
  /// Param: generation — intent được phép publish.
  /// Param: phase — phase mới, profile chỉ cho full.
  /// Param: profile — kết quả server đã đối chiếu identity khi full.
  /// Param: failure — lỗi typed không raw payload/native detail.
  /// Param: workspaces — list summary tích lũy chỉ publish khi full, copy immutable trong state.
  /// Param: nextWorkspaceCursor — cursor opaque của page tiếp theo, không persist.
  /// Param: workspacesLoaded — phân biệt chưa tải với confirmed empty.
  /// Param: selectedWorkspace — detail operational đã recheck server và đúng id.
  void _publish(
    int generation,
    AppSessionPhase phase, {
    FullSessionProfile? profile,
    AppAuthFailure? failure,
    List<AvailableWorkspaceSummary> workspaces = const [],
    String? nextWorkspaceCursor,
    bool workspacesLoaded = false,
    WorkspaceAccessDetail? selectedWorkspace,
  }) {
    if (!_isCurrent(generation)) return;
    _state = AppSessionState(
      phase: phase,
      generation: generation,
      sessionGeneration: _sessionGeneration,
      contextGeneration: _contextGeneration,
      profile: phase == AppSessionPhase.full ? profile : null,
      failure: failure,
      workspaces: phase == AppSessionPhase.full ? workspaces : const [],
      nextWorkspaceCursor: phase == AppSessionPhase.full
          ? nextWorkspaceCursor
          : null,
      workspacesLoaded: phase == AppSessionPhase.full && workspacesLoaded,
      selectedWorkspace: phase == AppSessionPhase.full
          ? selectedWorkspace
          : null,
    );
    _events.add(_state);
  }

  /// Thực thi yêu cầu Batch 3 bằng bearer hiện hành bên trong ranh giới repository (`FEAT-TN-041–048`).
  /// Input
  /// Param: sender — adapter HTTP nhận token nội bộ để gọi API đã kiểm định.
  /// Param: request — mô tả method, path, header và body của endpoint Batch 3.
  /// Param: isCurrent — callback kiểm tra generation bổ sung từ caller.
  /// Output: `Batch3HttpResponse` sau khi xác nhận phiên và ngữ cảnh vẫn hợp lệ.
  Future<Batch3HttpResponse> executeBatch3Request(
    Future<Batch3HttpResponse> Function(
      String token,
      Batch3HttpRequest request, {
      bool Function()? isCurrent,
    })
    sender,
    Batch3HttpRequest request, {
    bool Function()? isCurrent,
  }) async {
    final snapshot = _state;
    final token = _token;
    if (!_canUseCapabilities ||
        token == null ||
        snapshot.phase != AppSessionPhase.full) {
      throw const Batch3ApiException(
        code: 'SESSION_EXPIRED',
        message: 'Phiên đăng nhập chưa sẵn sàng hoặc đã hết hạn.',
        status: 401,
      );
    }
    try {
      final response = await sender(
        token,
        request,
        isCurrent: () =>
            identical(snapshot, _state) &&
            _canUseCapabilities &&
            (isCurrent?.call() ?? true),
      );
      if (!identical(snapshot, _state) || !_canUseCapabilities) {
        throw const Batch3ApiException(
          code: 'CONTEXT_CHANGED',
          message: 'Ngữ cảnh phiên hoặc workspace đã thay đổi.',
        );
      }
      return response;
    } on Batch3ApiException catch (e) {
      if (!identical(snapshot, _state) || !_canUseCapabilities) {
        throw const Batch3ApiException(
          code: 'CONTEXT_CHANGED',
          message: 'Ngữ cảnh phiên hoặc workspace đã thay đổi.',
        );
      }
      if (e.status == 401 || e.code == 'PASSWORD_CHANGE_REQUIRED') {
        final generation = ++_generation;
        await _workspaceFailure(
          generation,
          AppAuthFailure(
            e.code == 'PASSWORD_CHANGE_REQUIRED'
                ? AppAuthFailureKind.passwordChangeRequired
                : AppAuthFailureKind.sessionExpired,
          ),
          snapshot.profile,
        );
      }
      rethrow;
    }
  }

  /// Cập nhật `displayTimezone`/`preferencesRevision` vào state hiện tại khi `PATCH /me/preferences` thành công,
  /// không tăng `_generation` để giữ nguyên màn hình cài đặt đang mở (`FEAT-TN-041`).
  /// Input
  /// Param: displayTimezone — tên múi giờ IANA canonical đã lưu lên server.
  /// Param: preferencesRevision — revision mới từ phản hồi server.
  void updateLocalProfilePreference({
    required String displayTimezone,
    required int preferencesRevision,
  }) {
    final current = _state;
    final profile = current.profile;
    if (!_canUseCapabilities ||
        current.phase != AppSessionPhase.full ||
        profile == null ||
        preferencesRevision < profile.preferencesRevision) {
      return;
    }
    _state = AppSessionState(
      phase: current.phase,
      generation: current.generation,
      sessionGeneration: current.sessionGeneration,
      contextGeneration: current.contextGeneration,
      profile: profile.withUpdatedPreferences(
        displayTimezone: displayTimezone,
        preferencesRevision: preferencesRevision,
      ),
      failure: current.failure,
      workspaces: current.workspaces,
      nextWorkspaceCursor: current.nextWorkspaceCursor,
      workspacesLoaded: current.workspacesLoaded,
      selectedWorkspace: current.selectedWorkspace,
    );
    _events.add(_state);
  }

  /// Kiểm tra user hiện tại còn ACTIVE Membership cho `workspaceId` qua toàn bộ các trang `GET /workspaces` (`RC-RESUME-001`, `RC-DEEPLINK-005`).
  /// Input
  /// Param: workspaceId — UUID workspace đích cần kiểm tra.
  /// Output: `true` nếu tìm thấy workspace ACTIVE trong bất kỳ trang nào của cùng sessionGeneration.
  /// Errors: ném `AppAuthFailure` nếu phiên hết hạn (401/403) hoặc mạng/503; không hạ state nếu chỉ là lỗi tạm thời của Batch 3.
  Future<bool> hasActiveWorkspaceAcrossPages(String workspaceId) async {
    final token = _token;
    final startSessionGen = _sessionGeneration;
    if (!_canUseCapabilities ||
        token == null ||
        _state.phase != AppSessionPhase.full) {
      throw const AppAuthFailure(AppAuthFailureKind.sessionExpired);
    }
    final target = workspaceId.toLowerCase();
    final workspaceApi = _workspaceApi;
    if (workspaceApi == null) {
      return _state.workspaces.any(
        (w) => w.id.toLowerCase() == target && w.status == 'ACTIVE',
      );
    }
    String? cursor;
    final seenCursors = <String>{};
    for (var pageIndex = 0; pageIndex < 100; pageIndex++) {
      final page = await workspaceApi.listWorkspaces(token, cursor: cursor);
      if (_disposed ||
          _sessionGeneration != startSessionGen ||
          !_canUseCapabilities) {
        return false;
      }
      if (page.items.any(
        (w) => w.id.toLowerCase() == target && w.status == 'ACTIVE',
      )) {
        return true;
      }
      final next = page.nextCursor;
      if (next == null || next.isEmpty || !seenCursors.add(next)) {
        return false;
      }
      cursor = next;
    }
    return false;
  }

  /// Xác thực lại `GET /me` và kiểm tra quyền truy cập workspace across pages khi App resume (`FEAT-TN-042` §8.2).
  /// Input
  /// Param: workspaceId — UUID workspace đang mở (null nếu người dùng chỉ mở tùy chọn cá nhân).
  /// Output: `FullSessionProfile` mới nhất khi hợp lệ, hoặc `null` nếu workspace không còn ACTIVE.
  /// Errors: ném `AppAuthFailure` khi 401/403/503 để coordinator đồng bộ ánh xạ sang `authRequired`/`noWorkspace`/`offline`.
  Future<FullSessionProfile?> verifyBatch3SessionAndWorkspace({
    String? workspaceId,
  }) async {
    final token = _token;
    final startSessionGen = _sessionGeneration;
    if (!_canUseCapabilities ||
        token == null ||
        _state.phase != AppSessionPhase.full) {
      throw const AppAuthFailure(AppAuthFailureKind.sessionExpired);
    }
    final me = await _api.getProfile(token);
    if (_disposed ||
        _sessionGeneration != startSessionGen ||
        !_canUseCapabilities ||
        _state.profile?.userId.toLowerCase() != me.userId.toLowerCase()) {
      throw const AppAuthFailure(AppAuthFailureKind.sessionExpired);
    }
    updateLocalProfilePreference(
      displayTimezone: me.displayTimezone,
      preferencesRevision: me.preferencesRevision,
    );
    if (workspaceId == null) {
      return me;
    }
    final hasMembership = await hasActiveWorkspaceAcrossPages(workspaceId);
    if (!hasMembership) {
      return null;
    }
    return me;
  }

  /// Chuyển workspace đích theo UUID (kể cả từ trang 2+ hoặc từ deep link B khi đang ở A) và kiểm operational status từ server.
  /// Input
  /// Param: workspaceId — UUID workspace đích đã được xác minh ACTIVE.
  /// Output: `true` nếu chuyển thành công sang workspace đích ở cùng sessionGeneration.
  Future<bool> selectWorkspaceAcrossPages(String workspaceId) async {
    if (!_canUseCapabilities || _state.phase != AppSessionPhase.full) {
      return false;
    }
    final previous = _state;
    final token = _token!;
    _advanceContextAndPurgeDeviceState();
    final targetContextGeneration = _contextGeneration;
    final targetSessionGeneration = _sessionGeneration;
    await _start(AppSessionPhase.checking, (generation) async {
      try {
        if (_workspaceApi == null) throw _protocolFailure;
        final selected = await _workspaceApi.getWorkspace(token, workspaceId);
        if (!_isCurrent(generation) ||
            targetContextGeneration != _contextGeneration ||
            targetSessionGeneration != _sessionGeneration ||
            _pendingPasswordChangeSessionGeneration == _sessionGeneration) {
          return;
        }
        if (selected.id.toLowerCase() != workspaceId.toLowerCase()) {
          throw _protocolFailure;
        }
        if (!selected.isOperational) {
          throw const AppAuthFailure(AppAuthFailureKind.permissionDenied);
        }
        _publish(
          generation,
          AppSessionPhase.full,
          profile: previous.profile,
          workspaces: previous.workspaces,
          nextWorkspaceCursor: previous.nextWorkspaceCursor,
          workspacesLoaded: previous.workspacesLoaded,
          selectedWorkspace: selected,
        );
      } on AppAuthFailure catch (failure) {
        await _workspaceFailure(generation, failure, previous.profile);
      }
    });
    return _state.phase == AppSessionPhase.full &&
        _state.selectedWorkspace?.id.toLowerCase() == workspaceId.toLowerCase();
  }
}

/// Mục lưu trữ tạm trong RAM cho snapshot chi tiết thiết bị kèm mốc thời gian hết hạn 15 phút.
final class _CachedDeviceEntry {
  /// Tạo bản ghi cache bất biến theo thời điểm fetch, không sliding TTL.
  /// Input
  /// Param: snapshot — DTO thiết bị đã xác thực từ máy chủ.
  /// Param: cachedAt — mốc UTC khi lưu vào RAM.
  /// Param: cachedElapsedMs — mốc thời gian đơn điệu trong tiến trình lúc lưu cache.
  /// Param: authorizedSequence — thứ tự request đã được máy chủ cấp phép cho bản ghi này.
  const _CachedDeviceEntry({
    required this.snapshot,
    required this.cachedAt,
    required this.cachedElapsedMs,
    required this.authorizedSequence,
  });

  final DeviceDetailSnapshot snapshot;
  final DateTime cachedAt;
  final int cachedElapsedMs;
  final int authorizedSequence;
}

/// Dùng timer của Dart cho retry production; repository có thể thay clock scheduler trong test.
/// Input
/// Param: duration — khoảng chờ đã được kiểm bằng `nextAttemptAt`.
/// Param: callback — worker retry sẽ đọc lại secure outbox trước POST.
/// Output: Timer có thể hủy khi suspend/dispose.
Timer _createLogoutRetryTimer(Duration duration, void Function() callback) =>
    Timer(duration, callback);

const _protocolFailure = AppAuthFailure(
  AppAuthFailureKind.protocol,
  outcomeUnknown: true,
);

// Boundary secure storage cũng phải đúng token68 như transport; full-match chống newline cuối chuỗi.
final _storedBearerPattern = RegExp(r'^[A-Za-z0-9._~+/\-]+=*$');

/// So identity giống provider: chỉ trim whitespace ASCII và hạ chữ hoa ASCII.
/// Input
/// Param: value — email gốc; không dùng hàm này để sửa password hoặc wire request.
/// Output: null khi có Unicode; không gộp dot/+tag hoặc normalize địa chỉ thành account khác.
String? _normalizedEmail(String value) {
  if (value.codeUnits.any(
    /// Input
    /// Param: unit — code unit email; Output: chặn normalization Unicode khác provider.
    (unit) => unit > 127,
  ))
    return null;
  // Rust is_ascii_whitespace loại vertical tab 0B; không mở rộng thành Dart.trim/POSIX whitespace.
  // https://doc.rust-lang.org/std/primitive.char.html#method.is_ascii_whitespace
  return value
      .replaceAll(
        RegExp(r'^[\x09\x0a\x0c\x0d\x20]+|[\x09\x0a\x0c\x0d\x20]+$'),
        '',
      )
      .toLowerCase();
}
