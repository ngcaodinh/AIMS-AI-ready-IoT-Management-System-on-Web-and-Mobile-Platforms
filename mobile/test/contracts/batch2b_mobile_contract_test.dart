import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../lib/features/batch3/data/batch3_capability_gates.dart';
import '../../lib/features/batch3/data/batch3_http_transport.dart';
import '../../lib/features/devices/data/device_realtime_client.dart';
import '../../lib/features/rules_parity/data/http_rule_parity_repository.dart';
import '../../lib/features/rules_parity/data/rule_parity_models.dart';

import '../../lib/features/rules_parity/presentation/rule_execution_history_screen.dart';
import '../../lib/features/rules_parity/presentation/rule_parity_controller.dart';

const workspace = '10000000-0000-4000-8000-000000000004';
const rule = '10000000-0000-4000-8000-000000000010';
const execution = '10000000-0000-4000-8000-000000000001';
const version = '10000000-0000-4000-8000-000000000002';

/// Kiểm thử hợp đồng lịch sử và tín hiệu riêng từ fixture do backend phát hành.
void main() {
  final fixture = jsonDecode(
    File('../contracts/fixtures/rule/batch2b-runtime.v1.json')
        .readAsStringSync(),
  ) as Map<String, dynamic>;
  final page = fixture['historyPage'] as Map<String, dynamic>;

  testWidgets('ERROR_DISABLED requires a committed disable before enabling', (
    tester,
  ) async {
    final operations = <String>[];
    final repository = HttpRuleParityRepository(
      capabilities: Batch3CapabilityRegistry.batch2bLab,
      transport: (request, {isCurrent}) async {
        final operation = request.pathSegments.last;
        operations.add(operation);
        final status = switch (operation) {
          'publish' => 'ERROR_DISABLED',
          'disable' => 'DISABLED',
          'enable' => 'ENABLED',
          _ => throw StateError(operation),
        };
        return Batch3HttpResponse(
          status: 200,
          bytes: Uint8List.fromList(
            utf8.encode(
              jsonEncode({
                'id': rule,
                'workspaceId': workspace,
                'ownerId': workspace,
                'name': 'Luật kiểm thử',
                'status': status,
                'publishedVersionId': version,
                'activeVersionId': status == 'ENABLED' ? version : null,
                'nextRunAt': null,
                'revision': operations.length + 1,
                'draftRevision': 1,
                'createdAt': '2026-12-04T02:00:00Z',
                'updatedAt': '2026-12-04T02:00:00Z',
              }),
            ),
          ),
        );
      },
    );
    final controller = RuleParityController(
      repository: repository,
      accountId: workspace,
      workspaceId: workspace,
    );
    addTearDown(controller.dispose);
    await controller.publishRule(
      ruleId: rule,
      ifMatchRevision: 1,
      activate: false,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RuleExecutionHistoryScreen(
            controller: controller,
            displayTimezone: 'UTC',
            sampleRuleId: rule,
          ),
        ),
      ),
    );
    expect(
      find.byKey(const ValueKey('rule-error-disabled-diagnostic')),
      findsOneWidget,
    );
    final toggle = find.byKey(const ValueKey('rule-toggle-enable-btn'));
    await tester.scrollUntilVisible(
      toggle,
      250,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(operations, ['publish', 'disable']);
    expect(
      find.byKey(const ValueKey('rule-error-disabled-diagnostic')),
      findsNothing,
    );
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(operations, ['publish', 'disable', 'enable']);
  });

  test('reads the two provider RunNow receipts without interpreting device success', () {
    final skipped = RuleRunNowAdmissionDto.fromJson({
      'status': 'SKIPPED',
      'reasonCode': 'SKIPPED_BUSY',
    }, requestedVersionId: version);
    final admitted = RuleRunNowAdmissionDto.fromJson({
      'status': 'ADMITTED',
      'versionId': version,
      'executionId': execution,
      'triggerId': 'manual:occurrence-1',
      'correlationId': workspace,
    }, requestedVersionId: version);
    expect(skipped.reasonCode, 'SKIPPED_BUSY');
    expect(admitted.executionId, execution);
    expect(admitted.status, RuleRunNowStatus.admitted);
  });

  test('reads a SKIPPED summary without inventing a deadline or timeline', () {
    final item = RuleExecutionsPageDto.fromJson(
      page,
      workspaceId: workspace,
      ruleId: rule,
    ).items.single;
    expect(item.status, RuleExecutionStatus.skipped);
    expect(item.reason, 'SKIPPED_BUSY');
    expect(item.deadlineUtc, isNull);
    expect(item.startedAtUtc, isNull);
    expect(item.actionTimeline, isEmpty);
  });

  test('pins version and keeps UNKNOWN and manual override on the committed timeline', () {
    final summary = (page['items'] as List).single as Map<String, dynamic>;
    final detail = ExecutionDetailDto.fromHistoryWire({
      ...summary,
      'status': 'NEEDS_ATTENTION',
      'terminalReason': 'COMMAND_OUTCOME_UNKNOWN',
      'ruleVersion': {
        'ruleVersionId': version,
        'policy': {'onFailure': 'CONTINUE'},
      },
      'trigger': {'type': 'MANUAL'},
      'inputSnapshot': {'inputs': <Object?>[]},
      'conditionTrace': {'decision': 'TRUE'},
      'deadline': '2026-12-04T02:15:00+00:00',
      'actionTimeline': [
        {
          'index': 0,
          'stableActionId': 'a' * 64,
          'type': 'SET_VALUE',
          'status': 'NEEDS_ATTENTION',
          'startedAt': '2026-12-04T02:00:00Z',
          'completedAt': '2026-12-04T02:00:08Z',
          'dueAt': null,
          'commandId': '10000000-0000-4000-8000-000000000020',
          'resultCode': 'UNKNOWN',
          'reason': 'COMMAND_OUTCOME_UNKNOWN',
          'lateEvidence': [
            {'evidenceId': execution, 'receivedAt': '2026-12-04T02:00:10Z'},
          ],
        },
        {
          'index': 1,
          'stableActionId': 'b' * 64,
          'type': 'SET_VALUE',
          'status': 'CANCELLED',
          'startedAt': null,
          'completedAt': null,
          'dueAt': null,
          'commandId': null,
          'resultCode': 'CANCELLED_GUARD',
          'reason': 'CANCELLED_MANUAL_OVERRIDE',
          'lateEvidence': <Object?>[],
        },
      ],
    }, workspaceId: workspace);
    expect(detail.ruleVersionId, version);
    expect(detail.failurePolicy, 'CONTINUE');
    expect(detail.deadlineUtc, '2026-12-04T02:15:00Z');
    expect(detail.status, RuleExecutionStatus.needsAttention);
    expect(detail.actionTimeline.first.resultCode, 'UNKNOWN');
    expect(detail.actionTimeline.first.lateEvidence, contains(execution));
    expect(detail.actionTimeline.last.isCancelledByManualOverride, isTrue);
  });

  test(
    'sends a scoped filtered request and preserves the signed opaque cursor',
    () async {
      final captured = <Batch3HttpRequest>[];
      final repository = HttpRuleParityRepository(
        capabilities: Batch3CapabilityRegistry.batch2bLab,
        transport: (request, {isCurrent}) async {
          captured.add(request);
          return Batch3HttpResponse(
            status: 200,
            bytes: Uint8List.fromList(utf8.encode(jsonEncode(page))),
            headers: const {},
          );
        },
      );
      await repository.listRuleExecutions(
        workspace,
        rule,
        cursor: 'opaque+cursor',
        status: RuleExecutionStatus.skipped,
        from: DateTime.parse('2026-12-02T07:00:00+07:00'),
        to: DateTime.utc(2026, 12, 5),
      );
      expect(captured.single.workspaceId, workspace);
      expect(captured.single.pathSegments, ['rules', rule, 'executions']);
      expect(captured.single.queryParameters, {
        'limit': '20',
        'cursor': 'opaque+cursor',
        'status': 'SKIPPED',
        'from': '2026-12-02T00:00:00.000Z',
        'to': '2026-12-05T00:00:00.000Z',
      });
    },
  );

  test(
    'decodes private notification and event identities from committed frames',
    () {
      final frames = {
        for (final frame
            in (fixture['realtime'] as List).cast<Map<String, dynamic>>())
          frame['type']: frame,
      };
      final types = {
        'event.updated': RealtimeResourceType.event,
        'notification.updated': RealtimeResourceType.notification,
        'notification.created': RealtimeResourceType.notification,
        'execution.updated': RealtimeResourceType.execution,
      };
      for (final entry in types.entries) {
        final frame = frames[entry.key]!;
        final message = RealtimeInvalidationMessage.tryParseOther(
          frame,
        ) as RealtimePrivateInvalidationMessage;
        expect(message.resourceType, entry.value);
        expect(message.resourceId, frame['resourceId']);
        expect(message.resourceId, isNot(message.eventId));
        expect(message.revision, frame['revision']);
      }
      final invalid = {
        ...frames['notification.updated']!,
        'resourceId': execution,
      };
      expect(
        () => RealtimeInvalidationMessage.tryParseOther(invalid),
        throwsFormatException,
      );
    },
  );
}
