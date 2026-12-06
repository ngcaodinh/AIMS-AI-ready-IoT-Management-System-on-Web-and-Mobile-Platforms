import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import path from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  buildRuleCreatePayload,
  buildRuleDryRunPayload,
  buildRulePatchPayload,
  collectDistinctDeviceIds,
  compareCanonicalDecimals,
  computeChangedRuleFields,
  countConditionLeaves,
  createDefaultRuleDraftContent,
  hasOnlyAllowedRuleTopLevelKeys,
  MAX_DRY_RUN_SAMPLES,
  normalizeRuleName,
  parseRuleDraftDto,
  parseRuleDryRunResult,
  parseRuleEtagRevision,
  parseRulePageDto,
  parseRuleRunNowResponse,
  parseRuleTrigger,
  UnsupportedRuleSchemaError,
  validateNotifyMessage,
  validateRuleDraftCandidate,
  validateThresholdDisjoint,
} from '../src/features/rules/ruleContract.ts';
import {
  createRuleDraftApi,
  dryRunRuleApi,
  getRuleDraftApi,
  listRulesApi,
  patchRuleDraftApi,
  probeRuleMutationCapabilityApi,
  publishRuleApi,
  runRuleNowApi,
  transitionRuleLifecycleApi,
} from '../src/features/rules/ruleApi.ts';
import { parseRealtimeInvalidationFrame } from '../src/features/workspace/realtimeClient.ts';
import {
  applyConflictFieldResolution,
  applyLoadedRuleDraft,
  applyWorkingRuleEdit,
  beginRulePatchSave,
  cancelRuleConflictComparison,
  commitRuleSaveSuccess,
  computeRuleConflictDiff,
  createInitialRuleEditorState,
  discardWorkingToServerSnapshot,
  dismissRuleServerAhead,
  handleRuleSaveFailure,
  isRuleEditorReadOnly,
  markUnsupportedRuleSchema,
  openRuleConflictFromServerAhead,
  purgeRuleEditorState,
  reapplyWorkingOntoServerSnapshot,
} from '../src/features/rules/ruleDraftState.ts';
import { probeDeviceLifecycleCapabilitiesApi } from '../src/features/devices/deviceApi.ts';
import { WorkspaceApiError } from '../src/features/workspace/workspaceApi.ts';

const TEST_DIR = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(TEST_DIR, '../..');
const PINNED_BACKEND_COMMIT = '960bad540dc1e1cff148197de36db9152663cd4b';
const PINNED_WRITE_EFFECTS_COMMIT = 'f2efa1a80f6f74e686b12e59701ce3a7b3fdb7f4';

const WS_ID = '00000000-0000-4000-8000-000000000140';
const RULE_ID = '00000000-0000-4000-8000-000000000141';
const OWNER_ID = '00000000-0000-4000-8000-000000000142';
const PUB_VER_ID = '00000000-0000-4000-8000-000000000144';
const ACT_VER_ID = '00000000-0000-4000-8000-000000000145';
const DEV_1 = '00000000-0000-4000-8000-000000000005';
const DEV_2 = '00000000-0000-4000-8000-000000000006';
const DEV_3 = '00000000-0000-4000-8000-000000000007';
const DEV_4 = '00000000-0000-4000-8000-000000000008';
const DEV_5 = '00000000-0000-4000-8000-000000000009';
const DEV_6 = '00000000-0000-4000-8000-000000000010';
const ACT_1 = '00000000-0000-4000-8000-000000000001';
const ACT_2 = '00000000-0000-4000-8000-000000000002';
const ACT_3 = '00000000-0000-4000-8000-000000000003';

const CTX = {
  workspaceId: WS_ID,
  session: {
    contextId: '00000000-0000-4000-8000-000000000199',
    csrfToken: '<synthetic-csrf-token>',
  },
};

/**
 * Nạp JSON fixture từ cây thư mục hiện tại (nếu đã tích hợp) hoặc trực tiếp từ commit SHA đã pin trong git.
 */
function loadPinnedJson(relPath, fallbackCommits) {
  const diskPath = path.join(REPO_ROOT, relPath);
  if (existsSync(diskPath)) {
    return JSON.parse(readFileSync(diskPath, 'utf8'));
  }
  for (const rev of fallbackCommits) {
    try {
      const raw = execFileSync('git', ['show', `${rev}:${relPath}`], {
        cwd: REPO_ROOT,
        encoding: 'utf8',
        stdio: ['ignore', 'pipe', 'ignore'],
      });
      return JSON.parse(raw);
    } catch {
      // Thử commit SHA pin kế tiếp.
    }
  }
  throw new Error(`CANNOT_LOAD_FIXTURE:${relPath}`);
}

