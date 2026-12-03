import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../lib/features/auth/data/app_auth_api.dart';
import '../../lib/features/auth/data/app_auth_failure.dart';
import '../../lib/features/auth/data/app_session_repository.dart';
import '../../lib/features/auth/data/app_session_state.dart';
import '../../lib/features/auth/data/full_session_profile.dart';
import '../../lib/features/auth/presentation/app_auth_application.dart';
import '../../lib/features/auth/presentation/app_auth_coordinator.dart';
import '../../lib/features/auth/presentation/login_screen.dart';
import '../../lib/features/devices/data/device_detail_snapshot.dart';
import '../../lib/features/devices/data/device_realtime_client.dart';
import '../../lib/features/devices/presentation/device_detail_screen.dart';
import '../../lib/features/devices/presentation/device_detail_state.dart';
import '../../lib/features/workspaces/data/available_workspace_page.dart';
import '../../lib/features/workspaces/data/workspace_access_detail.dart';
import '../../lib/features/workspaces/presentation/workspace_selection_state.dart';
import '../auth/app_session_repository_test.dart' as session;
import 'device_detail_contract_test.dart' as contract;

const _workspaceA = '11111111-1111-4111-8111-111111111111';
const _workspaceB = '22222222-2222-4222-8222-222222222222';
const _deviceA = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const _deviceB = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
const _ticketHexA =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _ticketHexB =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

/// Tạo workspace summary phục vụ chuyển đổi hai workspace A (ADMIN) và B (USER).
/// Input
/// Param: items — danh sách cặp (workspaceId, name, role).
/// Output: `AvailableWorkspacePage` hợp lệ theo schema.
AvailableWorkspacePage _twoWorkspacesPage(
  List<(String, String, String)> items,
) => AvailableWorkspacePage.fromJson({
  'items': [
    for (final (id, name, role) in items)
      {'id': id, 'name': name, 'status': 'ACTIVE', 'role': role, 'revision': 1},
  ],
  'nextCursor': null,
});

/// Tạo `WorkspaceAccessDetail` cho đúng workspace A hoặc B.
/// Input
/// Param: workspaceId — UUID workspace.
/// Param: name — tên workspace hiển thị.
/// Param: role — `ADMIN` hoặc `USER`.
/// Output: detail hợp lệ của server recheck.
WorkspaceAccessDetail _workspaceDetail(
  String workspaceId,
  String name,
  String role,
) => WorkspaceAccessDetail.fromJson({
  'id': workspaceId,
  'name': name,
  'description': null,
  'defaultTimezone': 'Asia/Bangkok',
  'status': 'ACTIVE',
  'revision': 1,
  'role': role,
  'creatorId': session.sessionIdentity,
  'membershipStatus': 'ACTIVE',
  'authzVersion': 1,
  'membershipRevision': 1,
  'membershipAuthzVersion': 1,
  'createdAt': '2026-10-22T00:00:00Z',
  'archivedAt': null,
});

/// Fake device API ghi nhận mọi lời gọi và cho phép test giữ `Completer` để mô phỏng response trễ.
final class FakeDeviceApi implements AppDeviceApi {
  final detailCalls = <(String, String, String)>[];
  final ticketCalls = <(String, String)>[];
  final Map<String, Completer<DeviceDetailSnapshot>> detailGates = {};
  final Map<String, Completer<RealtimeTicketResponse>> ticketGates = {};
  final Map<String, DeviceDetailSnapshot> responsesByWorkspaceDevice = {};
  final Map<String, AppAuthFailure> failuresByWorkspaceDevice = {};
  Future<DeviceDetailSnapshot> Function(
    int callIndex,
    String workspaceId,
    String deviceId,
  )?
  detailHandler;
  AppAuthFailure? ticketFailure;

  /// Trả `DeviceDetailSnapshot` hoặc đợi gate theo cặp `$workspaceId|$deviceId`.
  @override
  Future<DeviceDetailSnapshot> getDeviceDetail(
    String token,
    String workspaceId,
    String deviceId,
  ) async {
    final callIndex = detailCalls.length;
    detailCalls.add((token, workspaceId, deviceId));
    if (detailHandler != null) {
      return detailHandler!(callIndex, workspaceId, deviceId);
    }
    final key = '${workspaceId.toLowerCase()}|${deviceId.toLowerCase()}';
    final gate = detailGates[key];
    if (gate != null) return gate.future;
    final failure = failuresByWorkspaceDevice[key];
    if (failure != null) throw failure;
    final response = responsesByWorkspaceDevice[key];
    if (response != null) return response;
    throw const AppAuthFailure(AppAuthFailureKind.resourceNotFound);
  }

  /// Trả ticket 64 hex theo workspace hoặc đợi gate để test switch giữa lúc xin ticket.
  @override
  Future<RealtimeTicketResponse> createRealtimeTicket(
    String token,
    String workspaceId,
  ) async {
    ticketCalls.add((token, workspaceId));
    final gate = ticketGates[workspaceId.toLowerCase()];
    if (gate != null) return gate.future;
    if (ticketFailure != null) throw ticketFailure!;
    return RealtimeTicketResponse(
      ticket: workspaceId.toLowerCase() == _workspaceA
          ? _ticketHexA
          : _ticketHexB,
      expiresAt: DateTime.utc(2030, 1, 1, 0, 0, 30),
    );
  }
}

/// Fake handle WebSocket cho phép test đẩy event `"AUTHENTICATED"` hoặc frame trễ sau switch.
final class FakeRealtimeHandle implements AppRealtimeHandle {
  /// Tạo handle giả gắn đúng `workspaceId` và `contextGeneration`.
  FakeRealtimeHandle({
    required this.ticket,
    required this.workspaceId,
    required this.contextGeneration,
  });

  final String ticket;
  final String workspaceId;
  final int contextGeneration;
  final _controller = StreamController<AppRealtimeSocketEvent>.broadcast();
  bool closed = false;

  /// Output: stream sự kiện WebSocket giả.
  @override
  Stream<AppRealtimeSocketEvent> get events => _controller.stream;

  /// Đẩy sự kiện bất kỳ từ phía server để kiểm tra bộ lọc generation và workspaceId.
  /// Input
  /// Param: event — sự kiện WS giả.
  void emit(AppRealtimeSocketEvent event) {
    if (!closed && !_controller.isClosed) {
      _controller.add(event);
    }
  }

  /// Đánh dấu socket đã đóng và hoàn tất stream.
  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    if (!_controller.isClosed) {
      _controller.add(
        AppRealtimeClosedEvent(
          workspaceId: workspaceId,
          contextGeneration: contextGeneration,
          failed: false,
        ),
      );
      await _controller.close();
    }
  }
}

/// Fake client WebSocket ghi nhận tất cả các kết nối đã mở theo thứ tự thời gian.
final class FakeRealtimeClient implements AppDeviceRealtimeClient {
  final handles = <FakeRealtimeHandle>[];

  /// Ghi lại `FakeRealtimeHandle` mới cho mỗi lần kết nối.
  @override
  AppRealtimeHandle connect({
    required String ticket,
    required String workspaceId,
    required int contextGeneration,
  }) {
    final handle = FakeRealtimeHandle(
      ticket: ticket,
      workspaceId: workspaceId,
      contextGeneration: contextGeneration,
    );
    handles.add(handle);
    return handle;
  }
}

/// Fake `AppWorkspaceApi` hỗ trợ 2 workspace A (ADMIN) và B (USER).
final class DualWorkspaceApi implements AppWorkspaceApi, AppPasswordApi {
  final workspaces = <String, WorkspaceAccessDetail>{
    _workspaceA: _workspaceDetail(_workspaceA, 'Workspace A', 'ADMIN'),
    _workspaceB: _workspaceDetail(_workspaceB, 'Workspace B', 'USER'),
  };
  AvailableWorkspacePage page = _twoWorkspacesPage([
    (_workspaceA, 'Workspace A', 'ADMIN'),
    (_workspaceB, 'Workspace B', 'USER'),
  ]);
  final detailCalls = <(String, String)>[];
  Completer<WorkspaceAccessDetail>? getWorkspaceGate;
  Completer<void>? changePasswordGate;
  AppAuthFailure? changePasswordFailure;

  @override
  Future<AvailableWorkspacePage> listWorkspaces(
    String token, {
    String? cursor,
  }) async => page;

  @override
  Future<WorkspaceAccessDetail> getWorkspace(
    String token,
    String workspaceId,
  ) async {
    detailCalls.add((token, workspaceId));
    if (getWorkspaceGate != null) {
      return getWorkspaceGate!.future;
    }
    return workspaces[workspaceId.toLowerCase()]!;
  }

  @override
  Future<void> changePassword(
    String token,
    String currentPassword,
    String newPassword,
  ) async {
    if (changePasswordGate != null) {
      return changePasswordGate!.future;
    }
    if (changePasswordFailure != null) {
      throw changePasswordFailure!;
    }
  }
}

/// Bộ harness hợp nhất repository + coordinator + fake device API + fake WebSocket cho kiểm thử 067/010.
final class IsolationHarness {
  /// Khởi tạo bộ đối tượng thật trừ transport mạng và secure storage.
  /// Input
  /// Param: deterministicTimers — true để dùng scheduler tất định theo `currentTime` trong test TTL/retry.
  IsolationHarness({bool deterministicTimers = false}) {
    auth = session.SessionApiFake(events);
    store = session.SessionStoreFake(events)..value = session.sessionToken;
    timers = session.SessionTimerScheduler(() => currentTime);
    repository = AppSessionRepository(
      api: auth,
      tokenStore: store,
      workspaceApi: workspaceApi,
      passwordApi: workspaceApi,
      deviceApi: deviceApi,
      realtimeClient: realtimeClient,
      now: () => currentTime,
      retryTimerFactory: deterministicTimers ? timers.create : null,
    );
    coordinator = AppAuthCoordinator(repository: repository);
  }

  final events = <String>[];
  late final session.SessionApiFake auth;
  late final session.SessionStoreFake store;
  late final session.SessionTimerScheduler timers;
  final workspaceApi = DualWorkspaceApi();
  final deviceApi = FakeDeviceApi();
  final realtimeClient = FakeRealtimeClient();
  late final AppSessionRepository repository;
  late final AppAuthCoordinator coordinator;
  DateTime currentTime = DateTime.utc(2026, 11, 27, 5, 10, 0);
}

/// Nhường microtask cho Future hoàn tất trong test.
Future<void> _flush() => Future<void>.delayed(Duration.zero);

