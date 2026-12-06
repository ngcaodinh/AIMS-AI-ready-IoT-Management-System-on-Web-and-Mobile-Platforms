import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_iot/core/workspace_read_cache.dart';
import 'package:nexa_iot/ui/nexa_status_badge.dart';
import 'package:nexa_iot/features/auth/data/workspace_transport.dart';
import 'package:nexa_iot/features/commands/data/command_models.dart';
import 'package:nexa_iot/features/commands/data/pending_command_store.dart';
import 'package:nexa_iot/features/dashboards/presentation/workspace_dashboard_flow.dart';
import 'package:nexa_iot/features/devices/data/device_detail_snapshot.dart';
import 'package:nexa_iot/features/devices/data/device_presence_snapshot.dart';
import 'package:nexa_iot/features/devices/data/device_realtime_client.dart';

const _acctId = '11111111-1111-4111-8111-111111111111';
const _wsId = '00000000-0000-4000-8000-000000000101';
const _wsOther = '00000000-0000-4000-8000-000000000199';
const _devId = '00000000-0000-4000-8000-000000000201';
const _devOther = '00000000-0000-4000-8000-000000000299';
const _dashId = '00000000-0000-4000-8000-000000000901';
const _tplVerId = '00000000-0000-4000-8000-000000000301';

Map<String, Object?> _presenceV2Json({
  String workspaceId = _wsId,
  String deviceId = _devId,
  String lifecycle = 'ACTIVE',
  String connectivity = 'ONLINE',
  String? lastSeen = '2026-12-06T10:00:10Z',
  int presenceVersion = 1,
  String snapshotTime = '2026-12-06T10:00:20Z',
  Object? clockStatus = 'SYNCED',
}) => {
  'workspaceId': workspaceId,
  'deviceId': deviceId,
  'lifecycle': lifecycle,
  'connectivity': connectivity,
  'lastSeen': lastSeen,
  'presenceVersion': presenceVersion,
  'snapshotTime': snapshotTime,
  'clockStatus': clockStatus,
};

Map<String, Object?> _presenceV1Json({
  String workspaceId = _wsId,
  String deviceId = _devId,
  int presenceVersion = 1,
  String snapshotTime = '2026-12-06T10:00:20Z',
}) => {
  'workspaceId': workspaceId,
  'deviceId': deviceId,
  'lifecycle': 'ACTIVE',
  'connectivity': 'ONLINE',
  'lastSeen': '2026-12-06T10:00:10Z',
  'presenceVersion': presenceVersion,
  'snapshotTime': snapshotTime,
};

WorkspaceResponse _jsonOk(
  Object? json, {
  Map<String, String> headers = const {},
}) => WorkspaceResponse(
  Uint8List.fromList(utf8.encode(jsonEncode(json))),
  headers: headers,
);

/// Kho lưu intent trên RAM dùng riêng cho kiểm thử dashboard/presence 589.
final class _MemoryPendingCommandStore implements PendingCommandStore {
  final Map<String, PendingCommandDescriptor> _items = {};

  String _k(PendingCommandScope s) =>
      '${s.accountId}:${s.workspaceId}:${s.deviceId}:${s.actuatorKey}';

  @override
  Future<PendingCommandDescriptor?> read(PendingCommandScope scope) async =>
      _items[_k(scope)];

  @override
  Future<void> write(
    PendingCommandScope scope,
    PendingCommandDescriptor descriptor,
  ) async => _items[_k(scope)] = descriptor;

  @override
  Future<void> delete(PendingCommandScope scope) async =>
      _items.remove(_k(scope));
}

/// Handle WebSocket giả cho phép bơm subscribe.ack, frame v1 và ngắt kết nối tức thì.
final class _FakePresenceWsHandle implements SubscribableRealtimeHandle {
  _FakePresenceWsHandle({
    required this.workspaceId,
    required this.contextGeneration,
  });

  final String workspaceId;
  final int contextGeneration;
  final _controller = StreamController<AppRealtimeSocketEvent>.broadcast();

  @override
  Stream<AppRealtimeSocketEvent> get events => _controller.stream;

  void emit(AppRealtimeSocketEvent event) => _controller.add(event);

