import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_iot/features/audit/data/audit_log_models.dart';
import 'package:nexa_iot/features/audit/data/http_audit_repository.dart';
import 'package:nexa_iot/features/audit/presentation/admin_audit_section.dart';
import 'package:nexa_iot/features/audit/presentation/audit_log_controller.dart';
import 'package:nexa_iot/features/auth/data/workspace_transport.dart';
import 'package:nexa_iot/features/batch3/data/batch3_capability_gates.dart';
import 'package:nexa_iot/features/batch3/data/batch3_http_transport.dart';
import 'package:nexa_iot/features/devices/data/device_detail_snapshot.dart';
import 'package:nexa_iot/features/devices/data/device_realtime_client.dart';
import 'package:nexa_iot/features/devices/presentation/device_detail_screen.dart';
import 'package:nexa_iot/features/devices/presentation/device_detail_state.dart';
import 'package:nexa_iot/features/rules/data/rule_draft_models.dart';
import 'package:nexa_iot/features/rules/presentation/workspace_rules_flow.dart';
import 'package:nexa_iot/features/rules_parity/data/http_rule_parity_repository.dart';
import 'package:nexa_iot/features/rules_parity/data/rule_parity_models.dart';
import 'package:nexa_iot/features/rules_parity/presentation/rule_parity_controller.dart';
import 'package:nexa_iot/features/sync/data/ambiguous_intent_tracker.dart';
import 'package:nexa_iot/ui/nexa_auth_theme.dart';

const _acctId = '00000000-0000-4000-8000-000000000011';
const _wsId = '00000000-0000-4000-8000-000000000101';
const _otherWsId = '00000000-0000-4000-8000-000000000199';
const _ruleId = '00000000-0000-4000-8000-000000000701';
const _verId1 = '00000000-0000-4000-8000-000000000810';
const _devId = '00000000-0000-4000-8000-000000000301';
const _tplVerId = '00000000-0000-4000-8000-000000000401';
const _corrId = '00000000-0000-4000-8000-000000000999';

final class _MemoryIntentStore implements AmbiguousIntentStore {
  final List<AmbiguousIntentDescriptor> _items = [];

  @override
  Future<void> clearAll() async => _items.clear();

  @override
  Future<List<AmbiguousIntentDescriptor>> readAll() async =>
      List<AmbiguousIntentDescriptor>.unmodifiable(_items);

  @override
  Future<void> writeAll(List<AmbiguousIntentDescriptor> items) async {
    _items
      ..clear()
      ..addAll(items);
  }
}

Map<String, Object?> _deviceJson({
  String lifecycle = 'ACTIVE',
  String connectivity = 'ONLINE',
  String credentialStatus = 'ACTIVE',
}) => {
  'id': _devId,
  'workspaceId': _wsId,
  'ownerId': _acctId,
  'templateVersionId': _tplVerId,
  'serial': 'NX-SER-22',
  'name': 'Sensor 301',
  'model': 'NX-TH1',
  'room': 'Lab',
  'tags': const <String>[],
  'lifecycle': lifecycle,
  'connectivity': connectivity,
  'lastSeen': '2026-12-06T10:00:15Z',
  'firmwareVersion': '1.0.0',
  'firmwareDigest': 'a' * 64,
  'hardwareRevision': 'rev-1',
  'credentialStatus': credentialStatus,
  'maintenance': 'NONE',
  'capabilities': const [
    {'type': 'SET_VALUE', 'stream': 'relay', 'safeValue': false},
  ],
  'revision': 2,
  'createdAt': '2026-12-06T09:00:00Z',
  'updatedAt': '2026-12-06T10:00:00Z',
  'snapshotAt': '2026-12-06T10:00:20Z',
  'templateSnapshot': {
    'id': _tplVerId,
    'schemaVersion': 1,
    'model': 'NX-TH1',
    'streams': const [
      {
        'key': 'temperature',
        'type': 'NUMBER',
        'channelKind': 'TELEMETRY',
        'direction': 'READ',
        'unit': '°C',
        'min': -20,
        'max': 100,
      },
      {
        'key': 'relay',
        'type': 'BOOLEAN',
        'channelKind': 'STATE',
        'direction': 'READ_WRITE',
        'unit': null,
      },
    ],
    'commands': const [
      {'type': 'SET_VALUE', 'stream': 'relay', 'safeValue': false},
    ],
  },
};