/// Chạy kiểm thử cách ly workspace (`FEAT-TN-067`) và chi tiết thiết bị theo quyền (`FEAT-TN-010`).
void main() {
  test(
    'UI-WSISO-001 / RC-WSISO-001: rejects late W1 HTTP response after A->B and A->B->A switches and purges cache',

    /// Chứng minh response chậm của W1 (kể cả sau A->B->A) không render hoặc ghi đè cache của W2/A mới.
    () async {
      final h = IsolationHarness();
      addTearDown(h.coordinator.close);
      final deviceAInW1 = DeviceDetailSnapshot.fromJson(
        contract.sampleDetailPayload({
          'id': _deviceA,
          'workspaceId': _workspaceA,
          'name': 'Device Alpha W1',
        }),
      );
      final deviceBInW2 = DeviceDetailSnapshot.fromJson(
        contract.sampleDetailPayload({
          'id': _deviceB,
          'workspaceId': _workspaceB,
          'name': 'Device Beta W2',
        }),
      );
      h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
          deviceAInW1;
      h.deviceApi.responsesByWorkspaceDevice['$_workspaceB|$_deviceB'] =
          deviceBInW2;

      await h.coordinator.initialize();
      final optA = h.coordinator.session.workspaces.firstWhere(
        (w) => w.id == _workspaceA,
      );
      final optB = h.coordinator.session.workspaces.firstWhere(
        (w) => w.id == _workspaceB,
      );

      await h.coordinator.selectWorkspace(
        _toOption(optA),
        expectedGeneration: h.coordinator.generation,
      );
      final gen1 = h.coordinator.contextGeneration;

      // Giữ pending HTTP GET của W1 ở generation g1.
      final gateA1 = Completer<DeviceDetailSnapshot>();
      h.deviceApi.detailGates['$_workspaceA|$_deviceA'] = gateA1;
      unawaited(
        h.coordinator.openDeviceDetail(
          _deviceA,
          expectedGeneration: h.coordinator.generation,
        ),
      );
      await _flush();
      expect(h.coordinator.deviceDetail.phase, DeviceDetailPhase.loading);

      // Người dùng chuyển sang W2 trước khi W1 trả response.
      await h.coordinator.selectWorkspace(
        _toOption(optB),
        expectedGeneration: h.coordinator.generation,
      );
      final gen2 = h.coordinator.contextGeneration;
      expect(gen2, greaterThan(gen1));
      expect(h.coordinator.deviceDetail.phase, DeviceDetailPhase.idle);
      expect(h.coordinator.deviceDetail.detail, isNull);

      // Response muộn của W1 tới khi đang ở W2 -> bị bỏ hoàn toàn.
      gateA1.complete(deviceAInW1);
      await _flush();
      expect(h.coordinator.deviceDetail.phase, DeviceDetailPhase.idle);
      expect(h.coordinator.deviceDetail.detail, isNull);

      // Tải thiết bị ở W2 thành công, rồi chuyển về A (A->B->A, tạo contextGeneration g3 mới).
      await h.coordinator.openDeviceDetail(
        _deviceB,
        expectedGeneration: h.coordinator.generation,
      );
      expect(h.coordinator.deviceDetail.detail?.name, 'Device Beta W2');

      final gateA2 = Completer<DeviceDetailSnapshot>();
      final gateA3 = Completer<DeviceDetailSnapshot>();
      h.deviceApi.detailGates['$_workspaceA|$_deviceA'] = gateA2;
      await h.coordinator.selectWorkspace(
        _toOption(optA),
        expectedGeneration: h.coordinator.generation,
      );
      unawaited(
        h.coordinator.openDeviceDetail(
          _deviceA,
          expectedGeneration: h.coordinator.generation,
        ),
      );
      await _flush();
      await h.coordinator.selectWorkspace(
        _toOption(optB),
        expectedGeneration: h.coordinator.generation,
      );
      await h.coordinator.selectWorkspace(
        _toOption(optA),
        expectedGeneration: h.coordinator.generation,
      );
      final gen3 = h.coordinator.contextGeneration;
      expect(gen3, greaterThan(gen2));

      // Tạo response mới cho lượt A sau (A2) và hoàn tất A1 cũ trước với tên cũ để kiểm tra lọc A->B->A.
      h.deviceApi.detailGates['$_workspaceA|$_deviceA'] = gateA3;
      unawaited(
        h.coordinator.openDeviceDetail(
          _deviceA,
          expectedGeneration: h.coordinator.generation,
        ),
      );
      await _flush();

      final staleAlpha = DeviceDetailSnapshot.fromJson(
        contract.sampleDetailPayload({
          'id': _deviceA,
          'workspaceId': _workspaceA,
          'name': 'Stale Alpha First Visit',
        }),
      );
      gateA2.complete(staleAlpha);
      await _flush();
      // Response của lần mở A đầu (generation cũ) bị từ chối dù cùng workspaceId = A.
      expect(h.coordinator.deviceDetail.phase, DeviceDetailPhase.loading);

      gateA3.complete(deviceAInW1);
      await _flush();
      expect(h.coordinator.deviceDetail.detail?.name, 'Device Alpha W1');
      expect(h.coordinator.deviceDetail.contextGeneration, gen3);
    },
  );

  test(
    'UI-WSISO-002: closes old WS on switch and drops stale WS authenticated/frame callbacks',

    /// Khi chuyển workspace hoặc logout, socket cũ phải đóng và mọi sự kiện gắn generation cũ bị bỏ qua.
    () async {
      final h = IsolationHarness();
      addTearDown(h.coordinator.close);
      final deviceA = DeviceDetailSnapshot.fromJson(
        contract.sampleDetailPayload({
          'id': _deviceA,
          'workspaceId': _workspaceA,
        }),
      );
      h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
          deviceA;
      await h.coordinator.initialize();
      final optA = _toOption(
        h.coordinator.session.workspaces.firstWhere((w) => w.id == _workspaceA),
      );
      final optB = _toOption(
        h.coordinator.session.workspaces.firstWhere((w) => w.id == _workspaceB),
      );

      await h.coordinator.selectWorkspace(
        optA,
        expectedGeneration: h.coordinator.generation,
      );
      await h.coordinator.openDeviceDetail(
        _deviceA,
        expectedGeneration: h.coordinator.generation,
      );
      await _flush();
      expect(h.realtimeClient.handles.length, 1);
      final oldHandle = h.realtimeClient.handles.single;
      oldHandle.emit(
        AppRealtimeAuthenticatedEvent(
          workspaceId: _workspaceA,
          contextGeneration: oldHandle.contextGeneration,
        ),
      );
      await _flush();
      expect(
        h.coordinator.deviceDetail.realtimePhase,
        RealtimeConnectionPhase.authenticated,
      );

      // Chuyển sang workspace B: socket W1 đóng ngay và frame muộn từ W1 bị loại.
      await h.coordinator.selectWorkspace(
        optB,
        expectedGeneration: h.coordinator.generation,
      );
      expect(oldHandle.closed, isTrue);
      oldHandle.emit(
        AppRealtimeFrameEvent(
          workspaceId: _workspaceA,
          contextGeneration: oldHandle.contextGeneration,
          frame: RealtimeEventFrame(
            eventId: '00000000-0000-4000-8000-000000000301',
            type: 'device.presence.changed',
            workspaceId: _workspaceA,
            resourceId: _deviceA,
            revision: 9,
            occurredAt: DateTime.utc(2026, 11, 28, 9, 0, 0),
          ),
        ),
      );
      await _flush();
      expect(h.coordinator.deviceDetail.phase, DeviceDetailPhase.idle);
      expect(h.coordinator.deviceDetail.lastPresenceRevision, isNull);
    },
  );

  test(
    'RC-WSISO-004: 401 from old workspace revokes current session, but 403/404 from old workspace does not pollute W2',

    /// Tách ranh giới `sessionGeneration` khỏi `contextGeneration`.
    () async {
      final h = IsolationHarness();
      addTearDown(h.coordinator.close);
      await h.coordinator.initialize();
      final optA = _toOption(
        h.coordinator.session.workspaces.firstWhere((w) => w.id == _workspaceA),
      );
      final optB = _toOption(
        h.coordinator.session.workspaces.firstWhere((w) => w.id == _workspaceB),
      );

      await h.coordinator.selectWorkspace(
        optA,
        expectedGeneration: h.coordinator.generation,
      );
      final gate404 = Completer<DeviceDetailSnapshot>();
      h.deviceApi.detailGates['$_workspaceA|$_deviceA'] = gate404;
      unawaited(
        h.coordinator.openDeviceDetail(
          _deviceA,
          expectedGeneration: h.coordinator.generation,
        ),
      );
      await _flush();

      await h.coordinator.selectWorkspace(
        optB,
        expectedGeneration: h.coordinator.generation,
      );
      gate404.completeError(
        const AppAuthFailure(AppAuthFailureKind.resourceNotFound),
      );
      await _flush();
      // 404 từ W1 cũ không được xóa hoặc báo lỗi trên W2.
      expect(h.coordinator.page, AppAuthPage.summary);
      expect(h.coordinator.deviceDetail.phase, DeviceDetailPhase.idle);

      // 401 SESSION_EXPIRED từ request W2 khi người dùng vừa đổi về W1 (cùng sessionGeneration) phải thu hồi phiên.
      final gate401 = Completer<DeviceDetailSnapshot>();
      h.deviceApi.detailGates['$_workspaceB|$_deviceB'] = gate401;
      unawaited(
        h.coordinator.openDeviceDetail(
          _deviceB,
          expectedGeneration: h.coordinator.generation,
        ),
      );
      await _flush();
      await h.coordinator.selectWorkspace(
        optA,
        expectedGeneration: h.coordinator.generation,
      );
      gate401.completeError(
        const AppAuthFailure(AppAuthFailureKind.sessionExpired),
      );
      await _flush();
      expect(h.coordinator.page, AppAuthPage.login);
      expect(h.store.value, isNull);
    },
  );

  testWidgets(
    '010 widget flow: renders pinned detail, OTA/404/control guard states, and stays overflow-free at 2.0x textScale',

    /// Kiểm tra luồng UI đầy đủ từ chọn workspace -> mở UUID -> OTA banner -> 404 chung -> responsive 375x667 & 800x375.
    (tester) async {
      final h = IsolationHarness();
      final otaDetail = DeviceDetailSnapshot.fromJson(
        contract.sampleDetailPayload({
          'id': _deviceA,
          'workspaceId': _workspaceA,
          'name': 'OTA Furnace Sensor',
          'maintenance': 'OTA',
          'connectivity': 'ONLINE',
          'lifecycle': 'ACTIVE',
          'credentialStatus': 'ACTIVE',
        }),
      );
      h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
          otaDetail;

      // Kiểm tra responsive cả khung dọc hẹp 375x667 lẫn khung ngang 800x375 ở cỡ chữ 200%.
      tester.view.physicalSize = const Size(375, 667);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MediaQuery(
          data: MediaQueryData.fromView(tester.view).copyWith(
            textScaler: const TextScaler.linear(2.0),
            disableAnimations: true,
          ),
          child: AppAuthApplication(coordinator: h.coordinator),
        ),
      );
      await tester.pumpAndSettle();

      final workspaceTarget = find.byKey(
        const ValueKey('workspace-select-$_workspaceA'),
      );
      await tester.scrollUntilVisible(
        workspaceTarget,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(workspaceTarget);
      await tester.pumpAndSettle();
      await tester.tap(workspaceTarget);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('session-summary')), findsOneWidget);

      // Nhập UUID sai định dạng -> báo lỗi tại chỗ, không gọi HTTP.
      final uuidInput = find.byKey(const ValueKey('device-uuid-input'));
      await tester.ensureVisible(uuidInput);
      await tester.pumpAndSettle();
      await tester.enterText(uuidInput, 'bad-uuid');
      final openBtn = find.byKey(const ValueKey('device-open'));
      await tester.ensureVisible(openBtn);
      await tester.pumpAndSettle();
      await tester.tap(openBtn);
      await tester.pumpAndSettle();
      expect(h.deviceApi.detailCalls, isEmpty);
      expect(find.byType(DeviceDetailScreen), findsNothing);

      // Mở thiết bị OTA hợp lệ.
      await tester.ensureVisible(uuidInput);
      await tester.pumpAndSettle();
      await tester.enterText(uuidInput, _deviceA);
      await tester.ensureVisible(openBtn);
      await tester.pumpAndSettle();
      await tester.tap(openBtn);
      await tester.pumpAndSettle();

      expect(find.byType(DeviceDetailScreen), findsOneWidget);
      expect(find.byKey(const ValueKey('device-ota-banner')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('device-telemetry-empty')),
        findsOneWidget,
      );
      final controlButton = tester.widget<FilledButton>(
        find.byKey(const ValueKey('device-control-fan')),
      );
      expect(controlButton.onPressed, isNull);
      expect(find.textContaining('OTA'), findsWidgets);
      expect(tester.takeException(), isNull);

      // Kiểm tra xoay ngang 800x375 với chữ 200% không tràn layout trên DeviceDetailScreen.
      tester.view.physicalSize = const Size(800, 375);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      tester.view.physicalSize = const Size(375, 667);
      await tester.pumpAndSettle();

      // Chuyển sang workspace B (USER) và mở UUID B không được gán -> 404 thống nhất không lộ tồn tại.
      final switchBtn = find.byKey(
        const ValueKey('device-switch-workspace-$_workspaceB'),
      );
      await tester.ensureVisible(switchBtn);
      await tester.pumpAndSettle();
      await tester.tap(switchBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('session-summary')), findsOneWidget);
      expect(find.text('OTA Furnace Sensor'), findsNothing);

      await tester.ensureVisible(uuidInput);
      await tester.pumpAndSettle();
      await tester.enterText(uuidInput, _deviceB);
      await tester.ensureVisible(openBtn);
      await tester.pumpAndSettle();
      await tester.tap(openBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('device-detail-error')), findsOneWidget);
      expect(find.text('Không tìm thấy thiết bị'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Kiểm tra thoát/cleanup coordinator sạch sẽ qua `runAsync`.
      await tester.runAsync(() => h.coordinator.close());
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(find.byType(LoginScreen), findsNothing);
    },
  );

  test('PR29-001: 401/403/404 moi phai xoa detail va cache truoc do, dong thoi giu pham vi transient/offline', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    final snap = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceA,
        'workspaceId': _workspaceA,
        'name': 'Cached Pump A',
      }),
    );
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] = snap;

    // Lan mo dau nap 200 OK vao cache va mo realtime handle.
    await h.repository.openDeviceDetail(_deviceA);
    await _flush();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.detail?.name, 'Cached Pump A');
    final initialHandle = h.realtimeClient.handles.single;
    initialHandle.emit(
      AppRealtimeAuthenticatedEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
      ),
    );
    await _flush();
    // PR29-FE-014: sau AUTHENTICATED ACK tren WS phai refetch scoped detail de dong khoang tre GET -> subscribe.
    expect(h.deviceApi.detailCalls, hasLength(2));

    // 1) Loi transient/offline o ticket chi ha realtime ve failed va GIU NGUYEN detail + cache.
    h.deviceApi.ticketFailure = const AppAuthFailure(
      AppAuthFailureKind.networkUnavailable,
    );
    await h.repository.reconnectDeviceRealtime();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.detail?.name, 'Cached Pump A');
    expect(
      h.repository.deviceState.realtimePhase,
      RealtimeConnectionPhase.failed,
    );

    // Reopen voi bypassCache: false khi mang gian doan van cho phep roi ve ban luu tam co gan nhan offline.
    final callsBeforeTransientReopen = h.deviceApi.detailCalls.length;
    expect(callsBeforeTransientReopen, 3);
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    await h.repository.openDeviceDetail(_deviceA);
    expect(h.deviceApi.detailCalls, hasLength(callsBeforeTransientReopen + 1));
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.detail?.name, 'Cached Pump A');
    expect(h.repository.deviceState.isCachedSnapshot, isTrue);
    expect(
      h.repository.deviceState.realtimePhase,
      RealtimeConnectionPhase.failed,
    );

    // 2) Fresh 404 tren getDeviceDetail phai xoa cache va khong roi ve snapshot cu khi mo lai (ke ca khi offline).
    h.deviceApi.ticketFailure = null;
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.resourceNotFound);
    await h.repository.openDeviceDetail(_deviceA, bypassCache: true);
    expect(h.repository.deviceState.phase, DeviceDetailPhase.notFound);
    expect(h.repository.deviceState.detail, isNull);
    expect(initialHandle.closed, isTrue);

    final callsAfter404 = h.deviceApi.detailCalls.length;
    // Ke ca khi mat mang ngay sau 404, cache da bi xoa nen khong duoc roi ve snapshot cu.
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    await h.repository.openDeviceDetail(_deviceA);
    expect(h.deviceApi.detailCalls.length, callsAfter404 + 1);
    expect(
      h.repository.deviceState.phase,
      DeviceDetailPhase.networkUnavailable,
    );
    expect(h.repository.deviceState.detail, isNull);

    // 3) Nap lai 200 OK roi gap 403 o realtime ticket -> xoa sach detail + cache ngay lap tuc.
    h.deviceApi.failuresByWorkspaceDevice.remove('$_workspaceA|$_deviceA');
    await h.repository.openDeviceDetail(_deviceA, bypassCache: true);
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.detail?.name, 'Cached Pump A');

    h.deviceApi.ticketFailure = const AppAuthFailure(
      AppAuthFailureKind.permissionDenied,
    );
    await h.repository.openDeviceDetail(_deviceA);
    await _flush();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.permissionDenied);
    expect(h.repository.deviceState.detail, isNull);

    // Cache workspace A da bi xoa sau 403 -> mo lai phai goi API chu khong fall back ve cache cu.
    final callsAfter403 = h.deviceApi.detailCalls.length;
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.permissionDenied);
    await h.repository.openDeviceDetail(_deviceA);
    expect(h.deviceApi.detailCalls.length, callsAfter403 + 1);
    expect(h.repository.deviceState.detail, isNull);

    // 4) Nap lai 200 OK roi gap 401 khi ticket fail -> xoa cache + thu hồi phien ngay.
    h.deviceApi.failuresByWorkspaceDevice.remove('$_workspaceA|$_deviceA');
    h.deviceApi.ticketFailure = null;
    await h.repository.openDeviceDetail(_deviceA);
    await _flush();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    h.deviceApi.ticketFailure = const AppAuthFailure(
      AppAuthFailureKind.sessionExpired,
    );
    await h.repository.reconnectDeviceRealtime();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.idle);
    expect(h.repository.deviceState.detail, isNull);
    expect(h.repository.state.phase, AppSessionPhase.signedOut);
  });

  test('PR29-003: logout dong socket WS va vo hieu hoa generation ngay ca khi ghi secure outbox bi treo hoac loi', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    final snap = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceA,
        'workspaceId': _workspaceA,
        'name': 'Live Valve',
      }),
    );
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] = snap;

    await h.repository.openDeviceDetail(_deviceA);
    await _flush();
    final socketHandle = h.realtimeClient.handles.single;
    final activeGen = h.coordinator.contextGeneration;
    socketHandle.emit(
      AppRealtimeAuthenticatedEvent(
        workspaceId: _workspaceA,
        contextGeneration: activeGen,
      ),
    );
    await _flush();
    expect(
      h.repository.deviceState.realtimePhase,
      RealtimeConnectionPhase.authenticated,
    );

    // Treo va gay loi ghi secure outbox trong luc logout().
    final gate = Completer<void>();
    addTearDown(
      /// Dam bao gate luon hoan tat neu test fail truoc do de dispose khong bi treo.
      () {
        if (!gate.isCompleted) {
          gate.complete();
        }
      },
    );
    h.store.outboxWriteGate = gate;
    h.store.failOutboxWrite = true;

    final logoutFuture = h.repository.logout();
    await _flush();

    // Trong khi writeLogoutIntent con dang treo, socket da phai dong va generation/state da bi thu hoi.
    expect(socketHandle.closed, isTrue);
    expect(h.repository.deviceState.phase, DeviceDetailPhase.idle);
    expect(h.repository.deviceState.detail, isNull);
    // Frame den muon sau khi bat dau logout khong duoc sua state.
    socketHandle.emit(
      AppRealtimeFrameEvent(
        workspaceId: _workspaceA,
        contextGeneration: activeGen,
        frame: RealtimeEventFrame(
          eventId: '00000000-0000-4000-8000-000000000309',
          type: 'device.presence.changed',
          workspaceId: _workspaceA,
          resourceId: _deviceA,
          revision: 99,
          occurredAt: DateTime.utc(2026, 11, 27, 5, 20),
          connectivityTo: DeviceConnectivity.offline,
        ),
      ),
    );
    await h.repository.openDeviceDetail(_deviceA);
    expect(h.repository.deviceState.phase, DeviceDetailPhase.idle);

    // Cho writeLogoutIntent that bai -> giu nghia vu logout ben vung (storageFailure) va recover van thu hoi duoc.
    gate.complete();
    await logoutFuture;
    expect(h.repository.state.phase, AppSessionPhase.storageFailure);
    expect(h.store.storedSession?.token, session.sessionToken);

    h.store.outboxWriteGate = null;
    h.store.failOutboxWrite = false;
    await h.repository.recover();
    expect(h.auth.logoutTokens, contains(session.sessionToken));
    expect(h.repository.state.phase, AppSessionPhase.signedOut);
  });

  test('PR29-005: dong chinh sach 1008 sau AUTHENTICATED phai che giau detail, xoa cache ngay va kiem chung lai', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    final snap = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceA,
        'workspaceId': _workspaceA,
        'name': 'Protected Sensor A',
      }),
    );
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] = snap;

    await h.repository.openDeviceDetail(_deviceA);
    await _flush();
    final socketHandle = h.realtimeClient.handles.single;
    socketHandle.emit(
      AppRealtimeAuthenticatedEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
      ),
    );
    await _flush();
    expect(
      h.repository.deviceState.realtimePhase,
      RealtimeConnectionPhase.authenticated,
    );

    // Giu profile revalidation o trang thai dang cho de kiem tra detail bi che giau va cache bi xoa NGAY LAP TUC.
    final profileGate = Completer<FullSessionProfile>();
    addTearDown(
      /// Dam bao profileGate luon hoan tat neu test fail som.
      () {
        if (!profileGate.isCompleted) {
          profileGate.completeError(
            const AppAuthFailure(AppAuthFailureKind.sessionExpired),
          );
        }
      },
    );
    h.auth.profileGate = profileGate;

    socketHandle.emit(
      AppRealtimeClosedEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
        failed: true,
        closeCode: 1008,
      ),
    );
    await _flush();

    // Trong khi HTTP revalidation con dang treo, protected detail phai bi an ngay.
    expect(h.repository.deviceState.detail, isNull);
    expect(h.repository.deviceState.phase, DeviceDetailPhase.loading);

    // Hoan tat revalidation voi 401 session revoked -> thu hoi phien sang signedOut.
    profileGate.completeError(
      const AppAuthFailure(AppAuthFailureKind.sessionExpired),
    );
    await _flush();
    await _flush();
    expect(h.repository.state.phase, AppSessionPhase.signedOut);
    expect(h.repository.deviceState.detail, isNull);

    // Kich ban B: profile van 200 nhung quyen thiet bi bi thu hoi (404) sau 1008 -> cache bi xoa, khong fallback.
    final h2 = IsolationHarness();
    addTearDown(h2.coordinator.close);
    await _bootstrapWorkspaceA(h2);
    h2.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] = snap;
    await h2.repository.openDeviceDetail(_deviceA);
    await _flush();
    final handle2 = h2.realtimeClient.handles.single;
    handle2.emit(
      AppRealtimeAuthenticatedEvent(
        workspaceId: _workspaceA,
        contextGeneration: h2.coordinator.contextGeneration,
      ),
    );
    await _flush();

    h2.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.resourceNotFound);
    handle2.emit(
      AppRealtimeClosedEvent(
        workspaceId: _workspaceA,
        contextGeneration: h2.coordinator.contextGeneration,
        failed: true,
        closeCode: 1008,
      ),
    );
    await _flush();
    await _flush();
    expect(h2.repository.deviceState.phase, DeviceDetailPhase.notFound);
    expect(h2.repository.deviceState.detail, isNull);

    // Mo lai voi bypassCache: false khong duoc doc lai cache cu; phai goi API.
    final callsBefore = h2.deviceApi.detailCalls.length;
    await h2.repository.openDeviceDetail(_deviceA);
    expect(h2.deviceApi.detailCalls.length, callsBefore + 1);
    expect(h2.repository.deviceState.detail, isNull);
  });

  test('PR29-006: PASSWORD_CHANGE_REQUIRED den muon trong luc switch workspace dang in-flight khong bi ket o checking', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    // Giu request device detail cua W1 dang cho trong luc user bat dau chuyen sang W2.
    final detailGate = Completer<DeviceDetailSnapshot>();
    addTearDown(
      /// Hoan tat detailGate neu test thoat som.
      () {
        if (!detailGate.isCompleted) {
          detailGate.completeError(
            const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
          );
        }
      },
    );
    h.deviceApi.detailGates['$_workspaceA|$_deviceA'] = detailGate;
    final openFuture = h.repository.openDeviceDetail(_deviceA);
    await _flush();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.loading);

    // Bat dau switch sang workspace B (operation giu `_active` va dat phase = checking).
    final switchGate = Completer<WorkspaceAccessDetail>();
    addTearDown(
      /// Hoan tat switchGate neu test thoat som.
      () {
        if (!switchGate.isCompleted) {
          switchGate.complete(
            _workspaceDetail(_workspaceB, 'Workspace B', 'USER'),
          );
        }
      },
    );
    h.workspaceApi.getWorkspaceGate = switchGate;
    final switchFuture = h.repository.selectWorkspace(_workspaceB);
    expect(h.repository.state.phase, AppSessionPhase.checking);

    // Trong luc switch W2 con dang pending (`_canStart == false`), request W1 tra 403 PASSWORD_CHANGE_REQUIRED.
    detailGate.completeError(
      const AppAuthFailure(AppAuthFailureKind.passwordChangeRequired),
    );
    await _flush();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.idle);

    // Switch W2 tra 200 muon -> transition `limited` toan phien phai duoc ap ngay, khong ket o checking hay ve full.
    switchGate.complete(_workspaceDetail(_workspaceB, 'Workspace B', 'USER'));
    await switchFuture;
    await openFuture;
    expect(h.repository.state.phase, AppSessionPhase.limited);
    expect(h.repository.state.selectedWorkspace, isNull);
    expect(h.repository.deviceState.phase, DeviceDetailPhase.idle);
    expect(h.repository.deviceState.detail, isNull);
  });

  test('PR29-007: reconnectDeviceRealtime phai goi lai scoped GET va xoa detail/cache neu 404 du ticket van 201', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    final snap = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceA,
        'workspaceId': _workspaceA,
        'name': 'Owned Pump A',
      }),
    );
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] = snap;

    await h.repository.openDeviceDetail(_deviceA);
    await _flush();
    final socketHandle = h.realtimeClient.handles.single;
    socketHandle.emit(
      AppRealtimeAuthenticatedEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
      ),
    );
    await _flush();

    // Gia lap thiet bi bi thu hoi/xoa (404) trong khi ticket workspace van thanh cong neu duoc goi.
    h.deviceApi.ticketFailure = null;
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.resourceNotFound);
    final ticketCallsBefore = h.deviceApi.ticketCalls.length;
    final detailCallsBefore = h.deviceApi.detailCalls.length;

    await h.repository.reconnectDeviceRealtime();

    expect(h.deviceApi.detailCalls.length, detailCallsBefore + 1);
    expect(h.deviceApi.ticketCalls.length, ticketCallsBefore);
    expect(h.repository.deviceState.phase, DeviceDetailPhase.notFound);
    expect(h.repository.deviceState.detail, isNull);
    expect(socketHandle.closed, isTrue);

    // Reopen voi bypassCache: false phai goi server vi cache da bi xoa sau 404 tren reconnect.
    await h.repository.openDeviceDetail(_deviceA);
    expect(h.deviceApi.detailCalls.length, detailCallsBefore + 2);
    expect(h.repository.deviceState.detail, isNull);

    // Nhanh duoc cap quyen lai 200 -> reconnect cap nhat snapshot moi va mo lai WS.
    h.deviceApi.failuresByWorkspaceDevice.remove('$_workspaceA|$_deviceA');
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        DeviceDetailSnapshot.fromJson(
          contract.sampleDetailPayload({
            'id': _deviceA,
            'workspaceId': _workspaceA,
            'name': 'Owned Pump A v2',
          }),
        );
    await h.repository.openDeviceDetail(_deviceA);
    await _flush();
    expect(h.repository.deviceState.detail?.name, 'Owned Pump A v2');
    await h.repository.reconnectDeviceRealtime();
    expect(h.repository.deviceState.detail?.name, 'Owned Pump A v2');
    expect(h.deviceApi.ticketCalls.length, ticketCallsBefore + 2);
  });

  test('PR29-008: cache thiet bi tu dong xoa ban ghi qua han TTL duoi nguong cap va gioi han toi da 32 muc', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    /// Sinh UUID v4 hop le theo chi so thu tu de kiem thu cap cache.
    /// Input
    /// Param: index — so thu tu thiet bi (1..99).
    /// Output: chuoi UUID 36 ky tu chuan RFC 4122.
    String uuidFor(int index) =>
        '00000000-0000-4000-8000-${index.toString().padLeft(12, '0')}';

    for (var i = 1; i <= 33; i++) {
      final id = uuidFor(i);
      h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$id'] =
          DeviceDetailSnapshot.fromJson(
            contract.sampleDetailPayload({
              'id': id,
              'workspaceId': _workspaceA,
              'name': 'Device $i',
            }),
          );
    }

    // 1) Nap 33 thiet bi cung moc t0 -> muc cu nhat (device 1) bi day ra khi vuot cap 32.
    for (var i = 1; i <= 33; i++) {
      await h.repository.openDeviceDetail(uuidFor(i));
    }
    // Khi offline (networkUnavailable): device 2 va 33 van con trong cache, device 1 da bi evict theo cap 32.
    for (final id in [uuidFor(1), uuidFor(2), uuidFor(33)]) {
      h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$id'] =
          const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    }
    await h.repository.openDeviceDetail(uuidFor(2));
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.isCachedSnapshot, isTrue);
    expect(h.repository.deviceState.detail?.name, 'Device 2');

    await h.repository.openDeviceDetail(uuidFor(33));
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.isCachedSnapshot, isTrue);
    expect(h.repository.deviceState.detail?.name, 'Device 33');

    await h.repository.openDeviceDetail(uuidFor(1));
    expect(
      h.repository.deviceState.phase,
      DeviceDetailPhase.networkUnavailable,
    );
    expect(h.repository.deviceState.detail, isNull);

    // 2) Kiem tra xoa DTO qua han TTL 15p DUOI NGUONG CAP 32 (chi nap 2 thiet bi d40 luc t0, d41 luc +10p).
    final h2 = IsolationHarness();
    addTearDown(h2.coordinator.close);
    await _bootstrapWorkspaceA(h2);
    for (final i in [40, 41]) {
      final id = uuidFor(i);
      h2.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$id'] =
          DeviceDetailSnapshot.fromJson(
            contract.sampleDetailPayload({
              'id': id,
              'workspaceId': _workspaceA,
              'name': 'Device $i',
            }),
          );
    }
    await h2.repository.openDeviceDetail(uuidFor(40));
    h2.currentTime = h2.currentTime.add(const Duration(minutes: 10));
    await h2.repository.openDeviceDetail(uuidFor(41));

    // O +16p (chi co 2 muc << 32): d40 da qua han (>15p), con d41 (6p) van con han.
    h2.currentTime = h2.currentTime.add(const Duration(minutes: 6));
    h2.deviceApi.failuresByWorkspaceDevice['$_workspaceA|${uuidFor(40)}'] =
        const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    h2.deviceApi.failuresByWorkspaceDevice['$_workspaceA|${uuidFor(41)}'] =
        const AppAuthFailure(AppAuthFailureKind.networkUnavailable);

    await h2.repository.openDeviceDetail(uuidFor(41));
    expect(h2.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h2.repository.deviceState.isCachedSnapshot, isTrue);
    expect(h2.repository.deviceState.detail?.name, 'Device 41');

    await h2.repository.openDeviceDetail(uuidFor(40));
    expect(
      h2.repository.deviceState.phase,
      DeviceDetailPhase.networkUnavailable,
    );
    expect(h2.repository.deviceState.detail, isNull);
  });

  test('PR29-010: thu hoi phien 401 terminal khi switch workspace thang co PASSWORD_CHANGE_REQUIRED tu device tre', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    final detailGate = Completer<DeviceDetailSnapshot>();
    addTearDown(
      /// Hoan tat detailGate neu test thoat som.
      () {
        if (!detailGate.isCompleted) {
          detailGate.completeError(
            const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
          );
        }
      },
    );
    h.deviceApi.detailGates['$_workspaceA|$_deviceA'] = detailGate;
    final openFuture = h.repository.openDeviceDetail(_deviceA);
    await _flush();

    final switchGate = Completer<WorkspaceAccessDetail>();
    addTearDown(
      /// Hoan tat switchGate neu test thoat som.
      () {
        if (!switchGate.isCompleted) {
          switchGate.completeError(
            const AppAuthFailure(AppAuthFailureKind.sessionExpired),
          );
        }
      },
    );
    h.workspaceApi.getWorkspaceGate = switchGate;
    final switchFuture = h.repository.selectWorkspace(_workspaceB);
    expect(h.repository.state.phase, AppSessionPhase.checking);

    // Device tre tra 403 PASSWORD_CHANGE_REQUIRED -> latch co trong khi switch đang pending.
    detailGate.completeError(
      const AppAuthFailure(AppAuthFailureKind.passwordChangeRequired),
    );
    await _flush();

    // Switch workspace GET tra 401 SESSION_EXPIRED -> terminal 401 phai thang latch va xoa sach phien.
    switchGate.completeError(
      const AppAuthFailure(AppAuthFailureKind.sessionExpired),
    );
    await switchFuture;
    await openFuture;

    expect(h.repository.state.phase, AppSessionPhase.signedOut);
    expect(h.store.storedSession, isNull);
    expect(h.repository.deviceState.phase, DeviceDetailPhase.idle);
    expect(h.repository.deviceState.detail, isNull);
  });

  test('PR29-011: PASSWORD_CHANGE_REQUIRED tu device tre khong ghi de pending/quarantine khi password mutation tra unknown outcome', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    final detailGate = Completer<DeviceDetailSnapshot>();
    addTearDown(
      /// Hoan tat detailGate neu test thoat som.
      () {
        if (!detailGate.isCompleted) {
          detailGate.completeError(
            const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
          );
        }
      },
    );
    h.deviceApi.detailGates['$_workspaceA|$_deviceA'] = detailGate;
    final openFuture = h.repository.openDeviceDetail(_deviceA);
    await _flush();

    final changeGate = Completer<void>();
    addTearDown(
      /// Hoan tat changeGate neu test thoat som.
      () {
        if (!changeGate.isCompleted) {
          changeGate.completeError(
            const AppAuthFailure(
              AppAuthFailureKind.networkUnavailable,
              outcomeUnknown: true,
            ),
          );
        }
      },
    );
    h.workspaceApi.changePasswordGate = changeGate;
    final changeFuture = h.repository.changePassword(
      'OldPass123!',
      'NewPass456!',
    );
    expect(h.repository.state.phase, AppSessionPhase.checking);

    // Device tre tra 403 PASSWORD_CHANGE_REQUIRED trong luc changePassword dang in-flight.
    detailGate.completeError(
      const AppAuthFailure(AppAuthFailureKind.passwordChangeRequired),
    );
    await _flush();

    // Mutation ket thuc voi unknown outcome -> phai giu nguyen `pending`/quarantine, khong tro ve `limited`.
    changeGate.completeError(
      const AppAuthFailure(
        AppAuthFailureKind.networkUnavailable,
        outcomeUnknown: true,
      ),
    );
    await changeFuture;
    await openFuture;
    await _flush();

    expect(h.repository.state.phase, AppSessionPhase.pending);
    expect(h.coordinator.page, AppAuthPage.recovery);

    // Admission van bi chan khi dang quarantine/pending.
    h.workspaceApi.changePasswordGate = null;
    await h.repository.changePassword('OldPass123!', 'AnotherPass789!');
    expect(h.repository.state.phase, AppSessionPhase.pending);
  });

  test('PR29-012: cache-hit close/reopen phai goi scoped GET truoc khi mo realtime, xoa khi bi tu choi va gan nhan cached/offline tren UI', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    final snap = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceA,
        'workspaceId': _workspaceA,
        'name': 'Assigned Pump A',
      }),
    );
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] = snap;

    await h.repository.openDeviceDetail(_deviceA);
    await _flush();
    expect(h.repository.deviceState.isCachedSnapshot, isFalse);
    final ws1 = h.realtimeClient.handles.single;
    ws1.emit(
      AppRealtimeAuthenticatedEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
      ),
    );
    await _flush();

    // Dong chi tiet va gia lap bi thu hoi quyen rieng thiet bi (404) du ticket workspace van hop le.
    h.repository.closeDeviceDetail();
    await _flush();
    expect(ws1.closed, isTrue);
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.resourceNotFound);
    final detailCallsBeforeReopen = h.deviceApi.detailCalls.length;
    final ticketCallsBeforeReopen = h.deviceApi.ticketCalls.length;

    await h.repository.openDeviceDetail(_deviceA);
    expect(h.deviceApi.detailCalls.length, detailCallsBeforeReopen + 1);
    expect(h.deviceApi.ticketCalls.length, ticketCallsBeforeReopen);
    expect(h.repository.deviceState.phase, DeviceDetailPhase.notFound);
    expect(h.repository.deviceState.detail, isNull);

    // Cache da bi xoa -> mat mang sau do cung khong hien snapshot cu.
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    await h.repository.openDeviceDetail(_deviceA);
    expect(h.repository.deviceState.detail, isNull);
  });

  testWidgets(
    'PR29-012 widget: gan nhan ban luu tam ngoai tuyen ro rang khi reopen chi doc duoc cache luc offline',
    (tester) async {
      final h = IsolationHarness();
      final snap = DeviceDetailSnapshot.fromJson(
        contract.sampleDetailPayload({
          'id': _deviceA,
          'workspaceId': _workspaceA,
          'name': 'Offline Cached Valve',
        }),
      );
      h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] = snap;

      tester.view.physicalSize = const Size(375, 812);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(home: AppAuthApplication(coordinator: h.coordinator)),
      );
      await tester.runAsync(() => h.coordinator.initialize());
      await tester.pumpAndSettle();

      final workspaceTarget = find.byKey(
        const ValueKey('workspace-select-$_workspaceA'),
      );
      await tester.scrollUntilVisible(
        workspaceTarget,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(workspaceTarget);
      await tester.pumpAndSettle();
      await tester.tap(workspaceTarget);
      await tester.pumpAndSettle();

      final uuidInput = find.byKey(const ValueKey('device-uuid-input'));
      final openBtn = find.byKey(const ValueKey('device-open'));
      await tester.ensureVisible(uuidInput);
      await tester.pumpAndSettle();
      await tester.enterText(uuidInput, _deviceA);
      await tester.ensureVisible(openBtn);
      await tester.pumpAndSettle();
      await tester.tap(openBtn);
      await tester.pumpAndSettle();
      expect(find.text('Offline Cached Valve'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('device-cached-snapshot-banner')),
        findsNothing,
      );

      // Dong man hinh chi tiet qua nut Back roi mo lai trong tinh trang mat mang -> hien snapshot cache co gan nhan va khoa control.
      final backBtn = find.byKey(const ValueKey('device-back'));
      await tester.ensureVisible(backBtn);
      await tester.pumpAndSettle();
      await tester.tap(backBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('session-summary')), findsOneWidget);
      h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
          const AppAuthFailure(AppAuthFailureKind.networkUnavailable);

      await tester.ensureVisible(uuidInput);
      await tester.pumpAndSettle();
      await tester.enterText(uuidInput, _deviceA);
      await tester.ensureVisible(openBtn);
      await tester.pumpAndSettle();
      await tester.tap(openBtn);
      await tester.pumpAndSettle();

      expect(find.text('Offline Cached Valve'), findsWidgets);
      expect(
        find.byKey(const ValueKey('device-cached-snapshot-banner')),
        findsOneWidget,
      );
      // PR29-N01: Nhan "Ban luu tam ngoai tuyen" chi xuat hien dung 1 lan trong the trang thai.
      expect(find.text('Bản lưu tạm ngoại tuyến'), findsOneWidget);
      final controlButton = tester.widget<FilledButton>(
        find.byKey(const ValueKey('device-control-fan')),
      );
      expect(controlButton.onPressed, isNull);
      expect(tester.takeException(), isNull);

      await tester.runAsync(() => h.coordinator.close());
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  test('PR29-010 unknown POST: device GET 401 terminal cung session khi password POST tra unknown van don credential ma khong sua ket qua POST, va 401 the he cu khong don phien moi', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);
    final sessionGen1 = h.repository.sessionGeneration;

    final observedStates = <AppSessionState>[];
    final sub = h.repository.changes.listen(observedStates.add);
    addTearDown(sub.cancel);

    final detailGate = Completer<DeviceDetailSnapshot>();
    addTearDown(
      /// Hoan tat detailGate neu test thoat som.
      () {
        if (!detailGate.isCompleted) {
          detailGate.completeError(
            const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
          );
        }
      },
    );
    h.deviceApi.detailGates['$_workspaceA|$_deviceA'] = detailGate;
    final openFuture = h.repository.openDeviceDetail(_deviceA);
    await _flush();

    final changeGate = Completer<void>();
    addTearDown(
      /// Hoan tat changeGate neu test thoat som.
      () {
        if (!changeGate.isCompleted) {
          changeGate.completeError(
            const AppAuthFailure(
              AppAuthFailureKind.networkUnavailable,
              outcomeUnknown: true,
            ),
          );
        }
      },
    );
    h.workspaceApi.changePasswordGate = changeGate;
    final changeFuture = h.repository.changePassword(
      'OldPass123!',
      'NewPass456!',
    );
    expect(h.repository.state.phase, AppSessionPhase.checking);

    // Scoped device GET nhan 401 terminal tren CUNG session trong luc changePassword POST dang active.
    detailGate.completeError(
      const AppAuthFailure(AppAuthFailureKind.sessionExpired),
    );
    await _flush();

    // Sau do changePassword POST ket thuc voi ket qua chua xac dinh (`outcomeUnknown: true`).
    changeGate.completeError(
      const AppAuthFailure(
        AppAuthFailureKind.networkUnavailable,
        outcomeUnknown: true,
      ),
    );
    await changeFuture;
    await openFuture;
    await _flush();

    // 1) Khong bien ket qua POST thanh da biet: phase `pending` voi `outcomeUnknown: true` phai duoc phat tu POST.
    expect(
      observedStates.any(
        /// Xac nhan phat trang thai `pending` voi `outcomeUnknown == true` tu password POST.
        (s) =>
            s.phase == AppSessionPhase.pending &&
            (s.failure?.outcomeUnknown ?? false),
      ),
      isTrue,
    );
    // 2) Terminal 401 cung phien van don sach credential khoi store/RAM va dua ve signedOut.
    expect(h.repository.state.phase, AppSessionPhase.signedOut);
    expect(h.store.storedSession, isNull);
    expect(h.repository.sessionGeneration, greaterThan(sessionGen1));
    expect(h.repository.deviceState.phase, DeviceDetailPhase.idle);
    expect(h.repository.deviceState.detail, isNull);

    // 3) Kiem tra the he cu: 401 den muon tu session 1 KHONG duoc don credential `pending` cua session 2 moi.
    final h2 = IsolationHarness();
    addTearDown(h2.coordinator.close);
    await _bootstrapWorkspaceA(h2);

    final oldDetailGate = Completer<DeviceDetailSnapshot>();
    addTearDown(
      /// Hoan tat oldDetailGate neu test thoat som.
      () {
        if (!oldDetailGate.isCompleted) {
          oldDetailGate.completeError(
            const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
          );
        }
      },
    );
    h2.deviceApi.detailGates['$_workspaceA|$_deviceA'] = oldDetailGate;
    final oldOpenFuture = h2.repository.openDeviceDetail(_deviceA);
    await _flush();

    // Logout khoi session 1 va dang nhap session 2 moi.
    await h2.repository.logout();
    expect(h2.repository.state.phase, AppSessionPhase.signedOut);
    h2.auth.result = session.issuedSession(
      expiry: h2.currentTime.add(const Duration(hours: 2)),
    );
    await h2.repository.login(session.sessionEmail, session.privatePassword);
    expect(h2.repository.state.phase, AppSessionPhase.full);
    final sessionGen2 = h2.repository.sessionGeneration;

    // Tren session 2, password POST tra unknown outcome -> giu pending va credential tren disk.
    h2.workspaceApi.changePasswordGate = null;
    h2.workspaceApi.changePasswordFailure = const AppAuthFailure(
      AppAuthFailureKind.networkUnavailable,
      outcomeUnknown: true,
    );
    await h2.repository.changePassword('OldPass123!', 'NewPass456!');
    expect(h2.repository.state.phase, AppSessionPhase.pending);
    expect(h2.store.storedSession?.token, session.sessionToken);

    // Bay gio 401 muôn tu device GET cua session 1 moi toi -> TUYET DOI KHONG don credential cua session 2!
    oldDetailGate.completeError(
      const AppAuthFailure(AppAuthFailureKind.sessionExpired),
    );
    await oldOpenFuture;
    await _flush();

    expect(h2.repository.sessionGeneration, sessionGen2);
    expect(h2.repository.state.phase, AppSessionPhase.pending);
    expect(h2.store.storedSession?.token, session.sessionToken);
  });

  test('PR29-012 reconnect TTL: reconnectDeviceRealtime giu offline label trong 15p va xoa detail o phut 16 duoi cache cap', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    final snap = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceA,
        'workspaceId': _workspaceA,
        'name': 'TTL Reconnect Sensor',
      }),
    );
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] = snap;

    // Chi nap dung 1 thiet bi (duoi xa cap 32) o phut 0.
    await h.repository.openDeviceDetail(_deviceA);
    await _flush();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.isCachedSnapshot, isFalse);

    // O phut +10 (con trong TTL 15p), reconnect khi mat mang giu snapshot kem nhan offline.
    h.currentTime = h.currentTime.add(const Duration(minutes: 10));
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    await h.repository.reconnectDeviceRealtime();

    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.detail?.name, 'TTL Reconnect Sensor');
    expect(h.repository.deviceState.isCachedSnapshot, isTrue);
    expect(
      h.repository.deviceState.realtimePhase,
      RealtimeConnectionPhase.failed,
    );

    // O phut +16 (qua TTL 15p, du chi co 1 muc duoi cap), reconnect khi mat mang phai xoa detail het han.
    h.currentTime = h.currentTime.add(const Duration(minutes: 6));
    await h.repository.reconnectDeviceRealtime();

    expect(
      h.repository.deviceState.phase,
      DeviceDetailPhase.networkUnavailable,
    );
    expect(h.repository.deviceState.detail, isNull);
    expect(h.repository.deviceState.isCachedSnapshot, isFalse);
  });

  test('PR29-010 suspend/resume offline: 401 cung phien khi password POST unknown -> suspend -> resume mat mang van don sach credential va signedOut', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);
    final sessionGen1 = h.repository.sessionGeneration;

    final detailGate = Completer<DeviceDetailSnapshot>();
    addTearDown(
      /// Hoan tat detailGate neu test thoat som.
      () {
        if (!detailGate.isCompleted) {
          detailGate.completeError(
            const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
          );
        }
      },
    );
    h.deviceApi.detailGates['$_workspaceA|$_deviceA'] = detailGate;
    final openFuture = h.repository.openDeviceDetail(_deviceA);
    await _flush();

    final changeGate = Completer<void>();
    addTearDown(
      /// Hoan tat changeGate neu test thoat som.
      () {
        if (!changeGate.isCompleted) {
          changeGate.completeError(
            const AppAuthFailure(
              AppAuthFailureKind.networkUnavailable,
              outcomeUnknown: true,
            ),
          );
        }
      },
    );
    h.workspaceApi.changePasswordGate = changeGate;
    final changeFuture = h.repository.changePassword(
      'OldPass123!',
      'NewPass456!',
    );

    // 1) Nhan 401 terminal cung phien trong luc POST dang pending, sau do app chuyen nen (`suspend`) truoc khi POST xong.
    detailGate.completeError(
      const AppAuthFailure(AppAuthFailureKind.sessionExpired),
    );
    await _flush();
    h.repository.suspend();

    // 2) Trong luc app dang suspend, password POST ket thuc voi `outcomeUnknown: true`.
    changeGate.completeError(
      const AppAuthFailure(
        AppAuthFailureKind.networkUnavailable,
        outcomeUnknown: true,
      ),
    );
    await changeFuture;
    await openFuture;
    await _flush();

    // 3) Quay lai foreground khi `/me` mat mang: credential da bi 401 terminal phai bi xoa sach ma khong can goi `/me`.
    final profileCallsBeforeResume = h.auth.profileTokens.length;
    h.auth.profileFailure = const AppAuthFailure(
      AppAuthFailureKind.networkUnavailable,
    );
    await h.repository.resume();

    expect(h.auth.profileTokens.length, profileCallsBeforeResume);
    expect(h.repository.state.phase, AppSessionPhase.signedOut);
    expect(h.store.storedSession, isNull);
    expect(h.repository.sessionGeneration, greaterThan(sessionGen1));
    expect(h.repository.deviceState.phase, DeviceDetailPhase.idle);

    // 4) Phien moi dang nhap sau khong bi anh huong boi 401 tu the he cu.
    h.auth.profileFailure = null;
    h.auth.result = session.issuedSession(
      expiry: h.currentTime.add(const Duration(hours: 2)),
    );
    await h.repository.login(session.sessionEmail, session.privatePassword);
    expect(h.repository.state.phase, AppSessionPhase.full);
    expect(h.store.storedSession?.token, session.sessionToken);
  });

  test('PR29-012 idle TTL: man hinh cache offline mo o phut +10 tu an detail o phut +16 khong can retry, nhung ban 200 moi thay the van song sot', () async {
    final h = IsolationHarness(deterministicTimers: true);
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    final snap = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceA,
        'workspaceId': _workspaceA,
        'name': 'Idle TTL Pump',
      }),
    );
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] = snap;

    // Tai thanh cong o phut 0.
    await h.repository.openDeviceDetail(_deviceA);
    await _flush();

    // Phut +10 mo lai khi mat mang -> hien snapshot cache va dat timer han phut +15.
    h.repository.closeDeviceDetail();
    h.currentTime = h.currentTime.add(const Duration(minutes: 10));
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    await h.repository.openDeviceDetail(_deviceA);
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.isCachedSnapshot, isTrue);

    // Dung yen toi phut +16 -> detail tu bien mat ma khong goi lai API.
    final detailCallsAtOffline = h.deviceApi.detailCalls.length;
    h.currentTime = h.currentTime.add(const Duration(minutes: 6));
    h.timers.fireDue();
    expect(h.deviceApi.detailCalls.length, detailCallsAtOffline);
    expect(
      h.repository.deviceState.phase,
      DeviceDetailPhase.networkUnavailable,
    );
    expect(h.repository.deviceState.detail, isNull);
    expect(h.repository.deviceState.isCachedSnapshot, isFalse);

    // Kich ban B: nap 200 OK moi thay the truoc khi het han -> callback timer cu khong duoc xoa du lieu moi.
    h.deviceApi.failuresByWorkspaceDevice.remove('$_workspaceA|$_deviceA');
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        DeviceDetailSnapshot.fromJson(
          contract.sampleDetailPayload({
            'id': _deviceA,
            'workspaceId': _workspaceA,
            'name': 'Idle TTL Pump Refreshed',
          }),
        );
    await h.repository.openDeviceDetail(_deviceA);
    await _flush();

    // Mat mang mo offline o +10p, nhung sau do user refresh 200 OK truoc +16p.
    h.repository.closeDeviceDetail();
    h.currentTime = h.currentTime.add(const Duration(minutes: 10));
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    await h.repository.openDeviceDetail(_deviceA);
    expect(h.repository.deviceState.isCachedSnapshot, isTrue);

    h.deviceApi.failuresByWorkspaceDevice.remove('$_workspaceA|$_deviceA');
    await h.repository.openDeviceDetail(_deviceA, bypassCache: true);
    await _flush();
    expect(h.repository.deviceState.isCachedSnapshot, isFalse);

    h.currentTime = h.currentTime.add(const Duration(minutes: 6));
    h.timers.fireDue();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.detail?.name, 'Idle TTL Pump Refreshed');
  });

  test('Late scoped denial: GET/ticket 403/404 den sau khi dong man hoac chuyen thiet bi van xoa dung cache, giu thiet bi khac va chan doc cu hoi sinh', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    final snapA = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceA,
        'workspaceId': _workspaceA,
        'name': 'Denied Device A',
      }),
    );
    final snapB = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceB,
        'workspaceId': _workspaceA,
        'name': 'Surviving Device B',
      }),
    );
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] = snapA;
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceB'] = snapB;

    // Nap ca A va B vao cache workspace A.
    await h.repository.openDeviceDetail(_deviceA);
    await _flush();
    await h.repository.openDeviceDetail(_deviceB);
    await _flush();

    // 1) Bat dau lam moi A va dong man (`closeDeviceDetail`) truoc khi GET A tra 404.
    final olderPendingGateA = Completer<DeviceDetailSnapshot>();
    final refreshDeniedGateA = Completer<DeviceDetailSnapshot>();
    addTearDown(
      /// Don gate neu test ket thuc som.
      () {
        if (!olderPendingGateA.isCompleted) {
          olderPendingGateA.completeError(
            const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
          );
        }
        if (!refreshDeniedGateA.isCompleted) {
          refreshDeniedGateA.completeError(
            const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
          );
        }
      },
    );
    var stage = 0;
    h.deviceApi.detailHandler = (_, _, deviceId) {
      if (deviceId == _deviceA && stage == 0) {
        stage = 1;
        return olderPendingGateA.future;
      }
      if (deviceId == _deviceA && stage == 1) {
        stage = 2;
        return refreshDeniedGateA.future;
      }
      throw const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    };

    final oldReadA = h.repository.openDeviceDetail(_deviceA, bypassCache: true);
    final refreshA = h.repository.openDeviceDetail(_deviceA, bypassCache: true);
    h.repository.closeDeviceDetail();
    // Mo san B offline/active trong workspace A.
    h.deviceApi.detailHandler = null;
    await h.repository.openDeviceDetail(_deviceB);
    await _flush();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.detail?.name, 'Surviving Device B');

    // Refresh A tra 404 muon sau khi da dong A & dang mo B -> phai xoa cache A nhung GIU B!
    refreshDeniedGateA.completeError(
      const AppAuthFailure(AppAuthFailureKind.resourceNotFound),
    );
    await refreshA;
    await _flush();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.detail?.name, 'Surviving Device B');

    // Doc cu 200 OK cua A den sau 404 khong duoc lam du lieu bi tu choi hoi sinh.
    olderPendingGateA.complete(snapA);
    await oldReadA;
    await _flush();

    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    await h.repository.openDeviceDetail(_deviceA);
    expect(
      h.repository.deviceState.phase,
      DeviceDetailPhase.networkUnavailable,
    );
    expect(h.repository.deviceState.detail, isNull);

    // B van mo duoc tu cache hop le trong tinh trang mat mang.
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceB'] =
        const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    await h.repository.openDeviceDetail(_deviceB);
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.detail?.name, 'Surviving Device B');

    // 2) Ticket 404 sau khi dong A van xoa cache A ma giu B; Ticket 403 sau khi dong man xoa cache workspace A ma khong anh huong phien sau.
    final ticket404Gate = Completer<RealtimeTicketResponse>();
    addTearDown(
      /// Hoan tat ticket404Gate neu test thoat som.
      () {
        if (!ticket404Gate.isCompleted) {
          ticket404Gate.completeError(
            const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
          );
        }
      },
    );
    h.deviceApi.failuresByWorkspaceDevice.remove('$_workspaceA|$_deviceA');
    await h.repository.openDeviceDetail(_deviceA);
    await _flush();

    h.deviceApi.ticketGates[_workspaceA] = ticket404Gate;
    final openAWithTicketGate = h.repository.openDeviceDetail(
      _deviceA,
      bypassCache: true,
    );
    await _flush();
    h.repository.closeDeviceDetail();
    ticket404Gate.completeError(
      const AppAuthFailure(AppAuthFailureKind.resourceNotFound),
    );
    await openAWithTicketGate;
    await _flush();

    h.deviceApi.ticketGates.clear();
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    await h.repository.openDeviceDetail(_deviceA);
    expect(
      h.repository.deviceState.phase,
      DeviceDetailPhase.networkUnavailable,
    );
    await h.repository.openDeviceDetail(_deviceB);
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.detail?.name, 'Surviving Device B');

    h.deviceApi.failuresByWorkspaceDevice.remove('$_workspaceA|$_deviceB');
    final ticket403Gate = Completer<RealtimeTicketResponse>();
    addTearDown(
      /// Hoan tat ticket403Gate neu test thoat som.
      () {
        if (!ticket403Gate.isCompleted) {
          ticket403Gate.completeError(
            const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
          );
        }
      },
    );
    h.deviceApi.ticketGates[_workspaceA] = ticket403Gate;
    final openBWithTicketGate = h.repository.openDeviceDetail(_deviceB);
    await _flush();
    h.repository.closeDeviceDetail();

    ticket403Gate.completeError(
      const AppAuthFailure(AppAuthFailureKind.permissionDenied),
    );
    await openBWithTicketGate;
    await _flush();

    h.deviceApi.ticketGates.clear();
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceB'] =
        const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    await h.repository.openDeviceDetail(_deviceB);
    expect(
      h.repository.deviceState.phase,
      DeviceDetailPhase.networkUnavailable,
    );
    expect(h.repository.deviceState.detail, isNull);

    // Dang xuat va dang nhap lai o phien moi van hoat dong binh thuong.
    await h.repository.logout();
    h.auth.result = session.issuedSession(
      expiry: h.currentTime.add(const Duration(hours: 2)),
    );
    await h.repository.login(session.sessionEmail, session.privatePassword);
    await h.repository.loadWorkspaces();
    await h.repository.selectWorkspace(_workspaceA);
    h.deviceApi.failuresByWorkspaceDevice.remove('$_workspaceA|$_deviceB');
    await h.repository.openDeviceDetail(_deviceB);
    await _flush();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.detail?.name, 'Surviving Device B');
  });

  testWidgets(
    'Presence invalidation: su kien WS OFFLINE goi GET cung subscription o revision cau hinh khong doi, cap nhat UI, gop <=3 vong va stale khi loi',
    (tester) async {
      final h = IsolationHarness();
      final onlineSnap = DeviceDetailSnapshot.fromJson(
        contract.sampleDetailPayload({
          'id': _deviceA,
          'workspaceId': _workspaceA,
          'name': 'Live Presence Fan',
          'lifecycle': 'ACTIVE',
          'connectivity': 'ONLINE',
          'credentialStatus': 'ACTIVE',
          'maintenance': 'NONE',
          'revision': 1,
          'lastSeen': '2026-11-27T05:09:58Z',
          'snapshotAt': '2026-11-27T05:10:00Z',
        }),
      );
      final offlineSnap = DeviceDetailSnapshot.fromJson(
        contract.sampleDetailPayload({
          'id': _deviceA,
          'workspaceId': _workspaceA,
          'name': 'Live Presence Fan',
          'lifecycle': 'ACTIVE',
          'connectivity': 'OFFLINE',
          'credentialStatus': 'ACTIVE',
          'maintenance': 'NONE',
          'revision': 1,
          'lastSeen': '2026-11-27T05:11:05Z',
          'snapshotAt': '2026-11-27T05:11:06Z',
        }),
      );
      h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
          onlineSnap;

      tester.view.physicalSize = const Size(375, 812);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(home: AppAuthApplication(coordinator: h.coordinator)),
      );
      await tester.runAsync(() => h.coordinator.initialize());
      await tester.pumpAndSettle();

      final workspaceTarget = find.byKey(
        const ValueKey('workspace-select-$_workspaceA'),
      );
      await tester.scrollUntilVisible(
        workspaceTarget,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(workspaceTarget);
      await tester.pumpAndSettle();
      await tester.tap(workspaceTarget);
      await tester.pumpAndSettle();

      final uuidInput = find.byKey(const ValueKey('device-uuid-input'));
      final openBtn = find.byKey(const ValueKey('device-open'));
      await tester.ensureVisible(uuidInput);
      await tester.pumpAndSettle();
      await tester.enterText(uuidInput, _deviceA);
      await tester.ensureVisible(openBtn);
      await tester.pumpAndSettle();
      await tester.tap(openBtn);
      await tester.pumpAndSettle();

      expect(find.text('Trực tuyến'), findsOneWidget);
      final wsHandle = h.realtimeClient.handles.single;
      wsHandle.emit(
        AppRealtimeAuthenticatedEvent(
          workspaceId: _workspaceA,
          contextGeneration: h.coordinator.contextGeneration,
        ),
      );
      await tester.pumpAndSettle();

      // 1) Presence OFFLINE moi (rev 5) dù config `revision` vẫn = 1: refetch GET trên ĐÚNG subscription hiện tại.
      final detailCallsBeforeEvent = h.deviceApi.detailCalls.length;
      final handlesBeforeEvent = h.realtimeClient.handles.length;
      h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
          offlineSnap;
      wsHandle.emit(
        AppRealtimeFrameEvent(
          workspaceId: _workspaceA,
          contextGeneration: h.coordinator.contextGeneration,
          frame: RealtimeEventFrame(
            eventId: '00000000-0000-4000-8000-000000000505',
            type: 'device.presence.changed',
            workspaceId: _workspaceA,
            resourceId: _deviceA,
            revision: 5,
            occurredAt: DateTime.utc(2026, 11, 27, 5, 11, 5),
            connectivityTo: DeviceConnectivity.offline,
            lastSeen: DateTime.utc(2026, 11, 27, 5, 11, 5),
          ),
        ),
      );
      await tester.runAsync(_flush);
      await tester.pumpAndSettle();

      expect(h.realtimeClient.handles.length, handlesBeforeEvent);
      expect(h.deviceApi.detailCalls.length, detailCallsBeforeEvent + 1);
      expect(find.text('Ngoại tuyến'), findsWidgets);
      expect(find.text('2026-11-27T05:11:05.000Z'), findsOneWidget);
      expect(find.byKey(const ValueKey('device-stale-banner')), findsNothing);
      final controlBtn = tester.widget<FilledButton>(
        find.byKey(const ValueKey('device-control-fan')),
      );
      expect(controlBtn.onPressed, isNull);

      // 2) Su kien trung revision (5) hoac cu hon (4) KHONG goi them GET va KHONG lam lui UI.
      wsHandle.emit(
        AppRealtimeFrameEvent(
          workspaceId: _workspaceA,
          contextGeneration: h.coordinator.contextGeneration,
          frame: RealtimeEventFrame(
            eventId: '00000000-0000-4000-8000-000000000504',
            type: 'device.presence.changed',
            workspaceId: _workspaceA,
            resourceId: _deviceA,
            revision: 4,
            occurredAt: DateTime.utc(2026, 11, 27, 5, 9, 59),
            connectivityTo: DeviceConnectivity.online,
            lastSeen: DateTime.utc(2026, 11, 27, 5, 9, 59),
          ),
        ),
      );
      wsHandle.emit(
        AppRealtimeFrameEvent(
          workspaceId: _workspaceA,
          contextGeneration: h.coordinator.contextGeneration,
          frame: RealtimeEventFrame(
            eventId: '00000000-0000-4000-8000-000000000505',
            type: 'device.presence.changed',
            workspaceId: _workspaceA,
            resourceId: _deviceA,
            revision: 5,
            occurredAt: DateTime.utc(2026, 11, 27, 5, 11, 5),
            connectivityTo: DeviceConnectivity.online,
          ),
        ),
      );
      await tester.runAsync(_flush);
      await tester.pumpAndSettle();
      expect(h.deviceApi.detailCalls.length, detailCallsBeforeEvent + 1);
      expect(find.text('Ngoại tuyến'), findsWidgets);

      // 3) Burst invalidation trong luc refetch bi loi mang -> giu nguyen socket & danh dau stale, khoa dieu khien.
      h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
          const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
      wsHandle.emit(
        AppRealtimeFrameEvent(
          workspaceId: _workspaceA,
          contextGeneration: h.coordinator.contextGeneration,
          frame: RealtimeEventFrame(
            eventId: '00000000-0000-4000-8000-000000000506',
            type: 'device.presence.changed',
            workspaceId: _workspaceA,
            resourceId: _deviceA,
            revision: 6,
            occurredAt: DateTime.utc(2026, 11, 27, 5, 11, 20),
            connectivityTo: DeviceConnectivity.online,
          ),
        ),
      );
      await tester.runAsync(_flush);
      await tester.pumpAndSettle();
      expect(wsHandle.closed, isFalse);
      expect(h.repository.deviceState.isPresenceStale, isTrue);
      expect(find.byKey(const ValueKey('device-stale-banner')), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey('device-control-fan')),
            )
            .onPressed,
        isNull,
      );

      // Khoi phuc trang thai dong bo truoc khi kiem tra burst gop vong.
      h.deviceApi.failuresByWorkspaceDevice.remove('$_workspaceA|$_deviceA');
      h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
          onlineSnap;
      await tester.runAsync(
        () => h.coordinator.openDeviceDetail(
          _deviceA,
          expectedGeneration: h.coordinator.generation,
          bypassCache: true,
        ),
      );
      await tester.pumpAndSettle();
      final wsBurst = h.realtimeClient.handles.last;
      wsBurst.emit(
        AppRealtimeAuthenticatedEvent(
          workspaceId: _workspaceA,
          contextGeneration: h.coordinator.contextGeneration,
        ),
      );
      await tester.runAsync(_flush);
      await tester.pumpAndSettle();

      // 4) Gop toi da <=3 vong khi su kien lien tuc den trong luc fetch, va switch workspace giua fetch loai ket qua tre.
      var roundCalls = 0;
      h.deviceApi.detailHandler = (_, _, _) async {
        roundCalls++;
        final nextRev = 7 + roundCalls;
        wsBurst.emit(
          AppRealtimeFrameEvent(
            workspaceId: _workspaceA,
            contextGeneration: h.coordinator.contextGeneration,
            frame: RealtimeEventFrame(
              eventId: '00000000-0000-4000-8000-00000000060$roundCalls',
              type: 'device.presence.changed',
              workspaceId: _workspaceA,
              resourceId: _deviceA,
              revision: nextRev,
              occurredAt: DateTime.utc(2026, 11, 27, 5, 12, roundCalls),
              connectivityTo: DeviceConnectivity.online,
            ),
          ),
        );
        // Nhuong microtask de Stream broadcast phat frame trong luc GET con dang cho.
        await _flush();
        return onlineSnap;
      };
      wsBurst.emit(
        AppRealtimeFrameEvent(
          workspaceId: _workspaceA,
          contextGeneration: h.coordinator.contextGeneration,
          frame: RealtimeEventFrame(
            eventId: '00000000-0000-4000-8000-000000000507',
            type: 'device.presence.changed',
            workspaceId: _workspaceA,
            resourceId: _deviceA,
            revision: 7,
            occurredAt: DateTime.utc(2026, 11, 27, 5, 11, 30),
            connectivityTo: DeviceConnectivity.online,
          ),
        ),
      );
      for (var i = 0; i < 8; i++) {
        await tester.runAsync(_flush);
      }
      await tester.pumpAndSettle();
      expect(roundCalls, 3);
      expect(h.repository.deviceState.isPresenceStale, isTrue);

      // Khoi phuc lai truoc khi thu switch workspace luc mot refetch tre dang cho.
      h.deviceApi.detailHandler = null;
      await tester.runAsync(
        () => h.coordinator.openDeviceDetail(
          _deviceA,
          expectedGeneration: h.coordinator.generation,
          bypassCache: true,
        ),
      );
      await tester.pumpAndSettle();
      final wsSwitch = h.realtimeClient.handles.last;
      wsSwitch.emit(
        AppRealtimeAuthenticatedEvent(
          workspaceId: _workspaceA,
          contextGeneration: h.coordinator.contextGeneration,
        ),
      );
      await tester.runAsync(_flush);
      await tester.pumpAndSettle();

      // Switch sang workspace B khi mot refetch tre dang cho -> ket qua tre khong lam lech workspace B.
      final lateGate = Completer<DeviceDetailSnapshot>();
      addTearDown(
        /// Dam bao lateGate hoan tat neu test ket thuc som.
        () {
          if (!lateGate.isCompleted) {
            lateGate.complete(offlineSnap);
          }
        },
      );
      h.deviceApi.detailHandler = (_, _, _) => lateGate.future;
      wsSwitch.emit(
        AppRealtimeFrameEvent(
          workspaceId: _workspaceA,
          contextGeneration: h.coordinator.contextGeneration,
          frame: RealtimeEventFrame(
            eventId: '00000000-0000-4000-8000-000000000599',
            type: 'device.presence.changed',
            workspaceId: _workspaceA,
            resourceId: _deviceA,
            revision: 99,
            occurredAt: DateTime.utc(2026, 11, 27, 5, 15, 0),
            connectivityTo: DeviceConnectivity.offline,
          ),
        ),
      );
      await tester.runAsync(_flush);
      await tester.runAsync(() => h.repository.selectWorkspace(_workspaceB));
      lateGate.complete(offlineSnap);
      await tester.runAsync(_flush);
      expect(h.repository.deviceState.phase, DeviceDetailPhase.idle);
      expect(h.repository.deviceState.detail, isNull);

      await tester.runAsync(() => h.coordinator.close());
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    },
  );

  test('PR29-FE-013: 403/404 den khi reconnect GET dang pending phai che ngay detail LIVE cu, van giu ban 200 hop le moi hon', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    final initialSnap = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceA,
        'workspaceId': _workspaceA,
        'name': 'Live Authorized Pump',
      }),
    );
    final newerSnap = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceA,
        'workspaceId': _workspaceA,
        'name': 'Newer Legit Pump',
      }),
    );
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        initialSnap;

    // 1) Dang hien thi detail LIVE (`isCachedSnapshot == false`).
    await h.repository.openDeviceDetail(_deviceA);
    await _flush();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.isCachedSnapshot, isFalse);
    expect(h.repository.deviceState.detail?.name, 'Live Authorized Pump');

    // Bat dau reconnect #1 (se bi 404) va reconnect #2 dang pending (`_deviceRequestCounter` da nhay).
    final deniedReconnectGate = Completer<DeviceDetailSnapshot>();
    final pendingReconnectGate = Completer<DeviceDetailSnapshot>();
    addTearDown(
      /// Hoan tat hai gate reconnect neu test ket thuc som.
      () {
        if (!deniedReconnectGate.isCompleted) {
          deniedReconnectGate.completeError(
            const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
          );
        }
        if (!pendingReconnectGate.isCompleted) {
          pendingReconnectGate.completeError(
            const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
          );
        }
      },
    );
    var callStage = 0;
    h.deviceApi.detailHandler = (_, _, _) {
      callStage++;
      if (callStage == 1) return deniedReconnectGate.future;
      if (callStage == 2) return pendingReconnectGate.future;
      return Future.value(newerSnap);
    };

    final reconnect1 = h.repository.reconnectDeviceRealtime();
    final reconnect2 = h.repository.reconnectDeviceRealtime();
    await _flush();

    // 404 cua reconnect #1 ve trong luc reconnect #2 van pending -> PHAI che ngay live detail + xoa cache!
    deniedReconnectGate.completeError(
      const AppAuthFailure(AppAuthFailureKind.resourceNotFound),
    );
    await reconnect1;
    await _flush();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.notFound);
    expect(h.repository.deviceState.detail, isNull);

    // Cho reconnect #2 fails offline -> khong duoc roi ve cache da xoa.
    pendingReconnectGate.completeError(
      const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
    );
    await reconnect2;
    await _flush();
    expect(
      h.repository.deviceState.phase,
      DeviceDetailPhase.networkUnavailable,
    );
    expect(h.repository.deviceState.detail, isNull);

    // 2) Kich ban nguoc: reconnect #2 tra 200 OK moi hon TRUOC khi 403/404 cu den muon -> GIU ban 200 OK moi.
    h.deviceApi.detailHandler = null;
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        initialSnap;
    await h.repository.openDeviceDetail(_deviceA);
    await _flush();

    final lateDenialGate = Completer<DeviceDetailSnapshot>();
    final fastLegitGate = Completer<DeviceDetailSnapshot>();
    addTearDown(
      /// Hoan tat gate neu test ket thuc som.
      () {
        if (!lateDenialGate.isCompleted) {
          lateDenialGate.completeError(
            const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
          );
        }
        if (!fastLegitGate.isCompleted) {
          fastLegitGate.completeError(
            const AppAuthFailure(AppAuthFailureKind.networkUnavailable),
          );
        }
      },
    );
    var stage2 = 0;
    h.deviceApi.detailHandler = (_, _, _) {
      stage2++;
      if (stage2 == 1) return lateDenialGate.future;
      if (stage2 == 2) return fastLegitGate.future;
      return Future.value(newerSnap);
    };

    final olderReconnect = h.repository.reconnectDeviceRealtime();
    final newerReconnect = h.repository.reconnectDeviceRealtime();
    await _flush();

    fastLegitGate.complete(newerSnap);
    await newerReconnect;
    await _flush();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.detail?.name, 'Newer Legit Pump');

    lateDenialGate.completeError(
      const AppAuthFailure(AppAuthFailureKind.permissionDenied),
    );
    await olderReconnect;
    await _flush();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.ready);
    expect(h.repository.deviceState.detail?.name, 'Newer Legit Pump');
  });

  test('PR29-FE-014: sau AUTHENTICATED WS goi scoped detail GET de hoi tu gap dau tien va huy neu doi context', () async {
    final h = IsolationHarness();
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    final initialOnline = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceA,
        'workspaceId': _workspaceA,
        'name': 'Gap Sensor',
        'connectivity': 'ONLINE',
        'revision': 1,
        'lastSeen': '2026-11-27T05:09:58Z',
      }),
    );
    final convergedOffline = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceA,
        'workspaceId': _workspaceA,
        'name': 'Gap Sensor',
        'connectivity': 'OFFLINE',
        'revision': 1,
        'lastSeen': '2026-11-27T05:10:02Z',
      }),
    );
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        initialOnline;

    await h.repository.openDeviceDetail(_deviceA);
    await _flush();
    expect(
      h.repository.deviceState.detail?.connectivity,
      DeviceConnectivity.online,
    );

    // Server doi sang OFFLINE trong khoang gap giua GET dau va WS AUTHENTICATED ACK.
    final callsBeforeAck = h.deviceApi.detailCalls.length;
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        convergedOffline;
    final ws1 = h.realtimeClient.handles.single;
    ws1.emit(
      AppRealtimeAuthenticatedEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
      ),
    );
    await _flush();

    expect(h.deviceApi.detailCalls.length, callsBeforeAck + 1);
    expect(
      h.repository.deviceState.realtimePhase,
      RealtimeConnectionPhase.authenticated,
    );
    expect(h.repository.deviceState.isPresenceStale, isFalse);
    expect(
      h.repository.deviceState.detail?.connectivity,
      DeviceConnectivity.offline,
    );
    expect(
      h.repository.deviceState.detail?.lastSeen,
      DateTime.utc(2026, 11, 27, 5, 10, 2),
    );

    // Neu user switch workspace trong luc ACK refetch dang cho -> ket qua muon bi bo qua an toan.
    final ackGate = Completer<DeviceDetailSnapshot>();
    addTearDown(
      /// Hoan tat ackGate neu test ket thuc som.
      () {
        if (!ackGate.isCompleted) {
          ackGate.complete(initialOnline);
        }
      },
    );
    h.deviceApi.detailHandler = (callIdx, _, _) {
      if (callIdx <= callsBeforeAck + 1) {
        return Future.value(initialOnline);
      }
      return ackGate.future;
    };
    await h.repository.openDeviceDetail(_deviceA, bypassCache: true);
    await _flush();
    final ws2 = h.realtimeClient.handles.last;
    ws2.emit(
      AppRealtimeAuthenticatedEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
      ),
    );
    await _flush();

    await h.repository.selectWorkspace(_workspaceB);
    ackGate.complete(convergedOffline);
    await _flush();
    expect(h.repository.deviceState.phase, DeviceDetailPhase.idle);
    expect(h.repository.deviceState.detail, isNull);
  });

  test('PR29-FE-015: sau loi/qua gioi han vong invalidation dat lich retry co tre, hoi tu khi stream yen va huy sach khi doi context/tai khoan', () async {
    final h = IsolationHarness(deterministicTimers: true);
    addTearDown(h.coordinator.close);
    await _bootstrapWorkspaceA(h);

    final onlineSnap = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceA,
        'workspaceId': _workspaceA,
        'name': 'Backoff Sensor',
        'connectivity': 'ONLINE',
        'lastSeen': '2026-11-27T05:10:00Z',
      }),
    );
    final recoveredOffline = DeviceDetailSnapshot.fromJson(
      contract.sampleDetailPayload({
        'id': _deviceA,
        'workspaceId': _workspaceA,
        'name': 'Backoff Sensor',
        'connectivity': 'OFFLINE',
        'lastSeen': '2026-11-27T05:12:00Z',
      }),
    );
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        onlineSnap;

    await h.repository.openDeviceDetail(_deviceA);
    await _flush();
    final ws1 = h.realtimeClient.handles.single;
    ws1.emit(
      AppRealtimeAuthenticatedEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
      ),
    );
    await _flush();

    // 1) Burst >3 vong khien danh dau stale + len lich retry tre 1s -> khi stream im va server khoe, retry hoi tu.
    var burstRound = 0;
    h.deviceApi.detailHandler = (_, _, _) async {
      burstRound++;
      if (burstRound <= 3) {
        ws1.emit(
          AppRealtimeFrameEvent(
            workspaceId: _workspaceA,
            contextGeneration: h.coordinator.contextGeneration,
            frame: RealtimeEventFrame(
              eventId: '00000000-0000-4000-8000-00000000070$burstRound',
              type: 'device.presence.changed',
              workspaceId: _workspaceA,
              resourceId: _deviceA,
              revision: 1 + burstRound,
              occurredAt: DateTime.utc(2026, 11, 27, 5, 11, burstRound),
              connectivityTo: DeviceConnectivity.offline,
            ),
          ),
        );
        await _flush();
        return onlineSnap;
      }
      return recoveredOffline;
    };

    ws1.emit(
      AppRealtimeFrameEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
        frame: RealtimeEventFrame(
          eventId: '00000000-0000-4000-8000-000000000700',
          type: 'device.presence.changed',
          workspaceId: _workspaceA,
          resourceId: _deviceA,
          revision: 1,
          occurredAt: DateTime.utc(2026, 11, 27, 5, 11, 0),
          connectivityTo: DeviceConnectivity.offline,
        ),
      ),
    );
    for (var i = 0; i < 8; i++) {
      await _flush();
    }
    expect(burstRound, 3);
    expect(h.repository.deviceState.isPresenceStale, isTrue);
    expect(h.timers.activeCount, 1);

    // Trong luc cho backoff, event moi chi bump invalidation ma khong busy-loop goi them GET ngay.
    ws1.emit(
      AppRealtimeFrameEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
        frame: RealtimeEventFrame(
          eventId: '00000000-0000-4000-8000-000000000709',
          type: 'device.presence.changed',
          workspaceId: _workspaceA,
          resourceId: _deviceA,
          revision: 9,
          occurredAt: DateTime.utc(2026, 11, 27, 5, 11, 9),
          connectivityTo: DeviceConnectivity.offline,
        ),
      ),
    );
    await _flush();
    expect(burstRound, 3);

    // Sau 1s stream yen -> retry co tre hoi tu va xoa co stale.
    h.currentTime = h.currentTime.add(const Duration(seconds: 1));
    h.timers.fireDue();
    await _flush();
    await _flush();
    expect(burstRound, 4);
    expect(h.repository.deviceState.isPresenceStale, isFalse);
    expect(
      h.repository.deviceState.detail?.connectivity,
      DeviceConnectivity.offline,
    );
    expect(h.timers.activeCount, 0);

    // 2) Gioi han cung toi da 3 lan backoff khi loi lien tuc (1s, 2s, 4s), khong lap vo han.
    h.deviceApi.detailHandler = null;
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.unavailable);
    ws1.emit(
      AppRealtimeFrameEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
        frame: RealtimeEventFrame(
          eventId: '00000000-0000-4000-8000-000000000710',
          type: 'device.presence.changed',
          workspaceId: _workspaceA,
          resourceId: _deviceA,
          revision: 10,
          occurredAt: DateTime.utc(2026, 11, 27, 5, 12, 10),
          connectivityTo: DeviceConnectivity.online,
        ),
      ),
    );
    await _flush();
    expect(h.repository.deviceState.isPresenceStale, isTrue);
    expect(h.timers.activeCount, 1);

    final callsAtBackoffStart = h.deviceApi.detailCalls.length;
    for (final seconds in [1, 2, 4]) {
      h.currentTime = h.currentTime.add(Duration(seconds: seconds));
      h.timers.fireDue();
      await _flush();
    }
    expect(h.deviceApi.detailCalls.length, callsAtBackoffStart + 3);
    expect(h.timers.activeCount, 0);
    expect(h.repository.deviceState.isPresenceStale, isTrue);

    // Sau khi can ngan sach 1s/2s/4s, cac su kien presence tang revision tiep theo (du mang khoe lai)
    // KHONG duoc kich hoat GET ngay lap tuc hay khoi dong lai timer, chi giai phong khi reconnect/scope moi.
    h.deviceApi.failuresByWorkspaceDevice.remove('$_workspaceA|$_deviceA');
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        onlineSnap;
    final callsAfterExhaustion = h.deviceApi.detailCalls.length;
    for (final rev in [11, 12]) {
      ws1.emit(
        AppRealtimeFrameEvent(
          workspaceId: _workspaceA,
          contextGeneration: h.coordinator.contextGeneration,
          frame: RealtimeEventFrame(
            eventId: '00000000-0000-4000-8000-0000000007$rev',
            type: 'device.presence.changed',
            workspaceId: _workspaceA,
            resourceId: _deviceA,
            revision: rev,
            occurredAt: DateTime.utc(2026, 11, 27, 5, 12, rev),
            connectivityTo: DeviceConnectivity.online,
          ),
        ),
      );
      await _flush();
    }
    expect(h.deviceApi.detailCalls.length, callsAfterExhaustion);
    expect(h.timers.activeCount, 0);
    expect(h.repository.deviceState.lastPresenceRevision, 12);
    expect(h.repository.deviceState.isPresenceStale, isTrue);

    // Goi reconnectDeviceRealtime() chu dong phai go cooldown exhausted va khoi phuc kha nang dong bo binh thuong.
    await h.repository.reconnectDeviceRealtime();
    await _flush();
    final wsReconnected = h.realtimeClient.handles.last;
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        recoveredOffline;
    wsReconnected.emit(
      AppRealtimeAuthenticatedEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
      ),
    );
    await _flush();
    expect(h.repository.deviceState.isPresenceStale, isFalse);
    expect(
      h.repository.deviceState.detail?.connectivity,
      DeviceConnectivity.offline,
    );

    h.deviceApi.responsesByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        onlineSnap;
    final callsBeforeRev13 = h.deviceApi.detailCalls.length;
    wsReconnected.emit(
      AppRealtimeFrameEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
        frame: RealtimeEventFrame(
          eventId: '00000000-0000-4000-8000-000000000713',
          type: 'device.presence.changed',
          workspaceId: _workspaceA,
          resourceId: _deviceA,
          revision: 13,
          occurredAt: DateTime.utc(2026, 11, 27, 5, 12, 13),
          connectivityTo: DeviceConnectivity.online,
        ),
      ),
    );
    await _flush();
    expect(h.deviceApi.detailCalls.length, callsBeforeRev13 + 1);
    expect(h.repository.deviceState.isPresenceStale, isFalse);
    expect(
      h.repository.deviceState.detail?.connectivity,
      DeviceConnectivity.online,
    );

    // 3) Huy sach timer backoff khi switch workspace / dong man / doi tai khoan -> khong cap nhat state moi.
    h.deviceApi.failuresByWorkspaceDevice.remove('$_workspaceA|$_deviceA');
    await h.repository.openDeviceDetail(_deviceA, bypassCache: true);
    await _flush();
    final ws2 = h.realtimeClient.handles.last;
    ws2.emit(
      AppRealtimeAuthenticatedEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
      ),
    );
    await _flush();
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceA|$_deviceA'] =
        const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    ws2.emit(
      AppRealtimeFrameEvent(
        workspaceId: _workspaceA,
        contextGeneration: h.coordinator.contextGeneration,
        frame: RealtimeEventFrame(
          eventId: '00000000-0000-4000-8000-000000000720',
          type: 'device.presence.changed',
          workspaceId: _workspaceA,
          resourceId: _deviceA,
          revision: 20,
          occurredAt: DateTime.utc(2026, 11, 27, 5, 13, 0),
          connectivityTo: DeviceConnectivity.online,
        ),
      ),
    );
    await _flush();
    expect(h.timers.activeCount, 1);

    await h.repository.selectWorkspace(_workspaceB);
    expect(h.timers.activeCount, 0);

    // Tai lai trong W_B va doi tai khoan (logout -> login) -> timer cu cung bi huy sach.
    h.deviceApi.failuresByWorkspaceDevice.remove('$_workspaceB|$_deviceB');
    h.deviceApi.responsesByWorkspaceDevice['$_workspaceB|$_deviceB'] =
        DeviceDetailSnapshot.fromJson(
          contract.sampleDetailPayload({
            'id': _deviceB,
            'workspaceId': _workspaceB,
            'name': 'User B Device',
          }),
        );
    await h.repository.openDeviceDetail(_deviceB);
    await _flush();
    final wsB = h.realtimeClient.handles.last;
    wsB.emit(
      AppRealtimeAuthenticatedEvent(
        workspaceId: _workspaceB,
        contextGeneration: h.coordinator.contextGeneration,
      ),
    );
    await _flush();
    h.deviceApi.failuresByWorkspaceDevice['$_workspaceB|$_deviceB'] =
        const AppAuthFailure(AppAuthFailureKind.networkUnavailable);
    wsB.emit(
      AppRealtimeFrameEvent(
        workspaceId: _workspaceB,
        contextGeneration: h.coordinator.contextGeneration,
        frame: RealtimeEventFrame(
          eventId: '00000000-0000-4000-8000-000000000721',
          type: 'device.presence.changed',
          workspaceId: _workspaceB,
          resourceId: _deviceB,
          revision: 21,
          occurredAt: DateTime.utc(2026, 11, 27, 5, 13, 5),
          connectivityTo: DeviceConnectivity.offline,
        ),
      ),
    );
    await _flush();
    expect(h.timers.activeCount, 1);

    await h.repository.logout();
    expect(h.timers.activeCount, 0);
    final callsAfterLogout = h.deviceApi.detailCalls.length;
    h.currentTime = h.currentTime.add(const Duration(seconds: 10));
    h.timers.fireDue();
    await _flush();
    expect(h.deviceApi.detailCalls.length, callsAfterLogout);
    expect(h.repository.deviceState.phase, DeviceDetailPhase.idle);
  });
}

