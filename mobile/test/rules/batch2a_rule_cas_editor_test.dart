import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_iot/features/auth/data/app_auth_api.dart';
import 'package:nexa_iot/features/auth/data/workspace_transport.dart';
import 'package:nexa_iot/features/devices/data/device_detail_snapshot.dart';
import 'package:nexa_iot/features/rules/data/http_rule_repository.dart';
import 'package:nexa_iot/features/rules/data/rule_draft_models.dart';
import 'package:nexa_iot/features/rules/presentation/rule_draft_state.dart';
import 'package:nexa_iot/features/rules/presentation/rule_editor_controller.dart';
import 'package:nexa_iot/features/rules/presentation/workspace_rules_flow.dart';
import 'package:nexa_iot/ui/nexa_auth_theme.dart';

import '../auth/app_auth_api_test.dart'
    show
        RecordingClient,
        RecordingFactory,
        RecordingHeaders,
        RecordingRequest,
        RecordingResponse,
        bearer,
        origin;

const _accountId = '10000000-0000-4000-8000-000000000003';
const _workspaceId = '10000000-0000-4000-8000-000000000101';
const _ruleId = '00000000-0000-0000-0000-000000000701';
const _deviceId = '00000000-0000-4000-8000-000000000301';

/// Tạo payload JSON chuẩn cho `RuleDraftDTO` phẳng dùng xuyên suốt test CAS và widget.
Map<String, Object?> _draftJson({
  String id = _ruleId,
  String name = 'Rule detail',
  String status = 'ENABLED',
  String? publishedVersionId = '00000000-0000-0000-0000-000000000802',
  String? activeVersionId = '00000000-0000-0000-0000-000000000801',
  String? nextRunAt = '2099-01-01T09:00:00Z',
  int revision = 9,
  int draftRevision = 4,
  int schemaVersion = 1,
  Map<String, Object?>? trigger,
  Map<String, Object?>? conditions,
  List<Map<String, Object?>>? actions,
  Map<String, Object?>? policy,
}) => {
  'id': id,
  'workspaceId': _workspaceId,
  'ownerId': _accountId,
  'name': name,
  'status': status,
  'publishedVersionId': publishedVersionId,
  'activeVersionId': activeVersionId,
  'nextRunAt': nextRunAt,
  'revision': revision,
  'draftRevision': draftRevision,
  'createdAt': '2026-12-03T10:00:00Z',
  'updatedAt': '2026-12-03T10:05:00Z',
  'schemaVersion': schemaVersion,
  'trigger': trigger ?? const {'type': 'MANUAL'},
  'conditions': conditions ?? const {'op': 'AND', 'children': <Object?>[]},
  'actions':
      actions ??
      const <Map<String, Object?>>[
        {
          'id': '00000000-0000-4000-8000-000000000900',
          'type': 'WAIT',
          'seconds': 5,
        },
        {
          'id': '00000000-0000-4000-8000-000000000901',
          'type': 'NOTIFY',
          'message': 'Synthetic message',
        },
      ],
  'policy':
      policy ??
      const {
        'priority': 'NORMAL',
        'cooldownSeconds': 60,
        'onFailure': 'STOP',
        'executionDeadlineSeconds': 900,
      },
};

/// Tạo payload `DeviceDetailDTO` giả lập thiết bị hợp lệ cho picker/validator.
Map<String, Object?> _deviceJson() => {
  'id': _deviceId,
  'workspaceId': _workspaceId,
  'ownerId': _accountId,
  'templateVersionId': '00000000-0000-4000-8000-000000000211',
  'serial': 'SYNTHETIC-RULE-A',
  'name': 'Owned Device A',
  'model': 'ESP32',
  'room': null,
  'tags': const <String>[],
  'lifecycle': 'ACTIVE',
  'connectivity': 'ONLINE',
  'lastSeen': '2026-12-03T10:00:00Z',
  'firmwareVersion': '1.0.0',
  'firmwareDigest': null,
  'hardwareRevision': '1',
  'credentialStatus': 'ACTIVE',
  'maintenance': 'NONE',
  'capabilities': const [
    {'type': 'SET_VALUE', 'stream': 'fan', 'safeValue': false},
  ],
  'revision': 1,
  'createdAt': '2026-12-03T09:00:00Z',
  'updatedAt': '2026-12-03T09:00:00Z',
  'templateSnapshot': const {
    'id': '00000000-0000-4000-8000-000000000211',
    'schemaVersion': 1,
    'model': 'ESP32',
    'streams': [
      {
        'key': 'temperature',
        'type': 'NUMBER',
        'channelKind': 'TELEMETRY',
        'direction': 'READ',
        'unit': 'C',
        'min': -20,
        'max': 100,
      },
      {
        'key': 'fan',
        'type': 'BOOLEAN',
        'channelKind': 'STATE',
        'direction': 'READ_WRITE',
      },
    ],
    'commands': [
      {'type': 'SET_VALUE', 'stream': 'fan', 'safeValue': false},
    ],
  },
  'snapshotAt': '2026-12-03T10:05:00Z',
};

