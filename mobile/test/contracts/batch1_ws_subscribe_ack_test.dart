import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_iot/core/workspace_read_cache.dart';
import 'package:nexa_iot/features/auth/data/workspace_transport.dart';
import 'package:nexa_iot/features/dashboards/presentation/dashboard_widgets.dart';
import 'package:nexa_iot/features/dashboards/presentation/workspace_dashboard_flow.dart';
import 'package:nexa_iot/features/devices/data/device_realtime_client.dart';
import 'package:nexa_iot/features/devices/data/realtime_subscription_controller.dart';
import 'package:nexa_iot/ui/nexa_auth_theme.dart';

const _wsId = '11111111-1111-4111-8111-111111111111';
const _accountId = '22222222-2222-4222-8222-222222222222';
const _dashboardId = '33333333-3333-4333-8333-333333333333';
const _deviceId = '44444444-4444-4444-8444-444444444444';
const _commandId = '55555555-5555-4555-8555-555555555555';
const _templateVerId = '66666666-6666-4666-8666-666666666666';
const _ticket1 =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';
const _ticket2 =
    'fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210';

void main() {
  test('private inbox discovery waits for the actor feed ACK and dedupes occurrences', () async {
    final client = _FakeSubscribableClient();
    const feed = RealtimeResourceRef(
      resourceType: RealtimeResourceType.notificationFeed,
      resourceId: _accountId,
    );
    final received = <AppRealtimeSocketEvent>[];
    final subscription = RealtimeSubscriptionController(
      workspaceId: _wsId,
      contextGeneration: 1,
      createTicket: (_) async => RealtimeTicketResponse(
        ticket: _ticket1,
        expiresAt: DateTime.now().toUtc().add(const Duration(minutes: 1)),
      ),
      realtimeClient: client,
      initialResources: const [feed],
      onSubscribed: (_, __, ___) {},
      onInvalidation: received.add,
      onDisconnected: ({required failed, closeCode, errorCode}) {},
      onPolicyClose: (_) {},
    );
    addTearDown(subscription.dispose);
    subscription.start();
    await Future<void>.delayed(Duration.zero);
    final handle = client.handles.single;
    handle.emit(
      const AppRealtimeAuthenticatedEvent(
        workspaceId: _wsId,
        contextGeneration: 1,
      ),
    );
    final newNotification = AppRealtimeInvalidationEvent(
      workspaceId: _wsId,
      contextGeneration: 1,
      message: RealtimePrivateInvalidationMessage(
        eventId: _commandId,
        workspaceId: _wsId,
        resourceId: _deviceId,
        occurredAt: DateTime.utc(2026, 12, 4),
        resourceType: RealtimeResourceType.notification,
        revision: 1,
      ),
    );
    handle.emit(newNotification);
    await Future<void>.delayed(Duration.zero);
    expect(received, isEmpty);
    final request =
        jsonDecode(handle.sentFrames.single) as Map<String, Object?>;
    expect(request['resources'], [
      {'resourceType': 'NOTIFICATION_FEED', 'resourceId': _accountId},
    ]);
    handle.emit(
      AppRealtimeControlEvent(
        workspaceId: _wsId,
        contextGeneration: 1,
        kind: RealtimeControlKind.subscribeAck,
        requestId: request['requestId'] as String,
        resources: const [feed],
      ),
    );
    handle.emit(newNotification);
    handle.emit(newNotification);
    handle.emit(
      AppRealtimeInvalidationEvent(
        workspaceId: _wsId,
        contextGeneration: 1,
        message: RealtimePrivateInvalidationMessage(
          eventId: _dashboardId,
          workspaceId: _wsId,
          resourceId: _deviceId,
          occurredAt: DateTime.utc(2026, 12, 4),
          resourceType: RealtimeResourceType.execution,
          revision: 1,
        ),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(received, [newNotification]);
  });

  test(
    'wire builders & parsers enforce resource types, ordered ACK, error, config.updated (UPDATED/DELETED), device.updated, and telemetry.stored revision=null',
    () {
      final deduped = dedupeRealtimeResources([
        const RealtimeResourceRef(
          resourceType: RealtimeResourceType.dashboard,
          resourceId: _dashboardId,
        ),
        RealtimeResourceRef(
          resourceType: RealtimeResourceType.dashboard,
          resourceId: _dashboardId.toUpperCase(),
        ),
        const RealtimeResourceRef(
          resourceType: RealtimeResourceType.device,
          resourceId: _deviceId,
        ),
      ]);
      expect(deduped.length, 2);

      final subJson =
          jsonDecode(
                buildRealtimeSubscriptionFrame(
                  action: 'subscribe',
                  requestId: 'req-mob_01',
                  resources: deduped,
                ),
              )
              as Map<String, dynamic>;
      expect(subJson['type'], 'subscribe');
      expect((subJson['resources'] as List).first['resourceType'], 'DASHBOARD');

      expect(
        () => buildRealtimeSubscriptionFrame(
          action: 'subscribe',
          requestId: 'bad space',
          resources: deduped,
        ),
        throwsFormatException,
      );

      final ack = AppRealtimeControlEvent.tryFromJson(
        {
          'type': 'subscribe.ack',
          'requestId': 'req-mob_01',
          'resources': [
            {'resourceType': 'DASHBOARD', 'resourceId': _dashboardId},
            {'resourceType': 'DEVICE', 'resourceId': _deviceId},
          ],
        },
        workspaceId: _wsId,
        contextGeneration: 1,
      );
      expect(ack?.kind, RealtimeControlKind.subscribeAck);
      expect(haveSameOrderedResources(deduped, ack!.resources), isTrue);
      expect(
        haveSameOrderedResources(deduped.reversed.toList(), ack.resources),
        isFalse,
      );

      final err = AppRealtimeControlEvent.tryFromJson(
        {
          'type': 'error',
          'requestId': null,
          'code': 'INVALID_SUBSCRIPTION',
        },
        workspaceId: _wsId,
        contextGeneration: 1,
      );
      expect(err?.kind, RealtimeControlKind.error);
      expect(err?.errorCode, 'INVALID_SUBSCRIPTION');

      final deleted =
          RealtimeInvalidationMessage.tryParseOther({
                'eventId': 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1',
                'type': 'config.updated',
                'workspaceId': _wsId,
                'resourceId': _dashboardId,
                'revision': 7,
                'occurredAt': '2026-12-03T10:00:00Z',
                'data': {'resourceType': 'DASHBOARD', 'changeKind': 'DELETED'},
              })
              as RealtimeDashboardConfigUpdatedMessage?;
      expect(deleted?.changeKind, 'DELETED');
      expect(deleted?.revision, 7);

      final devUpdated =
          RealtimeInvalidationMessage.tryParseOther({
                'eventId': 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa2',
                'type': 'device.updated',
                'workspaceId': _wsId,
                'resourceId': _deviceId,
                'revision': 4,
                'occurredAt': '2026-12-03T10:01:00Z',
                'data': {
                  'resourceType': 'DEVICE',
                  'changeKind': 'UPDATED',
                  'changedFields': ['name', 'tags'],
                },
              })
              as RealtimeDeviceUpdatedMessage?;
      expect(devUpdated?.changedFields, ['name', 'tags']);

      final telStored =
          RealtimeInvalidationMessage.tryParseOther({
                'eventId': 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa3',
                'type': 'telemetry.stored',
                'workspaceId': _wsId,
                'resourceId': _deviceId,
                'revision': null,
                'occurredAt': '2026-12-03T10:02:00Z',
                'data': <String, Object?>{},
              })
              as RealtimeTelemetryStoredMessage?;
      expect(telStored?.resourceId, _deviceId);

      // telemetry.stored với revision khác null hoặc data khác rỗng phải bị từ chối.
      expect(
        () => RealtimeInvalidationMessage.tryParseOther({
          'eventId': 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa4',
          'type': 'telemetry.stored',
          'workspaceId': _wsId,
          'resourceId': _deviceId,
          'revision': 1,
          'occurredAt': '2026-12-03T10:02:00Z',
          'data': <String, Object?>{},
        }),
        throwsFormatException,
      );
    },
  );

  test(
    'RealtimeSubscriptionController completes raw first-frame auth, subscribe.ack, eventId dedupe, reconnect fresh ticket, and 1008 stop over loopback WS',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final capturedTickets = <String>[];
      final sockets = <WebSocket>[];
      var connectionCount = 0;

      server.listen((request) async {
        expect(request.uri.hasQuery, isFalse);
        expect(request.uri.path, '/api/v1/realtime');
        final ws = await WebSocketTransformer.upgrade(request);
        sockets.add(ws);
        connectionCount += 1;
        final connIdx = connectionCount;
        var authed = false;

        ws.listen((frame) {
          if (frame is! String) return;
          if (!authed) {
            capturedTickets.add(frame);
            authed = true;
            ws.add('AUTHENTICATED');
            return;
          }
          final msg = jsonDecode(frame) as Map<String, dynamic>;
          if (msg['type'] == 'subscribe') {
            ws.add(
              jsonEncode({
                'type': 'subscribe.ack',
                'requestId': msg['requestId'],
                'resources': msg['resources'],
              }),
            );
            if (connIdx == 1 && (msg['resources'] as List).length == 2) {
              // Gửi trùng eventId telemetry.stored -> client chỉ được nhận đúng 1 lần.
              final telFrame = jsonEncode({
                'eventId': 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb1',
                'type': 'telemetry.stored',
                'workspaceId': _wsId,
                'resourceId': _deviceId,
                'revision': null,
                'occurredAt': '2026-12-03T10:05:00Z',
                'data': <String, Object?>{},
              });
              ws.add(telFrame);
              ws.add(telFrame);
            }
          }
        });
      });

      var ticketCalls = 0;
      final ackEvents = <bool>[];
      final invalidations = <AppRealtimeSocketEvent>[];
      final policyCloses = <String>[];
      final firstAckDone = Completer<void>();
      final cmdAckDone = Completer<void>();
      final reconnectAckDone = Completer<void>();
      final policyCloseDone = Completer<void>();

      final controller = RealtimeSubscriptionController(
        workspaceId: _wsId,
        contextGeneration: 1,
        backoffDelays: const [Duration(milliseconds: 20)],
        createTicket: (_) async {
          ticketCalls += 1;
          return RealtimeTicketResponse(
            ticket: ticketCalls == 1 ? _ticket1 : _ticket2,
            expiresAt: DateTime.now().toUtc().add(const Duration(seconds: 30)),
          );
        },
        realtimeClient: _PlainLoopbackRealtimeClient(server.port),
        initialResources: const [
          RealtimeResourceRef(
            resourceType: RealtimeResourceType.dashboard,
            resourceId: _dashboardId,
          ),
          RealtimeResourceRef(
            resourceType: RealtimeResourceType.device,
            resourceId: _deviceId,
          ),
        ],
        onSubscribed: (resources, isInitialForSocket, isReconnect) {
          ackEvents.add(isReconnect);
          if (isInitialForSocket && !isReconnect && !firstAckDone.isCompleted) {
            firstAckDone.complete();
          } else if (!isInitialForSocket && !cmdAckDone.isCompleted) {
            cmdAckDone.complete();
          } else if (isReconnect && !reconnectAckDone.isCompleted) {
            reconnectAckDone.complete();
          }
        },
        onInvalidation: invalidations.add,
        onDisconnected: ({required failed, closeCode, errorCode}) {},
        onPolicyClose: (reason) {
          policyCloses.add(reason);
          if (!policyCloseDone.isCompleted) {
            policyCloseDone.complete();
          }
        },
      );
      addTearDown(controller.dispose);

      controller.start();
      await firstAckDone.future.timeout(const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(capturedTickets, [_ticket1]);
      expect(invalidations.length, 1);

      // Bổ sung COMMAND trên cùng socket -> chỉ ACK diff.
      controller.setResources(const [
        RealtimeResourceRef(
          resourceType: RealtimeResourceType.dashboard,
          resourceId: _dashboardId,
        ),
        RealtimeResourceRef(
          resourceType: RealtimeResourceType.device,
          resourceId: _deviceId,
        ),
        RealtimeResourceRef(
          resourceType: RealtimeResourceType.command,
          resourceId: _commandId,
        ),
      ]);
      await cmdAckDone.future.timeout(const Duration(seconds: 3));
      expect(capturedTickets.length, 1);

      // Ngắt socket thường (1001) -> reconnect dùng ticket mới (_ticket2).
      await sockets[0].close(1001, 'drop');
      await reconnectAckDone.future.timeout(const Duration(seconds: 3));
      expect(capturedTickets, [_ticket1, _ticket2]);
      expect(ackEvents.last, isTrue);

      // Đóng mã 1008 -> báo policy close và dừng hẳn không mở socket thứ 3.
      await sockets[1].close(1008, 'AUTH_REVOKED');
      await policyCloseDone.future.timeout(const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(connectionCount, 2);
      expect(policyCloses, ['WS_POLICY_CLOSE_1008']);
    },
  );

  test(
    'CoalescedPostAckSync merges up to 3 immediate rounds then holds syncing across bounded backoff',
    () async {
      final states = <bool>[];
      var count = 0;
      Completer<void>? gate;

      final runner = CoalescedPostAckSync(
        maxImmediateRounds: 3,
        retryDelays: const [Duration(milliseconds: 20)],
        runFetch: () async {
          count += 1;
          gate = Completer<void>();
          await gate!.future;
        },
        onPhaseChanged: states.add,
      );
      addTearDown(runner.dispose);

      runner.requestSync();
      await Future<void>.delayed(Duration.zero);
      expect(count, 1);
      expect(states, [true]);

      runner.notifyInvalidation();
      gate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(count, 2);

      runner.notifyInvalidation();
      gate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(count, 3);

      // Sau vòng 3 vẫn có invalidation -> giữ syncing=true qua timer backoff.
      runner.notifyInvalidation();
      gate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(states.last, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 35));
      expect(count, 4);
      gate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      expect(states.last, isFalse);
    },
  );

  testWidgets(
    'WorkspaceDashboardFlow gates SWITCH until subscribe.ack + post-ACK GET, refreshes on telemetry.stored, and clears on DELETED',
    (tester) async {
      final fakeClient = _FakeSubscribableClient();
      final cache = WorkspaceReadCache();
      var detailFetches = 0;
      var telemetryVal = 24;

      Future<WorkspaceResponse> transport(
        String workspaceId,
        WorkspaceRequest request,
      ) async {
        WorkspaceResponse jsonResp(
          Map<String, Object?> payload, {
          Map<String, String> headers = const {},
        }) => WorkspaceResponse(
          Uint8List.fromList(utf8.encode(jsonEncode(payload))),
          headers: headers,
        );

        final joined = request.path.join('/');
        if (joined == 'dashboards') {
          return jsonResp({
            'items': [
              {
                'id': _dashboardId,
                'workspaceId': _wsId,
                'ownerId': _accountId,
                'name': 'Dashboard Điều Khiển',
                'schemaVersion': 1,
                'revision': 1,
                'createdAt': '2026-12-03T01:00:00Z',
                'updatedAt': '2026-12-03T02:00:00Z',
              },
            ],
            'nextCursor': null,
          });
        }
        if (joined == 'dashboards/$_dashboardId') {
          detailFetches += 1;
          return jsonResp({
            'id': _dashboardId,
            'workspaceId': _wsId,
            'ownerId': _accountId,
            'name': 'Dashboard Điều Khiển',
            'schemaVersion': 1,
            'revision': 1,
            'createdAt': '2026-12-03T01:00:00Z',
            'updatedAt': '2026-12-03T02:00:00Z',
            'widgets': [
              {
                'id': '77777777-7777-4777-8777-777777777701',
                'type': 'SWITCH',
                'binding': {'deviceId': _deviceId, 'stream': 'fan'},
                'layout': {'x': 0, 'y': 0, 'w': 6, 'h': 2},
                'mobileOrder': 10,
              },
              {
                'id': '77777777-7777-4777-8777-777777777702',
                'type': 'CHART',
                'binding': {'deviceId': _deviceId, 'stream': 'temp'},
                'layout': {'x': 0, 'y': 2, 'w': 12, 'h': 3},
                'mobileOrder': 20,
                'config': {
                  'windowSeconds': 3600,
                  'resolution': 'MINUTE',
                  'aggregate': 'avg',
                },
              },
            ],
          }, headers: const {'etag': '"1"'});
        }
        if (joined == 'devices/$_deviceId') {
          return jsonResp({
            'id': _deviceId,
            'workspaceId': _wsId,
            'ownerId': _accountId,
            'templateVersionId': _templateVerId,
            'serial': 'SN-MOB-01',
            'name': 'Thiết Bị Mobile 01',
            'model': 'NX-1',
            'room': null,
            'tags': <String>[],
            'lifecycle': 'ACTIVE',
            'connectivity': 'ONLINE',
            'maintenance': 'NONE',
            'lastSeen': DateTime.now().toUtc().toIso8601String(),
            'credentialStatus': 'ACTIVE',
            'revision': 2,
            'templateSnapshot': {
              'id': _templateVerId,
              'templateId': '88888888-8888-4888-8888-888888888888',
              'schemaVersion': 1,
              'name': 'T1',
              'streams': [
                {
                  'key': 'fan',
                  'type': 'BOOLEAN',
                  'channelKind': 'STATE',
                  'direction': 'READ_WRITE',
                },
                {
                  'key': 'temp',
                  'type': 'NUMBER',
                  'channelKind': 'TELEMETRY',
                  'direction': 'READ',
                  'unit': '°C',
                },
              ],
              'commands': [
                {'type': 'SET_VALUE', 'stream': 'fan', 'safeValue': false},
              ],
            },
          });
        }
        if (joined == 'devices/$_deviceId/telemetry') {
          final isAvg = request.query['resolution'] == 'MINUTE';
          return jsonResp({
            'deviceId': _deviceId,
            'stream': 'temp',
            'unit': '°C',
            'resolution': isAvg ? 'MINUTE' : 'RAW',
            'aggregate': isAvg ? 'avg' : null,
            'requestedRange': {
              'from': '2026-12-03T00:00:00Z',
              'to': '2026-12-03T01:00:00Z',
            },
            'coverageRange': {
              'from': '2026-12-03T00:00:00Z',
              'to': '2026-12-03T01:00:00Z',
            },
            'retentionTruncated': false,
            'snapshotAt': '2026-12-03T01:00:00Z',
            'totalItems': 1,
            'items': [
              isAvg
                  ? {
                      'bucketStart': '2026-12-03T00:59:00Z',
                      'value': telemetryVal,
                      'gap': false,
                      'count': 1,
                    }
                  : {
                      'pointId': 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa99',
                      'effectiveAt': '2026-12-03T00:59:58Z',
                      'observedAt': '2026-12-03T00:59:58Z',
                      'receivedAt': '2026-12-03T00:59:59Z',
                      'value': telemetryVal,
                      'quality': 'GOOD',
                      'timeBasis': 'DEVICE',
                    },
            ],
            'nextCursor': null,
          });
        }
        throw const WorkspaceFailure('RESOURCE_NOT_FOUND', status: 404);
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: WorkspaceDashboardFlow(
            transport: transport,
            createRealtimeTicket: (_) async => RealtimeTicketResponse(
              ticket: _ticket1,
              expiresAt: DateTime.now().toUtc().add(const Duration(seconds: 30)),
            ),
            realtimeClient: fakeClient,
            accountId: _accountId,
            workspaceId: _wsId,
            workspaceName: 'Workspace Mobile WS',
            cache: cache,
            onClose: () {},
          ),
        ),
      );

      await tester.pumpAndSettle();
      await tester.tap(find.text('Dashboard Điều Khiển'));
      await tester.pumpAndSettle();

      // Đã có socket kết nối nhưng chưa có `subscribe.ack` -> ở SYNCING & khóa điều khiển.
      expect(find.text('Realtime chưa sẵn sàng'), findsOneWidget);
      expect(fakeClient.handles.length, 1);
      final handle = fakeClient.handles.single;
      handle.emit(
        const AppRealtimeAuthenticatedEvent(
          workspaceId: _wsId,
          contextGeneration: 2,
        ),
      );
      await tester.pump();
      expect(handle.sentFrames.length, 1);
      final sentSub = jsonDecode(handle.sentFrames.single) as Map<String, dynamic>;
      expect(sentSub['type'], 'subscribe');
      expect((sentSub['resources'] as List).length, 2);

      // Gửi subscribe.ack -> refetch hậu ACK -> `Realtime đã đồng bộ`.
      final preAckFetches = detailFetches;
      handle.emit(
        AppRealtimeControlEvent(
          workspaceId: _wsId,
          contextGeneration: 2,
          kind: RealtimeControlKind.subscribeAck,
          requestId: sentSub['requestId'] as String,
          resources: const [
            RealtimeResourceRef(
              resourceType: RealtimeResourceType.dashboard,
              resourceId: _dashboardId,
            ),
            RealtimeResourceRef(
              resourceType: RealtimeResourceType.device,
              resourceId: _deviceId,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(detailFetches, greaterThan(preAckFetches));
      expect(find.text('Realtime đã đồng bộ'), findsOneWidget);

      // telemetry.stored (revision=null) cập nhật số liệu chart mà không mở lại socket.
      telemetryVal = 77;
      handle.emit(
        AppRealtimeInvalidationEvent(
          workspaceId: _wsId,
          contextGeneration: 2,
          message: RealtimeTelemetryStoredMessage(
            eventId: 'cccccccc-cccc-4ccc-8ccc-ccccccccccc1',
            workspaceId: _wsId,
            resourceId: _deviceId,
            occurredAt: DateTime.utc(2026, 12, 3, 10, 10),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(DashboardChartWidgetCard), findsOneWidget);
      expect(fakeClient.handles.length, 1);

      // config.updated DELETED -> đóng trạng thái dashboard về Không tìm thấy dashboard.
      handle.emit(
        AppRealtimeInvalidationEvent(
          workspaceId: _wsId,
          contextGeneration: 2,
          message: RealtimeDashboardConfigUpdatedMessage(
            eventId: 'cccccccc-cccc-4ccc-8ccc-ccccccccccc2',
            workspaceId: _wsId,
            resourceId: _dashboardId,
            revision: 9,
            occurredAt: DateTime.utc(2026, 12, 3, 10, 11),
            changeKind: 'DELETED',
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump();
      expect(find.text('Không tìm thấy dashboard'), findsOneWidget);
    },
  );
}

final class _PlainLoopbackRealtimeClient implements AppDeviceRealtimeClient {
  _PlainLoopbackRealtimeClient(this.port);
  final int port;

  @override
  AppRealtimeHandle connect({
    required String ticket,
    required String workspaceId,
    required int contextGeneration,
  }) => _PlainLoopbackHandle(
    port: port,
    ticket: ticket,
    workspaceId: workspaceId,
    contextGeneration: contextGeneration,
  );
}

final class _PlainLoopbackHandle implements SubscribableRealtimeHandle {
  _PlainLoopbackHandle({
    required int port,
    required String ticket,
    required this.workspaceId,
    required this.contextGeneration,
  }) {
    unawaited(_start(port, ticket));
  }

  final String workspaceId;
  final int contextGeneration;
  final _controller = StreamController<AppRealtimeSocketEvent>.broadcast();
  WebSocket? _socket;
  bool _closed = false;
  bool _authed = false;

  @override
  Stream<AppRealtimeSocketEvent> get events => _controller.stream;

  @override
  void sendText(String textFrame) {
    if (_closed || !_authed) return;
    _socket?.add(textFrame);
  }

  Future<void> _start(int port, String ticket) async {
    try {
      final ws = await WebSocket.connect('ws://127.0.0.1:$port/api/v1/realtime');
      if (_closed) {
        await ws.close();
        return;
      }
      _socket = ws;
      ws.listen(
        (msg) {
          if (_closed || _controller.isClosed || msg is! String) return;
          if (!_authed) {
            if (msg == 'AUTHENTICATED') {
              _authed = true;
              _controller.add(
                AppRealtimeAuthenticatedEvent(
                  workspaceId: workspaceId,
                  contextGeneration: contextGeneration,
                ),
              );
            }
            return;
          }
          final decoded = jsonDecode(msg);
          final ctrl = AppRealtimeControlEvent.tryFromJson(
            decoded,
            workspaceId: workspaceId,
            contextGeneration: contextGeneration,
          );
          if (ctrl != null) {
            _controller.add(ctrl);
            return;
          }
          if (decoded is Map<String, dynamic>) {
            final other = RealtimeInvalidationMessage.tryParseOther(decoded);
            if (other != null) {
              _controller.add(
                AppRealtimeInvalidationEvent(
                  workspaceId: workspaceId,
                  contextGeneration: contextGeneration,
                  message: other,
                ),
              );
            }
          }
        },
        onError: (_) => unawaited(_finish(failed: true)),
        onDone: () =>
            unawaited(_finish(failed: !_authed || ws.closeCode == 1008, code: ws.closeCode)),
      );
      ws.add(ticket);
    } catch (_) {
      await _finish(failed: true);
    }
  }

  @override
  Future<void> close() => _finish(failed: false);

  Future<void> _finish({required bool failed, int? code}) async {
    if (_closed) return;
    _closed = true;
    await _socket?.close();
    if (!_controller.isClosed) {
      _controller.add(
        AppRealtimeClosedEvent(
          workspaceId: workspaceId,
          contextGeneration: contextGeneration,
          failed: failed,
          closeCode: code,
        ),
      );
      await _controller.close();
    }
  }
}

final class _FakeSubscribableClient implements AppDeviceRealtimeClient {
  final handles = <_FakeSubscribableHandle>[];

  @override
  AppRealtimeHandle connect({
    required String ticket,
    required String workspaceId,
    required int contextGeneration,
  }) {
    final handle = _FakeSubscribableHandle(
      workspaceId: workspaceId,
      contextGeneration: contextGeneration,
    );
    handles.add(handle);
    return handle;
  }
}

final class _FakeSubscribableHandle implements SubscribableRealtimeHandle {
  _FakeSubscribableHandle({
    required this.workspaceId,
    required this.contextGeneration,
  });

  final String workspaceId;
  final int contextGeneration;
  final _controller = StreamController<AppRealtimeSocketEvent>.broadcast();
  final sentFrames = <String>[];
  bool closed = false;

  @override
  Stream<AppRealtimeSocketEvent> get events => _controller.stream;

  @override
  void sendText(String textFrame) {
    if (!closed) {
      sentFrames.add(textFrame);
    }
  }

  void emit(AppRealtimeSocketEvent event) {
    if (!closed && !_controller.isClosed) {
      _controller.add(event);
    }
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }
}
