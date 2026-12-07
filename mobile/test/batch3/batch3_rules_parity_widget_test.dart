import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../lib/features/batch3/data/batch3_capability_gates.dart';
import '../../lib/features/batch3/data/batch3_http_transport.dart';
import '../../lib/features/batch3/presentation/batch3_workspace_hub.dart';
import '../../lib/features/notifications/data/http_notifications_repository.dart';
import '../../lib/features/notifications/presentation/notifications_inbox_controller.dart';
import '../../lib/features/notifications/presentation/push_deep_link_coordinator.dart';
import '../../lib/features/preferences/data/http_preferences_repository.dart';
import '../../lib/features/preferences/presentation/preferences_controller.dart';
import '../../lib/features/push/data/http_push_repository.dart';
import '../../lib/features/push/data/push_installation_store.dart';
import '../../lib/features/push/data/push_models.dart';
import '../../lib/features/push/data/push_platform_adapter.dart';
import '../../lib/features/push/presentation/push_installation_coordinator.dart';
import '../../lib/features/rules_parity/data/http_rule_parity_repository.dart';
import '../../lib/features/rules_parity/data/rule_parity_models.dart';
import '../../lib/features/rules_parity/presentation/rule_parity_controller.dart';
import '../../lib/features/sync/data/ambiguous_intent_tracker.dart';
import '../../lib/features/sync/data/sync_fencing_models.dart';
import '../../lib/features/sync/presentation/resume_sync_coordinator.dart';
import '../../lib/ui/nexa_auth_theme.dart';

final class _NoopPushStore implements PushInstallationStore {
  PushInstallationRecord? _record;
  @override
  Future<void> deleteRecord() async => _record = null;
  @override
  Future<PushInstallationRecord?> readRecord() async => _record;
  @override
  Future<void> writeRecord(PushInstallationRecord record) async =>
      _record = record;
}

final class _NoopIntentStore implements AmbiguousIntentStore {
  List<AmbiguousIntentDescriptor> _items = const [];
  @override
  Future<void> clearAll() async => _items = const [];
  @override
  Future<List<AmbiguousIntentDescriptor>> readAll() async => _items;
  @override
  Future<void> writeAll(List<AmbiguousIntentDescriptor> items) async =>
      _items = items;
}

