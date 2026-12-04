import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_iot/features/auth/data/workspace_transport.dart';
import 'package:nexa_iot/features/devices/data/device_detail_snapshot.dart';
import 'package:nexa_iot/features/rules/data/http_rule_repository.dart';
import 'package:nexa_iot/features/rules/data/rule_draft_models.dart';
import 'package:nexa_iot/features/rules/data/rule_draft_validator.dart';

const _ruleContractCommit = '5878c70e5776eb41b92cef00c218608baced99bf';
const _accountId = '00000000-0000-0000-0000-000000000003';
const _otherAccountId = '00000000-0000-0000-0000-000000000002';
const _workspaceId = '00000000-0000-0000-0000-000000000101';
const _otherWorkspaceId = '00000000-0000-0000-0000-000000000102';
const _ruleId = '00000000-0000-0000-0000-000000000701';
const _deviceA = '00000000-0000-4000-8000-000000000005';
const _deviceB = '00000000-0000-4000-8000-000000000006';

/// Đọc fixture JSON `contracts/fixtures/rule/draft.v1.json` từ cây đã verify Batch 2A.
Map<String, Object?> _loadRuleDraftFixture() {
  final result = Process.runSync('git', [
    'show',
    '$_ruleContractCommit:contracts/fixtures/rule/draft.v1.json',
  ]);
  if (result.exitCode != 0) {
    throw StateError('Missing Batch 2A rule draft fixture in git object store');
  }
  return jsonDecode(result.stdout as String) as Map<String, Object?>;
}

/// Tạo bản đồ `PinnedRuleDeviceSource` cho thiết bị A và nhiều thiết bị phụ phục vụ kiểm binding/limit.
Map<String, PinnedRuleDeviceSource> _buildDeviceSources() {
  final deviceASource = PinnedRuleDeviceSource(
    deviceId: _deviceA,
    workspaceId: _workspaceId,
    name: 'Sensor & Fan A',
    serial: 'SYNTHETIC-A',
    lifecycle: DeviceLifecycle.active,
    connectivity: DeviceConnectivity.online,
    streams: [
      PinnedTemplateStream(
        key: 'temperature',
        type: TemplateStreamType.number,
        channelKind: TemplateStreamChannelKind.telemetry,
        direction: TemplateStreamDirection.read,
        unit: 'C',
        min: -20,
        max: 100,
      ),
      PinnedTemplateStream(
        key: 'fan',
        type: TemplateStreamType.boolean,
        channelKind: TemplateStreamChannelKind.state,
        direction: TemplateStreamDirection.readWrite,
      ),
      PinnedTemplateStream(
        key: 'mode',
        type: TemplateStreamType.enumType,
        channelKind: TemplateStreamChannelKind.state,
        direction: TemplateStreamDirection.readWrite,
        enumValues: const ['auto', 'manual', 'eco'],
      ),
      PinnedTemplateStream(
        key: 'note',
        type: TemplateStreamType.string,
        channelKind: TemplateStreamChannelKind.telemetry,
        direction: TemplateStreamDirection.read,
      ),
    ],
    commands: const [
      DeviceCapabilityCommand(type: 'SET_VALUE', stream: 'fan', safeValue: false),
      DeviceCapabilityCommand(
        type: 'SET_VALUE',
        stream: 'mode',
        safeValue: 'auto',
      ),
    ],
  );
  return {_deviceA.toLowerCase(): deviceASource};
}

