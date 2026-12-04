import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../lib/features/auth/data/app_auth_api.dart';
import '../../lib/features/auth/data/app_auth_failure.dart';
import '../../lib/features/auth/data/app_session_repository.dart';
import '../../lib/features/auth/presentation/app_auth_application.dart';
import '../../lib/features/auth/presentation/app_auth_coordinator.dart';
import '../contracts/workspace_access_detail_test.dart' as detail;
import '../auth/app_auth_api_test.dart' as wire;
import '../auth/app_session_repository_test.dart' as session;
import '../auth/session_token_store_test.dart' show storageChannel;

const _digestChannel = MethodChannel('dev.nexa.nexa_iot/batch1');
const _empty = {'items': <Object?>[], 'nextCursor': null};
const _name = 'Demo workspace';
const _inputKey = ValueKey('workspace-create-name');
const _createKey = ValueKey('workspace-create');
const _submitKey = ValueKey('workspace-create-submit');

/// Dùng auth stack thật với TLS transport ghi request, không cần thiết bị.
AppAuthCoordinator _coordinator(List<wire.RecordingClient> clients) {
  final api = HttpAppAuthApi(
    wire.origin,
    createClient: wire.RecordingFactory(clients).create,
  );
  final store = session.SessionStoreFake([])..value = session.sessionToken;
  return AppAuthCoordinator(
    repository: AppSessionRepository(
      api: api,
      workspaceApi: api,
      tokenStore: store,
      now: () => session.initialTime,
    ),
  );
}

/// Cấp bootstrap full và picker rỗng tổng hợp từ GET.
List<wire.RecordingClient> _initial() => [
  wire.clientFor(body: wire.profileBody()),
  wire.clientFor(body: _empty),
];

/// Receipt luôn ADMIN; GET detail riêng có thể cho thấy role đã thay đổi.
wire.RecordingClient _created() => wire.clientFor(
  status: 201,
  body: {...detail.detailBody(), 'name': _name, 'role': 'ADMIN'},
);

/// Kiểm UI thật mở form, nhập tên rồi gửi qua auth coordinator hiện hành.
Future<void> _submit(WidgetTester tester) async {
  final create = find.byKey(_createKey);
  await tester.ensureVisible(create);
  await tester.pumpAndSettle();
  await tester.tap(create);
  await tester.pumpAndSettle();
  await tester.enterText(find.byKey(_inputKey), _name);
  final submit = find.byKey(_submitKey);
  await tester.ensureVisible(submit);
  await tester.pumpAndSettle();
  await tester.tap(submit);
  await tester.pumpAndSettle();
}