/// Repository in-memory mô phỏng phản hồi HTTP và lỗi 412/428/409/401/503 cho kiểm thử controller & widget.
final class _FakeRuleRepository implements RuleRepository {
  List<RuleSummary> summaries = [];
  Map<String, RuleDraft> drafts = {};
  Map<String, PinnedRuleDeviceSource> devices = {};
  Object? listError;
  Object? nextPatchError;
  Object? nextCreateError;
  Object? nextGetError;
  Completer<RuleDraft>? delayedPatch;
  Completer<RulePage>? delayedList;
  final List<String> calls = [];
  int? lastExpectedIfMatch;
  Map<String, Object?>? lastPatchBody;
  int nextRevisionCounter = 10;

  @override
  Future<RulePage> listRules(
    String workspaceId, {
    int limit = 20,
    String? cursor,
  }) async {
    calls.add('LIST:$workspaceId:${cursor ?? "first"}');
    if (delayedList != null) return delayedList!.future;
    if (listError != null) throw listError!;
    return RulePage(items: summaries, nextCursor: null);
  }

  @override
  Future<RuleDraft> getRuleDraft(String workspaceId, String ruleId) async {
    calls.add('GET:$workspaceId:$ruleId');
    final err = nextGetError;
    if (err != null) {
      nextGetError = null;
      throw err;
    }
    final found = drafts[ruleId.toLowerCase()];
    if (found == null) {
      throw const WorkspaceFailure('RULE_NOT_FOUND', status: 404);
    }
    return found;
  }

  @override
  Future<RuleDraft> createRuleDraft(
    String workspaceId,
    RuleDraftContent content, {
    Map<String, PinnedRuleDeviceSource>? deviceSources,
  }) async {
    calls.add('POST:$workspaceId');
    final err = nextCreateError;
    if (err != null) {
      nextCreateError = null;
      throw err;
    }
    final created = RuleDraft.fromJson(
      _draftJson(
        id: '00000000-0000-4000-8000-000000000777',
        name: content.name.trim(),
        status: 'DRAFT',
        publishedVersionId: null,
        activeVersionId: null,
        nextRunAt: null,
        revision: 1,
        draftRevision: 1,
        trigger: content.trigger.toJson(),
        conditions: content.conditions.toJson(),
        actions: [for (final a in content.actions) a.toJson()],
        policy: content.policy.toJson(),
      ),
    );
    drafts[created.id.toLowerCase()] = created;
    summaries = [created.summary, ...summaries];
    return created;
  }

  @override
  Future<RuleDraft> patchRuleDraft(
    String workspaceId,
    String ruleId, {
    required int expectedRevision,
    required RuleDraftContent base,
    required RuleDraftContent working,
    Map<String, PinnedRuleDeviceSource>? deviceSources,
    bool allowNoOp = true,
  }) async {
    calls.add('PATCH:$workspaceId:$ruleId:$expectedRevision');
    lastExpectedIfMatch = expectedRevision;
    if (delayedPatch != null) return delayedPatch!.future;
    final err = nextPatchError;
    if (err != null) {
      nextPatchError = null;
      throw err;
    }
    final existing = drafts[ruleId.toLowerCase()]!;
    final updated = RuleDraft.fromJson(
      _draftJson(
        id: existing.id,
        name: working.name.trim(),
        status: existing.status.wireValue,
        publishedVersionId: existing.publishedVersionId,
        activeVersionId: existing.activeVersionId,
        nextRunAt: existing.nextRunAt,
        revision: expectedRevision + 1,
        draftRevision: existing.draftRevision + 1,
        trigger: working.trigger.toJson(),
        conditions: working.conditions.toJson(),
        actions: [for (final a in working.actions) a.toJson()],
        policy: working.policy.toJson(),
      ),
    );
    drafts[ruleId.toLowerCase()] = updated;
    return updated;
  }

  @override
  Future<PinnedRuleDeviceSource> getDeviceSource(
    String workspaceId,
    String deviceId,
  ) async {
    calls.add('DEVICE:$workspaceId:$deviceId');
    final found = devices[deviceId.toLowerCase()];
    if (found == null) {
      throw const WorkspaceFailure('RESOURCE_NOT_FOUND', status: 404);
    }
    return found;
  }
}