Map<String, Object?> _ruleSummaryJson({
  String status = 'DRAFT',
  String? publishedVersionId,
  String? activeVersionId,
  int revision = 1,
  int draftRevision = 1,
}) => {
  'id': _ruleId,
  'workspaceId': _wsId,
  'ownerId': _acctId,
  'name': 'Rule 2A',
  'status': status,
  'publishedVersionId': publishedVersionId,
  'activeVersionId': activeVersionId,
  'nextRunAt': null,
  'revision': revision,
  'draftRevision': draftRevision,
  'createdAt': '2026-12-06T09:00:00Z',
  'updatedAt': '2026-12-06T10:00:00Z',
};

Map<String, Object?> _ruleDraftJson({
  String status = 'DRAFT',
  String? publishedVersionId,
  String? activeVersionId,
  int revision = 1,
  int draftRevision = 1,
}) => {
  ..._ruleSummaryJson(
    status: status,
    publishedVersionId: publishedVersionId,
    activeVersionId: activeVersionId,
    revision: revision,
    draftRevision: draftRevision,
  ),
  'schemaVersion': 1,
  'trigger': const {'type': 'MANUAL'},
  'conditions': const {
    'op': 'AND',
    'children': [
      {
        'type': 'VALUE',
        'deviceId': _devId,
        'stream': 'temperature',
        'operator': 'GT',
        'value': 30,
      },
    ],
  },
  'actions': const [
    {
      'id': '00000000-0000-4000-8000-000000000901',
      'type': 'WAIT',
      'seconds': 5,
    },
  ],
  'policy': const {
    'priority': 'NORMAL',
    'cooldownSeconds': 60,
    'onFailure': 'STOP',
    'executionDeadlineSeconds': 900,
  },
};