  @override
  void sendText(String textFrame) {
    final decoded = jsonDecode(textFrame) as Map<String, Object?>;
    final action = decoded['type'] as String;
    final requestId = decoded['requestId'] as String;
    final resources = (decoded['resources'] as List<Object?>)
        .cast<Map<String, Object?>>()
        .map(
          (item) => RealtimeResourceRef(
            resourceType: item['resourceType'] == 'COMMAND'
                ? RealtimeResourceType.command
                : (item['resourceType'] == 'DASHBOARD'
                      ? RealtimeResourceType.dashboard
                      : RealtimeResourceType.device),
            resourceId: item['resourceId'] as String,
          ),
        )
        .toList();
    _controller.add(
      AppRealtimeControlEvent(
        workspaceId: workspaceId,
        contextGeneration: contextGeneration,
        kind: action == 'subscribe'
            ? RealtimeControlKind.subscribeAck
            : RealtimeControlKind.unsubscribeAck,
        requestId: requestId,
        resources: resources,
      ),
    );
  }

  @override
  Future<void> close() async {
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }
}

final class _FakePresenceWsClient implements AppDeviceRealtimeClient {
  final handles = <_FakePresenceWsHandle>[];

  @override
  AppRealtimeHandle connect({
    required String ticket,
    required String workspaceId,
    required int contextGeneration,
  }) {
    final handle = _FakePresenceWsHandle(
      workspaceId: workspaceId,
      contextGeneration: contextGeneration,
    );
    handles.add(handle);
    Future<void>.microtask(() {
      if (!handle._controller.isClosed) {
        handle.emit(
          AppRealtimeAuthenticatedEvent(
            workspaceId: workspaceId,
            contextGeneration: contextGeneration,
          ),
        );
      }
    });
    return handle;
  }
}

Map<String, Object?> _buildDashboardDetailPayload({int revision = 3}) => {
  'id': _dashId,
  'workspaceId': _wsId,
  'ownerId': _acctId,
  'name': 'Board 589',
  'schemaVersion': 1,
  'revision': revision,
  'createdAt': '2026-12-06T09:00:00Z',
  'updatedAt': '2026-12-06T10:00:00Z',
  'widgets': [
    {
      'id': 'w-switch',
      'type': 'SWITCH',
      'binding': {'deviceId': _devId, 'stream': 'fan'},
      'layout': {'x': 0, 'y': 0, 'w': 6, 'h': 2},
      'mobileOrder': 0,
      'config': <String, Object?>{},
    },
    {
      'id': 'w-button',
      'type': 'BUTTON',
      'binding': {'deviceId': _devId, 'stream': 'fan'},
      'layout': {'x': 6, 'y': 0, 'w': 6, 'h': 2},
      'mobileOrder': 1,
      'config': {'value': false},
    },
  ],
};

Map<String, Object?> _buildDevicePayload() => {
  'id': _devId,
  'workspaceId': _wsId,
  'ownerId': _acctId,
  'templateVersionId': _tplVerId,
  'serial': 'NX-589-01',
  'name': 'Fan Node 589',
  'model': 'NX-RELAY',
  'room': 'Lab',
  'tags': const <String>[],
  'lifecycle': 'ACTIVE',
  'connectivity': 'ONLINE',
  'lastSeen': '2026-12-06T10:00:10Z',
  'firmwareVersion': '1.0.0',
  'firmwareDigest': 'a' * 64,
  'hardwareRevision': 'rev-1',
  'credentialStatus': 'ACTIVE',
  'maintenance': 'NONE',
  'capabilities': const [
    {'type': 'SET_VALUE', 'stream': 'fan', 'safeValue': false},
  ],
  'revision': 5,
  'createdAt': '2026-12-06T09:00:00Z',
  'updatedAt': '2026-12-06T10:00:00Z',
  'snapshotAt': '2026-12-06T10:00:20Z',
  'templateSnapshot': {
    'id': _tplVerId,
    'schemaVersion': 1,
    'model': 'NX-RELAY',
    'streams': const [
      {
        'key': 'fan',
        'type': 'BOOLEAN',
        'channelKind': 'STATE',
        'direction': 'READ_WRITE',
        'unit': null,
      },
    ],
    'commands': const [
      {'type': 'SET_VALUE', 'stream': 'fan', 'safeValue': false},
    ],
  },
};