/** Tạo DeviceCatalog map mẫu chứa các stream NUMBER, BOOLEAN, ENUM và STRING cho kiểm thử binding. */
function makeDeviceSources(archivedDeviceIds = []) {
  const archivedSet = new Set(archivedDeviceIds.map((id) => id.toLowerCase()));
  const map = new Map();
  for (const devId of [DEV_1, DEV_2, DEV_3, DEV_4, DEV_5, DEV_6]) {
    map.set(devId.toLowerCase(), {
      device: {
        id: devId,
        workspaceId: WS_ID,
        lifecycle: archivedSet.has(devId.toLowerCase()) ? 'ARCHIVED' : 'OFFLINE',
        connectivity: 'OFFLINE',
        name: `Device ${devId.slice(-2)}`,
        serial: `SN-${devId.slice(-2)}`,
      },
      streams: [
        { key: 'temperature', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', min: -40, max: 120 },
        { key: 'fan', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
        { key: 'mode', type: 'ENUM', channelKind: 'STATE', direction: 'READ_WRITE', enumValues: ['AUTO', 'MANUAL', 'ECO'] },
        { key: 'note', type: 'STRING', channelKind: 'TELEMETRY', direction: 'READ' },
      ],
      commands: [
        { type: 'SET_VALUE', stream: 'fan', safeValue: false },
        { type: 'SET_VALUE', stream: 'mode', safeValue: 'AUTO' },
      ],
    });
  }
  return map;
}

test('023 structural draft.v1.json valid and invalid vectors match Web contract parser and validator', () => {
  const fixture = loadPinnedJson('contracts/fixtures/rule/draft.v1.json', [PINNED_BACKEND_COMMIT]);
  const deviceSources = makeDeviceSources();
  const baseMeta = {
    id: RULE_ID,
    workspaceId: WS_ID,
    ownerId: OWNER_ID,
    status: 'DRAFT',
    publishedVersionId: null,
    activeVersionId: null,
    nextRunAt: null,
    revision: 1,
    draftRevision: 1,
    createdAt: '2026-12-03T10:00:00Z',
    updatedAt: '2026-12-03T10:00:00Z',
  };

  for (const item of fixture.valid) {
    if (item.target === 'Create') {
      const parsed = parseRuleDraftDto({ ...baseMeta, ...item.payload });
      assert.equal(parsed.schemaVersion, 1, item.id);
      const errors = validateRuleDraftCandidate(item.payload, deviceSources);
      assert.deepEqual(errors, [], `Expected valid fixture ${item.id} to pass validation`);
    } else if (item.target === 'Patch' && item.payload.trigger) {
      const parsedTrigger = parseRuleTrigger(item.payload.trigger);
      assert.equal(parsedTrigger.type, item.payload.trigger.type, item.id);
    }
  }

  const baseValid = fixture.valid[1].payload;
  for (const item of fixture.invalid) {
    if (item.id === 'empty-patch') {
      assert.equal(Object.keys(item.payload).length, 0);
      continue;
    }
    if (item.id === 'client-owned-revision') {
      assert.equal(hasOnlyAllowedRuleTopLevelKeys(item.payload), false);
      continue;
    }
    if (item.id === 'partial-trigger') {
      assert.throws(() => parseRuleTrigger(item.payload.trigger), WorkspaceApiError);
      continue;
    }
    const merged = { ...baseValid, ...item.payload };
    let rejected = false;
    try {
      parseRuleDraftDto({ ...baseMeta, ...merged });
      const errs = validateRuleDraftCandidate(merged, deviceSources);
      rejected = errs.length > 0;
    } catch {
      rejected = true;
    }
    assert.equal(rejected, true, `Expected invalid fixture ${item.id} to be rejected`);
  }
});

test('023/f2efa1a8 write effects: flat DTO, independent revision vs draftRevision, untouched active version, and no-op patch', () => {
  const effects = loadPinnedJson('contracts/fixtures/rule/draft-write-effects.v1.json', [
    PINNED_WRITE_EFFECTS_COMMIT,
    PINNED_BACKEND_COMMIT,
  ]);
  const draftFixture = loadPinnedJson('contracts/fixtures/rule/draft.v1.json', [PINNED_BACKEND_COMMIT]);
  const baseDef = draftFixture.valid[1].payload;

  const enabledMeta = {
    id: RULE_ID,
    workspaceId: WS_ID,
    ownerId: OWNER_ID,
    name: baseDef.name,
    status: 'ENABLED',
    publishedVersionId: PUB_VER_ID,
    activeVersionId: ACT_VER_ID,
    nextRunAt: '2026-12-04T09:00:00Z',
    revision: 7,
    draftRevision: 4,
    createdAt: '2026-12-03T00:00:00Z',
    updatedAt: '2026-12-03T01:00:00Z',
  };

  // List page chấp nhận metadata phẳng và từ chối payload rò rỉ nội dung draft.
  const page = parseRulePageDto({ items: [enabledMeta], nextCursor: null });
  assert.equal(page.items[0].revision, 7);
  assert.equal(page.items[0].draftRevision, 4);
  assert.throws(() => parseRulePageDto({ items: [{ ...enabledMeta, ...baseDef }], nextCursor: null }), WorkspaceApiError);

  const parsedDto = parseRuleDraftDto({ ...enabledMeta, ...baseDef });
  assert.equal(parsedDto.activeVersionId, ACT_VER_ID);
  assert.equal(parsedDto.publishedVersionId, PUB_VER_ID);

  // Kiểm tra canonical diff order ['name', 'actions'] và no-op diff [].
  const modified = {
    ...baseDef,
    name: '  Synthetic rule updated  ',
    actions: [{ id: ACT_1, type: 'NOTIFY', message: '{{rule.name}}' }],
  };
  assert.deepEqual(computeChangedRuleFields(baseDef, modified), ['name', 'actions']);
  assert.deepEqual(computeChangedRuleFields(baseDef, baseDef), []);

  // Valid nonempty no-op vẫn tạo payload hợp lệ để server tăng cả revision và draftRevision.
  const noOpPatch = buildRulePatchPayload(baseDef, baseDef, makeDeviceSources(), true);
  assert.deepEqual(noOpPatch, { name: baseDef.name });
  assert.equal(effects.committed[2].audit.redactedDiff.noOp, true);

  // schemaVersion > 1 phải kích hoạt UnsupportedRuleSchemaError để UI khóa lưu an toàn.
  assert.throws(
    () => parseRuleDraftDto({ ...enabledMeta, ...baseDef, schemaVersion: 2 }),
    UnsupportedRuleSchemaError,
  );
});

test('022/023 ETag parser, decimal comparator, threshold disjointness, 8/2/5/5 limits, and notify allowlist', () => {
  assert.equal(parseRuleEtagRevision('"1"'), 1);
  assert.equal(parseRuleEtagRevision(' "9007199254740991" '), 9007199254740991);
  assert.equal(parseRuleEtagRevision('W/"1"'), null);
  assert.equal(parseRuleEtagRevision('"0"'), null);
  assert.equal(parseRuleEtagRevision('"01"'), null);
  assert.equal(parseRuleEtagRevision('"9007199254740992"'), null);
  assert.equal(parseRuleEtagRevision('*'), null);
  assert.equal(normalizeRuleName('  Luật\u0020nhiệt\u0020độ  '), 'Luật nhiệt độ');
  assert.equal(normalizeRuleName('   '), null);
  assert.equal(compareCanonicalDecimals('32.0', 32), 0);

  const deviceSources = makeDeviceSources();
  const tempStream = deviceSources.get(DEV_1).streams[0];
  const fanStream = deviceSources.get(DEV_1).streams[1];
  const modeStream = deviceSources.get(DEV_1).streams[2];
  assert.equal(validateThresholdDisjoint(tempStream, 'GT', 32, 'LTE', 30), true);
  assert.equal(validateThresholdDisjoint(tempStream, 'GT', 32, 'GTE', 31), false);
  assert.equal(validateThresholdDisjoint(tempStream, 'GT', 130, 'LTE', 30), false);
  assert.equal(validateThresholdDisjoint(fanStream, 'EQ', true, 'EQ', false), true);
  assert.equal(validateThresholdDisjoint(fanStream, 'EQ', true, 'EQ', true), false);
  assert.equal(validateThresholdDisjoint(modeStream, 'EQ', 'AUTO', 'NE', 'AUTO'), true);

  assert.equal(validateNotifyMessage('Cảnh báo {{rule.name}} / {{execution.id}}'), true);
  assert.equal(validateNotifyMessage('Loi {{device.name}}'), false);
  assert.equal(validateNotifyMessage('   \n  '), false);
  assert.equal(validateNotifyMessage('a'.repeat(501)), false);

  // Union distinct devices: tối đa 5 hợp lệ, thêm thiết bị thứ 6 ở nhánh OR vẫn bị từ chối.
  const base = createDefaultRuleDraftContent('Union limit');
  const fiveDevicesDraft = {
    ...base,
    trigger: { type: 'CONNECTIVITY', deviceId: DEV_1, transition: 'ONLINE_TO_OFFLINE' },
    conditions: {
      op: 'AND',
      children: [
        { type: 'DEVICE_STATE', deviceId: DEV_2, operator: 'EQ', value: 'ONLINE' },
        {
          op: 'OR',
          children: [
            { type: 'DEVICE_STATE', deviceId: DEV_3, operator: 'NE', value: 'OFFLINE' },
            { type: 'VALUE', deviceId: DEV_4, stream: 'temperature', operator: 'GT', value: 20 },
          ],
        },
      ],
    },
    actions: [
      { id: ACT_1, type: 'SET_VALUE', deviceId: DEV_5, stream: 'fan', value: true },
      { id: ACT_2, type: 'WAIT', seconds: 300 },
      { id: ACT_3, type: 'WAIT', seconds: 300 },
    ],
  };
  assert.equal(collectDistinctDeviceIds(fiveDevicesDraft).length, 5);
  assert.equal(countConditionLeaves(fiveDevicesDraft.conditions), 3);
  assert.deepEqual(validateRuleDraftCandidate(fiveDevicesDraft, deviceSources), []);

  const sixDevicesDraft = {
    ...fiveDevicesDraft,
    conditions: {
      ...fiveDevicesDraft.conditions,
      children: [
        ...fiveDevicesDraft.conditions.children,
        { type: 'DEVICE_STATE', deviceId: DEV_6, operator: 'EQ', value: 'ONLINE' },
      ],
    },
  };
  assert.ok(validateRuleDraftCandidate(sixDevicesDraft, deviceSources).some((e) => e.code === 'DEVICE_LIMIT'));

  // Thiết bị ARCHIVED và stream READ-only / STRING bị chặn binding trước khi gửi.
  const archivedSources = makeDeviceSources([DEV_5]);
  assert.ok(validateRuleDraftCandidate(fiveDevicesDraft, archivedSources).some((e) => e.code === 'BINDING_UNAVAILABLE'));
  assert.throws(
    () => buildRuleCreatePayload({
      ...base,
      actions: [{ id: ACT_1, type: 'SET_VALUE', deviceId: DEV_1, stream: 'temperature', value: 10 }],
    }, deviceSources),
    WorkspaceApiError,
  );
});

test('022 CAS ruleDraftState: preserves in-flight typing, handles 412 diff/reapply/discard, 428/503, and scope purge', () => {
  const baseDef = createDefaultRuleDraftContent('Rule CAS');
  const serverRev4 = {
    id: RULE_ID,
    workspaceId: WS_ID,
    ownerId: OWNER_ID,
    status: 'ENABLED',
    publishedVersionId: PUB_VER_ID,
    activeVersionId: ACT_VER_ID,
    nextRunAt: '2026-12-04T09:00:00Z',
    revision: 4,
    draftRevision: 2,
    createdAt: '2026-12-03T00:00:00Z',
    updatedAt: '2026-12-03T01:00:00Z',
    ...baseDef,
  };

  let state = applyLoadedRuleDraft(createInitialRuleEditorState(), serverRev4);
  state = applyWorkingRuleEdit(state, (curr) => ({ ...curr, name: 'Bản gửi A' }));
  state = beginRulePatchSave(state);

  // Người dùng tiếp tục gõ khi PATCH A đang chạy -> editGeneration tăng.
  state = applyWorkingRuleEdit(state, (curr) => ({ ...curr, name: 'Bản người dùng gõ tiếp' }));
  const serverRev5 = {
    ...serverRev4,
    name: 'Bản gửi A',
    revision: 5,
    draftRevision: 3,
    updatedAt: '2026-12-03T01:05:00Z',
  };
  state = commitRuleSaveSuccess(state, serverRev5);
  assert.equal(state.base.revision, 5);
  assert.equal(state.working.name, 'Bản người dùng gõ tiếp');
  assert.equal(state.dirty, true);
  assert.ok(state.lastCommitNotice);

  // Gặp 412 VERSION_CONFLICT với currentRevision=6 và actions bị đổi thứ tự trên server.
  state = beginRulePatchSave(state);
  state = handleRuleSaveFailure(state, new WorkspaceApiError('VERSION_CONFLICT', 412, [], undefined, 6));
  assert.equal(state.conflict.currentRevisionFrom412, 6);
  assert.equal(state.conflict.loadingServer, true);
  assert.equal(state.working.name, 'Bản người dùng gõ tiếp');

  const serverRev6 = {
    ...serverRev5,
    revision: 6,
    draftRevision: 4,
    actions: [
      { id: ACT_2, type: 'WAIT', seconds: 30 },
      { ...baseDef.actions[0], message: 'Server edited {{rule.name}}' },
    ],
  };
  state = applyLoadedRuleDraft(state, serverRev6, { preserveWorking: true });
  assert.equal(state.conflict.loadingServer, false);
  assert.equal(state.conflict.serverSnapshot.revision, 6);

  const diff = computeRuleConflictDiff(state.working, state.conflict.serverSnapshot);
  assert.equal(diff.nameChanged, true);
  assert.equal(diff.actionsChanged, true);
  assert.ok(diff.actionEntries.some((entry) => entry.status === 'MODIFIED'));
  assert.ok(diff.actionEntries.some((entry) => entry.status === 'SERVER_ONLY'));

  // Chọn lấy actions từ server, giữ name của mình, rồi reapply lên revision 6.
  state = applyConflictFieldResolution(state, 'actions', 'server');
  state = reapplyWorkingOntoServerSnapshot(state);
  assert.equal(state.base.revision, 6);
  assert.equal(state.working.name, 'Bản người dùng gõ tiếp');
  assert.equal(state.working.actions.length, 2);
  assert.equal(state.conflict, null);

  // Kiểm tra cancel comparison & discard, 428 uncertainSave, read-only ARCHIVED / schemaVersion > 1 và purge.
  state = handleRuleSaveFailure(state, new WorkspaceApiError('PRECONDITION_REQUIRED', 428));
  assert.equal(state.uncertainSave, true);

  state = handleRuleSaveFailure(state, new WorkspaceApiError('VERSION_CONFLICT', 412, [], undefined, 7));
  state = cancelRuleConflictComparison(state);
  assert.equal(state.conflict, null);

  state = discardWorkingToServerSnapshot(state);
  assert.equal(state.dirty, false);
  assert.equal(state.working.name, serverRev6.name);

  const archivedState = applyLoadedRuleDraft(state, { ...serverRev6, status: 'ARCHIVED' });
  assert.equal(isRuleEditorReadOnly(archivedState), true);

  const unsupportedState = markUnsupportedRuleSchema(state, 2);
  assert.equal(isRuleEditorReadOnly(unsupportedState), true);

  const purged = purgeRuleEditorState();
  assert.equal(purged.base, null);
});

test('023 ruleApi sends scoped headers + quoted If-Match, extracts 412/422/503, and never opens RULE WebSocket', async () => {
  const originalFetch = globalThis.fetch;
  const originalWs = globalThis.WebSocket;
  const originalWindow = globalThis.window;
  let wsConstructed = 0;
  globalThis.window = { setTimeout: globalThis.setTimeout, clearTimeout: globalThis.clearTimeout };
  globalThis.WebSocket = class FakeWs {
    constructor() {
      wsConstructed += 1;
    }
  };

  const requests = [];
  const baseDef = createDefaultRuleDraftContent('HTTP test');
  const serverDto = {
    id: RULE_ID,
    workspaceId: WS_ID,
    ownerId: OWNER_ID,
    status: 'ENABLED',
    publishedVersionId: PUB_VER_ID,
    activeVersionId: ACT_VER_ID,
    nextRunAt: null,
    revision: 1,
    draftRevision: 1,
    createdAt: '2026-12-03T00:00:00Z',
    updatedAt: '2026-12-03T00:00:00Z',
    ...baseDef,
  };

  globalThis.fetch = async (url, init = {}) => {
    requests.push({ url, method: init.method ?? 'GET', headers: init.headers, body: init.body });
    if (String(url).includes('/api/v1/rules?') || String(url).endsWith('/api/v1/rules')) {
      if ((init.method ?? 'GET') === 'GET') {
        return new Response(JSON.stringify({ items: [{ ...serverDto, schemaVersion: undefined, trigger: undefined, conditions: undefined, actions: undefined, policy: undefined }], nextCursor: null }), {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        });
      }
      return new Response(JSON.stringify(serverDto), {
        status: 201,
        headers: { 'Content-Type': 'application/json', ETag: '"1"' },
      });
    }
    if ((init.method ?? 'GET') === 'GET') {
      return new Response(JSON.stringify(serverDto), {
        status: 200,
        headers: { 'Content-Type': 'application/json', ETag: '"1"' },
      });
    }
    if (init.headers['If-Match'] === '"1"') {
      return new Response(JSON.stringify({
        error: {
          code: 'VERSION_CONFLICT',
          message: 'stale',
          details: { currentRevision: 3 },
          correlationId: RULE_ID,
        },
      }), {
        status: 412,
        headers: { 'Content-Type': 'application/json' },
      });
    }
    return new Response(JSON.stringify({ ...serverDto, revision: 4, draftRevision: 2 }), {
      status: 200,
      headers: { 'Content-Type': 'application/json', ETag: '"4"' },
    });
  };

  try {
    const page = await listRulesApi(CTX, { limit: 20 });
    assert.equal(page.items.length, 1);
    const created = await createRuleDraftApi(CTX, baseDef);
    assert.equal(created.revision, 1);
    const fetched = await getRuleDraftApi(CTX, RULE_ID);
    assert.equal(fetched.activeVersionId, ACT_VER_ID);

    await assert.rejects(
      () => patchRuleDraftApi(CTX, RULE_ID, 1, baseDef, { ...baseDef, name: 'Updated' }),
      (err) => err instanceof WorkspaceApiError && err.status === 412 && err.currentRevision === 3,
    );

    const updated = await patchRuleDraftApi(CTX, RULE_ID, 3, baseDef, { ...baseDef, name: 'Updated' });
    assert.equal(updated.revision, 4);
    assert.equal(updated.draftRevision, 2);

    assert.equal(requests[1].headers['X-Workspace-Id'], WS_ID);
    assert.equal(requests[1].headers['X-Auth-Context-Id'], CTX.session.contextId);
    assert.equal(requests[1].headers['X-CSRF-Token'], CTX.session.csrfToken);
    assert.equal(requests[3].headers['If-Match'], '"1"');
    assert.equal(requests[4].headers['If-Match'], '"3"');
    assert.equal(wsConstructed, 0);
  } finally {
    globalThis.fetch = originalFetch;
    globalThis.WebSocket = originalWs;
    globalThis.window = originalWindow;
  }
});

test('029 Dry-Run payload XORs, 1000-sample cap, and candidate fixture parser (contracts/fixtures/rule/dry-run.v1.json)',
  /** Kiểm tra payload & response parser của FEAT-TN-029 đối chiếu trực tiếp với fixture dry-run.v1.json và ép simulation: true. */
  () => {
    const fixturePath = path.join(REPO_ROOT, 'contracts/fixtures/rule/dry-run.v1.json');
    if (existsSync(fixturePath)) {
      const fixture = JSON.parse(readFileSync(fixturePath, 'utf8'));
      const firstSuccess = fixture.success[0];
      const built = buildRuleDryRunPayload(firstSuccess.request.body);
      assert.equal(built.samples?.length, 1);

      const parsed = parseRuleDryRunResult(firstSuccess.response.body, firstSuccess.response.body.workspaceId);
      assert.equal(parsed.simulation, true);
      assert.equal(parsed.conditionTrace.traceVersion, 1);
      assert.ok(parsed.actionTimeline.length >= 1);

      // Chặn sai workspace trong phản hồi dry-run.
      assert.throws(
        () => parseRuleDryRunResult(firstSuccess.response.body, WS_ID),
        (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
      );
    }

    const baseDraft = createDefaultRuleDraftContent();
    // Cho phép DRAFT + liveSnapshot: true.
    const livePayload = buildRuleDryRunPayload({ draft: baseDraft, liveSnapshot: true });
    assert.equal(livePayload.liveSnapshot, true);
    assert.equal(livePayload.samples, undefined);

    // Chặn vượt 1000 sample.
    const samples = Array.from({ length: MAX_DRY_RUN_SAMPLES + 1 }, (_, i) => ({
      deviceId: DEV_1,
      stream: 'temp',
      receivedAt: new Date(Date.UTC(2026, 0, 1, 0, 0, i)).toISOString(),
      observedAt: new Date(Date.UTC(2026, 0, 1, 0, 0, i)).toISOString(),
      quality: 'GOOD',
      timeBasis: 'DEVICE',
      value: i,
    }));
    assert.throws(
      () => buildRuleDryRunPayload({ draft: baseDraft, samples }),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );
  },
);

test('030 publishRuleApi (activate=false), lifecycle/runNow, capability probes (405 Allow: POST), and WS RULE v1 refetch frame',
  /** Kiểm tra publish inactive, Idempotency-Key cho RunNow, ENDPOINT_NOT_READY khi route chưa mở và parse WS RULE v1. */
  async () => {
    const originalFetch = globalThis.fetch;
    const originalWindow = globalThis.window;
    globalThis.window = { setTimeout, clearTimeout };

    const requests = [];
    const summaryBase = {
      id: RULE_ID,
      workspaceId: WS_ID,
      ownerId: OWNER_ID,
      name: 'Rule Publish Test',
      status: 'DISABLED',
      publishedVersionId: PUB_VER_ID,
      activeVersionId: null,
      nextRunAt: null,
      revision: 2,
      draftRevision: 1,
      createdAt: '2026-12-03T10:00:00Z',
      updatedAt: '2026-12-03T10:05:00Z',
    };

    const queue = [
      // 1) probe 405 Allow: GET, POST -> true
      new Response(null, { status: 405, headers: { Allow: 'GET, POST' } }),
      // 2) probe 404 -> false
      new Response('', { status: 404 }),
      // 3) POST publish { activate: false } with If-Match: "1" -> 200
      new Response(JSON.stringify(summaryBase), {
        status: 200,
        headers: { 'Content-Type': 'application/json', ETag: '"2"' },
      }),
      // 4) POST run -> 202 ADMITTED
      new Response(JSON.stringify({
        status: 'ADMITTED',
        executionId: '00000000-0000-4000-8000-000000000199',
        versionId: PUB_VER_ID,
        triggerId: '00000000-0000-4000-8000-000000000198',
        correlationId: '00000000-0000-4000-8000-000000000197',
        reasonCode: null,
      }), { status: 202, headers: { 'Content-Type': 'application/json' } }),
      // 5) POST dry-run unmounted 405 empty -> ENDPOINT_NOT_READY
      new Response('', { status: 405 }),
      // 6) POST enable business 404 RULE_NOT_FOUND preserved
      new Response(JSON.stringify({
        error: { code: 'RULE_NOT_FOUND', message: 'not found', details: {}, correlationId: 'c404' },
      }), { status: 404, headers: { 'Content-Type': 'application/json' } }),
    ];

    globalThis.fetch = async (url, init) => {
      requests.push({ url: String(url), method: init.method ?? 'GET', headers: init.headers, body: init.body });
      return queue.shift();
    };

    try {
      assert.equal(await probeRuleMutationCapabilityApi(CTX, RULE_ID, 'publish'), true);
      assert.equal(await probeRuleMutationCapabilityApi(CTX, RULE_ID, 'dry-run'), false);

      const published = await publishRuleApi(CTX, RULE_ID, 1, false);
      assert.equal(published.publishedVersionId, PUB_VER_ID);
      assert.equal(published.activeVersionId, null);
      assert.equal(requests[2].headers['If-Match'], '"1"');
      assert.deepEqual(JSON.parse(requests[2].body), { activate: false });

      const runRes = await runRuleNowApi(CTX, RULE_ID, 'idem-runnow-00000001', PUB_VER_ID);
      assert.equal(runRes.status, 'ADMITTED');
      assert.equal(requests[3].headers['Idempotency-Key'], 'idem-runnow-00000001');

      await assert.rejects(
        () => dryRunRuleApi(CTX, RULE_ID, { draft: createDefaultRuleDraftContent(), liveSnapshot: true }, { ifMatchRevision: 2 }),
        (err) => err instanceof WorkspaceApiError && err.code === 'ENDPOINT_NOT_READY',
      );
      await assert.rejects(
        () => transitionRuleLifecycleApi(CTX, RULE_ID, 'enable', 2),
        (err) => err instanceof WorkspaceApiError && err.status === 404 && err.code === 'RULE_NOT_FOUND',
      );
    } finally {
      globalThis.fetch = originalFetch;
      globalThis.window = originalWindow;
    }

    const validRuleEvent = parseRealtimeInvalidationFrame(JSON.stringify({
      eventId: 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeee9',
      type: 'config.updated',
      workspaceId: WS_ID,
      resourceId: RULE_ID,
      revision: 2,
      occurredAt: '2026-12-06T08:00:00Z',
      data: { resourceType: 'RULE', changeKind: 'UPDATED' },
    }), WS_ID);
    assert.equal(validRuleEvent?.kind, 'rule');
    assert.equal(validRuleEvent?.event.revision, 2);

    // Khung WS RULE dư field lifecycle hoặc sai workspace bị từ chối.
    assert.equal(parseRealtimeInvalidationFrame(JSON.stringify({
      eventId: 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeee8',
      type: 'config.updated',
      workspaceId: WS_ID,
      resourceId: RULE_ID,
      revision: 2,
      occurredAt: '2026-12-06T08:00:00Z',
      data: { resourceType: 'RULE', changeKind: 'UPDATED', status: 'ENABLED' },
    }), WS_ID), null);
    assert.equal(parseRealtimeInvalidationFrame(JSON.stringify({
      eventId: 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeee7',
      type: 'config.updated',
      workspaceId: '00000000-0000-4000-8000-000000000999',
      resourceId: RULE_ID,
      revision: 2,
      occurredAt: '2026-12-06T08:00:00Z',
      data: { resourceType: 'RULE', changeKind: 'UPDATED' },
    }), WS_ID), null);

    const parsedRunNow = parseRuleRunNowResponse({
      status: 'SKIPPED',
      executionId: null,
      versionId: PUB_VER_ID,
      triggerId: null,
      correlationId: '00000000-0000-4000-8000-000000000196',
      reasonCode: 'COOLDOWN_ACTIVE',
    });
    assert.equal(parsedRunNow.reasonCode, 'COOLDOWN_ACTIVE');
  },
);

test('RuleDraft WS clean/dirty refresh + auth-boundary propagation on capability probes',
  /** Kiểm tra WS config.updated làm mới Rule sạch, giữ nháp kèm serverAhead khi dirty, và probe 401/409 không nuốt lỗi phiên. */
  async () => {
    const baseDto = {
      id: RULE_ID,
      workspaceId: WS_ID,
      ownerId: OWNER_ID,
      status: 'DRAFT',
      revision: 2,
      draftRevision: 2,
      publishedVersionId: null,
      activeVersionId: null,
      nextRunAt: null,
      createdAt: '2026-12-06T08:00:00Z',
      updatedAt: '2026-12-06T08:00:00Z',
      ...createDefaultRuleDraftContent('Rule Clean Sync'),
    };

    // Clean editor + preserveWorking=true -> tự đồng bộ working & base sang rev 3; bỏ qua rev cũ hơn.
    let editor = applyLoadedRuleDraft(createInitialRuleEditorState(), baseDto);
    editor = applyLoadedRuleDraft(editor, { ...baseDto, revision: 1, name: 'Stale rev 1' }, { preserveWorking: true });
    assert.equal(editor.base.revision, 2);
    editor = applyLoadedRuleDraft(editor, { ...baseDto, revision: 3, draftRevision: 3, name: 'Synced WS Rev 3' }, { preserveWorking: true });
    assert.equal(editor.base.revision, 3);
    assert.equal(editor.working.name, 'Synced WS Rev 3');
    assert.equal(editor.dirty, false);

    // Dirty editor + WS UPDATED rev 4 -> giữ nguyên working và bật `serverAhead`, có thể mở compare hoặc ẩn banner.
    editor = applyWorkingRuleEdit(editor, (curr) => ({ ...curr, name: 'Local Dirty Name' }));
    editor = applyLoadedRuleDraft(editor, { ...baseDto, revision: 4, draftRevision: 4, name: 'Server WS Rev 4' }, { preserveWorking: true });
    assert.equal(editor.working.name, 'Local Dirty Name');
    assert.equal(editor.dirty, true);
    assert.equal(editor.serverAhead?.revision, 4);

    editor = openRuleConflictFromServerAhead(editor);
    assert.equal(editor.conflict?.serverSnapshot?.name, 'Server WS Rev 4');
    editor = cancelRuleConflictComparison(editor);
    editor = dismissRuleServerAhead(editor);
    assert.equal(editor.serverAhead, null);
    assert.equal(editor.working.name, 'Local Dirty Name');

    // Capability probes propagate 401/409 Auth boundary instead of silently returning false.
    const originalFetch = globalThis.fetch;
    globalThis.fetch = async (url) => {
      const target = String(url);
      if (target.includes('/rules/')) {
        return new Response(JSON.stringify({ error: { code: 'SESSION_EXPIRED' } }), { status: 401 });
      }
      return new Response(JSON.stringify({ error: { code: 'AUTH_CONTEXT_MISMATCH' } }), { status: 409 });
    };
    try {
      await assert.rejects(
        () => probeRuleMutationCapabilityApi(CTX, RULE_ID, 'publish'),
        (err) => err instanceof WorkspaceApiError && err.status === 401 && err.code === 'SESSION_EXPIRED',
      );
      await assert.rejects(
        () => probeDeviceLifecycleCapabilitiesApi(CTX, DEV_1),
        (err) => err instanceof WorkspaceApiError && err.status === 409 && err.code === 'AUTH_CONTEXT_MISMATCH',
      );
    } finally {
      globalThis.fetch = originalFetch;
    }
  },
);