void main() {
  const accountId = '11111111-1111-4111-8111-111111111111';
  const workspaceId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  const ruleId = '99999999-9999-4999-8999-999999999999';
  const versionId = '88888888-8888-4888-8888-888888888888';

  group('FEAT-TN-044 RuleDraftParityGuard & RuleParityController', () {
    test('enforces schemaVersion 1, CONNECTIVITY direction wire, WAIT/NOTIFY limits, and read-only on unknown schema', () {
      expect(
        RuleDraftParityGuard.isEditableSchemaV1({
          'schemaVersion': 1,
          'trigger': {'type': 'CONNECTIVITY', 'direction': 'ONLINE_TO_OFFLINE'},
          'actions': [
            {'type': 'WAIT', 'durationSeconds': 60},
            {'type': 'NOTIFY', 'message': 'Cảnh báo {{rule.name}}'},
          ],
        }),
        isTrue,
      );

      // Từ chối alias ONLINE thô & unknown schemaVersion=2 (chuyển read-only).
      expect(
        RuleDraftParityGuard.isEditableSchemaV1({
          'schemaVersion': 1,
          'trigger': {'type': 'CONNECTIVITY', 'direction': 'ONLINE'},
          'actions': const [],
        }),
        isFalse,
      );
      expect(
        RuleDraftParityGuard.isEditableSchemaV1({
          'schemaVersion': 2,
          'trigger': {'type': 'MANUAL'},
          'actions': const [],
        }),
        isFalse,
      );
    });

    test('gates unmounted 029/030/035 routes as BLOCKED_DEPENDENCY and handles simulation/RunNow/executions when ready', () async {
      final gatedRepo = HttpRuleParityRepository(
        transport: (_, {isCurrent}) async =>
            throw StateError('MUST_NOT_CALL_NETWORK'),
        capabilities: const Batch3CapabilityRegistry(),
      );
      expect(
        () => gatedRepo.dryRunRule(workspaceId, ruleId, body: const {}),
        throwsA(
          isA<Batch3ApiException>().having(
            (e) => e.code,
            'code',
            'BLOCKED_DEPENDENCY',
          ),
        ),
      );
      expect(
        () => gatedRepo.listRuleExecutions(workspaceId, ruleId),
        throwsA(
          isA<Batch3ApiException>().having(
            (e) => e.code,
            'code',
            'BLOCKED_DEPENDENCY',
          ),
        ),
      );

      // Khi route sẵn sàng: dry-run giữ simulation=true & đánh dấu stale nếu draft bị chỉnh tiếp; RunNow chấp nhận 202 SKIPPED không có executionId.
      final readyRepo = HttpRuleParityRepository(
        capabilities: const Batch3CapabilityRegistry(
          readyCapabilities: {
            Batch3CapabilityId.ruleDryRun,
            Batch3CapabilityId.ruleLifecycle,
            Batch3CapabilityId.ruleExecutions,
          },
        ),
        transport: (request, {isCurrent}) async {
          if (request.pathSegments.last == 'dry-run') {
            return Batch3HttpResponse(
              status: 200,
              headers: const {'cache-control': 'no-store'},
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'schemaVersion': 1,
                    'traceVersion': 1,
                    'simulation': true,
                    'workspaceId': workspaceId,
                    'source': {
                      'kind': 'DRAFT',
                      'ruleId': ruleId,
                      'revision': 4,
                    },
                    'input': {
                      'mode': 'LIVE_SNAPSHOT',
                      'snapshotAt': '2026-12-04T01:00:00Z',
                      'inputHash': 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
                      'sampleCount': 1,
                      'pointRefs': const <Object?>[],
                    },
                    'conditionTrace': {
                      'traceVersion': 1,
                      'evaluationAt': '2026-12-04T01:00:00Z',
                      'rootTruth': 'TRUE',
                      'nodes': const [
                        {
                          'path': '/conditions',
                          'kind': 'AND',
                          'truth': 'TRUE',
                          'reasonCode': 'EMPTY_CONDITIONS_TRUE',
                        },
                      ],
                    },
                    'triggerTrace': const {
                      'type': 'MANUAL',
                      'outcome': 'ELIGIBLE',
                      'reasonCode': 'MANUAL_SIMULATION',
                    },
                    'actionTimeline': const [
                      {
                        'index': 0,
                        'type': 'SET_VALUE',
                        'plannedAt': '2026-12-04T01:00:00Z',
                        'predictedOutcome': 'WOULD_ADMIT',
                        'reasonCode': 'TARGET_ELIGIBLE',
                      },
                    ],
                    'warnings': const <Object?>[],
                    'evaluatedAt': '2026-12-04T01:00:00Z',
                  }),
                ),
              ),
            );
          }
          if (request.pathSegments.last == 'run') {
            return Batch3HttpResponse(
              status: 202,
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'status': 'SKIPPED',
                    'versionId': versionId,
                    'reasonCode': 'COOLDOWN_ACTIVE',
                  }),
                ),
              ),
            );
          }
          return Batch3HttpResponse(
            status: 200,
            bytes: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'items': [
                    {
                      'id': '77777777-7777-4777-8777-777777777777',
                      'workspaceId': workspaceId,
                      'ruleId': ruleId,
                      'ruleVersionId': versionId,
                      'trigger': 'MANUAL',
                      'status': 'CANCELLED_MANUAL_OVERRIDE',
                      'deadline': '2026-12-04T01:15:00Z',
                      'conditionTrace': ['TRUE'],
                      'actionTimeline': [
                        {
                          'stepIndex': 0,
                          'actionType': 'SET_VALUE',
                          'status': 'CANCELLED_MANUAL_OVERRIDE',
                        },
                      ],
                      'createdAt': '2026-12-04T01:00:00Z',
                      'updatedAt': '2026-12-04T01:01:00Z',
                    },
                  ],
                  'nextCursor': null,
                }),
              ),
            ),
          );
        },
      );

      final ctrl = RuleParityController(
        repository: readyRepo,
        accountId: accountId,
        workspaceId: workspaceId,
        intentTracker: AmbiguousIntentTracker(store: _NoopIntentStore()),
      );
      addTearDown(ctrl.dispose);

      await ctrl.executeDryRun(
        ruleId: ruleId,
        body: const {'liveSnapshot': true},
        draftEditGeneration: 1,
      );
      expect(ctrl.lastDryRun?.simulation, isTrue);
      expect(ctrl.isDryRunStaleByEdit, isFalse);
      ctrl.markDraftEditedAfterDryRun();
      expect(ctrl.isDryRunStaleByEdit, isTrue);

      await ctrl.confirmAndRunNow(
        ruleId: ruleId,
        confirmedVersionId: versionId,
      );
      expect(ctrl.lastRunNowAdmission?.status, RuleRunNowStatus.skipped);
      expect(ctrl.lastRunNowAdmission?.executionId, isNull);

      await ctrl.loadExecutions(ruleId);
      expect(ctrl.executions.single.ruleVersionId, versionId);
      expect(
        ctrl
            .executions
            .single
            .actionTimeline
            .single
            .isCancelledByManualOverride,
        isTrue,
      );
    });
  });

  group('Batch3WorkspaceHub UI widget tests', () {
    testWidgets(
      'renders all 4 Batch 3 tabs truthfully with BLOCKED_DEPENDENCY banners and OS DENIED state',
      (tester) async {
        Future<Batch3HttpResponse> blockedTransport(
          Batch3HttpRequest req, {
          bool Function()? isCurrent,
        }) async => throw const Batch3ApiException(code: 'BLOCKED_DEPENDENCY');

        final syncCoord = ResumeSyncCoordinator(
          readCache: ScopedReadOnlyCache(),
        );
        await syncCoord.synchronize(
          accountId: accountId,
          workspaceId: workspaceId,
          sessionGeneration: 1,
          contextGeneration: 1,
          /// Xác nhận workspace của fixture để kiểm tra các tab sau khi đồng bộ.
          verifySessionAndMembership: (_) async => true,
        );
        final prefCtrl = PreferencesController(
          repository: HttpPreferencesRepository(transport: blockedTransport),
          accountId: accountId,
          sessionGeneration: 1,
          initialDisplayTimezone: 'Asia/Ho_Chi_Minh',
          initialPreferencesRevision: 3,
          workspaceId: workspaceId,
          workspaceRole: 'ADMIN',
        );
        final pushCtrl = PushInstallationCoordinator(
          repository: HttpPushRepository(transport: blockedTransport),
          store: _NoopPushStore(),
          platform: const UnavailablePushPlatformAdapter(
            permissionStatus: PushPermissionStatus.denied,
          ),
          accountId: accountId,
          sessionGeneration: 1,
          workspaceId: workspaceId,
          isWorkspaceAdmin: true,
        );
        await pushCtrl.syncOnResume();

        final notifRepo = HttpNotificationsRepository(
          transport: blockedTransport,
        );
        final inboxCtrl = NotificationsInboxController(
          repository: notifRepo,
          accountId: accountId,
          workspaceId: workspaceId,
        );
        final deepLinkCtrl = PushDeepLinkCoordinator(
          repository: notifRepo,
          verifyTargetAccessible: (_, _, _) async {},
          hasActiveMembership: (_) async => true,
          switchWorkspace: (_) async => true,
        );
        final ruleCtrl = RuleParityController(
          repository: HttpRuleParityRepository(transport: blockedTransport),
          accountId: accountId,
          workspaceId: workspaceId,
        );

        addTearDown(() {
          syncCoord.dispose();
          prefCtrl.dispose();
          pushCtrl.dispose();
          inboxCtrl.dispose();
          deepLinkCtrl.dispose();
          ruleCtrl.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: nexaAuthTheme(Brightness.light),
            darkTheme: nexaAuthTheme(Brightness.dark),
            home: Batch3WorkspaceHub(
              workspaceName: 'Phòng Lab A',
              syncCoordinator: syncCoord,
              preferencesController: prefCtrl,
              pushCoordinator: pushCtrl,
              inboxController: inboxCtrl,
              deepLinkCoordinator: deepLinkCtrl,
              ruleParityController: ruleCtrl,
              onClose: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Tab 0: Múi giờ & WS hiển thị banner BLOCKED_DEPENDENCY và preview UTC gốc giữ nguyên.
        expect(
          find.byKey(const ValueKey('pref-profile-blocked-banner')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('pref-preview-label')),
          findsOneWidget,
        );

        // Tab 1: Push hiển thị OS DENIED tách biệt và gate BLOCKED_DEPENDENCY.
        await tester.tap(find.text('Push'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('push-os-denied-note')),
          findsOneWidget,
        );
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('push-pref-blocked')),
          200,
          scrollable: find.byWidgetPredicate(
            (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
          ),
        );
        expect(find.byKey(const ValueKey('push-pref-blocked')), findsOneWidget);

        // Tab 2: Hộp thư & Sự kiện hiển thị BLOCKED_DEPENDENCY.
        await tester.tap(find.text('Hộp thư'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('inbox-notif-blocked')),
          findsOneWidget,
        );
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('inbox-events-blocked')),
          200,
          scrollable: find.byWidgetPredicate(
            (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
          ),
        );
        expect(
          find.byKey(const ValueKey('inbox-events-blocked')),
          findsOneWidget,
        );

        // Tab 3: Rule Parity hiển thị BLOCKED_DEPENDENCY cho 029/030/035.
        await tester.tap(find.text('Rule Parity'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('rule-dryrun-blocked')),
          findsOneWidget,
        );
        await tester.scrollUntilVisible(
          find.byKey(const ValueKey('rule-history-blocked')),
          200,
          scrollable: find.byWidgetPredicate(
            (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
          ),
        );
        expect(
          find.byKey(const ValueKey('rule-history-blocked')),
          findsOneWidget,
        );
      },
    );
  });
}