void main() {
  test('029 Dry-run contract decodes official dry-run.v1.json success fixtures and validates request XOR/limits', () {
    final fixtureFile = File('../contracts/fixtures/rule/dry-run.v1.json');
    expect(fixtureFile.existsSync(), isTrue);
    final fixture =
        jsonDecode(fixtureFile.readAsStringSync()) as Map<String, Object?>;
    final cases = (fixture['success'] as List<Object?>)
        .cast<Map<String, Object?>>();
    expect(cases.length, greaterThanOrEqualTo(2));

    for (final item in cases) {
      final response = item['response'] as Map<String, Object?>;
      final parsed = DryRunResultDto.fromJson(response['body']);
      expect(parsed.simulation, isTrue);
      expect(parsed.schemaVersion, 1);
      expect(parsed.traceVersion, 1);
      expect(parsed.workspaceId, _wsId);
      expect(parsed.ruleId, _ruleId);
      expect(parsed.conditionTrace.nodes, isNotEmpty);
    }

    // Từ chối simulation=false và WAIT+WOULD_WAIT thiếu waitUntil.
    final firstBody = Map<String, Object?>.from(
      ((cases.first['response'] as Map<String, Object?>)['body']
          as Map<String, Object?>),
    );
    expect(
      () => DryRunResultDto.fromJson({...firstBody, 'simulation': false}),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => DryRunActionStepDto.fromJson(const {
        'index': 0,
        'type': 'WAIT',
        'plannedAt': '2026-01-01T00:00:00Z',
        'predictedOutcome': 'WOULD_WAIT',
        'reasonCode': 'SIMULATED_WAIT',
      }),
      throwsA(isA<FormatException>()),
    );

    // Request XOR & monotonic receivedAt validation.
    final validReq = buildDryRunRequestBody(
      versionId: _verId1,
      samples: const [
        DryRunSampleInput(
          deviceId: _devId,
          stream: 'temperature',
          receivedAtUtc: '2026-01-01T00:00:00Z',
          observedAtUtc: '2026-01-01T00:00:00Z',
          quality: DryRunSampleQuality.good,
          timeBasis: DryRunSampleTimeBasis.device,
          value: 32,
        ),
      ],
    );
    expect(validReq['versionId'], _verId1);
    expect(
      () => buildDryRunRequestBody(
        versionId: _verId1,
        samples: const [
          DryRunSampleInput(
            deviceId: _devId,
            stream: 'temperature',
            receivedAtUtc: '2026-01-01T00:00:05Z',
            observedAtUtc: '2026-01-01T00:00:05Z',
            quality: DryRunSampleQuality.good,
            timeBasis: DryRunSampleTimeBasis.device,
            value: 32,
          ),
          DryRunSampleInput(
            deviceId: _devId,
            stream: 'temperature',
            receivedAtUtc: '2026-01-01T00:00:00Z',
            observedAtUtc: '2026-01-01T00:00:00Z',
            quality: DryRunSampleQuality.good,
            timeBasis: DryRunSampleTimeBasis.device,
            value: 30,
          ),
        ],
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('030 Publish inactive (activate=false) works with rulePublish gate alone while activate=true/enable/RunNow stay BLOCKED_DEPENDENCY', () async {
    final sentRequests = <Batch3HttpRequest>[];
    final repo = HttpRuleParityRepository(
      capabilities: const Batch3CapabilityRegistry(
        readyCapabilities: {Batch3CapabilityId.rulePublish},
      ),
      transport: (req, {isCurrent}) async {
        sentRequests.add(req);
        return Batch3HttpResponse(
          status: 200,
          headers: const {'etag': '"2"', 'cache-control': 'no-store'},
          bytes: Uint8List.fromList(
            utf8.encode(
              jsonEncode(
                _ruleSummaryJson(
                  status: 'DISABLED',
                  publishedVersionId: _verId1,
                  activeVersionId: null,
                  revision: 2,
                  draftRevision: 1,
                ),
              ),
            ),
          ),
        );
      },
    );
    final ctrl = RuleParityController(
      repository: repo,
      accountId: _acctId,
      workspaceId: _wsId,
      intentTracker: AmbiguousIntentTracker(store: _MemoryIntentStore()),
    );
    addTearDown(ctrl.dispose);

    // Inactive publish succeeds with If-Match + {activate: false}.
    final published = await ctrl.publishRule(
      ruleId: _ruleId,
      ifMatchRevision: 1,
      activate: false,
    );
    expect(published, isNotNull);
    expect(published!.status, RuleStatus.disabled);
    expect(published.publishedVersionId, _verId1);
    expect(published.activeVersionId, isNull);
    expect(published.revision, 2);
    expect(sentRequests.single.ifMatchRevision, 1);
    expect(sentRequests.single.body, const {'activate': false});

    // activate=true, enable, archive, RunNow remain gated by ruleLifecycle.
    final activeAttempt = await ctrl.publishRule(
      ruleId: _ruleId,
      ifMatchRevision: 2,
      activate: true,
    );
    expect(activeAttempt, isNull);
    expect(sentRequests.length, 1);
    expect(ctrl.lifecycleMessage, contains('028/031'));

    await ctrl.setRuleEnabled(
      ruleId: _ruleId,
      enable: true,
      ifMatchRevision: 2,
    );
    await ctrl.confirmAndRunNow(ruleId: _ruleId, confirmedVersionId: _verId1);
    expect(sentRequests.length, 1);
  });

  test('023/030 WS RULE config.updated enforces strict refetch frame, monotonic revision dedup, and workspace isolation', () {
    final ctrl = RuleParityController(
      repository: HttpRuleParityRepository(
        transport: (_, {isCurrent}) async =>
            throw const Batch3ApiException(code: 'BLOCKED_DEPENDENCY'),
      ),
      accountId: _acctId,
      workspaceId: _wsId,
    );
    addTearDown(ctrl.dispose);

    final valid = RuleRealtimeInvalidationFrame.fromJson({
      'eventId': '11111111-1111-4111-8111-111111111111',
      'type': 'config.updated',
      'workspaceId': _wsId,
      'resourceId': _ruleId,
      'revision': 2,
      'occurredAt': '2026-12-06T10:00:00Z',
      'data': const {'resourceType': 'RULE', 'changeKind': 'UPDATED'},
    });
    expect(ctrl.acceptRealtimeInvalidation(valid), isTrue);
    expect(ctrl.pendingRefetchRevision, 2);
    // Trùng eventId -> từ chối.
    expect(ctrl.acceptRealtimeInvalidation(valid), isFalse);
    // Revision cũ hoặc bằng -> từ chối.
    expect(
      ctrl.acceptRealtimeInvalidation(
        RuleRealtimeInvalidationFrame.fromJson({
          'eventId': '22222222-2222-4222-8222-222222222222',
          'type': 'config.updated',
          'workspaceId': _wsId,
          'resourceId': _ruleId,
          'revision': 2,
          'occurredAt': '2026-12-06T10:00:01Z',
          'data': const {'resourceType': 'RULE', 'changeKind': 'UPDATED'},
        }),
      ),
      isFalse,
    );
    // Khác workspace -> từ chối.
    expect(
      ctrl.acceptRealtimeInvalidation(
        RuleRealtimeInvalidationFrame.fromJson({
          'eventId': '33333333-3333-4333-8333-333333333333',
          'type': 'config.updated',
          'workspaceId': _otherWsId,
          'resourceId': _ruleId,
          'revision': 3,
          'occurredAt': '2026-12-06T10:00:02Z',
          'data': const {'resourceType': 'RULE', 'changeKind': 'UPDATED'},
        }),
      ),
      isFalse,
    );
    // Rò lifecycle field trong frame -> FormatException.
    expect(
      () => RuleRealtimeInvalidationFrame.fromJson({
        'eventId': '44444444-4444-4444-8444-444444444444',
        'type': 'config.updated',
        'workspaceId': _wsId,
        'resourceId': _ruleId,
        'revision': 3,
        'occurredAt': '2026-12-06T10:00:03Z',
        'data': const {
          'resourceType': 'RULE',
          'changeKind': 'UPDATED',
          'status': 'ENABLED',
        },
      }),
      throwsA(isA<FormatException>()),
    );
  });

  testWidgets(
    '040 Scoped Admin Audit GET /api/v1/audit-logs accepts verified-batch3-rule-http-v1, rejects foreign workspace, and hides from non-Admin',
    (tester) async {
      final calls = <Batch3HttpRequest>[];
      final repo = HttpAuditRepository(
        capabilities: const Batch3CapabilityRegistry(),
        transport: (req, {isCurrent}) async {
          calls.add(req);
          return Batch3HttpResponse(
            status: 200,
            headers: const {
              'cache-control': 'no-store',
              'x-audit-coverage': 'verified-batch3-rule-http-v1',
            },
            bytes: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'items': [
                    {
                      'schemaVersion': 1,
                      'id': '55555555-5555-4555-8555-555555555555',
                      'workspaceId': _wsId,
                      'actorType': 'USER',
                      'actorId': _acctId,
                      'action': 'RULE_DRAFT_CREATED',
                      'resourceType': 'RULE',
                      'resourceId': _ruleId,
                      'phase': 'MUTATION',
                      'result': 'COMMITTED',
                      'reasonCode': 'RULE_DRAFT_CREATED',
                      'revisionBefore': null,
                      'revisionAfter': 1,
                      'changes': const [
                        {'field': 'name'},
                        {'field': 'trigger'},
                      ],
                      'links': const <Object?>[],
                      'occurredAt': '2026-12-06T10:00:00Z',
                      'createdAt': '2026-12-06T10:00:00Z',
                      'correlationId': _corrId,
                      'entryPoint': 'POST /api/v1/rules',
                    },
                  ],
                  'nextCursor': null,
                }),
              ),
            ),
          );
        },
      );

      // Chặn cross-workspace audit event.
      expect(
        () => AuditLogPageDto.fromJson(
          {
            'items': [
              {
                'schemaVersion': 1,
                'id': '55555555-5555-4555-8555-555555555555',
                'workspaceId': _otherWsId,
                'actorType': 'USER',
                'actorId': _acctId,
                'action': 'RULE_PUBLISHED',
                'resourceType': 'RULE',
                'resourceId': _ruleId,
                'phase': 'MUTATION',
                'result': 'COMMITTED',
                'reasonCode': 'RULE_PUBLISHED',
                'revisionBefore': 1,
                'revisionAfter': 2,
                'changes': const [
                  {'field': 'publishedVersionId'},
                ],
                'links': const <Object?>[],
                'occurredAt': '2026-12-06T10:00:00Z',
                'createdAt': '2026-12-06T10:00:00Z',
                'correlationId': _corrId,
                'entryPoint': 'POST /api/v1/rules/{id}/publish',
              },
            ],
            'nextCursor': null,
          },
          expectedWorkspaceId: _wsId,
          coverageHeader: 'verified-batch3-rule-http-v1',
        ),
        throwsA(isA<FormatException>()),
      );

      // Admin UI renders audit logs + correlation filter + coverage header.
      final adminCtrl = AuditLogController(
        repository: repo,
        accountId: _acctId,
        workspaceId: _wsId,
        isWorkspaceAdmin: true,
      );
      addTearDown(adminCtrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: Scaffold(
            body: SingleChildScrollView(
              child: AdminAuditSection(
                controller: adminCtrl,
                displayTimezone: 'Asia/Ho_Chi_Minh',
              ),
            ),
          ),
        ),
      );
      await tester.enterText(
        find.byKey(const ValueKey('admin-audit-correlation-input')),
        _corrId,
      );
      await tester.tap(find.byKey(const ValueKey('admin-audit-load-btn')));
      await tester.pumpAndSettle();

      expect(calls.single.queryParameters['correlationId'], _corrId);
      expect(
        find.byKey(const ValueKey('admin-audit-coverage')),
        findsOneWidget,
      );
      expect(find.textContaining('RULE_DRAFT_CREATED'), findsOneWidget);
      expect(find.textContaining(_corrId), findsWidgets);

      // Non-admin stays denied and sends zero HTTP requests.
      final memberCtrl = AuditLogController(
        repository: repo,
        accountId: _acctId,
        workspaceId: _wsId,
        isWorkspaceAdmin: false,
      );
      addTearDown(memberCtrl.dispose);
      await memberCtrl.loadAuditLogs();
      expect(calls.length, 1);
      expect(memberCtrl.items, isEmpty);

      // NOTIFICATION_READ từ backend dùng jsonb_strip_nulls nên lược bỏ revisionBefore/revisionAfter.
      final strippedPage = AuditLogPageDto.fromJson(
        {
          'items': [
            {
              'schemaVersion': 1,
              'id': '77777777-7777-4777-8777-777777777777',
              'workspaceId': _wsId,
              'actorType': 'USER',
              'actorId': _acctId,
              'action': 'NOTIFICATION_READ',
              'resourceType': 'NOTIFICATION',
              'resourceId': '88888888-8888-4888-8888-888888888888',
              'phase': 'MUTATION',
              'result': 'COMMITTED',
              'reasonCode': 'SELF_NOTIFICATION_READ',
              'changes': const <Object?>[],
              'links': const <Object?>[],
              'occurredAt': '2026-12-06T10:01:00Z',
              'createdAt': '2026-12-06T10:01:00Z',
              'correlationId': _corrId,
              'entryPoint': 'POST /api/v1/notifications/{id}/read',
            },
          ],
          'nextCursor': null,
        },
        expectedWorkspaceId: _wsId,
        coverageHeader: 'verified-batch3-http-v1',
      );
      expect(strippedPage.items.single.action, 'NOTIFICATION_READ');
      expect(strippedPage.items.single.revisionBefore, isNull);
      expect(strippedPage.items.single.revisionAfter, isNull);
    },
  );

  testWidgets(
    'WorkspaceRulesFlow integrates Admin serial lookup, inactive publish sync, and dirty-edit-preserving WS invalidation',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(900, 1800);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final wsController = StreamController<Object?>.broadcast();
      addTearDown(wsController.close);
      var currentDraft = _ruleDraftJson(revision: 1, draftRevision: 1);

      final parityCtrl = RuleParityController(
        repository: HttpRuleParityRepository(
          capabilities: const Batch3CapabilityRegistry(
            readyCapabilities: {Batch3CapabilityId.rulePublish},
          ),
          transport: (req, {isCurrent}) async {
            currentDraft = _ruleDraftJson(
              status: 'DISABLED',
              publishedVersionId: _verId1,
              activeVersionId: null,
              revision: 2,
              draftRevision: 1,
            );
            return Batch3HttpResponse(
              status: 200,
              headers: const {'etag': '"2"'},
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode(
                    _ruleSummaryJson(
                      status: 'DISABLED',
                      publishedVersionId: _verId1,
                      activeVersionId: null,
                      revision: 2,
                      draftRevision: 1,
                    ),
                  ),
                ),
              ),
            );
          },
        ),
        accountId: _acctId,
        workspaceId: _wsId,
      );
      addTearDown(parityCtrl.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: WorkspaceRulesFlow(
            accountId: _acctId,
            workspaceId: _wsId,
            workspaceName: 'Lab 2A',
            isWorkspaceAdmin: true,
            parityController: parityCtrl,
            ruleRealtimeStream: wsController.stream,
            onClose: () {},
            transport: (ws, req) async {
              final joined = req.path.join('/');
              if (joined == 'rules') {
                return WorkspaceResponse(
                  utf8.encode(
                    jsonEncode({
                      'items': [
                        _ruleSummaryJson(
                          revision: currentDraft['revision'] as int,
                          draftRevision: currentDraft['draftRevision'] as int,
                          status: currentDraft['status'] as String,
                          publishedVersionId:
                              currentDraft['publishedVersionId'] as String?,
                        ),
                      ],
                      'nextCursor': null,
                    }),
                  ),
                );
              }
              if (joined == 'rules/$_ruleId/draft') {
                return WorkspaceResponse(
                  utf8.encode(jsonEncode(currentDraft)),
                  headers: {'etag': '"${currentDraft['revision']}"'},
                );
              }
              if (joined == 'devices' && req.query['serial'] == 'NX-SER-22') {
                return WorkspaceResponse(
                  utf8.encode(
                    jsonEncode({
                      'items': [_deviceJson()],
                      'nextCursor': null,
                    }),
                  ),
                );
              }
              if (joined == 'devices/$_devId') {
                return WorkspaceResponse(
                  utf8.encode(jsonEncode(_deviceJson())),
                );
              }
              throw const WorkspaceFailure('NOT_FOUND', status: 404);
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Rule 2A'));
      await tester.pumpAndSettle();

      // Admin tra cứu serial thiết bị thành công vào catalog.
      await tester.enterText(
        find.byKey(const ValueKey('rule-device-serial-input')),
        'NX-SER-22',
      );
      await tester.tap(find.byKey(const ValueKey('rule-device-serial-load')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Sensor 301'), findsWidgets);

      // Mở bảng Kiểm thử & Vòng đời -> thấy gate 029/lifecycle blocked và bấm Xuất bản bất hoạt thành công.
      await tester.ensureVisible(
        find.byKey(const ValueKey('rule-open-parity-panel')),
      );
      await tester.tap(find.byKey(const ValueKey('rule-open-parity-panel')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('rule-dryrun-blocked')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('rule-lifecycle-blocked')),
        findsOneWidget,
      );

      final publishBtn = find.byKey(
        const ValueKey('rule-publish-inactive-btn'),
      );
      await tester.scrollUntilVisible(
        publishBtn,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(publishBtn);
      await tester.tap(publishBtn);
      await tester.pumpAndSettle();
      expect(find.textContaining('DISABLED'), findsWidgets);
      expect(find.textContaining(_verId1), findsWidgets);

      // Quay lại trình soạn thảo, sửa tên bản nháp -> giữ nguyên dirty khi WS báo rev 3.
      await tester.tap(find.byKey(const ValueKey('rule-parity-back')));
      await tester.pumpAndSettle();
      expect(find.text('Aggregate Rev 2'), findsOneWidget);

      final nameField = find.byKey(const ValueKey('rule-name-$_ruleId-2'));
      await tester.ensureVisible(nameField);
      await tester.enterText(nameField, 'Edited Local Draft');
      await tester.pumpAndSettle();

      wsController.add({
        'eventId': '66666666-6666-4666-8666-666666666666',
        'type': 'config.updated',
        'workspaceId': _wsId,
        'resourceId': _ruleId,
        'revision': 3,
        'occurredAt': '2026-12-06T10:05:00Z',
        'data': const {'resourceType': 'RULE', 'changeKind': 'UPDATED'},
      });
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('rule-ws-invalidation-banner')),
        findsOneWidget,
      );
      expect(find.text('Edited Local Draft'), findsOneWidget);
    },
  );

  testWidgets(
    '039 DeviceDetailScreen keeps suspended/archived controls disabled and distinguishes REVOCATION_PENDING vs REVOKED',
    (tester) async {
      final suspendedSnap = DeviceDetailSnapshot.fromJson(
        _deviceJson(
          lifecycle: 'SUSPENDED',
          credentialStatus: 'REVOCATION_PENDING',
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: DeviceDetailScreen(
            state: DeviceDetailState(
              contextGeneration: 1,
              phase: DeviceDetailPhase.ready,
              workspaceId: _wsId,
              deviceId: _devId,
              detail: suspendedSnap,
              realtimePhase: RealtimeConnectionPhase.authenticated,
            ),
            workspaceName: 'Lab 2A',
            workspaceRoleLabel: 'Member',
            workspaceOperational: true,
            switchableWorkspaces: const [],
            onBack: () {},
            onRefresh: () async {},
            onReconnectRealtime: () async {},
            onSwitchWorkspace: (_) async {},
            onChangeWorkspace: () async {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('device-suspended-banner')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('device-revocation-pending-banner')),
        findsOneWidget,
      );
      expect(
        find.textContaining('chưa hoàn tất thu hồi toàn phần'),
        findsOneWidget,
      );
      final relayBtn = tester.widget<FilledButton>(
        find.byKey(const ValueKey('device-control-relay')),
      );
      expect(relayBtn.onPressed, isNull);

      final archivedSnap = DeviceDetailSnapshot.fromJson(
        _deviceJson(lifecycle: 'ARCHIVED', credentialStatus: 'REVOKED'),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: nexaAuthTheme(Brightness.light),
          home: DeviceDetailScreen(
            state: DeviceDetailState(
              contextGeneration: 2,
              phase: DeviceDetailPhase.ready,
              workspaceId: _wsId,
              deviceId: _devId,
              detail: archivedSnap,
              realtimePhase: RealtimeConnectionPhase.authenticated,
            ),
            workspaceName: 'Lab 2A',
            workspaceRoleLabel: 'Member',
            workspaceOperational: true,
            switchableWorkspaces: const [],
            onBack: () {},
            onRefresh: () async {},
            onReconnectRealtime: () async {},
            onSwitchWorkspace: (_) async {},
            onChangeWorkspace: () async {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const ValueKey('device-archived-banner')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('device-revoked-banner')),
        findsOneWidget,
      );
    },
  );
}
