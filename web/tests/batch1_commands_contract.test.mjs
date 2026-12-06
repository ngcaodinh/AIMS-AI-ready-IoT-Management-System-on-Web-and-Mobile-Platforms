import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { test } from 'node:test';
import {
  buildAcknowledgeUnknownPayload,
  buildCommandRequestPayload,
  canonicalizeJson,
  computeCanonicalBodyHash,
  evaluateAuthoritativeCommandReadiness,
  evaluateCommandInvalidation,
  evaluateDeviceControlEligibility,
  formatCommandStatusSummary,
  isValidIdempotencyKey,
  mergeCommandRevision,
  parseCommandDto,
  parseCommandUpdatedEvent,
} from '../src/features/commands/commandContract.ts';
import {
  acknowledgeUnknownCommandApi,
  lookupDeviceCommandApi,
  submitDeviceCommandApi,
} from '../src/features/commands/commandApi.ts';
import { ScopedPendingCommandStore } from '../src/features/commands/pendingCommandStore.ts';
import { WorkspaceApiError } from '../src/features/workspace/workspaceApi.ts';

const ACCOUNT_A = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const ACCOUNT_B = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
const WORKSPACE_A = '11111111-1111-4111-8111-111111111111';
const WORKSPACE_B = '22222222-2222-4222-8222-222222222222';
const DEVICE_ID = '33333333-3333-4333-8333-333333333333';

const CTX_A = {
  workspaceId: WORKSPACE_A,
  session: {
    contextId: '44444444-4444-4444-8444-444444444444',
    csrfToken: '<synthetic-csrf-token>',
  },
};

const PINNED_CONTRACT_COMMIT = '9e298ae46ed136fa93ed57bdd02098f31c7524c1';

/** Nạp trực tiếp fixture command v0.1.2 từ tag donor hoặc commit contract đã pin trong git. */
function loadPinnedCommandFixture() {
  for (const rev of ['refs/donor/batch1-contract-v0.1.2', PINNED_CONTRACT_COMMIT]) {
    try {
      const raw = execFileSync(
        'git',
        ['show', `${rev}:contracts/fixtures/api/command.v1.json`],
        { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] },
      );
      return JSON.parse(raw);
    } catch {
      // Thử tiếp commit SHA pin khi nhánh phụ chưa tạo local ref donor.
    }
  }
  throw new Error('CANNOT_LOAD_PINNED_COMMAND_FIXTURE');
}

test('contract 0.1.2 command examples: CommandDTO, CommandUpdatedEvent, and IdempotencyKey match pin',
  /** Kiểm tra toàn bộ vector dương/âm của CommandDTO, WS command.updated và IdempotencyKey theo fixture 0.1.2. */
  () => {
    const fixture = loadPinnedCommandFixture();
    for (const ex of fixture.examples) {
      if (ex.definition === 'CommandDTO') {
        if (ex.valid) {
          const dto = parseCommandDto(ex.payload);
          assert.equal(dto.id, ex.payload.id);
        } else {
          assert.throws(() => parseCommandDto(ex.payload), WorkspaceApiError);
        }
      } else if (ex.definition === 'CommandUpdatedEvent') {
        if (ex.valid) {
          const ev = parseCommandUpdatedEvent(ex.payload);
          assert.equal(ev.type, 'command.updated');
        } else {
          assert.throws(() => parseCommandUpdatedEvent(ex.payload), WorkspaceApiError);
        }
      } else if (ex.definition === 'IdempotencyKey') {
        assert.equal(isValidIdempotencyKey(ex.payload), ex.valid);
      }
    }
  },
);