/// Khởi tạo phiên hợp lệ và chọn sẵn workspace A (ADMIN) cho các test hồi quy PR29.
/// Input
/// Param: h — bộ harness chứa coordinator và fake API/store.
Future<void> _bootstrapWorkspaceA(IsolationHarness h) async {
  await h.coordinator.initialize();
  final optA = h.coordinator.session.workspaces.firstWhere(
    /// Tìm workspace A trong danh sách summary đã tải.
    /// Input
    /// Param: w — bản ghi summary cần so ID.
    /// Output: true nếu trùng `_workspaceA`.
    (w) => w.id == _workspaceA,
  );
  await h.coordinator.selectWorkspace(
    _toOption(optA),
    expectedGeneration: h.coordinator.generation,
  );
}

/// Chuyển `AvailableWorkspaceSummary` sang `WorkspaceOption` để phát action qua coordinator thật.
/// Input
/// Param: summary — bản ghi summary từ `AppSessionState.workspaces`.
/// Output: `WorkspaceOption` tương ứng.
WorkspaceOption _toOption(AvailableWorkspaceSummary summary) => WorkspaceOption(
  id: summary.id,
  name: summary.name,
  role: summary.role == 'ADMIN' ? WorkspaceRole.admin : WorkspaceRole.user,
  revision: summary.revision,
  status: WorkspaceStatus.active,
);
