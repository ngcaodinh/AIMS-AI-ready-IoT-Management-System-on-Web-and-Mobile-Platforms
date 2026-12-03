import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_iot/core/workspace_read_cache.dart';
import 'package:nexa_iot/features/auth/data/app_auth_api.dart';
import 'package:nexa_iot/features/auth/data/workspace_transport.dart';
import 'package:nexa_iot/features/commands/data/command_models.dart';
import 'package:nexa_iot/features/commands/data/http_command_repository.dart';
import 'package:nexa_iot/features/commands/data/pending_command_store.dart';
import 'package:nexa_iot/features/commands/presentation/command_detail_screen.dart';
import 'package:nexa_iot/features/commands/presentation/command_detail_state.dart';
import 'package:nexa_iot/features/dashboards/data/http_dashboard_repository.dart';
import 'package:nexa_iot/features/dashboards/data/dashboard_detail.dart';
import 'package:nexa_iot/features/dashboards/data/dashboard_runtime_models.dart';
import 'package:nexa_iot/features/dashboards/presentation/dashboard_screen.dart';
import 'package:nexa_iot/features/dashboards/presentation/dashboard_view_state.dart';
import 'package:nexa_iot/features/dashboards/presentation/workspace_dashboard_flow.dart';
import 'package:nexa_iot/features/telemetry/data/http_telemetry_repository.dart';
import 'package:nexa_iot/features/telemetry/data/telemetry_history_models.dart';
import 'package:nexa_iot/ui/nexa_auth_theme.dart';

import '../auth/app_auth_api_test.dart'
    show
        RecordingClient,
        RecordingHeaders,
        RecordingRequest,
        RecordingResponse,
        bearer,
        origin;

const _contract = '9e298ae46ed136fa93ed57bdd02098f31c7524c1';
const _account = '10000000-0000-4000-8000-000000000004';
const _workspace = '10000000-0000-4000-8000-000000000002';

/// Đọc đúng cây contract trong clone; dữ liệu test không đến từ runtime giả.
Map<String, Object?> _fixture(String name) {
  final result = Process.runSync('git', [
    'show',
    '$_contract:contracts/fixtures/api/$name.v1.json',
  ]);
  if (result.exitCode != 0) {
    throw StateError('Missing Batch 1 v0.1.2 fixture: $name');
  }
  return jsonDecode(result.stdout as String) as Map<String, Object?>;
}

/// Tạo response test tại seam transport, giữ production parser chạy bình thường.
WorkspaceResponse _response(Object? value) =>
    WorkspaceResponse(utf8.encode(jsonEncode(value)));

/// Lấy các ví dụ của đúng DTO và giữ cờ valid do contract đặt.
Iterable<Map<String, Object?>> _examples(String fixture, String type) sync* {
  for (final value in _fixture(fixture)['examples'] as List<Object?>) {
    final example = value as Map<String, Object?>;
    if (example['definition'] == type) yield example;
  }
}