test('016 SET_VALUE capability checks, device eligibility rules, and canonical bodyHash stability',
  /** Kiểm tra quy tắc ép kiểu actuator, 5 điều kiện an toàn gửi lệnh và hàm băm canonical JCS. */
  async () => {
    const readOnlyStream = { key: 'temp', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', min: 0, max: 100 };
    assert.throws(
      () => buildCommandRequestPayload(readOnlyStream, 20),
      (err) => err instanceof WorkspaceApiError && err.code === 'COMMAND_INVALID',
    );

    const fanStream = { key: 'fan', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE' };
    assert.deepEqual(buildCommandRequestPayload(fanStream, true), {
      type: 'SET_VALUE',
      params: { key: 'fan', value: true },
    });
    assert.throws(
      () => buildCommandRequestPayload(fanStream, null),
      (err) => err instanceof WorkspaceApiError && err.code === 'COMMAND_INVALID',
    );

    const dimmerStream = { key: 'dimmer', type: 'NUMBER', channelKind: 'STATE', direction: 'WRITE', min: 0, max: 100 };
    assert.throws(
      () => buildCommandRequestPayload(dimmerStream, 101),
      (err) => err instanceof WorkspaceApiError && err.code === 'COMMAND_INVALID',
    );
    assert.deepEqual(buildCommandRequestPayload(dimmerStream, 0), {
      type: 'SET_VALUE',
      params: { key: 'dimmer', value: 0 },
    });

    const nowMs = Date.parse('2026-12-03T10:00:30.000Z');
    const freshDevice = {
      lifecycle: 'ACTIVE',
      connectivity: 'ONLINE',
      lastSeen: '2026-12-03T10:00:05.000Z',
      maintenance: 'NONE',
    };
    assert.equal(evaluateDeviceControlEligibility(freshDevice, 'SYNCED', nowMs).eligible, true);
    assert.equal(evaluateDeviceControlEligibility(freshDevice, 'UNSYNCED', nowMs).eligible, false);
    assert.equal(evaluateDeviceControlEligibility(freshDevice, null, nowMs).eligible, false);

    const staleDevice = { ...freshDevice, lastSeen: '2026-12-03T09:59:59.000Z' };
    assert.equal(evaluateDeviceControlEligibility(staleDevice, 'SYNCED', nowMs).eligible, false);

    assert.equal(
      canonicalizeJson({ b: 2, a: 1 }),
      canonicalizeJson({ a: 1, b: 2 }),
    );
    const h1 = await computeCanonicalBodyHash({ params: { value: true, key: 'fan' }, type: 'SET_VALUE' });
    const h2 = await computeCanonicalBodyHash({ type: 'SET_VALUE', params: { key: 'fan', value: true } });
    assert.equal(h1, h2);
  },
);

test('017–019 monotonic revision merge, WS invalidation gating, GPIO readback wording, and lookup 404 inconclusive',
  /** Kiểm tra chống ghi đè revision cũ, lọc event theo workspace/generation và xử lý lookup 404 / acknowledge-unknown. */
  async () => {
    const fixture = loadPinnedCommandFixture();
    const pendingAdmission = parseCommandDto(
      fixture.examples.find((e) => e.name === 'admission-and-identical-replay').payload,
    );
    const terminalSucceeded = parseCommandDto(
      fixture.examples.find((e) => e.name === 'lookup-terminal').payload,
    );
    const higherRevSameId = { ...terminalSucceeded, id: pendingAdmission.id, revision: 4 };

    assert.equal(mergeCommandRevision(higherRevSameId, pendingAdmission).revision, 4);
    assert.ok(formatCommandStatusSummary(terminalSucceeded).includes('GPIO/relay'));

    const timeoutCmd = parseCommandDto(
      fixture.examples.find((e) => e.name === 'uncertain-timeout').payload,
    );
    assert.ok(formatCommandStatusSummary(timeoutCmd).includes('TIMED_OUT / UNKNOWN'));

    const lateProofCmd = parseCommandDto(
      fixture.examples.find((e) => e.name === 'late-proof-keeps-unknown').payload,
    );
    assert.equal(lateProofCmd.outcome, 'UNKNOWN');
    assert.equal(lateProofCmd.resolutionStatus, 'DEVICE_CONFIRMED_LATE');

    const wsEvent = parseCommandUpdatedEvent(
      fixture.examples.find((e) => e.name === 'command-updated-refetch').payload,
    );
    assert.equal(evaluateCommandInvalidation(wsEvent, wsEvent.workspaceId, true, 0), 'SCOPED_GET');
    assert.equal(evaluateCommandInvalidation(wsEvent, wsEvent.workspaceId, false, 0), 'IGNORE');
    assert.equal(evaluateCommandInvalidation(wsEvent, WORKSPACE_B, true, 0), 'IGNORE');
    assert.equal(evaluateCommandInvalidation(wsEvent, wsEvent.workspaceId, true, wsEvent.revision), 'IGNORE');

    assert.throws(
      () => buildAcknowledgeUnknownPayload('   '),
      (err) => err instanceof WorkspaceApiError && err.code === 'VALIDATION_ERROR',
    );
    assert.deepEqual(
      buildAcknowledgeUnknownPayload(' Đã kiểm tra thực tế ', true, {
        key: 'fan',
        type: 'BOOLEAN',
        channelKind: 'STATE',
        direction: 'READ_WRITE',
      }),
      { reason: 'Đã kiểm tra thực tế', observedValue: true },
    );

    const origFetch = globalThis.fetch;
    globalThis.window ??= { setTimeout, clearTimeout };
    globalThis.fetch = async (url, init) => {
      const target = String(url);
      if (target.endsWith('/commands/lookup')) {
        return new Response(
          JSON.stringify({ error: { code: 'COMMAND_INTENT_NOT_FOUND', message: 'not found' } }),
          { status: 404 },
        );
      }
      if (target.endsWith('/acknowledge-unknown')) {
        const ifMatch = init.headers instanceof Headers ? init.headers.get('If-Match') : init.headers['If-Match'];
        assert.equal(ifMatch, '"3"');
        return new Response(
          JSON.stringify(fixture.examples.find((e) => e.name === 'manual-resolution-keeps-unknown').payload),
          { status: 200 },
        );
      }
      return new Response(JSON.stringify(pendingAdmission), { status: 202 });
    };

    try {
      const lookupMiss = await lookupDeviceCommandApi(CTX_A, DEVICE_ID, 'valid-idem-key-123456');
      assert.equal(lookupMiss, null);

      const submitted = await submitDeviceCommandApi(
        CTX_A,
        DEVICE_ID,
        { type: 'SET_VALUE', params: { key: 'fan', value: true } },
        'valid-idem-key-123456',
      );
      assert.equal(submitted.outcome, 'PENDING');

      const acked = await acknowledgeUnknownCommandApi(
        CTX_A,
        timeoutCmd.id,
        3,
        'ack-idem-key-123456',
        { reason: 'Đã kiểm tra thực tế' },
      );
      assert.equal(acked.outcome, 'UNKNOWN');
      assert.equal(acked.resolutionStatus, 'ACKNOWLEDGED_UNKNOWN');
    } finally {
      globalThis.fetch = origFetch;
    }
  },
);

test('018/067 ScopedPendingCommandStore isolates descriptors strictly by (accountId, workspaceId) and 24h expiry',
  /** Kiểm tra khóa descriptor cô lập tuyệt đối giữa account/workspace khác nhau và loại bỏ bản ghi quá 24h. */
  () => {
    const memMap = new Map();
    const storageAdapter = {
      getItem: (k) => memMap.get(k) ?? null,
      setItem: (k, v) => memMap.set(k, v),
      removeItem: (k) => memMap.delete(k),
    };
    const store = new ScopedPendingCommandStore(storageAdapter);
    const nowMs = Date.parse('2026-12-03T10:00:00.000Z');
    const hash = '0'.repeat(64);

    store.upsert(
      {
        accountId: ACCOUNT_A,
        workspaceId: WORKSPACE_A,
        deviceId: DEVICE_ID,
        actuatorKey: 'fan',
        idempotencyKey: 'key-workspace-a-123456',
        bodyHash: hash,
        requestedValue: true,
        submittedAt: '2026-12-03T09:55:00.000Z',
      },
      nowMs,
    );

    assert.equal(store.list(ACCOUNT_A, WORKSPACE_A, nowMs).length, 1);
    assert.equal(store.list(ACCOUNT_A, WORKSPACE_B, nowMs).length, 0);
    assert.equal(store.list(ACCOUNT_B, WORKSPACE_A, nowMs).length, 0);

    // Sau đúng 24h thì hết hạn descriptor chờ đối soát.
    const expiredMs = Date.parse('2026-12-04T09:56:00.000Z');
    assert.equal(store.list(ACCOUNT_A, WORKSPACE_A, expiredMs).length, 0);
  },
);

test('589 evaluateAuthoritativeCommandReadiness enforces SYNCED-only, v1 display-only lock, 0..30s monotonic window, and relock after transitions/rejections',
  /** Kiểm tra evaluator 589: chỉ SYNCED mới mở khóa, v1 bị khóa, cửa sổ lastSeen 0..30s dùng snapshotTime + monotonic elapsed dù Date.now lệch. */
  async () => {
    const {
      applyDevicePresenceSnapshot,
      applyDevicePresenceWsFrame,
      captureDevicePresenceSnapshotFetchContext,
      createDevicePresenceClientState,
      invalidateDevicePresenceSnapshotReadiness,
    } = await import('../src/features/devices/deviceContract.ts');

    const baseDevice = {
      lifecycle: 'ACTIVE',
      connectivity: 'ONLINE',
      lastSeen: '2026-12-03T10:00:00Z',
      maintenance: 'NONE',
      credentialStatus: 'ACTIVE',
    };
    const ctx = { authGeneration: 1, workspaceId: WORKSPACE_A, deviceId: DEVICE_ID };

    // (1) V1 display-only (không có clockStatus) -> khóa điều khiển dù ONLINE và WS ready.
    const v1Res = applyDevicePresenceSnapshot(
      createDevicePresenceClientState(ctx, { wsReady: true }),
      { authGeneration: 1, workspaceId: WORKSPACE_A, deviceId: DEVICE_ID, recoveryGeneration: 0 },
      {
        workspaceId: WORKSPACE_A,
        deviceId: DEVICE_ID,
        lifecycle: 'ACTIVE',
        connectivity: 'ONLINE',
        lastSeen: '2026-12-03T10:00:00Z',
        presenceVersion: 0,
        snapshotTime: '2026-12-03T10:00:10Z',
      },
      10_000,
    );
    const v1Readiness = evaluateAuthoritativeCommandReadiness({
      device: baseDevice,
      presenceState: v1Res.state,
      realtimeSyncReady: true,
      monotonicNowMs: 10_000,
    });
    assert.equal(v1Readiness.eligible, false);
    assert.ok(v1Readiness.reasons.some((r) => r.includes('v1 chỉ-hiển-thị')));

    // (2) Giá trị opaque khác exact `'SYNCED'` (vd `'UNSYNCED'`, `'SYNCED_DRAFT'`, `null`) -> bị khóa.
    for (const nonSyncedStatus of ['UNSYNCED', 'SYNCED_DRAFT', null]) {
      const nonSyncedState = applyDevicePresenceSnapshot(
        createDevicePresenceClientState(ctx, { wsReady: true }),
        { authGeneration: 1, workspaceId: WORKSPACE_A, deviceId: DEVICE_ID, recoveryGeneration: 0 },
        {
          workspaceId: WORKSPACE_A,
          deviceId: DEVICE_ID,
          lifecycle: 'ACTIVE',
          connectivity: 'ONLINE',
          lastSeen: '2026-12-03T10:00:00Z',
          presenceVersion: 1,
          snapshotTime: '2026-12-03T10:00:10Z',
          clockStatus: nonSyncedStatus,
        },
        10_000,
      ).state;
      const check = evaluateAuthoritativeCommandReadiness({
        device: baseDevice,
        presenceState: nonSyncedState,
        realtimeSyncReady: true,
        monotonicNowMs: 10_000,
      });
      assert.equal(check.eligible, false);
    }

    // (3) V2 với exact SYNCED ở presenceVersion=0: tuổi = (snapshotTime + elapsed) - lastSeen.
    // snapshotTime - lastSeen = 10s; tại +20s monotonic => tuổi đúng 30_000ms (hợp lệ), +20_001ms => 30_001ms (bị khóa).
    let syncedState = applyDevicePresenceSnapshot(
      createDevicePresenceClientState(ctx, { wsReady: true }),
      { authGeneration: 1, workspaceId: WORKSPACE_A, deviceId: DEVICE_ID, recoveryGeneration: 0 },
      {
        workspaceId: WORKSPACE_A,
        deviceId: DEVICE_ID,
        lifecycle: 'ACTIVE',
        connectivity: 'ONLINE',
        lastSeen: '2026-12-03T10:00:00Z',
        presenceVersion: 0,
        snapshotTime: '2026-12-03T10:00:10Z',
        clockStatus: 'SYNCED',
      },
      10_000,
    ).state;

    assert.equal(
      evaluateAuthoritativeCommandReadiness({
        device: baseDevice,
        presenceState: syncedState,
        realtimeSyncReady: true,
        monotonicNowMs: 30_000,
      }).eligible,
      true,
    );
    assert.equal(
      evaluateAuthoritativeCommandReadiness({
        device: baseDevice,
        presenceState: syncedState,
        realtimeSyncReady: true,
        monotonicNowMs: 30_001,
      }).eligible,
      false,
    );

    // (4) Guard quyền truy cập / writable target / bảo trì vẫn phải chặn kể cả khi SYNCED.
    assert.equal(
      evaluateAuthoritativeCommandReadiness({
        device: baseDevice,
        presenceState: syncedState,
        realtimeSyncReady: true,
        hasControlAccess: false,
        monotonicNowMs: 10_000,
      }).eligible,
      false,
    );
    assert.equal(
      evaluateAuthoritativeCommandReadiness({
        device: baseDevice,
        presenceState: syncedState,
        realtimeSyncReady: true,
        hasWritableTarget: false,
        monotonicNowMs: 10_000,
      }).eligible,
      false,
    );

    // (5) WS transition hợp lệ làm mất hiệu lực clockStatus cho tới khi refetch V2 mới; hoặc relock khi server trả 409/403.
    const transitionRes = applyDevicePresenceWsFrame(syncedState, {
      eventId: '00000000-0000-4000-8000-000000000801',
      type: 'device.presence.changed',
      workspaceId: WORKSPACE_A,
      resourceId: DEVICE_ID,
      revision: 1,
      occurredAt: '2026-12-03T10:00:12Z',
      data: {
        transitionId: '00000000-0000-4000-8000-000000000901',
        from: 'ONLINE',
        to: 'OFFLINE',
        reason: 'NORMAL',
        lastSeen: '2026-12-03T10:00:00Z',
        maintenanceJobId: null,
      },
    });
    assert.equal(transitionRes.outcome, 'TRANSITION_APPLIED');
    syncedState = transitionRes.state;
    assert.equal(
      evaluateAuthoritativeCommandReadiness({
        device: baseDevice,
        presenceState: syncedState,
        realtimeSyncReady: true,
        monotonicNowMs: 10_000,
      }).eligible,
      false,
    );

    const relocked = invalidateDevicePresenceSnapshotReadiness(
      applyDevicePresenceSnapshot(
        syncedState,
        captureDevicePresenceSnapshotFetchContext(syncedState),
        {
          workspaceId: WORKSPACE_A,
          deviceId: DEVICE_ID,
          lifecycle: 'ACTIVE',
          connectivity: 'ONLINE',
          lastSeen: '2026-12-03T10:00:14Z',
          presenceVersion: 2,
          snapshotTime: '2026-12-03T10:00:15Z',
          clockStatus: 'SYNCED',
        },
        15_000,
      ).state,
      false,
    );
    assert.equal(
      evaluateAuthoritativeCommandReadiness({
        device: baseDevice,
        presenceState: relocked,
        realtimeSyncReady: true,
        monotonicNowMs: 15_000,
      }).eligible,
      false,
    );
  },
);