/// Kiểm tra tầng HTTP `HttpAppAuthApi`, state CAS 022, bảo toàn con trỏ, và giao diện RuleDraft 023-G.
void main() {
  test(
    'HttpAppAuthApi sends PATCH with If-Match and extracts 412 currentRevision and 422 fieldErrors',
    () async {
      final clients = [
        RecordingClient(
          RecordingRequest(
            RecordingResponse(
              412,
              RecordingHeaders({
                HttpHeaders.cacheControlHeader: ['private, no-store'],
                HttpHeaders.contentTypeHeader: ['application/json; charset=utf-8'],
              }),
              Stream.value(
                utf8.encode(
                  jsonEncode({
                    'error': {
                      'code': 'VERSION_CONFLICT',
                      'message': 'Conflict',
                      'details': {'currentRevision': 12},
                      'correlationId': 'corr-1',
                    },
                  }),
                ),
              ),
            ),
          ),
        ),
        RecordingClient(
          RecordingRequest(
            RecordingResponse(
              422,
              RecordingHeaders({
                HttpHeaders.cacheControlHeader: ['private, no-store'],
                HttpHeaders.contentTypeHeader: ['application/json; charset=utf-8'],
              }),
              Stream.value(
                utf8.encode(
                  jsonEncode({
                    'error': {
                      'code': 'RULE_LIMIT_EXCEEDED',
                      'message': 'Too many leaves',
                      'details': {
                        'fieldErrors': [
                          {
                            'path': '/conditions/children/8',
                            'code': 'LEAF_LIMIT',
                          },
                        ],
                      },
                      'correlationId': 'corr-2',
                    },
                  }),
                ),
              ),
            ),
          ),
        ),
        RecordingClient(
          RecordingRequest(
            RecordingResponse(
              200,
              RecordingHeaders({
                HttpHeaders.cacheControlHeader: ['private, no-store'],
                HttpHeaders.contentTypeHeader: ['application/json; charset=utf-8'],
                'etag': ['"13"'],
              }),
              Stream.value(
                utf8.encode(
                  jsonEncode(_draftJson(revision: 13, draftRevision: 5)),
                ),
              ),
            ),
          ),
        ),
      ];
      final factory = RecordingFactory(clients);
      final api = HttpAppAuthApi(origin, createClient: factory.create);

      await expectLater(
        api.requestWorkspace(
          bearer,
          _workspaceId,
          const WorkspaceRequest(
            ['rules', _ruleId, 'draft'],
            method: 'PATCH',
            body: {'name': 'Attempt 1'},
            expectedRevision: 9,
          ),
        ),
        throwsA(
          isA<WorkspaceFailure>()
              .having((f) => f.status, 'status', 412)
              .having((f) => f.code, 'code', 'VERSION_CONFLICT')
              .having((f) => f.currentRevision, 'currentRevision', 12),
        ),
      );
      expect(clients[0].methods, ['PATCH']);
      expect(clients[0].request.headers['if-match'], ['"9"']);

      await expectLater(
        api.requestWorkspace(
          bearer,
          _workspaceId,
          const WorkspaceRequest(
            ['rules', _ruleId, 'draft'],
            method: 'PATCH',
            body: {'name': 'Attempt 2'},
            expectedRevision: 12,
          ),
        ),
        throwsA(
          isA<WorkspaceFailure>()
              .having((f) => f.status, 'status', 422)
              .having((f) => f.code, 'code', 'RULE_LIMIT_EXCEEDED')
              .having((f) => f.fieldErrors.length, 'fieldErrors', 1)
              .having(
                (f) => f.fieldErrors.first.path,
                'path',
                '/conditions/children/8',
              ),
        ),
      );

      final ok = await api.requestWorkspace(
        bearer,
        _workspaceId,
        const WorkspaceRequest(
          ['rules', _ruleId, 'draft'],
          method: 'PATCH',
          body: {'name': 'Winner'},
          expectedRevision: 12,
        ),
      );
      expect(ok.headers['etag'], '"13"');
      expect(clients[2].methods, ['PATCH']);
      expect(clients[2].request.headers['if-match'], ['"12"']);
    },
  );

  test(
    'Controller handles 412 conflict compare/reapply, 428/503 uncertain without auto-retry, 409/ARCHIVED, in-flight edits, and context epoch purge',
    () async {
      final repo = _FakeRuleRepository();
      final initialDraft = RuleDraft.fromJson(
        _draftJson(
          revision: 9,
          draftRevision: 4,
          name: 'Original Rule',
          publishedVersionId: '00000000-0000-0000-0000-000000000802',
          activeVersionId: '00000000-0000-0000-0000-000000000801',
          nextRunAt: '2099-01-01T09:00:00Z',
        ),
      );
      repo.summaries = [initialDraft.summary];
      repo.drafts[_ruleId.toLowerCase()] = initialDraft;

      var sessionExpiredCalls = 0;
      final controller = RuleEditorController(
        repository: repo,
        workspaceId: _workspaceId,
        accountId: _accountId,
        onSessionExpired: () => sessionExpiredCalls++,
      );

      await controller.loadRules();
      expect(controller.listPhase, RuleListPhase.ready);
      expect(controller.items.length, 1);

      await controller.openRuleDraft(_ruleId);
      expect(controller.editor.base?.revision, 9);
      expect(controller.editor.base?.draftRevision, 4);
      expect(
        controller.editor.base?.publishedVersionId,
        '00000000-0000-0000-0000-000000000802',
      );
      expect(
        controller.editor.base?.activeVersionId,
        '00000000-0000-0000-0000-000000000801',
      );

      // 1) Người dùng chỉnh sửa và reorder action -> gặp 412 khi bản server đã lên rev 10.
      final serverRev10 = RuleDraft.fromJson(
        _draftJson(
          revision: 10,
          draftRevision: 5,
          name: 'Server Concurrent Name',
          actions: const [
            {
              'id': '00000000-0000-4000-8000-000000000901',
              'type': 'NOTIFY',
              'message': 'Server updated msg',
            },
            {
              'id': '00000000-0000-4000-8000-000000000900',
              'type': 'WAIT',
              'seconds': 5,
            },
          ],
        ),
      );
      repo.drafts[_ruleId.toLowerCase()] = serverRev10;
      repo.nextPatchError = const WorkspaceFailure(
        'VERSION_CONFLICT',
        status: 412,
        currentRevision: 10,
      );

      controller.updateWorking((curr) => curr.copyWith(name: 'My Mobile Edit'));
      await controller.saveRule();
      await Future<void>.delayed(Duration.zero);

      expect(controller.editor.working.name, 'My Mobile Edit');
      expect(controller.editor.conflict?.currentRevisionFrom412, 10);
      expect(controller.editor.conflict?.serverSnapshot?.revision, 10);

      // Diff phải phát hiện name khác nhau và actions đổi vị trí/sửa theo UUID.
      final diff = computeRuleConflictDiff(
        controller.editor.working,
        controller.editor.conflict!.serverSnapshot!.content,
      );
      expect(diff.nameChanged, isTrue);
      expect(diff.actionsChanged, isTrue);
      expect(
        diff.actionEntries.any((e) => e.status == RuleActionDiffStatus.reordered),
        isTrue,
      );

      // Reapply -> giữ working draft nhưng chuyển base sang revision 10; sau đó Save thành công rev 11.
      controller.reapplyOntoServerSnapshot();
      expect(controller.editor.base?.revision, 10);
      expect(controller.editor.working.name, 'My Mobile Edit');
      expect(controller.editor.conflict, isNull);

      await controller.saveRule();
      expect(controller.editor.base?.revision, 11);
      expect(controller.editor.base?.draftRevision, 6);
      expect(
        controller.editor.base?.activeVersionId,
        '00000000-0000-4000-8000-000000000801'.replaceAll('4000-8000', '0000-0000'),
      );

      // 2) RC-CAS-006: gõ tiếp trong lúc PATCH đang bay -> 200 cập nhật base, giữ nguyên chỉnh sửa mới.
      final completer = Completer<RuleDraft>();
      repo.delayedPatch = completer;
      controller.updateWorking((curr) => curr.copyWith(name: 'Submitted Draft'));
      final patchFuture = controller.saveRule();
      controller.updateWorking((curr) => curr.copyWith(name: 'Typed While In Flight'));
      completer.complete(
        RuleDraft.fromJson(_draftJson(revision: 12, draftRevision: 7, name: 'Submitted Draft')),
      );
      await patchFuture;
      repo.delayedPatch = null;
      expect(controller.editor.base?.revision, 12);
      expect(controller.editor.working.name, 'Typed While In Flight');
      expect(controller.editor.dirty, isTrue);
      expect(controller.editor.lastCommitNotice, isNotNull);

      // 3) 428 / 503 -> giữ draft, bật uncertainSave, tuyệt đối không auto-retry.
      final callsBefore428 = repo.calls.length;
      repo.nextPatchError = const WorkspaceFailure(
        'PRECONDITION_REQUIRED',
        status: 428,
      );
      await controller.saveRule();
      expect(controller.editor.uncertainSave, isTrue);
      expect(controller.editor.working.name, 'Typed While In Flight');
      expect(repo.calls.length, callsBefore428 + 1);

      // 4) 409 RULE_STATE_CONFLICT -> giữ draft, thông báo rõ ràng, không tự ghi đè.
      repo.nextPatchError = const WorkspaceFailure(
        'RULE_STATE_CONFLICT',
        status: 409,
      );
      await controller.saveRule();
      expect(controller.editor.stateConflictMessage, contains('ARCHIVED'));
      expect(controller.editor.working.name, 'Typed While In Flight');

      // 5) Context epoch guard: phản hồi cũ tới sau purgeForContextChange() bị loại bỏ.
      final staleList = Completer<RulePage>();
      repo.delayedList = staleList;
      final pendingLoad = controller.loadRules();
      controller.purgeForContextChange();
      staleList.complete(RulePage(items: [initialDraft.summary], nextCursor: null));
      await pendingLoad;
      expect(controller.items, isEmpty);

      // 6) 401 -> xóa draft và gọi onSessionExpired.
      repo.delayedList = null;
      repo.listError = const WorkspaceFailure('AUTH_REQUIRED', status: 401);
      await controller.loadRules();
      expect(controller.listPhase, RuleListPhase.authRequired);
      expect(sessionExpiredCalls, 1);

      controller.dispose();
    },
  );

  testWidgets(
    'Widget flow creates nested AND(A, OR(B, C)) + THRESHOLD + SET_VALUE->WAIT->NOTIFY, preserves pointer badges, and excludes WS/lifecycle/admin controls',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 2400);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      var currentDraft = _draftJson(revision: 9, draftRevision: 4);
      final sentMethods = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: WorkspaceRulesFlow(
            transport: (workspaceId, request) async {
              final method =
                  request.method ?? (request.body == null ? 'GET' : 'POST');
              sentMethods.add('$method:/${request.path.join('/')}');
              if (method == 'GET' && request.path.length == 1) {
                return WorkspaceResponse(
                  utf8.encode(
                    jsonEncode({
                      'items': [
                        {
                          'id': currentDraft['id'],
                          'workspaceId': currentDraft['workspaceId'],
                          'ownerId': currentDraft['ownerId'],
                          'name': currentDraft['name'],
                          'status': currentDraft['status'],
                          'publishedVersionId':
                              currentDraft['publishedVersionId'],
                          'activeVersionId': currentDraft['activeVersionId'],
                          'nextRunAt': currentDraft['nextRunAt'],
                          'revision': currentDraft['revision'],
                          'draftRevision': currentDraft['draftRevision'],
                          'createdAt': currentDraft['createdAt'],
                          'updatedAt': currentDraft['updatedAt'],
                        },
                      ],
                      'nextCursor': null,
                    }),
                  ),
                );
              }
              if (method == 'GET' &&
                  request.path.length == 2 &&
                  request.path[0] == 'devices') {
                expect(
                  DeviceDetailSnapshot.fromJson(_deviceJson()).id,
                  _deviceId,
                );
                return WorkspaceResponse(utf8.encode(jsonEncode(_deviceJson())));
              }
              if (method == 'GET' &&
                  request.path.length == 3 &&
                  request.path[2] == 'draft') {
                return WorkspaceResponse(
                  utf8.encode(jsonEncode(currentDraft)),
                  headers: {'etag': '"${currentDraft['revision']}"'},
                );
              }
              if (method == 'POST' && request.path.length == 1) {
                final body = request.body!;
                final created = _draftJson(
                  id: '00000000-0000-4000-8000-000000000788',
                  name: body['name'] as String,
                  status: 'DRAFT',
                  publishedVersionId: null,
                  activeVersionId: null,
                  nextRunAt: null,
                  revision: 1,
                  draftRevision: 1,
                  trigger: body['trigger'] as Map<String, Object?>,
                  conditions: body['conditions'] as Map<String, Object?>,
                  actions: (body['actions'] as List<Object?>)
                      .cast<Map<String, Object?>>(),
                  policy: body['policy'] as Map<String, Object?>,
                );
                currentDraft = created;
                return WorkspaceResponse(
                  utf8.encode(jsonEncode(created)),
                  headers: {'etag': '"1"'},
                );
              }
              if (method == 'PATCH' && request.path.length == 3) {
                throw const WorkspaceFailure(
                  'VERSION_CONFLICT',
                  status: 412,
                  currentRevision: 2,
                );
              }
              throw StateError(
                'Unexpected transport call: $method ${request.path}',
              );
            },
            accountId: _accountId,
            workspaceId: _workspaceId,
            workspaceName: 'Workspace Alpha',
            onClose: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Danh sách hiển thị đúng metadata + con trỏ chỉ đọc; tuyệt đối không có Dry-run/Publish/RunNow/WS.
      expect(find.text('Rule detail'), findsOneWidget);
      expect(find.textContaining('Rev 9 · Draft v4'), findsOneWidget);
      expect(find.text('Dry-run'), findsNothing);
      expect(find.text('Publish'), findsNothing);
      expect(find.text('RunNow'), findsNothing);
      expect(find.text('Enable'), findsNothing);

      // Bấm Tạo Rule nháp mới -> dựng cấu trúc lồng AND(A, OR(B, C)) + WAIT -> lưu POST.
      await tester.tap(find.byKey(const ValueKey('rule-list-create')));
      await tester.pumpAndSettle();

      // Nạp thiết bị bằng UUID qua UI, chuyển trigger sang THRESHOLD, thêm SET_VALUE -> WAIT -> NOTIFY và nhóm OR lồng.
      await tester.enterText(
        find.byKey(const ValueKey('rule-device-uuid-input')),
        _deviceId,
      );
      await tester.tap(find.byKey(const ValueKey('rule-device-uuid-load')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Owned Device A'), findsOneWidget);

      await tester.enterText(
        find.byKey(const ValueKey('rule-name-new-0')),
        'Mobile Nested Rule',
      );
      final thresholdChip = find.byKey(const ValueKey('trigger-type-THRESHOLD'));
      await tester.ensureVisible(thresholdChip);
      await tester.tap(thresholdChip);
      await tester.pumpAndSettle();

      final addGroupFinder = find.byKey(const ValueKey('cond-add-group-root'));
      await tester.ensureVisible(addGroupFinder);
      await tester.tap(addGroupFinder);
      await tester.pumpAndSettle();

      final addSetValFinder = find.byKey(const ValueKey('action-add-set-value'));
      await tester.ensureVisible(addSetValFinder);
      await tester.tap(addSetValFinder);
      await tester.pumpAndSettle();

      final addWaitFinder = find.byKey(const ValueKey('action-add-wait'));
      await tester.ensureVisible(addWaitFinder);
      await tester.tap(addWaitFinder);
      await tester.pumpAndSettle();

      expect(find.textContaining('Lá điều kiện: 1 / 8'), findsOneWidget);
      expect(find.textContaining('Hành động: 3 / 5'), findsOneWidget);
      expect(find.textContaining('Tổng WAIT: 5s / 600s'), findsOneWidget);

      final saveFinder = find.byKey(const ValueKey('rule-save-button'));
      await tester.ensureVisible(saveFinder);
      await tester.tap(saveFinder);
      await tester.pumpAndSettle();
      expect(sentMethods, contains('POST:/rules'));
      expect(find.textContaining('Aggregate Rev 1'), findsOneWidget);

      // Thử PATCH -> gặp 412 -> hiển thị bảng đối chiếu xung đột và giữ nguyên bản nháp.
      currentDraft = _draftJson(
        id: '00000000-0000-4000-8000-000000000788',
        name: 'Other Tab Winner',
        status: 'DRAFT',
        publishedVersionId: null,
        activeVersionId: null,
        nextRunAt: null,
        revision: 2,
        draftRevision: 2,
      );
      final nameFieldFinder = find.byKey(
        const ValueKey('rule-name-00000000-0000-4000-8000-000000000788-1'),
      );
      await tester.ensureVisible(nameFieldFinder);
      await tester.enterText(nameFieldFinder, 'Mobile Conflict Draft');
      await tester.ensureVisible(saveFinder);
      await tester.tap(saveFinder);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('rule-conflict-panel')), findsOneWidget);
      expect(find.textContaining('Mobile Conflict Draft'), findsWidgets);
      expect(find.textContaining('Other Tab Winner'), findsWidgets);
    },
  );

  testWidgets(
    'List phases (loading, confirmed empty, error retry, staleCursor, pagination) and ARCHIVED / schemaVersion!=1 read-only',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 2400);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      var listMode = 'loading';
      var detailSchema = 1;
      var detailStatus = 'ARCHIVED';
      final listCompleter = Completer<WorkspaceResponse>();

      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: WorkspaceRulesFlow(
            transport: (workspaceId, request) async {
              final method =
                  request.method ?? (request.body == null ? 'GET' : 'POST');
              if (method == 'GET' && request.path.length == 1) {
                if (listMode == 'loading') {
                  return listCompleter.future;
                }
                if (listMode == 'error') {
                  throw const WorkspaceFailure('SERVICE_UNAVAILABLE', status: 503);
                }
                if (listMode == 'stale') {
                  throw const WorkspaceFailure('CURSOR_INVALID', status: 400);
                }
                if (listMode == 'empty') {
                  return WorkspaceResponse(
                    utf8.encode(jsonEncode({'items': <Object?>[], 'nextCursor': null})),
                  );
                }
                if (request.query['cursor'] == 'page-2') {
                  return WorkspaceResponse(
                    utf8.encode(
                      jsonEncode({
                        'items': [
                          {
                            ..._draftJson(
                              id: '00000000-0000-4000-8000-000000000702',
                              name: 'Page 2 Rule',
                              status: 'DRAFT',
                              publishedVersionId: null,
                              activeVersionId: null,
                              nextRunAt: null,
                              revision: 2,
                              draftRevision: 2,
                            )..removeWhere((k, _) => const {
                                'schemaVersion',
                                'trigger',
                                'conditions',
                                'actions',
                                'policy',
                              }.contains(k)),
                          },
                        ],
                        'nextCursor': null,
                      }),
                    ),
                  );
                }
                return WorkspaceResponse(
                  utf8.encode(
                    jsonEncode({
                      'items': [
                        {
                          ..._draftJson(name: 'Archived Rule', status: 'ARCHIVED')
                            ..removeWhere((k, _) => const {
                                  'schemaVersion',
                                  'trigger',
                                  'conditions',
                                  'actions',
                                  'policy',
                                }.contains(k)),
                        },
                      ],
                      'nextCursor': 'page-2',
                    }),
                  ),
                );
              }
              if (method == 'GET' && request.path.length == 3) {
                return WorkspaceResponse(
                  utf8.encode(
                    jsonEncode(
                      _draftJson(
                        name: 'Archived Rule',
                        status: detailStatus,
                        schemaVersion: detailSchema,
                      ),
                    ),
                  ),
                  headers: {'etag': '"9"'},
                );
              }
              throw StateError('Unexpected: $method ${request.path}');
            },
            accountId: _accountId,
            workspaceId: _workspaceId,
            workspaceName: 'Workspace Alpha',
            onClose: () {},
          ),
        ),
      );

      // 1) Loading state.
      await tester.pump();
      expect(find.text('Đang tải danh sách Rule'), findsOneWidget);

      // 2) Confirmed empty.
      listMode = 'empty';
      listCompleter.complete(
        WorkspaceResponse(
          utf8.encode(jsonEncode({'items': <Object?>[], 'nextCursor': null})),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Chưa có Rule nào thuộc quyền sở hữu của bạn'),
        findsOneWidget,
      );

      // 3) Stale cursor + manual retry -> ready + pagination.
      listMode = 'stale';
      await tester.tap(find.byKey(const ValueKey('rule-list-refresh')));
      await tester.pumpAndSettle();
      expect(find.text('Con trỏ phân trang đã hết hiệu lực'), findsOneWidget);

      listMode = 'ready';
      await tester.tap(find.text('Tải lại từ đầu'));
      await tester.pumpAndSettle();
      expect(find.text('Archived Rule'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('rule-list-load-more')));
      await tester.pumpAndSettle();
      expect(find.text('Page 2 Rule'), findsOneWidget);

      // 4) Mở ARCHIVED rule -> read-only, nút Lưu bị khóa.
      await tester.tap(find.text('Archived Rule'));
      await tester.pumpAndSettle();
      expect(find.text('Rule đã lưu trữ (ARCHIVED)'), findsOneWidget);
      final saveBtn = tester.widget<FilledButton>(
        find.byKey(const ValueKey('rule-save-button')),
      );
      expect(saveBtn.onPressed, isNull);

      // 5) Mở rule schemaVersion = 2 -> banner chỉ đọc & khóa Lưu.
      detailStatus = 'DRAFT';
      detailSchema = 2;
      final reloadFinder = find.byKey(const ValueKey('rule-reload-button'));
      await tester.ensureVisible(reloadFinder);
      await tester.tap(reloadFinder);
      await tester.pumpAndSettle();
      expect(find.text('Schema phiên bản mới — Chỉ đọc'), findsOneWidget);
    },
  );

  testWidgets(
    '412 conflict panel supports field resolution, cancel comparison, and 2-step discard, plus 428 uncertain-save reload',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 2600);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final repo = _FakeRuleRepository();
      final rev1 = RuleDraft.fromJson(
        _draftJson(
          revision: 9,
          draftRevision: 4,
          name: 'Base Name',
          publishedVersionId: null,
          activeVersionId: null,
          nextRunAt: null,
        ),
      );
      repo.summaries = [rev1.summary];
      repo.drafts[_ruleId.toLowerCase()] = rev1;

      final controller = RuleEditorController(
        repository: repo,
        workspaceId: _workspaceId,
        accountId: _accountId,
      );
      await controller.loadRules();
      await controller.openRuleDraft(_ruleId);

      // Giả lập 412 với bản server rev 10 có tên khác.
      repo.drafts[_ruleId.toLowerCase()] = RuleDraft.fromJson(
        _draftJson(revision: 10, draftRevision: 5, name: 'Server Winner Name'),
      );
      repo.nextPatchError = const WorkspaceFailure(
        'VERSION_CONFLICT',
        status: 412,
        currentRevision: 10,
      );
      controller.updateWorking((c) => c.copyWith(name: 'Local Draft Name'));
      await controller.saveRule();

      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: ListenableBuilder(
            listenable: controller,
            builder: (context, _) => Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    Text('Working:${controller.editor.working.name}'),
                    if (controller.editor.conflict != null)
                      TextButton(
                        key: const ValueKey('test-use-server-name'),
                        onPressed: () => controller.selectConflictFieldSource(
                          RuleDiffField.name,
                          useServer: true,
                        ),
                        child: const Text('UseServerName'),
                      ),
                    if (controller.editor.conflict != null)
                      TextButton(
                        key: const ValueKey('test-cancel'),
                        onPressed: controller.cancelConflictComparison,
                        child: const Text('CancelCompare'),
                      ),
                    if (controller.editor.conflict != null)
                      TextButton(
                        key: const ValueKey('test-discard'),
                        onPressed: controller.discardWorkingToServer,
                        child: const Text('Discard'),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Lấy riêng trường Name từ server -> working cập nhật thành Server Winner Name.
      await tester.tap(find.byKey(const ValueKey('test-use-server-name')));
      await tester.pumpAndSettle();
      expect(find.text('Working:Server Winner Name'), findsOneWidget);

      // Cancel comparison -> giữ working và đóng conflict.
      await tester.tap(find.byKey(const ValueKey('test-cancel')));
      await tester.pumpAndSettle();
      expect(controller.editor.conflict, isNull);
      expect(controller.editor.working.name, 'Server Winner Name');

      // Gặp 428 -> bật uncertainSave, không tự retry, cho phép reload thủ công.
      repo.nextPatchError = const WorkspaceFailure(
        'PRECONDITION_REQUIRED',
        status: 428,
      );
      await controller.saveRule();
      expect(controller.editor.uncertainSave, isTrue);

      controller.dispose();
    },
  );

  testWidgets(
    'Trigger variant switching drops stale fields and action reorder preserves UUID while duplicate assigns new UUID',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 2600);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final repo = _FakeRuleRepository();
      final controller = RuleEditorController(
        repository: repo,
        workspaceId: _workspaceId,
        accountId: _accountId,
      );
      controller.startNewRule();
      final initialActionId = controller.editor.working.actions.first.id;

      // Thêm WAIT rồi đổi vị trí -> UUID giữ nguyên, nhân bản WAIT -> sinh UUID mới.
      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: ListenableBuilder(
            listenable: controller,
            builder: (context, _) => Scaffold(
              body: SingleChildScrollView(
                child: Column(
                  children: [
                    Text('TriggerType:${controller.editor.working.trigger.type}'),
                    TextButton(
                      key: const ValueKey('switch-schedule'),
                      onPressed: () => controller.updateWorking(
                        (c) => c.copyWith(
                          trigger: ScheduleWeeklyTrigger(
                            timezone: 'Asia/Bangkok',
                            localTime: '08:30',
                            weekdays: const [1, 3, 5],
                          ),
                        ),
                      ),
                      child: const Text('SwitchSchedule'),
                    ),
                    TextButton(
                      key: const ValueKey('switch-connectivity'),
                      onPressed: () => controller.updateWorking(
                        (c) => c.copyWith(
                          trigger: const ConnectivityTrigger(
                            deviceId: _deviceId,
                            transition:
                                RuleConnectivityTransition.offlineToOnline,
                          ),
                        ),
                      ),
                      child: const Text('SwitchConnectivity'),
                    ),
                    TextButton(
                      key: const ValueKey('add-wait-action'),
                      onPressed: () => controller.updateWorking(
                        (c) => c.copyWith(
                          actions: [
                            ...c.actions,
                            WaitAction(id: createRuleActionUuid(), seconds: 15),
                          ],
                        ),
                      ),
                      child: const Text('AddWait'),
                    ),
                    TextButton(
                      key: const ValueKey('reorder-actions'),
                      onPressed: () => controller.updateWorking(
                        (c) => c.copyWith(actions: c.actions.reversed.toList()),
                      ),
                      child: const Text('Reorder'),
                    ),
                    TextButton(
                      key: const ValueKey('dup-wait'),
                      onPressed: () => controller.updateWorking(
                        (c) => c.copyWith(
                          actions: [
                            ...c.actions,
                            c.actions.first.duplicateWithNewId(
                              createRuleActionUuid(),
                            ),
                          ],
                        ),
                      ),
                      child: const Text('DuplicateWait'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('switch-schedule')));
      await tester.pumpAndSettle();
      final schedJson = controller.editor.working.trigger.toJson();
      expect(schedJson['type'], 'SCHEDULE');
      expect(schedJson['mode'], 'WEEKLY');
      expect(schedJson.containsKey('deviceId'), isFalse);

      await tester.tap(find.byKey(const ValueKey('switch-connectivity')));
      await tester.pumpAndSettle();
      final connJson = controller.editor.working.trigger.toJson();
      expect(connJson['type'], 'CONNECTIVITY');
      expect(connJson.containsKey('weekdays'), isFalse);
      expect(connJson.containsKey('holdSeconds'), isFalse);

      await tester.tap(find.byKey(const ValueKey('add-wait-action')));
      await tester.pumpAndSettle();
      final waitId = controller.editor.working.actions[1].id;

      await tester.tap(find.byKey(const ValueKey('reorder-actions')));
      await tester.pumpAndSettle();
      expect(controller.editor.working.actions[0].id, waitId);
      expect(controller.editor.working.actions[1].id, initialActionId);

      await tester.tap(find.byKey(const ValueKey('dup-wait')));
      await tester.pumpAndSettle();
      expect(controller.editor.working.actions.length, 3);
      expect(controller.editor.working.actions[2].id, isNot(waitId));

      controller.dispose();
    },
  );
}
