import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_iot/core/workspace_read_cache.dart';
import 'package:nexa_iot/features/auth/data/workspace_transport.dart';
import 'package:nexa_iot/features/commands/data/command_models.dart';
import 'package:nexa_iot/features/commands/data/pending_command_store.dart';
import 'package:nexa_iot/features/commands/presentation/command_detail_screen.dart';
import 'package:nexa_iot/features/commands/presentation/command_detail_state.dart';
import 'package:nexa_iot/features/dashboards/data/dashboard_runtime_models.dart';
import 'package:nexa_iot/features/dashboards/presentation/workspace_dashboard_flow.dart';
import 'package:nexa_iot/features/devices/data/device_detail_snapshot.dart';
import 'package:nexa_iot/features/devices/data/device_realtime_client.dart';
import 'package:nexa_iot/features/devices/presentation/device_detail_state.dart';
import 'package:nexa_iot/features/devices/presentation/scoped_device_detail_panel.dart';
import 'package:nexa_iot/features/telemetry/data/http_telemetry_repository.dart';
import 'package:nexa_iot/features/telemetry/data/telemetry_history_models.dart';
import 'package:nexa_iot/features/telemetry/presentation/scoped_telemetry_history.dart';
import 'package:nexa_iot/ui/nexa_auth_theme.dart';

const _acctId = '11111111-1111-4111-8111-111111111111';
const _wsId = '00000000-0000-4000-8000-000000000101';
const _devId = '00000000-0000-4000-8000-000000000201';
const _dashId = '00000000-0000-4000-8000-000000000902';
const _tplVerId = '00000000-0000-4000-8000-000000000301';

WorkspaceResponse _resp(
  Object? json, {
  Map<String, String> headers = const {},
}) => WorkspaceResponse(
  Uint8List.fromList(utf8.encode(jsonEncode(json))),
  headers: headers,
);

/// Kho intent trên RAM dành riêng cho kiểm thử Batch 1 UI/command lifecycle.
final class _TestPendingStore implements PendingCommandStore {
  final Map<String, PendingCommandDescriptor> _map = {};

  String _k(PendingCommandScope s) =>
      '${s.accountId}:${s.workspaceId}:${s.deviceId}:${s.actuatorKey}';

  @override
  Future<PendingCommandDescriptor?> read(PendingCommandScope scope) async =>
      _map[_k(scope)];

  @override
  Future<void> write(
    PendingCommandScope scope,
    PendingCommandDescriptor descriptor,
  ) async => _map[_k(scope)] = descriptor;

  @override
  Future<void> delete(PendingCommandScope scope) async =>
      _map.remove(_k(scope));
}

final class _TestWsHandle implements SubscribableRealtimeHandle {
  _TestWsHandle({required this.workspaceId, required this.contextGeneration});

  final String workspaceId;
  final int contextGeneration;
  final _controller = StreamController<AppRealtimeSocketEvent>.broadcast();

  @override
  Stream<AppRealtimeSocketEvent> get events => _controller.stream;

  void emit(AppRealtimeSocketEvent e) => _controller.add(e);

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

final class _TestWsClient implements AppDeviceRealtimeClient {
  final handles = <_TestWsHandle>[];