void main() {
  test(
    '589-WIRE: DevicePresenceSnapshot enforces closed keys, v2 clockStatus, v1 display-only, and presenceVersion 0',

    /// Xác minh parser khớp wire v2 cuối từ Backend 585 và fixture clockSnapshot/clockSnapshotDraft.
    () {
      final fixturePath = File(
        '../contracts/fixtures/messaging/device-presence-changed.v1.json',
      );
      if (fixturePath.existsSync()) {
        final fixture =
            jsonDecode(fixturePath.readAsStringSync()) as Map<String, Object?>;
        final block =
            (fixture['clockSnapshot'] ?? fixture['clockSnapshotDraft'])
                as Map<String, Object?>?;
        if (block != null) {
          final cases = (block['cases'] as List<Object?>)
              .cast<Map<String, Object?>>();
          for (final item in cases) {
            final payload = _presenceV2Json(clockStatus: item['clockStatus']);
            if (item['valid'] == true) {
              final parsed = DevicePresenceSnapshot.fromJson(
                payload,
                capturedElapsed: Duration.zero,
              );
              expect(parsed.hasClockProjection, isTrue);
              expect(
                parsed.isExactClockSynced,
                item['clockStatus'] == 'SYNCED',
              );
            } else {
              expect(
                () => DevicePresenceSnapshot.fromJson(
                  payload,
                  capturedElapsed: Duration.zero,
                ),
                throwsA(isA<FormatException>()),
              );
            }
          }
        }
      }

      // 0 là presenceVersion hợp lệ cho chuỗi chuyển đổi đầu tiên; âm phải từ chối.
      final zeroSnap = DevicePresenceSnapshot.fromJson(
        _presenceV2Json(presenceVersion: 0, clockStatus: 'SYNCED'),
        capturedElapsed: Duration.zero,
      );
      expect(zeroSnap.presenceVersion, 0);
      expect(zeroSnap.isExactClockSynced, isTrue);

      expect(
        () => DevicePresenceSnapshot.fromJson(
          _presenceV2Json(presenceVersion: -1),
          capturedElapsed: Duration.zero,
        ),
        throwsA(isA<FormatException>()),
      );

      // schemaVersion trên wire hoặc literal không phải exact SYNCED đều bị từ chối / khóa.
      expect(
        () => DevicePresenceSnapshot.fromJson({
          ..._presenceV2Json(),
          'schemaVersion': 2,
        }, capturedElapsed: Duration.zero),
        throwsA(isA<FormatException>()),
      );
      for (final nonSynced in const ['synced', 'SYNCED ', 'UNSYNCED', null]) {
        final snap = DevicePresenceSnapshot.fromJson(
          _presenceV2Json(clockStatus: nonSynced),
          capturedElapsed: Duration.zero,
        );
        expect(snap.isExactClockSynced, isFalse);
      }

      // v1 (không có clockStatus) parse được nhưng chỉ hỗ trợ hiển thị.
      final v1 = DevicePresenceSnapshot.fromJson(
        _presenceV1Json(presenceVersion: 0),
        capturedElapsed: Duration.zero,
      );
      expect(v1.hasClockProjection, isFalse);
      expect(v1.isExactClockSynced, isFalse);
    },
  );

  test(
    '589-GATE: enforces monotonic 0..30s lastSeen, high-water fencing, nanosecond timestamp, and WS v1 invalidation',

    /// Xác minh cửa sổ đơn điệu 0..30s, chặn snapshot/WS cũ, gap refetch và xóa readiness khi WS transition.
    () {
      var gate = const DevicePresenceGateState(
        authGeneration: 2,
        workspaceId: _wsId,
        deviceId: _devId,
        recoveryGeneration: 1,
        wsReady: true,
      );

      // 1. v1 display-only -> không bao giờ mở điều khiển.
      final v1Apply = gate.applySnapshot(
        DevicePresenceSnapshot.fromJson(
          _presenceV1Json(presenceVersion: 1),
          capturedElapsed: const Duration(seconds: 5),
        ),
        fetchAuthGeneration: 2,
        fetchWorkspaceId: _wsId,
        fetchDeviceId: _devId,
        fetchRecoveryGeneration: 1,
      );
      gate = v1Apply.state;
      expect(
        gate.evaluateControlReadiness(
          currentElapsed: const Duration(seconds: 5),
        ),
        PresenceClockEligibility.v1DisplayOnly,
      );

      // 2. Cùng version (1) nhưng snapshotTime mới hơn nâng lên v2 SYNCED -> sẵn sàng tại [0..30s] đơn điệu.
      final v2Apply = gate.applySnapshot(
        DevicePresenceSnapshot.fromJson(
          _presenceV2Json(
            presenceVersion: 1,
            lastSeen: '2026-12-06T10:00:10Z',
            snapshotTime: '2026-12-06T10:00:25.000000500Z',
            clockStatus: 'SYNCED',
          ),
          capturedElapsed: const Duration(seconds: 100),
        ),
        fetchAuthGeneration: 2,
        fetchWorkspaceId: _wsId,
        fetchDeviceId: _devId,
        fetchRecoveryGeneration: 1,
      );
      expect(v2Apply.outcome, PresenceSnapshotOutcome.applied);
      gate = v2Apply.state;

      // baseAge = 15s; +15s monotonic = 30s (hợp lệ), +15.001s = >30s (bị khóa).
      expect(
        gate.evaluateControlReadiness(
          currentElapsed: const Duration(seconds: 115),
        ),
        PresenceClockEligibility.ready,
      );
      expect(
        gate.evaluateControlReadiness(
          currentElapsed: const Duration(seconds: 115, milliseconds: 1),
        ),
        PresenceClockEligibility.lastSeenStale,
      );

      // 3. Từ chối cùng version nhưng snapshotTime cũ hơn (kể cả lệch 1 nanosecond), foreign scope, recovery cũ.
      final olderTs = gate.applySnapshot(
        DevicePresenceSnapshot.fromJson(
          _presenceV2Json(
            presenceVersion: 1,
            snapshotTime: '2026-12-06T10:00:25.000000499Z',
            clockStatus: 'UNSYNCED',
          ),
          capturedElapsed: const Duration(seconds: 101),
        ),
        fetchAuthGeneration: 2,
        fetchWorkspaceId: _wsId,
        fetchDeviceId: _devId,
        fetchRecoveryGeneration: 1,
      );
      expect(olderTs.outcome, PresenceSnapshotOutcome.staleTimestampIgnored);

      final foreignSnap = gate.applySnapshot(
        DevicePresenceSnapshot.fromJson(
          _presenceV2Json(workspaceId: _wsOther, deviceId: _devOther),
          capturedElapsed: const Duration(seconds: 101),
        ),
        fetchAuthGeneration: 2,
        fetchWorkspaceId: _wsId,
        fetchDeviceId: _devId,
        fetchRecoveryGeneration: 1,
      );
      expect(foreignSnap.outcome, PresenceSnapshotOutcome.foreignRejected);

      final staleGen = gate.applySnapshot(
        DevicePresenceSnapshot.fromJson(
          _presenceV2Json(presenceVersion: 5),
          capturedElapsed: const Duration(seconds: 101),
        ),
        fetchAuthGeneration: 1,
        fetchWorkspaceId: _wsId,
        fetchDeviceId: _devId,
        fetchRecoveryGeneration: 1,
      );
      expect(staleGen.outcome, PresenceSnapshotOutcome.staleContextIgnored);

      // 4. Transition WS v1 hợp lệ -> xóa readiness đồng hồ ngay và yêu cầu refetch snapshot.
      final wsTransition = gate.applyWsTransition(
        eventAuthGeneration: 2,
        eventWorkspaceId: _wsId,
        eventDeviceId: _devId,
        eventId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1',
        revision: 2,
        from: DeviceConnectivity.online,
        to: DeviceConnectivity.online,
        lastSeenUtc: '2026-12-06T10:00:28Z',
      );
      expect(wsTransition.outcome, PresenceWsOutcome.applied);
      expect(wsTransition.shouldRefetchSnapshot, isTrue);
      gate = wsTransition.state;
      expect(
        gate.evaluateControlReadiness(
          currentElapsed: const Duration(seconds: 102),
        ),
        PresenceClockEligibility.clockInvalidated,
      );

      // 5. Gap sequence revision=4 -> đặt highWater=4 và chặn snapshot version=3 cũ hơn.
      final gapEvent = gate.applyWsTransition(
        eventAuthGeneration: 2,
        eventWorkspaceId: _wsId,
        eventDeviceId: _devId,
        eventId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa2',
        revision: 4,
      );
      expect(gapEvent.outcome, PresenceWsOutcome.gapRefetchRequired);
      gate = gapEvent.state;
      expect(gate.highestObservedRevision, 4);

      final underGap = gate.applySnapshot(
        DevicePresenceSnapshot.fromJson(
          _presenceV2Json(presenceVersion: 3),
          capturedElapsed: const Duration(seconds: 103),
        ),
        fetchAuthGeneration: 2,
        fetchWorkspaceId: _wsId,
        fetchDeviceId: _devId,
        fetchRecoveryGeneration: 1,
      );
      expect(underGap.outcome, PresenceSnapshotOutcome.staleVersionIgnored);

      // Mất kết nối WS xóa readiness & tăng recoveryGeneration.
      final disconnected = gate.withWsReady(false);
      expect(disconnected.wsReady, isFalse);
      expect(
        disconnected.recoveryGeneration,
        greaterThan(gate.recoveryGeneration),
      );
      expect(
        disconnected.evaluateControlReadiness(
          currentElapsed: const Duration(seconds: 103),
        ),
        PresenceClockEligibility.transportNotSynced,
      );
    },
  );

  testWidgets(
    '589-UI: WorkspaceDashboardFlow gates controls until /presence v2 SYNCED, refuses pre-POST stale without auto-retry, and clears on pause/resume',

    /// Kiểm thử full lifecycle 589 trong WorkspaceDashboardFlow: mở khóa khi SYNCED, khóa & resync trước POST lỗi, không auto-retry, và xóa khi background/resume.
    (tester) async {
      final wsClient = _FakePresenceWsClient();
      final pendingStore = _MemoryPendingCommandStore();
      var presenceResponses = <Object>[
        _presenceV2Json(
          presenceVersion: 1,
          lastSeen: '2026-12-06T10:00:15Z',
          snapshotTime: '2026-12-06T10:00:20Z',
          clockStatus: 'SYNCED',
        ),
      ];
      var presenceIndex = 0;
      var postCalls = 0;
      var presenceCalls = 0;

      Future<WorkspaceResponse> transport(
        String workspaceId,
        WorkspaceRequest request,
      ) async {
        final joined = request.path.join('/');
        if (request.method == 'POST' && joined == 'devices/$_devId/commands') {
          postCalls += 1;
          return _jsonOk({
            'id': '00000000-0000-4000-8000-000000000777',
            'workspaceId': _wsId,
            'deviceId': _devId,
            'actuatorKey': 'fan',
            'type': 'SET_VALUE',
            'source': 'MANUAL',
            'state': 'PENDING',
            'outcome': 'PENDING',
            'requestedValue': false,
            'reported': null,
            'issuedAt': '2026-12-06T10:00:20Z',
            'expiresAt': '2026-12-06T10:00:30Z',
            'revision': 1,
            'resultCode': null,
            'acceptedAt': null,
            'completedAt': null,
            'resultReceivedAt': null,
            'observedAt': null,
            'provenance': null,
            'resolutionStatus': 'UNRESOLVED',
            'resolutionReason': null,
            'resolvedBy': null,
            'resolvedAt': null,
            'manualObservation': null,
            'lateEvidence': null,
          });
        }
        if (joined == 'dashboards') {
          return _jsonOk({
            'items': [
              {
                'id': _dashId,
                'workspaceId': _wsId,
                'ownerId': _acctId,
                'name': 'Board 589',
                'schemaVersion': 1,
                'revision': 3,
                'createdAt': '2026-12-06T09:00:00Z',
                'updatedAt': '2026-12-06T10:00:00Z',
              },
            ],
            'nextCursor': null,
          });
        }
        if (joined == 'dashboards/$_dashId') {
          return _jsonOk(
            _buildDashboardDetailPayload(),
            headers: const {'etag': '"3"'},
          );
        }
        if (joined == 'devices/$_devId') {
          return _jsonOk(_buildDevicePayload());
        }
        if (joined == 'devices/$_devId/presence') {
          presenceCalls += 1;
          final idx = presenceIndex < presenceResponses.length
              ? presenceIndex++
              : presenceResponses.length - 1;
          final item = presenceResponses[idx];
          if (item is WorkspaceFailure) throw item;
          return _jsonOk(item, headers: const {'cache-control': 'no-store'});
        }
        if (joined == 'devices/$_devId/telemetry') {
          return _jsonOk({
            'deviceId': _devId,
            'stream': 'fan',
            'unit': null,
            'resolution': 'RAW',
            'aggregate': null,
            'requestedRange': {
              'from': '2026-12-05T10:00:00Z',
              'to': '2026-12-06T10:00:20Z',
            },
            'coverageRange': {
              'from': '2026-12-06T10:00:10Z',
              'to': '2026-12-06T10:00:10Z',
            },
            'retentionTruncated': false,
            'snapshotAt': '2026-12-06T10:00:20Z',
            'totalItems': 1,
            'items': [
              {
                'pointId': '00000000-0000-4000-8000-000000000501',
                'effectiveAt': '2026-12-06T10:00:10Z',
                'observedAt': '2026-12-06T10:00:10Z',
                'receivedAt': '2026-12-06T10:00:10Z',
                'value': true,
                'quality': 'GOOD',
                'timeBasis': 'DEVICE',
              },
            ],
            'nextCursor': null,
          });
        }
        throw const WorkspaceFailure('UNEXPECTED', status: 404);
      }

      await tester.pumpWidget(
        MaterialApp(
          home: WorkspaceDashboardFlow(
            transport: transport,
            accountId: _acctId,
            workspaceId: _wsId,
            workspaceName: 'Workspace 589',
            cache: WorkspaceReadCache(),
            pendingStore: pendingStore,
            onClose: () {},
            createRealtimeTicket: (_) async => RealtimeTicketResponse(
              ticket: 'a' * 64,
              expiresAt: DateTime.now().toUtc().add(
                const Duration(seconds: 30),
              ),
            ),
            realtimeClient: wsClient,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('dashboard-item-$_dashId')));
      await tester.pumpAndSettle();

      // Ban đầu SYNCED + lastSeen tươi (5s <= 30s) -> BUTTON bật sẵn sàng.
      final buttonFinder = find.byKey(
        const ValueKey('button-control-w-button'),
      );
      await tester.ensureVisible(buttonFinder);
      final badgeLabels = tester
          .widgetList<NexaStatusBadge>(find.byType(NexaStatusBadge))
          .map((b) => b.label)
          .toList();
      expect(
        tester.widget<FilledButton>(buttonFinder).onPressed,
        isNotNull,
        reason: 'Badges: $badgeLabels',
      );

      // Lần preflight ngay trước POST nhận UNSYNCED + tiếp theo resync cũng UNSYNCED -> từ chối POST, relock ngay, không auto-retry.
      presenceResponses = [
        _presenceV2Json(
          presenceVersion: 2,
          lastSeen: '2026-12-06T10:00:18Z',
          snapshotTime: '2026-12-06T10:00:22Z',
          clockStatus: 'UNSYNCED',
        ),
        _presenceV2Json(
          presenceVersion: 2,
          lastSeen: '2026-12-06T10:00:18Z',
          snapshotTime: '2026-12-06T10:00:22Z',
          clockStatus: 'UNSYNCED',
        ),
      ];
      presenceIndex = 0;

      await tester.tap(buttonFinder);
      await tester.pumpAndSettle();
      // Dialog xác nhận BUTTON hiện ra -> bấm xác nhận để kích hoạt preflight ngay trước POST.
      await tester.tap(find.byKey(const ValueKey('button-confirm-w-button')));
      await tester.pumpAndSettle();

      expect(postCalls, 0);
      expect(tester.widget<FilledButton>(buttonFinder).onPressed, isNull);

      // Background app -> xóa readiness, sau đó resume với SYNCED mới -> đọc lại presence mới.
      presenceResponses = [
        _presenceV2Json(
          presenceVersion: 3,
          lastSeen: '2026-12-06T10:00:25Z',
          snapshotTime: '2026-12-06T10:00:30Z',
          clockStatus: 'SYNCED',
        ),
      ];
      presenceIndex = 0;
      final callsBeforeResume = presenceCalls;

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(tester.widget<FilledButton>(buttonFinder).onPressed, isNull);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pumpAndSettle();

      final resumeBadges = tester
          .widgetList<NexaStatusBadge>(find.byType(NexaStatusBadge))
          .map((b) => b.label)
          .toList();
      expect(presenceCalls, greaterThan(callsBeforeResume));
      expect(
        tester.widget<FilledButton>(buttonFinder).onPressed,
        isNotNull,
        reason: 'Resume badges: $resumeBadges',
      );
      await tester.pump(const Duration(seconds: 5));
    },
  );
}