/// Tập trung vào request global, retry bền và fence phiên của lát demo Android.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Map<String, String> stored;

  /// Chỉ giả lập hai channel native; không coi đây là kiểm chứng KeyStore vật lý.
  setUp(() {
    stored = {};
    messenger.setMockMethodCallHandler(
      storageChannel,

      /// Kiểm descriptor thật được ghi, đọc và xóa riêng theo account.
      (call) async {
        final args = Map<String, Object?>.from(call.arguments as Map);
        final key = args['key']! as String;
        if (call.method == 'read') return stored[key];
        if (call.method == 'write') stored[key] = args['value']! as String;
        if (call.method == 'delete') stored.remove(key);
        return null;
      },
    );
    messenger.setMockMethodCallHandler(
      _digestChannel,

      /// Dùng digest tổng hợp ổn định để phân biệt body của các trường hợp retry.
      (call) async {
        expect(call.method, 'digestCommandBody');
        final bytes = call.arguments as Uint8List;
        final result = Uint8List(32);
        for (var i = 0; i < bytes.length; i++) {
          result[i % 32] ^= bytes[i];
        }
        return result;
      },
    );
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(storageChannel, null);
    messenger.setMockMethodCallHandler(_digestChannel, null);
  });

  /// Kiểm wire và UI: lỗi 503 giữ key, 201 không thay detail hiện hành.
  testWidgets(
    'empty picker retries the same key and selects only after current GETs',
    (tester) async {
      final unavailable = wire.clientFor(
        status: 503,
        body: wire.errorBody('SERVICE_UNAVAILABLE'),
      );
      final created = _created();
      final list = wire.clientFor(
        body: {
          'items': [
            {
              'id': detail.workspaceIdentity,
              'name': _name,
              'status': 'ACTIVE',
              'role': 'USER',
              'revision': 11,
            },
          ],
          'nextCursor': null,
        },
      );
      final current = wire.clientFor(body: detail.detailBody());
      final coordinator = _coordinator([
        ..._initial(),
        unavailable,
        created,
        list,
        current,
      ]);
      await tester.pumpWidget(AppAuthApplication(coordinator: coordinator));
      await tester.pumpAndSettle();
      await _submit(tester);
      expect(coordinator.session.failure?.outcomeUnknown, isTrue);
      expect(coordinator.session.selectedWorkspace, isNull);
      final key = unavailable.request.headers.value('Idempotency-Key');
      expect(key, matches(r'^[A-Za-z0-9_-]{32}$'));
      expect(stored.values.single, contains(key!));
      expect(stored.values.single, isNot(contains(_name)));
      await _submit(tester);

      expect(created.methods, ['POST']);
      expect(created.uris.single.path, '/api/v1/workspaces');
      expect(created.request.headers.value('Idempotency-Key'), key);
      expect(
        created.request.headers.value(HttpHeaders.authorizationHeader),
        'Bearer ${session.sessionToken}',
      );
      expect(created.request.headers.value('X-Workspace-Id'), isNull);
      expect(created.request.headers.value('X-CSRF-Token'), isNull);
      expect(created.request.cookies, isEmpty);
      expect(jsonDecode(utf8.decode(created.request.bytes)), {
        'name': _name,
        'defaultTimezone': 'UTC',
      });
      expect(list.methods, ['GET']);
      expect(
        current.uris.single.path,
        '/api/v1/workspaces/${detail.workspaceIdentity}',
      );
      expect(coordinator.page, AppAuthPage.summary);
      expect(coordinator.session.selectedWorkspace?.role, 'USER');
      expect(stored, isEmpty);
      await tester.pumpWidget(const SizedBox());
    },
  );

  /// Không replay khi resume, không ingest ACK đến sau khi foreground bị khóa.
  test('suspended create cannot select or replay after resume', () async {
    final created = _created();
    final gate = Completer<HttpClientResponse>();
    created.request.closeGate = gate;
    final coordinator = _coordinator([..._initial(), created, ..._initial()]);
    addTearDown(coordinator.close);
    await coordinator.initialize();
    final epoch = coordinator.generation;
    final pending = coordinator.createWorkspace(
      _name,
      '',
      'UTC',
      expectedGeneration: epoch,
    );
    await Future<void>.delayed(Duration.zero);
    expect(created.request.closeCalls, 1);
    coordinator.suspend();
    gate.complete(created.request.response);
    await pending;
    await coordinator.resume();
    expect(coordinator.page, AppAuthPage.workspaces);
    expect(coordinator.session.selectedWorkspace, isNull);
    expect(stored, hasLength(1));
    await coordinator.createWorkspace(
      _name,
      '',
      'UTC',
      expectedGeneration: epoch,
    );
    expect(created.request.closeCalls, 1);
  });

  /// Pending của body khác không được cấp key hay gửi POST mới.
  test('unresolved create blocks a changed payload', () async {
    final unavailable = wire.clientFor(
      status: 503,
      body: wire.errorBody('SERVICE_UNAVAILABLE'),
    );
    final unexpected = _created();
    final coordinator = _coordinator([..._initial(), unavailable, unexpected]);
    addTearDown(coordinator.close);
    await coordinator.initialize();
    await coordinator.createWorkspace(
      _name,
      '',
      'UTC',
      expectedGeneration: coordinator.generation,
    );
    final original = stored.values.single;
    await coordinator.createWorkspace(
      'Different workspace',
      '',
      'UTC',
      expectedGeneration: coordinator.generation,
    );
    expect(unexpected.openCalls, 0);
    expect(stored.values.single, original);
    expect(
      coordinator.session.failure?.kind,
      AppAuthFailureKind.workspaceCreatePending,
    );
  });

  /// Picker chưa hết trang hoặc session limited không cấp capability.
  test('limited session and incomplete empty page cannot create', () async {
    final limited = _coordinator([
      wire.clientFor(
        status: 403,
        body: wire.errorBody('PASSWORD_CHANGE_REQUIRED'),
      ),
    ]);
    final incomplete = _coordinator([
      wire.clientFor(body: wire.profileBody()),
      wire.clientFor(body: {'items': <Object?>[], 'nextCursor': 'opaque-next'}),
    ]);
    for (final coordinator in [limited, incomplete]) {
      addTearDown(coordinator.close);
      await coordinator.initialize();
      expect(coordinator.canCreateWorkspace(coordinator.generation), isFalse);
    }
    expect(stored, isEmpty);
  });

  /// Quota 409 là từ chối chắc chắn, không dùng UI unknown hoặc giả thành thành công.
  test('quota rejection clears only the rejected intent', () async {
    final quota = wire.clientFor(
      status: 409,
      body: wire.errorBody('WORKSPACE_LIMIT_EXCEEDED'),
    );
    final coordinator = _coordinator([..._initial(), quota]);
    addTearDown(coordinator.close);
    await coordinator.initialize();
    await coordinator.createWorkspace(
      _name,
      '',
      'UTC',
      expectedGeneration: coordinator.generation,
    );
    expect(quota.request.closeCalls, 1);
    expect(
      coordinator.session.failure?.kind,
      AppAuthFailureKind.workspaceCreateQuota,
    );
    expect(coordinator.session.selectedWorkspace, isNull);
    expect(stored, isEmpty);
  });

  /// Khi backend thu hồi bearer, app phải xóa phiên và không định tuyến theo receipt.
  test(
    'create revocation returns to login without any workspace selection',
    () async {
      final revoked = wire.clientFor(
        status: 401,
        body: wire.errorBody('SESSION_REVOKED'),
      );
      final coordinator = _coordinator([..._initial(), revoked]);
      addTearDown(coordinator.close);
      await coordinator.initialize();
      await coordinator.createWorkspace(
        _name,
        '',
        'UTC',
        expectedGeneration: coordinator.generation,
      );
      expect(revoked.request.closeCalls, 1);
      expect(coordinator.page, AppAuthPage.login);
      expect(coordinator.session.selectedWorkspace, isNull);
    },
  );
}