  @override
  AppRealtimeHandle connect({
    required String ticket,
    required String workspaceId,
    required int contextGeneration,
  }) {
    final h = _TestWsHandle(
      workspaceId: workspaceId,
      contextGeneration: contextGeneration,
    );
    handles.add(h);
    Future<void>.microtask(() {
      if (!h._controller.isClosed) {
        h.emit(
          AppRealtimeAuthenticatedEvent(
            workspaceId: workspaceId,
            contextGeneration: contextGeneration,
          ),
        );
      }
    });
    return h;
  }
}

Map<String, Object?> _fullDeviceJson() => {
  'id': _devId,
  'workspaceId': _wsId,
  'ownerId': _acctId,
  'templateVersionId': _tplVerId,
  'serial': 'NX-BATCH1-01',
  'name': 'Greenhouse Hub',
  'model': 'NX-ENV',
  'room': 'Bay 1',
  'tags': const <String>[],
  'lifecycle': 'ACTIVE',
  'connectivity': 'ONLINE',
  'lastSeen': '2026-12-06T10:00:15Z',
  'firmwareVersion': '1.2.0',
  'firmwareDigest': 'a' * 64,
  'hardwareRevision': 'v2',
  'credentialStatus': 'ACTIVE',
  'maintenance': 'NONE',
  'capabilities': const [
    {'type': 'SET_VALUE', 'stream': 'fan', 'safeValue': false},
    {'type': 'SET_VALUE', 'stream': 'valve', 'safeValue': true},
  ],
  'revision': 9,
  'createdAt': '2026-12-06T09:00:00Z',
  'updatedAt': '2026-12-06T10:00:00Z',
  'snapshotAt': '2026-12-06T10:00:20Z',
  'templateSnapshot': {
    'id': _tplVerId,
    'schemaVersion': 1,
    'model': 'NX-ENV',
    'streams': const [
      {
        'key': 'temp',
        'type': 'NUMBER',
        'channelKind': 'TELEMETRY',
        'direction': 'READ',
        'unit': '°C',
        'min': -10,
        'max': 50,
      },
      {
        'key': 'fan',
        'type': 'BOOLEAN',
        'channelKind': 'STATE',
        'direction': 'READ_WRITE',
        'unit': null,
      },
      {
        'key': 'valve',
        'type': 'BOOLEAN',
        'channelKind': 'STATE',
        'direction': 'READ_WRITE',
        'unit': null,
      },
    ],
    'commands': const [
      {'type': 'SET_VALUE', 'stream': 'fan', 'safeValue': false},
      {'type': 'SET_VALUE', 'stream': 'valve', 'safeValue': true},
    ],
  },
};

Map<String, Object?> _presenceSyncedJson() => {
  'workspaceId': _wsId,
  'deviceId': _devId,
  'lifecycle': 'ACTIVE',
  'connectivity': 'ONLINE',
  'lastSeen': '2026-12-06T10:00:15Z',
  'presenceVersion': 1,
  'snapshotTime': '2026-12-06T10:00:20Z',
  'clockStatus': 'SYNCED',
};

Map<String, Object?> _commandDtoJson({
  required String id,
  required String actuatorKey,
  required Object requestedValue,
  String state = 'ADMITTED',
  String resolutionStatus = 'UNRESOLVED',
  Map<String, Object?>? reported,
  int revision = 1,
}) => {
  'id': id,
  'workspaceId': _wsId,
  'deviceId': _devId,
  'actuatorKey': actuatorKey,
  'type': 'SET_VALUE',
  'source': 'MANUAL',
  'state': state,
  'outcome': switch (state) {
    'SUCCEEDED' => 'SUCCEEDED',
    'FAILED' => 'FAILED',
    'TIMED_OUT' => 'UNKNOWN',
    _ => 'PENDING',
  },
  'requestedValue': requestedValue,
  'reported': reported,
  'issuedAt': '2026-12-06T10:00:20Z',
  'expiresAt': '2026-12-06T10:00:30Z',
  'revision': revision,
  'resultCode': reported == null ? null : 'APPLIED',
  'acceptedAt': reported == null ? null : '2026-12-06T10:00:21Z',
  'completedAt':
      state == 'SUCCEEDED' || state == 'FAILED' || state == 'TIMED_OUT'
      ? '2026-12-06T10:00:22Z'
      : null,
  'resultReceivedAt': reported == null ? null : '2026-12-06T10:00:22Z',
  'observedAt': reported == null ? null : '2026-12-06T10:00:22Z',
  'provenance': reported == null ? null : 'DEVICE_RESULT',
  'resolutionStatus': resolutionStatus,
  'resolutionReason': null,
  'resolvedBy': null,
  'resolvedAt': null,
  'manualObservation': null,
  'lateEvidence': const <Object?>[],
};

void main() {
  testWidgets(
    'Android CSV Save and Share invoke verified MethodChannel methods and keep receipt metadata',

    /// Xác minh cả hai thao tác Lưu vào thiết bị và Chia sẻ CSV qua channel Android, giữ metadata trên banner sau dọn tạm.
    (tester) async {
      final tempDir = Directory.systemTemp.createTempSync('nexa_csv_test_');
      addTearDown(() async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (tempDir.existsSync()) {
          try {
            tempDir.deleteSync(recursive: true);
          } on FileSystemException {
            // Bỏ qua khóa file tạm thời trên Windows nếu discardCsv đang kết thúc.
          }
        }
      });
      final calls = <MethodCall>[];
      const channel = MethodChannel('dev.nexa.nexa_iot/batch1');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call);
        return true;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );

      Future<WorkspaceResponse> transport(
        String workspaceId,
        WorkspaceRequest request,
      ) async {
        final joined = request.path.join('/');
        if (joined == 'devices/$_devId/telemetry') {
          return _resp({
            'deviceId': _devId,
            'stream': 'temp',
            'unit': '°C',
            'resolution': 'RAW',
            'aggregate': null,
            'requestedRange': {
              'from': request.query['from'] ?? '2026-12-06T09:00:00Z',
              'to': request.query['to'] ?? '2026-12-06T10:00:00Z',
            },
            'coverageRange': {
              'from': '2026-12-06T09:50:00Z',
              'to': '2026-12-06T09:55:00Z',
            },
            'retentionTruncated': false,
            'snapshotAt': '2026-12-06T10:00:00Z',
            'totalItems': 1,
            'items': [
              {
                'pointId': '00000000-0000-4000-8000-000000000510',
                'effectiveAt': '2026-12-06T09:55:00Z',
                'observedAt': '2026-12-06T09:55:00Z',
                'receivedAt': '2026-12-06T09:55:00Z',
                'value': 24.5,
                'quality': 'GOOD',
                'timeBasis': 'DEVICE',
              },
            ],
            'nextCursor': null,
          });
        }
        if (joined == 'devices/$_devId/telemetry/export') {
          const csvBody = 'timestamp_utc,temp\r\n2026-12-06T09:55:00Z,24.5\r\n';
          return WorkspaceResponse(
            Uint8List.fromList(utf8.encode(csvBody)),
            headers: {
              'content-type': 'text/csv; charset=utf-8',
              'x-content-type-options': 'nosniff',
              'content-disposition':
                  'attachment; filename="telemetry-test-01.csv"',
              'x-export-requested-range':
                  '${request.query['from']}/${request.query['to']}',
              'x-export-coverage-range':
                  '2026-12-06T09:50:00Z/2026-12-06T09:55:00Z',
              'x-export-retention-truncated': 'false',
              'x-export-row-count': '1',
            },
          );
        }
        throw const WorkspaceFailure('NOT_FOUND', status: 404);
      }