/// Kiểm parser và adapter theo pin, gồm các đường lỗi không được hiện thành thành công.
void main() {
  test(
    'pinned command.updated refetches by GET and rejects misplaced evidence',
    () async {
      final commands = {
        for (final example in _examples('command', 'CommandDTO'))
          example['name']: example['payload'],
      };
      final events = {
        for (final example in _examples('command', 'CommandUpdatedEvent'))
          example['name']: example['payload'],
      };
      final current = parseCommandDto(
        commands['admission-and-identical-replay'],
      );
      final event = events['command-updated-refetch'] as Map<String, Object?>;
      var gets = 0;
      final repository = HttpCommandRepository(
        /// Mỗi sự kiện phù hợp chỉ dẫn tới GET ledger, không có mutation.
        (workspace, request) async {
          gets++;
          expect(request.path, ['commands', current.id]);
          expect(request.body, isNull);
          return _response(
            gets == 1
                ? commands['admission-and-identical-replay']
                : commands['lookup-terminal'],
          );
        },
      );
      await repository.getCommand(current.workspaceId, current.id);
      expect(await repository.refreshOnInvalidation(_account, event), isNull);
      expect(
        await repository.refreshOnInvalidation(current.workspaceId, {
          ...event,
          'revision': 1,
        }),
        isNull,
      );
      await expectLater(
        repository.refreshOnInvalidation(
          current.workspaceId,
          events['reject-result-payload-in-websocket'],
        ),
        throwsFormatException,
      );
      expect(gets, 1);
      final refreshed = await repository.refreshOnInvalidation(
        current.workspaceId,
        event,
      );
      expect(refreshed?.outcome, CommandOutcome.succeeded);
      expect(gets, 2);
    },
  );

  testWidgets('UNKNOWN acknowledgement keeps its draft on revision conflict', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(900, 2200);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final example = _examples('command', 'CommandDTO').firstWhere(
      /// Chọn fixture TIMED_OUT chưa đối soát để mở form.
      (item) => item['name'] == 'uncertain-timeout',
    );
    final command = parseCommandDto(example['payload']);
    var phase = CommandDetailPhase.ready;
    await tester.pumpWidget(
      MaterialApp(
        theme: nexaAuthTheme(Brightness.light),
        home: StatefulBuilder(
          /// Đổi phase mà vẫn giữ đúng widget và controller của form.
          builder: (context, setState) => CommandDetailScreen(
            state: CommandDetailState(
              generation: 1,
              workspaceId: command.workspaceId,
              deviceName: 'Lab',
              phase: phase,
              command: command,
              canAcknowledge: true,
            ),
            onAcknowledgeUnknown:
                ({
                  required reason,
                  observedValue,
                  required expectedRevision,
                  required expectedGeneration,
                }) async {
                  expect(reason, 'Checked the device');
                  expect(expectedRevision, command.revision);
                  setState(() => phase = CommandDetailPhase.versionConflict);
                },
          ),
        ),
      ),
    );
      final draft = find.byKey(const ValueKey('ack-unknown-reason'));
      await tester.ensureVisible(draft);
    await tester.enterText(draft, 'Checked the device');
    final submit = find.byKey(const ValueKey('ack-unknown-submit'));
      await tester.ensureVisible(submit);
    await tester.tap(submit);
    await tester.pump();
    expect(phase, CommandDetailPhase.versionConflict);
    expect(
      tester.widget<TextFormField>(draft).controller?.text,
      'Checked the device',
    );
  });
  test(
    'scoped HTTPS sends request headers and blocks stale POST before close',
    () async {
      final response = RecordingResponse(
        200,
        RecordingHeaders({
          'cache-control': ['private, no-store'],
          'content-type': ['application/json; charset=utf-8'],
        }),
        Stream.value(utf8.encode('{}')),
      );
      final request = RecordingRequest(response);
      addTearDown(request.close);
      final staleRequest = RecordingRequest(response);
      final staleClient = RecordingClient(staleRequest)
        ..openGate = Completer<HttpClientRequest>();
      final clients = [RecordingClient(request), staleClient];
      final api = HttpAppAuthApi(
        origin,

        /// Cấp một client test riêng trên mỗi lần gọi, như transport thật.
        createClient: () => clients.removeAt(0),
      );
      const operation = WorkspaceRequest(
        ['commands', _account, 'acknowledge-unknown'],
        body: {'reason': 'checked'},
        expectedRevision: 4,
        idempotencyKey: 'test-ack-key-001',
      );
      await api.requestWorkspace(bearer, _workspace, operation);
      expect(request.headers.value('x-workspace-id'), _workspace);
      expect(request.headers.value('authorization'), 'Bearer $bearer');
      expect(request.headers.value('if-match'), '"4"');
      expect(request.headers.value('idempotency-key'), 'test-ack-key-001');
      expect(request.followRedirects, isFalse);
      expect(request.closeCalls, 1);
      var current = true;
      final outcome = api.requestWorkspace(
        bearer,
        _workspace,
        operation,

        /// Mô phỏng generation đổi sau lúc mở socket và trước khi gửi.
        isCurrent: () => current,
      );
      final rejection = expectLater(
        outcome,
        throwsA(
          isA<WorkspaceFailure>().having(
            (failure) => failure.code,
            'code',
            'CONTEXT_CHANGED',
          ),
        ),
      );
      current = false;
      staleClient.openGate!.complete(staleRequest);
      await rejection;
      expect(staleRequest.closeCalls, 0);
      expect(staleRequest.bytes, isEmpty);
    },
  );

  testWidgets(
    'six widgets follow mobileOrder and keep controls locked without runtime',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 6000);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final detail =
          DashboardReadResult.fromJson(_sixWidgetPayload()) as DashboardDetail;
      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: DashboardScreen(
            state: DashboardViewState(
              generation: 1,
              workspaceId: detail.workspaceId,
              workspaceName: 'Lab',
              dashboardId: detail.id,
              readResult: detail,
              syncPhase: DashboardSyncPhase.partialSync,
            ),
          ),
        ),
      );
      var previous = 0.0;
      for (final tile in detail.widgets) {
        final finder = find.byKey(ValueKey('dashboard-widget-${tile.id}'));
        expect(finder, findsOneWidget);
        final top = tester.getTopLeft(finder).dy;
        expect(top, greaterThan(previous));
        previous = top;
        if (tile.type == DashboardWidgetType.switchControl) {
          expect(
            tester
                .widget<Switch>(
                  find.byKey(ValueKey('switch-control-${tile.id}')),
                )
                .onChanged,
            isNull,
          );
        }
        if (tile.type == DashboardWidgetType.button) {
          expect(
            tester
                .widget<FilledButton>(
                  find.byKey(ValueKey('button-control-${tile.id}')),
                )
                .onPressed,
            isNull,
          );
        }
      }
      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: DashboardScreen(
            state: DashboardViewState(
              generation: 2,
              workspaceId: detail.workspaceId,
              workspaceName: 'Lab',
              dashboardId: detail.id,
              syncPhase: DashboardSyncPhase.partialSync,
              readResult: DashboardReadResult.fromJson({'schemaVersion': 2}),
            ),
          ),
        ),
      );
      expect(
        find.byKey(const ValueKey('dashboard-fallback-readonly')),
        findsOneWidget,
      );
      expect(find.byType(Switch), findsNothing);
    },
  );

  testWidgets(
    'late detail response after back does not populate dashboard or request bindings',
    (tester) async {
      final body = _sixWidgetPayload();
      final detail = DashboardReadResult.fromJson(body) as DashboardDetail;
      final gate = Completer<WorkspaceResponse>();
      final paths = <List<String>>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: WorkspaceDashboardFlow(
            accountId: detail.ownerId,
            workspaceId: detail.workspaceId,
            workspaceName: 'Lab',
            cache: WorkspaceReadCache(),
            onClose: () {},

            /// Giữ GET detail chưa hoàn tất để mô phỏng người dùng quay lại giữa request.
            transport: (_, request) async {
              paths.add(request.path);
              if (request.path.length > 1) return gate.future;
              final item = Map<String, Object?>.of(body)..remove('widgets');
              return _response({
                'items': [item],
                'nextCursor': null,
              });
            },
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(ValueKey('dashboard-item-${detail.id}')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('dashboard-back')));
      gate.complete(
        WorkspaceResponse(
          _response(body).bytes,
          headers: {'etag': '"${detail.revision}"'},
        ),
      );
      await tester.pump();
      expect(
        find.byKey(ValueKey('dashboard-item-${detail.id}')),
        findsOneWidget,
      );
      expect(
        find.byKey(ValueKey('dashboard-widgets-${detail.id}')),
        findsNothing,
      );
      expect(paths, [
        ['dashboards'],
        ['dashboards', detail.id],
      ]);
    },
  );

  test('pinned telemetry rows preserve zero, null, gaps and SERVER_TIME', () {
    final examples = _examples('telemetry', 'TelemetryHistory').toList();
    expect(examples, isNotEmpty);
    final series = <TelemetryHistorySeries>[];
    for (final example in examples) {
      if (example['valid'] == true) {
        series.add(parseTelemetryHistory(example['payload']));
      } else {
        expect(
          () => parseTelemetryHistory(example['payload']),
          throwsFormatException,
          reason: example['name'] as String,
        );
      }
    }
    final rows = series.expand((page) => page.rawItems).toList();
    expect(rows.any((point) => point.value == 0), isTrue);
    expect(
      rows.any(
        (point) =>
            point.value == null && point.quality == TelemetryQuality.nullValue,
      ),
      isTrue,
    );
    expect(
      rows.any((point) => point.timeBasis == TelemetryTimeBasis.server),
      isTrue,
    );
    expect(
      series.expand((page) => page.bucketItems).any((bucket) => bucket.gap),
      isTrue,
    );
    expect(series.any((page) => page.coverageRange == null), isTrue);
  });

  test('pinned commands keep accepted pending, failed read-back and UNKNOWN distinct', () {
    final examples = _examples('command', 'CommandDTO').toList();
    expect(examples, isNotEmpty);
    final commands = <String, CommandDto>{};
    for (final example in examples) {
      final name = example['name'] as String;
      if (example['valid'] == true) {
        commands[name] = parseCommandDto(example['payload']);
      } else {
        expect(
          () => parseCommandDto(example['payload']),
          throwsFormatException,
          reason: name,
        );
      }
    }
    expect(commands['iot-device-accepted-pending']!.isPending, isTrue);
    expect(commands['failed-readback-without-applied-at']!.observedAt, isNull);
    expect(commands['failed-no-readback']!.reported, isNull);
    expect(
      commands['manual-resolution-keeps-unknown']!.outcome,
      CommandOutcome.unknown,
    );
    expect(
      commands['manual-resolution-keeps-unknown']!.manualObservation,
      isNotNull,
    );
    expect(commands['late-proof-keeps-unknown']!.lateEvidence, hasLength(1));
  });

  test('pinned dashboard page requires cursor and enforces owner scope', () {
    for (final example in _examples('dashboard', 'DashboardListEnvelope')) {
      final payload = example['payload'];
      if (example['valid'] == true) {
        final page = parseDashboardList(
          payload,
          workspaceId: _workspace,
          accountId: _account,
        );
        if (page.items.isNotEmpty) {
          expect(
            () => parseDashboardList(
              payload,
              workspaceId: _workspace,
              accountId: _workspace,
            ),
            throwsFormatException,
          );
        }
      } else {
        expect(
          () => parseDashboardList(
            payload,
            workspaceId: _workspace,
            accountId: _account,
          ),
          throwsFormatException,
        );
      }
    }
  });

  test('pinned device detail exposes streams and leaves unsupported live state unknown', () {
    final scenario =
        (_fixture('device-detail')['scenarios'] as List).first as Map;
    final body = (scenario['response'] as Map)['body'] as Map;
    final device = parseDashboardDevice(
      body,
      body['workspaceId'] as String,
      body['id'] as String,
    );
    expect(device.streams['temperature']?.supportsNumericAggregate, isTrue);
    expect(device.latestByStream, isEmpty);
    expect(device.presenceVersion, isNull);
    expect(device.controlBlockReason, isNotNull);
  });

  test(
    'CSV uses export route, complete private bytes and deterministic cleanup',
    () async {
      final csv = _fixture('telemetry')['csv'] as Map;
      final headers = <String, String>{
        for (final entry
            in (csv['responseHeaders'] as Map<String, Object?>).entries)
          entry.key.toLowerCase(): entry.value as String,
        'content-disposition': 'attachment; filename="telemetry-test.csv"',
        'x-content-type-options': 'nosniff',
      };
      final dir = await Directory.systemTemp.createTemp('nexa-contract-test-');
      addTearDown(() => dir.delete(recursive: true));
      final responseBytes = utf8.encode('timestamp,value\r\n');
      final repository = HttpTelemetryRepository(
        /// Kiểm path và query của yêu cầu export trước khi cấp bytes test.
        (workspace, request) async {
          expect(workspace, _workspace);
          expect(request.csv, isTrue);
          expect(request.path.last, 'export');
          expect(request.query['stream'], 'temperature,fan');
          expect(request.query.containsKey('cursor'), isFalse);
          return WorkspaceResponse(responseBytes, headers: headers);
        },
        tempRoot: dir,
      );
      final range = headers['x-export-requested-range']!.split('/');
      final receipt = await repository.downloadCsv(
        TelemetryExportRequest(
          workspaceId: _workspace,
          deviceId: _account,
          streams: ['temperature', 'fan'],
          fromUtc: range.first,
          toUtc: range.last,
          resolution: TelemetryResolution.raw,
        ),
      );
      expect(receipt.rowCount, 3);
      final file = File(receipt.tempFilePath!);
      expect(await file.readAsBytes(), responseBytes);
      await repository.discardCsv(receipt);
      expect(await file.exists(), isFalse);
      expect(
        () => parseCsvHeaders({...headers, 'x-export-row-count': '10001'}),
        throwsFormatException,
      );
      expect(
        () => parseCsvHeaders({
          ...headers,
          'content-disposition': 'attachment; filename="../x.csv"',
        }),
        throwsFormatException,
      );
      expect(
        parseCsvHeaders({
          ...headers,
          'x-export-row-count': '0',
          'x-export-coverage-range': 'none',
        }).rowCount,
        0,
      );
    },
  );

  test('admission replay cannot revert terminal command; 412 keeps current revision', () async {
    final examples = {
      for (final example in _examples('command', 'CommandDTO'))
        example['name']: example['payload'],
    };
    final admitted = parseCommandDto(
      examples['admission-and-identical-replay'],
    );
    var requestCount = 0;
    final repository = HttpCommandRepository(
      /// Mô phỏng thứ tự response terminal đến trước admission replay.
      (scope, request) async {
        expect(scope, admitted.workspaceId);
        requestCount++;
        if (request.expectedRevision != null) {
          expect(request.path.last, 'acknowledge-unknown');
          expect(request.idempotencyKey, 'ack-test-key-00001');
          expect(request.expectedRevision, 3);
          throw const WorkspaceFailure(
            'VERSION_CONFLICT',
            status: 412,
            currentRevision: 4,
          );
        }
        return _response(
          request.body == null
              ? examples['lookup-terminal']
              : examples['admission-and-identical-replay'],
        );
      },
    );
    final terminal = await repository.getCommand(
      admitted.workspaceId,
      admitted.id,
    );
    final replay = await repository.submitSetValue(
      SubmitSetValueRequest(
        workspaceId: admitted.workspaceId,
        deviceId: admitted.deviceId,
        actuatorKey: admitted.actuatorKey,
        value: admitted.requestedValue,
        idempotencyKey: 'submit-test-key-00001',
      ),
    );
    expect(replay, same(terminal));
    await expectLater(
      repository.acknowledgeUnknown(
        AcknowledgeUnknownRequest(
          workspaceId: admitted.workspaceId,
          commandId: admitted.id,
          expectedRevision: 3,
          idempotencyKey: 'ack-test-key-00001',
          reason: 'Checked',
        ),
      ),
      throwsA(
        isA<CommandRepositoryException>()
            .having(
              (error) => error.kind,
              'kind',
              CommandFailureKind.versionConflict,
            )
            .having((error) => error.currentRevision, 'revision', 4),
      ),
    );
    expect(requestCount, 3);
  });

  test(
    'read-only recovery keeps absent intent and never replays mutation',
    () async {
      final store = _MemoryDescriptors();
      final scope = (
        accountId: _account,
        workspaceId: _workspace,
        deviceId: _account,
        actuatorKey: 'fan',
      );
      var now = DateTime.utc(2026, 10);
      var posts = 0;
      var reads = 0;
      final repository = HttpCommandRepository(
        /// Kiểm descriptor đã durable trước khi mô phỏng response thất lạc.
        (_, request) async {
          expect(store.descriptor, isNotNull);
          if (request.body != null) {
            posts++;
            throw const WorkspaceFailure('NETWORK_UNAVAILABLE');
          }
          reads++;
          expect(request.path.last, 'lookup');
          throw const WorkspaceFailure('COMMAND_INTENT_NOT_FOUND', status: 404);
        },
      );
      final tracker = CommandIntentTracker(
        repository,
        store,
        now: () => now,
        digest: (_) async => 'a' * 64,
      );
      await expectLater(
        tracker.submit(scope, false),
        throwsA(isA<CommandRepositoryException>()),
      );
      expect(await tracker.recover(scope), isNull);
      expect(store.descriptor?.submissionUncertain, isTrue);
      expect((posts, reads), (1, 1));
      now = now.add(const Duration(hours: 24));
      expect(await tracker.recover(scope), isNull);
      expect(store.descriptor, isNull);
      expect((posts, reads), (1, 1));
    },
  );

  test('RAM cache uses exact partitions and non-sliding 15-minute TTL', () {
    var time = Duration.zero;
    final cache = WorkspaceReadCache(elapsed: () => time);
    final key = (
      account: _account,
      workspace: _workspace,
      resource: 'resource',
    );
    cache.put(key, 'rest snapshot');
    time = const Duration(minutes: 14, seconds: 59);
    expect(cache.get<String>(key)?.value, 'rest snapshot');
    expect(
      cache.get<String>((
        account: _account,
        workspace: _account,
        resource: 'resource',
      )),
      isNull,
    );
    time = const Duration(minutes: 15);
    expect(cache.get<String>(key), isNull);
    cache.put(key, 'rest snapshot');
    cache.removeScope(_account, _workspace);
    expect(cache.get<String>(key), isNull);
  });
}

/// Lấy dashboard sáu widget đã được review trong 021-A.
Map<String, Object?> _sixWidgetPayload() {
  final examples = _fixture('dashboard')['examples'] as List;
  final item = examples.cast<Map<String, Object?>>().firstWhere(
    /// Giữ fixture chính xác đã pin và không tạo thêm schema widget riêng.
    (entry) => entry['name'] == 'six-widgets-sparse-mobile-order',
  );
  return item['payload'] as Map<String, Object?>;
}

final class _MemoryDescriptors implements PendingCommandStore {
  PendingCommandDescriptor? descriptor;

  /// Trả bản ghi test riêng để chứng minh thứ tự durable-before-send.
  @override
  Future<PendingCommandDescriptor?> read(PendingCommandScope scope) async =>
      descriptor;

  /// Chụp descriptor mà không cần plugin hoặc credential trong test.
  @override
  Future<void> write(
    PendingCommandScope scope,
    PendingCommandDescriptor descriptor,
  ) async {
    this.descriptor = descriptor;
  }

  /// Xóa descriptor đã hết cửa sổ phục hồi.
  @override
  Future<void> delete(PendingCommandScope scope) async {
    descriptor = null;
  }
}