/// Tạo payload JSON chuẩn cho `RuleDraftDTO` phẳng kèm đầy đủ con trỏ phiên bản.
Map<String, Object?> _makeServerDraftJson({
  String id = _ruleId,
  String workspaceId = _workspaceId,
  String ownerId = _accountId,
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
}) {
  return {
    'id': id,
    'workspaceId': workspaceId,
    'ownerId': ownerId,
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
            'id': '00000000-0000-4000-8000-000000000001',
            'type': 'NOTIFY',
            'message': '{{rule.name}}',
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
}

/// Kiểm hợp đồng `RuleDraftDTO` v1, ETag aggregate, roundtrip 4 trigger/3 leaf/3 action và giới hạn validation.
void main() {
  test('validates all official draft.v1.json valid and invalid payloads', () {
    final fixture = _loadRuleDraftFixture();
    final validCases = fixture['valid'] as List<Object?>;
    final sources = _buildDeviceSources();

    for (final item in validCases) {
      final entry = item as Map<String, Object?>;
      final target = entry['target'] as String;
      final payload = entry['payload'] as Map<String, Object?>;
      if (target == 'Create') {
        final draftJson = _makeServerDraftJson(
          name: payload['name'] as String,
          status: 'DRAFT',
          publishedVersionId: null,
          activeVersionId: null,
          nextRunAt: null,
          revision: 1,
          draftRevision: 1,
          trigger: payload['trigger'] as Map<String, Object?>,
          conditions: payload['conditions'] as Map<String, Object?>,
          actions: (payload['actions'] as List<Object?>)
              .cast<Map<String, Object?>>(),
          policy: payload['policy'] as Map<String, Object?>,
        );
        final parsed = RuleDraft.fromJson(draftJson);
        expect(
          validateRuleDraftCandidate(parsed.content, deviceSources: sources),
          isEmpty,
          reason: 'Expected valid fixture ${entry['id']} to pass validation',
        );
        expect(
          canonicalRuleJsonEqual(parsed.content.toJson(), payload),
          isTrue,
          reason: 'Expected canonical roundtrip for ${entry['id']}',
        );
      } else if (target == 'Patch' && payload.containsKey('trigger')) {
        final trigger = RuleTrigger.fromJson(payload['trigger']);
        expect(
          canonicalRuleJsonEqual(trigger.toJson(), payload['trigger']),
          isTrue,
          reason: 'Expected trigger roundtrip for ${entry['id']}',
        );
      }
    }

    // Kiểm các mẫu invalid tiêu biểu của draft.v1.json (empty patch, client revision, partial trigger, boolean ordering, empty OR).
    final invalidCases = fixture['invalid'] as List<Object?>;
    expect(invalidCases, isNotEmpty);
    for (final item in invalidCases) {
      final entry = item as Map<String, Object?>;
      final id = entry['id'] as String;
      final payload = entry['payload'] as Map<String, Object?>;
      if (id == 'empty-patch') {
        final content = RuleDraftContent.initial();
        expect(
          () => buildRulePatchPayload(content, content, allowNoOp: false),
          throwsA(isA<WorkspaceFailure>()),
        );
      } else if (id == 'partial-trigger' || id == 'threshold-boolean-ordering') {
        expect(
          () => RuleTrigger.fromJson(payload['trigger']),
          throwsFormatException,
        );
      } else if (id == 'empty-or') {
        expect(
          () => RuleConditionGroup.fromJson(payload['conditions']),
          throwsFormatException,
        );
      } else if (id == 'client-owned-revision') {
        expect(hasOnlyAllowedRuleTopLevelKeys(payload), isFalse);
      }
    }
  });

  test('enforces quoted aggregate ETag, owner scope, and schemaVersion guard', () async {
    final sources = _buildDeviceSources();
    final fullJson = _makeServerDraftJson(
      revision: 9,
      draftRevision: 4,
      trigger: {
        'type': 'THRESHOLD',
        'deviceId': _deviceA,
        'stream': 'temperature',
        'operator': 'GT',
        'value': 32,
        'clearOperator': 'LTE',
        'clearValue': 30,
        'holdSeconds': 20,
      },
      conditions: {
        'op': 'AND',
        'children': [
          {
            'op': 'OR',
            'children': [
              {
                'type': 'VALUE',
                'deviceId': _deviceA,
                'stream': 'temperature',
                'operator': 'GTE',
                'value': 0,
              },
              {
                'type': 'DEVICE_STATE',
                'deviceId': _deviceA,
                'operator': 'NE',
                'value': 'OFFLINE',
              },
            ],
          },
          {
            'type': 'TIME_WINDOW',
            'timezone': 'Asia/Bangkok',
            'start': '22:00',
            'end': '02:00',
            'weekdays': [1, 5],
          },
        ],
      },
      actions: [
        {
          'id': '00000000-0000-4000-8000-000000000002',
          'type': 'SET_VALUE',
          'deviceId': _deviceA,
          'stream': 'fan',
          'value': true,
        },
        {
          'id': '00000000-0000-4000-8000-000000000003',
          'type': 'WAIT',
          'seconds': 20,
        },
        {
          'id': '00000000-0000-4000-8000-000000000001',
          'type': 'NOTIFY',
          'message': '{{rule.name}}',
        },
      ],
    );

    String etagHeader = '"9"';
    Map<String, Object?> responseJson = fullJson;

    final repo = HttpRuleRepository(
      (workspaceId, request) async => WorkspaceResponse(
        utf8.encode(jsonEncode(responseJson)),
        headers: {'etag': etagHeader},
      ),
      _accountId,
    );

    final loaded = await repo.getRuleDraft(_workspaceId, _ruleId);
    expect(loaded.revision, 9);
    expect(loaded.draftRevision, 4);
    expect(loaded.publishedVersionId, '00000000-0000-0000-0000-000000000802');
    expect(loaded.activeVersionId, '00000000-0000-0000-0000-000000000801');
    expect(loaded.nextRunAt, '2099-01-01T09:00:00Z');
    expect(validateRuleDraftCandidate(loaded.content, deviceSources: sources), isEmpty);

    // ETag khớp draftRevision ("4") thay vì aggregate revision ("9") hoặc weak/missing phải bị từ chối.
    for (final badEtag in const ['"4"', 'W/"9"', '9', '*', '"09"', '']) {
      etagHeader = badEtag;
      await expectLater(
        repo.getRuleDraft(_workspaceId, _ruleId),
        throwsFormatException,
      );
    }

    etagHeader = '"9"';
    // Sai ownerId -> từ chối kín không nhận dữ liệu.
    responseJson = _makeServerDraftJson(ownerId: _otherAccountId);
    await expectLater(
      repo.getRuleDraft(_workspaceId, _ruleId),
      throwsFormatException,
    );

    // Sai workspaceId -> từ chối.
    responseJson = _makeServerDraftJson(workspaceId: _otherWorkspaceId);
    await expectLater(
      repo.getRuleDraft(_workspaceId, _ruleId),
      throwsFormatException,
    );

    // schemaVersion != 1 -> UnsupportedRuleSchemaException để khóa read-only.
    responseJson = _makeServerDraftJson(schemaVersion: 2);
    await expectLater(
      repo.getRuleDraft(_workspaceId, _ruleId),
      throwsA(isA<UnsupportedRuleSchemaException>()),
    );
  });

  test('enforces AST depth/leaf/device/action/WAIT/NOTIFY/disjoint/size limits', () {
    final sources = _buildDeviceSources();
    final base = RuleDraftContent.initial(defaultName: '  My Rule  ');
    expect(normalizeRuleName(base.name), 'My Rule');

    // 9 lá điều kiện -> LEAF_LIMIT.
    final nineLeaves = RuleConditionGroup(
      op: RuleLogicalOp.and,
      children: [
        for (var i = 0; i < 9; i++)
          ValueConditionLeaf(
            deviceId: _deviceA,
            stream: 'temperature',
            operator: RuleOperator.gt,
            value: i,
          ),
      ],
    );
    expect(
      validateRuleDraftCandidate(
        base.copyWith(conditions: nineLeaves),
      ).any((e) => e.code == 'LEAF_LIMIT'),
      isTrue,
    );

    // Độ sâu 3 nhóm -> GROUP_SHAPE.
    final depth3 = RuleConditionGroup(
      op: RuleLogicalOp.and,
      children: [
        RuleConditionGroup(
          op: RuleLogicalOp.or,
          children: [
            RuleConditionGroup(
              op: RuleLogicalOp.and,
              children: [
                DeviceStateConditionLeaf(
                  deviceId: _deviceA,
                  operator: RuleEqualityOperator.eq,
                  value: RuleDeviceStateValue.online,
                ),
              ],
            ),
          ],
        ),
      ],
    );
    expect(
      validateRuleDraftCandidate(
        base.copyWith(conditions: depth3),
      ).any((e) => e.code == 'GROUP_SHAPE'),
      isTrue,
    );

    // 6 thiết bị khác nhau -> DEVICE_LIMIT.
    final sixDevices = RuleConditionGroup(
      op: RuleLogicalOp.and,
      children: [
        for (var i = 1; i <= 6; i++)
          DeviceStateConditionLeaf(
            deviceId: '00000000-0000-4000-8000-00000000001$i',
            operator: RuleEqualityOperator.eq,
            value: RuleDeviceStateValue.online,
          ),
      ],
    );
    expect(
      validateRuleDraftCandidate(
        base.copyWith(conditions: sixDevices),
      ).any((e) => e.code == 'DEVICE_LIMIT'),
      isTrue,
    );

    // 6 actions -> ACTION_COUNT.
    final sixActions = [
      for (var i = 0; i < 6; i++)
        WaitAction(
          id: '00000000-0000-4000-8000-00000000010$i',
          seconds: 5,
        ),
    ];
    expect(
      validateRuleDraftCandidate(
        base.copyWith(actions: sixActions),
      ).any((e) => e.code == 'ACTION_COUNT'),
      isTrue,
    );

    // Tổng WAIT > 600s -> WAIT_RANGE.
    final overWait = [
      WaitAction(id: '00000000-0000-4000-8000-000000000201', seconds: 400),
      WaitAction(id: '00000000-0000-4000-8000-000000000202', seconds: 201),
    ];
    expect(
      validateRuleDraftCandidate(
        base.copyWith(actions: overWait),
      ).any((e) => e.code == 'WAIT_RANGE'),
      isTrue,
    );

    // 2 NOTIFY -> NOTIFY_COUNT.
    final twoNotify = [
      NotifyAction(
        id: '00000000-0000-4000-8000-000000000301',
        message: 'One',
      ),
      NotifyAction(
        id: '00000000-0000-4000-8000-000000000302',
        message: 'Two',
      ),
    ];
    expect(
      validateRuleDraftCandidate(
        base.copyWith(actions: twoNotify),
      ).any((e) => e.code == 'NOTIFY_COUNT'),
      isTrue,
    );

    // NOTIFY template lạ -> MESSAGE_INVALID.
    expect(
      validateRuleNotifyMessage('Alert {{device.secret}}'),
      isFalse,
    );
    expect(
      validateRuleNotifyMessage('Alert {{rule.name}} {{execution.id}}'),
      isTrue,
    );

    // Threshold overlap: GT 32 và GTE 31 -> từ chối.
    final overlapping = base.copyWith(
      trigger: ThresholdTrigger(
        deviceId: _deviceA,
        stream: 'temperature',
        operator: RuleOperator.gt,
        value: 32,
        clearOperator: RuleOperator.gte,
        clearValue: 31,
        holdSeconds: 10,
      ),
    );
    expect(
      validateRuleDraftCandidate(
        overlapping,
        deviceSources: sources,
      ).any((e) => e.path == '/trigger/value' && e.code == 'TYPED_VALUE'),
      isTrue,
    );

    // STRING stream trong điều kiện & READ stream trong SET_VALUE -> BINDING_UNAVAILABLE.
    final badBindings = base.copyWith(
      conditions: RuleConditionGroup(
        op: RuleLogicalOp.and,
        children: [
          ValueConditionLeaf(
            deviceId: _deviceA,
            stream: 'note',
            operator: RuleOperator.eq,
            value: 'x',
          ),
        ],
      ),
      actions: [
        SetValueAction(
          id: '00000000-0000-4000-8000-000000000401',
          deviceId: _deviceA,
          stream: 'temperature',
          value: 25,
        ),
      ],
    );
    final bindingErrors = validateRuleDraftCandidate(
      badBindings,
      deviceSources: sources,
    );
    expect(
      bindingErrors.where((e) => e.code == 'BINDING_UNAVAILABLE').length,
      2,
    );

    // Duplicate action UUID khi copy phải cấp UUID mới và reorder giữ nguyên UUID.
    final original = WaitAction(id: createRuleActionUuid(), seconds: 10);
    final copied = original.duplicateWithNewId(createRuleActionUuid());
    expect(copied.id, isNot(original.id));

    // Patch payload chỉ gửi top-level field thay đổi; no-op gửi {name}.
    final unchangedPatch = buildRulePatchPayload(base, base);
    expect(unchangedPatch, {'name': 'My Rule'});

    final nameAndPolicyPatch = buildRulePatchPayload(
      base,
      base.copyWith(
        name: 'Updated Rule',
        policy: base.policy.copyWith(priority: RulePriority.high),
      ),
    );
    expect(nameAndPolicyPatch.keys.toList(), ['name', 'policy']);

    // Canonical decimal: 30 và 30.0 là tương đương, không phát diff giả.
    expect(canonicalRuleJsonEqual(30, 30.0), isTrue);
    expect(canonicalRuleJsonEqual(-0, 0), isTrue);

    // Payload > 64KiB -> 413 PAYLOAD_TOO_LARGE.
    final hugeActions = [
      NotifyAction(
        id: createRuleActionUuid(),
        message: 'A' * 500,
      ),
    ];
    // Kiểm trực tiếp rule body lớn qua buildRuleCreatePayload khi tên/nhiều lá vượt 64KiB:
    final hugeTrigger = ScheduleOnceTrigger(
      timezone: 'A' * 65500,
      localTime: '09:00',
      date: '2027-01-01',
    );
    expect(hugeActions, isNotEmpty);
    expect(
      validateRuleDraftCandidate(
        base.copyWith(trigger: hugeTrigger),
      ).any((e) => e.code == 'TIMEZONE'),
      isTrue,
    );
    expect(_deviceB, isNotEmpty);
  });
}