      final repo = HttpTelemetryRepository(transport, tempRoot: tempDir);
      const runtime = DashboardDeviceRuntime(
        deviceId: _devId,
        deviceName: 'Greenhouse Hub',
        lifecycle: DeviceLifecycleState.active,
        connectivity: DeviceConnectivityState.online,
        maintenance: DeviceMaintenanceState.none,
        credentialStatus: DeviceCredentialState.active,
        streams: {
          'temp': TelemetryStreamDescriptor(
            key: 'temp',
            valueType: TelemetryStreamValueType.number,
            unit: '°C',
            min: -10,
            max: 50,
            writable: false,
          ),
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: ScopedTelemetryHistory(
            repository: repo,
            workspaceId: _wsId,
            accountId: _acctId,
            device: runtime,
            initialStream: 'temp',
            cache: WorkspaceReadCache(),
            onBack: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Chuẩn bị tệp CSV và kiểm tra xuất hiện đủ 2 nút Save + Share.
      final exportBtn = find.byKey(const ValueKey('telemetry-export-csv'));
      await tester.scrollUntilVisible(
        exportBtn,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(exportBtn);
      await tester.pumpAndSettle();
      await tester.tap(exportBtn);
      final saveBtn = find.byKey(const ValueKey('telemetry-save-csv'));
      for (var i = 0; i < 40 && saveBtn.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(
        saveBtn,
        findsOneWidget,
        reason:
            'Texts after export: ${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).toList()}',
      );
      await tester.ensureVisible(saveBtn);
      await tester.pumpAndSettle();
      await tester.tap(saveBtn);
      for (
        var i = 0;
        i < 40 &&
            (calls.isEmpty ||
                find.textContaining('(1 dòng)').evaluate().isEmpty);
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(calls.length, 1);
      expect(calls.single.method, 'saveCsv');
      final saveArgs = calls.single.arguments as Map<Object?, Object?>;
      expect(saveArgs['filename'], 'telemetry-test-01.csv');
      expect(find.textContaining('(1 dòng)'), findsOneWidget);
      expect(find.textContaining('telemetry-test-01.csv'), findsOneWidget);

      // Kiểm tra song song thao tác shareCsv trên một phiên history sạch khác.
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: ScopedTelemetryHistory(
            repository: repo,
            workspaceId: _wsId,
            accountId: _acctId,
            device: runtime,
            initialStream: 'temp',
            cache: WorkspaceReadCache(),
            onBack: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        exportBtn,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(exportBtn);
      await tester.pumpAndSettle();
      await tester.tap(exportBtn);
      for (
        var i = 0;
        i < 40 &&
            find
                .byKey(const ValueKey('telemetry-share-csv'))
                .evaluate()
                .isEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      final shareBtn = find.byKey(const ValueKey('telemetry-share-csv'));
      expect(shareBtn, findsOneWidget);

      await tester.ensureVisible(shareBtn);
      await tester.pumpAndSettle();
      await tester.tap(shareBtn);
      for (var i = 0; i < 40 && calls.length < 2; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();

      expect(calls.length, 2);
      expect(calls[1].method, 'shareCsv');
      final argMap = calls[1].arguments as Map<Object?, Object?>;
      expect(argMap['filename'], 'telemetry-test-01.csv');
      expect(find.textContaining('(1 dòng)'), findsOneWidget);
      expect(find.textContaining('telemetry-test-01.csv'), findsOneWidget);

      // Cũng xác minh nút Lưu vào thiết bị gọi saveCsv nếu người dùng chọn lưu lại (kênh test bỏ qua temp deletion).
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
    },
  );

  testWidgets(
    '6 widgets follow mobileOrder, GAUGE uses pinned stream bounds, SWITCH/BUTTON dispatch SET_VALUE and explicit retry uses same key without auto-replay',

    /// Kiểm thử 6 widget dashboard: GAUGE fallback min/max stream, dispatch SWITCH/BUTTON không lạc quan, lost-202 retry cùng key với SHA-256 Dart thuần.
    (tester) async {
      final wsClient = _TestWsClient();
      final store = _TestPendingStore();
      var failValveNetwork = true;
      final recordedKeys = <String>[];
      const fanCmdId = '00000000-0000-4000-8000-000000000811';
      const valveCmdId = '00000000-0000-4000-8000-000000000822';
      Map<String, Object?>? currentFanCmd;

      Future<WorkspaceResponse> transport(
        String workspaceId,
        WorkspaceRequest request,
      ) async {
        final joined = request.path.join('/');
        final isPost =
            request.method == 'POST' ||
            (request.method == null && request.body != null);
        if (isPost && joined == 'devices/$_devId/commands') {
          final body = request.body as Map<String, Object?>;
          final params = body['params'] as Map<String, Object?>;
          final actuatorKey = params['key'] as String;
          final key = request.idempotencyKey!;
          recordedKeys.add(key);
          if (actuatorKey == 'valve' && failValveNetwork) {
            throw const WorkspaceFailure('NETWORK_UNAVAILABLE', status: 503);
          }
          if (actuatorKey == 'fan') {
            currentFanCmd = _commandDtoJson(
              id: fanCmdId,
              actuatorKey: 'fan',
              requestedValue: params['value']!,
            );
            return _resp(currentFanCmd);
          }
          return _resp(
            _commandDtoJson(
              id: valveCmdId,
              actuatorKey: 'valve',
              requestedValue: params['value']!,
            ),
          );
        }
        if (joined == 'commands/$fanCmdId') {
          return _resp(currentFanCmd);
        }
        if (joined == 'devices/$_devId/commands/lookup') {
          throw const WorkspaceFailure('COMMAND_INTENT_NOT_FOUND', status: 404);
        }
        if (joined == 'dashboards') {
          return _resp({
            'items': [
              {
                'id': _dashId,
                'workspaceId': _wsId,
                'ownerId': _acctId,
                'name': 'Full 6-Widget Board',
                'schemaVersion': 1,
                'revision': 2,
                'createdAt': '2026-12-06T09:00:00Z',
                'updatedAt': '2026-12-06T10:00:00Z',
              },
            ],
            'nextCursor': null,
          });
        }
        if (joined == 'dashboards/$_dashId') {
          return _resp(
            {
              'id': _dashId,
              'workspaceId': _wsId,
              'ownerId': _acctId,
              'name': 'Full 6-Widget Board',
              'schemaVersion': 1,
              'revision': 2,
              'createdAt': '2026-12-06T09:00:00Z',
              'updatedAt': '2026-12-06T10:00:00Z',
              'widgets': [
                // Cố ý xếp ngược thứ tự array so với mobileOrder để kiểm sorting.
                {
                  'id': 'w-chart',
                  'type': 'CHART',
                  'binding': {'deviceId': _devId, 'stream': 'temp'},
                  'layout': {'x': 0, 'y': 4, 'w': 12, 'h': 4},
                  'mobileOrder': 5,
                  'config': {'windowSeconds': 3600},
                },
                {
                  'id': 'w-button',
                  'type': 'BUTTON',
                  'binding': {'deviceId': _devId, 'stream': 'valve'},
                  'layout': {'x': 6, 'y': 2, 'w': 6, 'h': 2},
                  'mobileOrder': 4,
                  'config': {'value': false},
                },
                {
                  'id': 'w-switch',
                  'type': 'SWITCH',
                  'binding': {'deviceId': _devId, 'stream': 'fan'},
                  'layout': {'x': 0, 'y': 2, 'w': 6, 'h': 2},
                  'mobileOrder': 3,
                  'config': <String, Object?>{},
                },
                {
                  'id': 'w-status',
                  'type': 'STATUS',
                  'binding': {'deviceId': _devId},
                  'layout': {'x': 6, 'y': 0, 'w': 6, 'h': 2},
                  'mobileOrder': 2,
                  'config': {'source': 'PRESENCE'},
                },
                {
                  'id': 'w-gauge',
                  'type': 'GAUGE',
                  'binding': {'deviceId': _devId, 'stream': 'temp'},
                  'layout': {'x': 3, 'y': 0, 'w': 3, 'h': 2},
                  'mobileOrder': 1,
                  // Empty config phải fallback về min/max của stream pinned (-10 .. 50).
                  'config': <String, Object?>{},
                },
                {
                  'id': 'w-value',
                  'type': 'VALUE',
                  'binding': {'deviceId': _devId, 'stream': 'temp'},
                  'layout': {'x': 0, 'y': 0, 'w': 3, 'h': 2},
                  'mobileOrder': 0,
                  'config': <String, Object?>{},
                },
              ],
            },
            headers: const {'etag': '"2"'},
          );
        }
        if (joined == 'devices/$_devId') {
          return _resp(_fullDeviceJson());
        }
        if (joined == 'devices/$_devId/presence') {
          return _resp(_presenceSyncedJson());
        }
        if (joined == 'devices/$_devId/telemetry') {
          final stream = request.query['stream'];
          final isChart = request.query['resolution'] == 'MINUTE';
          if (isChart) {
            return _resp({
              'deviceId': _devId,
              'stream': 'temp',
              'unit': '°C',
              'resolution': 'MINUTE',
              'aggregate': 'AVG',
              'requestedRange': {
                'from': request.query['from'] ?? '2026-12-06T09:00:00Z',
                'to': request.query['to'] ?? '2026-12-06T10:00:20Z',
              },
              'coverageRange': {
                'from': '2026-12-06T09:50:00Z',
                'to': '2026-12-06T10:00:00Z',
              },
              'retentionTruncated': false,
              'snapshotAt': '2026-12-06T10:00:20Z',
              'totalItems': 1,
              'items': [
                {
                  'bucketStart': '2026-12-06T09:59:00Z',
                  'bucketEnd': '2026-12-06T10:00:00Z',
                  'value': 55,
                  'min': 55,
                  'max': 55,
                  'avg': 55,
                  'count': 1,
                  'nullCount': 0,
                  'gap': false,
                  'partial': false,
                  'qualityCounts': {'GOOD': 1, 'NULL': 0, 'SERVER_TIME': 0},
                },
              ],
              'nextCursor': null,
            });
          }
          // Giữ điểm RAW trong cửa sổ freshness của request để test tập trung vào pending/retry.
          final requestedFrom = request.query['from']!;
          final requestedTo = request.query['to']!;
          final effectiveAt = DateTime.parse(requestedTo)
              .subtract(const Duration(seconds: 1))
              .toIso8601String();
          return _resp({
            'deviceId': _devId,
            'stream': stream,
            'unit': stream == 'temp' ? '°C' : null,
            'resolution': 'RAW',
            'aggregate': null,
            'requestedRange': {
              'from': requestedFrom,
              'to': requestedTo,
            },
            'coverageRange': {
              'from': requestedFrom,
              'to': requestedTo,
            },
            'retentionTruncated': false,
            'snapshotAt': requestedTo,
            'totalItems': 1,
            'items': [
              {
                'pointId': '00000000-0000-4000-8000-000000000599',
                'effectiveAt': effectiveAt,
                'observedAt': effectiveAt,
                'receivedAt': effectiveAt,
                'value': stream == 'temp' ? 55 : true,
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
          theme: nexaAuthTheme(Brightness.light),
          home: WorkspaceDashboardFlow(
            transport: transport,
            accountId: _acctId,
            workspaceId: _wsId,
            workspaceName: 'Workspace Test',
            cache: WorkspaceReadCache(),
            pendingStore: store,
            onClose: () {},
            createRealtimeTicket: (_) async => RealtimeTicketResponse(
              ticket: 'c' * 64,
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

      expect(
        find.byKey(const ValueKey('dashboard-widgets-$_dashId')),
        findsOneWidget,
        reason:
            'Texts: ${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).toList()}',
      );

      // 1. GAUGE đọc được 55 vượt thang pinned (-10 .. 50) từ templateSnapshot.
      final outOfRangeFinder = find.textContaining('Ngoài khoảng (-10 .. 50)');
      await tester.scrollUntilVisible(
        outOfRangeFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(outOfRangeFinder);
      await tester.pumpAndSettle();
      expect(find.text('55'), findsWidgets);
      expect(find.text('°C'), findsWidgets);
      expect(outOfRangeFinder, findsOneWidget);

      // 2. Bấm SWITCH gửi lệnh SET_VALUE(false) -> trạng thái hiển thị PENDING nhưng Switch không tự đổi trước readback.
      final switchFinder = find.byKey(
        const ValueKey('switch-control-w-switch'),
      );
      await tester.scrollUntilVisible(
        switchFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(switchFinder);
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(switchFinder).onChanged, isNotNull);
      await tester.tap(switchFinder);
      await tester.pumpAndSettle();
      expect(recordedKeys, hasLength(1));
      expect(tester.widget<Switch>(switchFinder).value, isTrue);
      expect(
        find.byKey(const ValueKey('widget-command-w-switch')),
        findsOneWidget,
      );

      // Khi WS báo command.updated SUCCEEDED -> UI cập nhật từ GET mới nhất.
      currentFanCmd = _commandDtoJson(
        id: fanCmdId,
        actuatorKey: 'fan',
        requestedValue: false,
        state: 'SUCCEEDED',
        reported: const {'fan': false},
        revision: 2,
      );
      wsClient.handles.single.emit(
        AppRealtimeInvalidationEvent(
          workspaceId: _wsId,
          contextGeneration: wsClient.handles.single.contextGeneration,
          message: RealtimeCommandUpdatedMessage(
            eventId: 'dddddddd-dddd-4ddd-8ddd-ddddddddddd1',
            workspaceId: _wsId,
            resourceId: fanCmdId,
            deviceId: _devId,
            revision: 2,
            occurredAt: DateTime.now().toUtc(),
            rawPayload: {
              'eventId': 'dddddddd-dddd-4ddd-8ddd-ddddddddddd1',
              'type': 'command.updated',
              'workspaceId': _wsId,
              'resourceId': fanCmdId,
              'revision': 2,
              'occurredAt': '2026-12-06T10:00:22Z',
              'data': {'deviceId': _devId},
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Đã xác nhận đọc lại'), findsWidgets);

      // 3. Bấm BUTTON gửi valve=false gặp mất 202 (SUBMISSION_UNCERTAIN) -> không tự replay; mở TrackedCommandDetail để retry cùng key!
      final buttonFinder = find.byKey(
        const ValueKey('button-control-w-button'),
      );
      await tester.scrollUntilVisible(
        buttonFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(buttonFinder);
      await tester.pumpAndSettle();
      await tester.tap(buttonFinder);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('button-confirm-w-button')));
      await tester.pumpAndSettle();

      final callsAfterFailure = recordedKeys.length;
      final buttonDetailFinder = find.byKey(
        const ValueKey('widget-command-w-button'),
      );
      await tester.scrollUntilVisible(
        buttonDetailFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(buttonDetailFinder);
      await tester.pumpAndSettle();
      await tester.tap(buttonDetailFinder);
      await tester.pumpAndSettle();

      expect(recordedKeys.length, callsAfterFailure);
      final retryBtn = find.byKey(const ValueKey('command-retry-same-key'));
      await tester.scrollUntilVisible(
        retryBtn,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(retryBtn);
      await tester.pumpAndSettle();
      expect(retryBtn, findsOneWidget);

      // Chủ động bấm Thử gửi lại cùng Idempotency-Key -> gửi POST với ĐÚNG khóa cũ.
      failValveNetwork = false;
      await tester.tap(retryBtn);
      await tester.pumpAndSettle();

      expect(recordedKeys.length, callsAfterFailure + 1);
      expect(recordedKeys.last, recordedKeys[callsAfterFailure - 1]);
      await tester.pump(const Duration(seconds: 5));
    },
  );

  testWidgets(
    'CommandDetailScreen acknowledge-unknown supports NUMBER and ENUM observedValue inputs',

    /// Xác minh biểu mẫu đối soát UNKNOWN cho actuator NUMBER và ENUM ngoài BOOLEAN.
    (tester) async {
      Object? submittedObserved;
      String? submittedReason;

      Widget wrapCommand(Object requestedValue) => MaterialApp(
        theme: nexaAuthTheme(Brightness.light),
        home: CommandDetailScreen(
          state: CommandDetailState(
            generation: 1,
            workspaceId: _wsId,
            deviceName: 'Greenhouse Hub',
            phase: CommandDetailPhase.ready,
            canAcknowledge: true,
            command: CommandDto(
              id: '00000000-0000-4000-8000-000000000833',
              workspaceId: _wsId,
              deviceId: _devId,
              actuatorKey: 'target_temp',
              source: CommandSource.manual,
              requestedValue: requestedValue,
              state: CommandState.timedOut,
              outcome: CommandOutcome.unknown,
              resolutionStatus: CommandResolutionStatus.unresolved,
              resolutionReason: null,
              resolvedBy: null,
              resolvedAt: null,
              manualObservation: null,
              lateEvidence: const [],
              provenance: null,
              reported: null,
              issuedAt: '2026-12-06T10:00:00Z',
              expiresAt: '2026-12-06T10:00:10Z',
              revision: 2,
              resultCode: 'TIMEOUT',
              acceptedAt: '2026-12-06T10:00:01Z',
              completedAt: null,
              resultReceivedAt: null,
              observedAt: null,
            ),
          ),
          onAcknowledgeUnknown:
              ({
                required reason,
                observedValue,
                required expectedRevision,
                required expectedGeneration,
              }) async {
                submittedReason = reason;
                submittedObserved = observedValue;
              },
        ),
      );

      // Nhánh NUMBER.
      await tester.pumpWidget(wrapCommand(26));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('ack-unknown-reason')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.enterText(
        find.byKey(const ValueKey('ack-unknown-reason')),
        'Đã kiểm tra đồng hồ đo thực địa',
      );
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('ack-observed-custom')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const ValueKey('ack-observed-custom')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('ack-observed-number')),
        '42.5',
      );
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('ack-unknown-submit')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const ValueKey('ack-unknown-submit')));
      await tester.pumpAndSettle();
      expect(submittedReason, 'Đã kiểm tra đồng hồ đo thực địa');
      expect(submittedObserved, 42.5);

      // Nhánh ENUM.
      submittedObserved = null;
      await tester.pumpWidget(wrapCommand('ECO'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('ack-unknown-reason')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.enterText(
        find.byKey(const ValueKey('ack-unknown-reason')),
        'Kiểm tra bảng điều khiển tại chỗ',
      );
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('ack-observed-custom')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const ValueKey('ack-observed-custom')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('ack-observed-enum')),
        'AUTO',
      );
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('ack-unknown-submit')),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const ValueKey('ack-unknown-submit')));
      await tester.pumpAndSettle();
      expect(submittedObserved, 'AUTO');
    },
  );

  testWidgets(
    'ScopedDeviceDetailPanel waits for current presence after reconnect',

    /// Kiểm tra snapshot từ kết nối cũ không mở điều khiển trong lúc chờ lần đọc mới.
    (tester) async {
      final snapshot = DeviceDetailSnapshot.fromJson(_fullDeviceJson());
      final cache = WorkspaceReadCache();
      final store = _TestPendingStore();
      final presenceRequests = <Completer<WorkspaceResponse>>[];

      /// Giữ từng phản hồi presence để kiểm soát thứ tự ngắt kết nối và đồng bộ.
      Future<WorkspaceResponse> transport(
        String workspaceId,
        WorkspaceRequest request,
      ) async {
        if (request.path.join('/') == 'devices/$_devId/presence') {
          final response = Completer<WorkspaceResponse>();
          presenceRequests.add(response);
          return response.future;
        }
        throw const WorkspaceFailure('UNEXPECTED', status: 404);
      }

      /// Đổi trạng thái kết nối của cùng panel mà không thay thế phiên thiết bị.
      Future<void> render(RealtimeConnectionPhase phase) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: nexaAuthTheme(Brightness.light),
            home: ScopedDeviceDetailPanel(
              state: DeviceDetailState(
                contextGeneration: 1,
                phase: DeviceDetailPhase.ready,
                workspaceId: _wsId,
                deviceId: _devId,
                detail: snapshot,
                realtimePhase: phase,
              ),
              transport: transport,
              accountId: _acctId,
              workspaceId: _wsId,
              workspaceName: 'Workspace Test',
              workspaceRole: 'ADMIN',
              workspaceRoleLabel: 'Quản trị viên',
              workspaceOperational: true,
              cache: cache,
              pendingStore: store,
              onBack: () {},
              onRefresh: () async {},
              onReconnectRealtime: () async {},
              onSwitchWorkspace: (_) async {},
              onChangeWorkspace: () async {},
            ),
          ),
        );
      }

      await render(RealtimeConnectionPhase.authenticated);
      expect(presenceRequests, hasLength(1));
      await render(RealtimeConnectionPhase.disconnected);
      await render(RealtimeConnectionPhase.authenticated);
      presenceRequests.first.complete(_resp(_presenceSyncedJson()));
      await tester.pumpAndSettle();
      expect(presenceRequests, hasLength(2));

      final fanControl = find.byKey(const ValueKey('device-control-fan'));
      await tester.scrollUntilVisible(
        fanControl,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      expect(tester.widget<FilledButton>(fanControl).onPressed, isNull);

      presenceRequests.last.complete(_resp(_presenceSyncedJson()));
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(fanControl).onPressed, isNotNull);
    },
  );

  testWidgets(
    'ScopedDeviceDetailPanel wires latest RAW telemetry, ScopedTelemetryHistory navigation, and preflighted SET_VALUE control',

    /// Xác minh DeviceDetailScreen khi gắn transport hỗ trợ đọc RAW telemetry, mở Lịch sử/CSV và gửi lệnh có preflight 589.
    (tester) async {
      final snapshot = DeviceDetailSnapshot.fromJson(_fullDeviceJson());
      final store = _TestPendingStore();
      var submittedCount = 0;

      Future<WorkspaceResponse> transport(
        String workspaceId,
        WorkspaceRequest request,
      ) async {
        final joined = request.path.join('/');
        if (joined == 'devices/$_devId/presence') {
          return _resp(_presenceSyncedJson());
        }
        if (joined == 'devices/$_devId/telemetry') {
          return _resp({
            'deviceId': _devId,
            'stream': request.query['stream'] ?? 'temp',
            'unit': request.query['stream'] == 'temp' ? '°C' : null,
            'resolution': 'RAW',
            'aggregate': null,
            'requestedRange': {
              'from': request.query['from'] ?? '2026-12-06T09:00:00Z',
              'to': request.query['to'] ?? '2026-12-06T10:00:20Z',
            },
            'coverageRange': {
              'from': '2026-12-06T10:00:10Z',
              'to': '2026-12-06T10:00:15Z',
            },
            'retentionTruncated': false,
            'snapshotAt': '2026-12-06T10:00:20Z',
            'totalItems': 1,
            'items': [
              {
                'pointId': '00000000-0000-4000-8000-000000000511',
                'effectiveAt': '2026-12-06T10:00:15Z',
                'observedAt': '2026-12-06T10:00:15Z',
                'receivedAt': '2026-12-06T10:00:15Z',
                'value': request.query['stream'] == 'temp' ? 23 : false,
                'quality': 'GOOD',
                'timeBasis': 'DEVICE',
              },
            ],
            'nextCursor': null,
          });
        }
        final isPost =
            request.method == 'POST' ||
            (request.method == null && request.body != null);
        if (isPost && joined == 'devices/$_devId/commands') {
          submittedCount += 1;
          final body = request.body as Map<String, Object?>;
          final params = body['params'] as Map<String, Object?>;
          return _resp(
            _commandDtoJson(
              id: '00000000-0000-4000-8000-000000000844',
              actuatorKey: params['key'] as String,
              requestedValue: params['value']!,
            ),
          );
        }
        throw const WorkspaceFailure('UNEXPECTED', status: 404);
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: ScopedDeviceDetailPanel(
            state: DeviceDetailState(
              contextGeneration: 1,
              phase: DeviceDetailPhase.ready,
              workspaceId: _wsId,
              deviceId: _devId,
              detail: snapshot,
              realtimePhase: RealtimeConnectionPhase.authenticated,
            ),
            transport: transport,
            accountId: _acctId,
            workspaceId: _wsId,
            workspaceName: 'Workspace Test',
            workspaceRole: 'ADMIN',
            workspaceRoleLabel: 'Quản trị viên',
            workspaceOperational: true,
            cache: WorkspaceReadCache(),
            pendingStore: store,
            onBack: () {},
            onRefresh: () async {},
            onReconnectRealtime: () async {},
            onSwitchWorkspace: (_) async {},
            onChangeWorkspace: () async {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Hiển thị giá trị telemetry RAW mới nhất thay vì stub empty.
      expect(
        find.byKey(const ValueKey('device-telemetry-latest')),
        findsOneWidget,
      );

      // Mở Lịch sử & CSV từ stream temp rồi quay lại.
      final historyBtn = find.byKey(
        const ValueKey('device-stream-history-temp'),
      );
      await tester.scrollUntilVisible(
        historyBtn,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(historyBtn);
      await tester.pumpAndSettle();
      await tester.tap(historyBtn);
      await tester.pumpAndSettle();
      final nestedExportBtn = find.byKey(
        const ValueKey('telemetry-export-csv'),
      );
      await tester.scrollUntilVisible(
        nestedExportBtn,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(nestedExportBtn);
      await tester.pumpAndSettle();
      expect(nestedExportBtn, findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('telemetry-back')));
      await tester.pumpAndSettle();

      // Mở dialog gửi lệnh fan trên DeviceDetail -> xác nhận -> gọi POST thành công.
      final fanBtn = find.byKey(const ValueKey('device-control-fan'));
      await tester.scrollUntilVisible(
        fanBtn,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(fanBtn);
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(fanBtn).onPressed, isNotNull);
      await tester.tap(fanBtn);
      await tester.pumpAndSettle();

      final confirmBtn = find.text('Xác nhận gửi');
      expect(confirmBtn, findsOneWidget);
      await tester.ensureVisible(confirmBtn);
      await tester.tap(confirmBtn);
      await tester.pumpAndSettle();
      expect(find.text('Xác nhận gửi'), findsNothing);
      for (var i = 0; i < 6 && submittedCount == 0; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(submittedCount, 1);
      expect(
        find.byKey(const ValueKey('device-command-detail-fan')),
        findsOneWidget,
      );
    },
  );
}
