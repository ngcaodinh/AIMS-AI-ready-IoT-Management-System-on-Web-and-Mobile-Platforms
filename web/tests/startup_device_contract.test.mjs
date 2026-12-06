import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import {
  applyDevicePresenceSnapshot,
  applyDevicePresenceWsFrame,
  buildDevicePresenceStateKey,
  canClaimUsbCredential,
  captureDevicePresenceSnapshotFetchContext,
  createDevicePresenceClientState,
  estimatePresenceServerNowMs,
  formatDeviceClockStatus,
  invalidateDevicePresenceSnapshotReadiness,
  markDevicePresenceReconnect,
  parseClaimCredentialResponse,
  parseClockBearingDevicePresenceSnapshot,
  parseCreateCredentialResponse,
  parseCredentialBundle,
  parseDevicePresenceChangedFrame,
  parseDevicePresenceChangedFrameJsonText,
  parseDevicePresenceSnapshot,
  parseDevicePresenceSnapshotJsonText,
  parseProvisioningPollResponse,
  setDevicePresenceTransportReady,
} from '../src/features/devices/deviceContract.ts';
import { WorkspaceApiError } from '../src/features/workspace/workspaceApi.ts';

const WORKSPACE_A = '00000000-0000-4000-8000-000000000101';
const WORKSPACE_B = '00000000-0000-4000-8000-000000000102';
const DEVICE_A = '00000000-0000-4000-8000-000000000201';
const DEVICE_B = '00000000-0000-4000-8000-000000000202';
const OP_UUID = '00000000-0000-4000-8000-000000000301';
const CRED_UUID = '00000000-0000-4000-8000-000000000401';
const VERSION_UUID = '00000000-0000-4000-8000-000000000501';

/**
 * Tạo frame WS v1 `device.presence.changed` tổng hợp theo schema G1 để kiểm thử thuần túy.
 * Input
 * Param: overrides — các trường ghi đè phục vụ từng kịch bản test.
 * Output: object frame hợp lệ mặc định từ `ONLINE -> OFFLINE` tại revision 2.
 */
function makePresenceFrame(overrides = {}) {
  const { data: dataOverrides, ...topOverrides } = overrides;
  return {
    eventId: '00000000-0000-4000-8000-000000000601',
    type: 'device.presence.changed',
    workspaceId: WORKSPACE_A,
    resourceId: DEVICE_A,
    revision: 2,
    occurredAt: '2026-12-02T09:00:00Z',
    data: {
      transitionId: '00000000-0000-4000-8000-000000000701',
      from: 'ONLINE',
      to: 'OFFLINE',
      reason: 'NORMAL',
      lastSeen: '2026-12-02T08:59:29Z',
      maintenanceJobId: null,
      ...dataOverrides,
    },
    ...topOverrides,
  };
}

/**
 * Tạo snapshot presence v1 tổng hợp theo `DevicePresenceSnapshot` trong contract G1.
 * Input
 * Param: overrides — các trường ghi đè cho từng tình huống kiểm thử.
 * Output: snapshot v1 mặc định ở `ACTIVE` / `ONLINE` với `presenceVersion: 1`.
 */
function makePresenceSnapshot(overrides = {}) {
  return {
    workspaceId: WORKSPACE_A,
    deviceId: DEVICE_A,
    lifecycle: 'ACTIVE',
    connectivity: 'ONLINE',
    lastSeen: '2026-12-02T08:59:00Z',
    presenceVersion: 1,
    snapshotTime: '2026-12-02T08:59:05Z',
    ...overrides,
  };
}

test('WS v1 presence frame parser accepts golden fixtures and strictly rejects invalid shapes, trailing newlines, clockStatus, and unsafe revisions',
  /** Kiểm tra parser WS v1 khớp fixture `device-presence-changed.v1.json`, từ chối mọi frame bị cấm, `clockStatus` lén thêm vào v1 và số revision không an toàn. */
  () => {
    const fixtureRaw = readFileSync(
      new URL('../../contracts/fixtures/messaging/device-presence-changed.v1.json', import.meta.url),
      'utf8',
    );
    const fixture = JSON.parse(fixtureRaw);

    for (const scenario of fixture.scenarios) {
      if (scenario.wsFrame) {
        const parsed = parseDevicePresenceChangedFrame(scenario.wsFrame);
        assert.equal(parsed.type, 'device.presence.changed');
        assert.equal(parsed.resourceId, scenario.wsFrame.resourceId);
      }
      if (scenario.given?.committedSequence) {
        for (const frame of scenario.given.committedSequence) {
          const parsed = parseDevicePresenceChangedFrame(frame);
          assert.equal(parsed.type, 'device.presence.changed');
        }
      }
      if (scenario.given?.snapshotRefetchResponse) {
        const parsedSnap = parseDevicePresenceSnapshot(scenario.given.snapshotRefetchResponse);
        assert.equal(parsedSnap.presenceVersion, scenario.given.snapshotRefetchResponse.presenceVersion);
      }
    }

    for (const rejected of fixture.rejectedWsFrames) {
      assert.throws(
        () => parseDevicePresenceChangedFrame(rejected.frame),
        (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
        rejected.id,
      );
    }

    // Chèn `clockStatus` vào WS v1 envelope hoặc `data` đều phải bị từ chối.
    const withOuterClock = makePresenceFrame({ clockStatus: 'SYNCED' });
    const withDataClock = makePresenceFrame({ data: { clockStatus: 'SYNCED' } });
    for (const bad of [withOuterClock, withDataClock]) {
      assert.throws(
        () => parseDevicePresenceChangedFrame(bad),
        (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
      );
    }

    // Từ chối trailing `\r\n`, unsafe integer token (bị JSON.parse làm tròn) và duplicate key trên raw JSON text.
    const unsafeJson = JSON.stringify(makePresenceFrame()).replace('"revision":2', '"revision":9007199254740993');
    assert.throws(
      () => parseDevicePresenceChangedFrameJsonText(unsafeJson),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
    const dupKeyJson = JSON.stringify(makePresenceFrame()).replace('"revision":2', '"revision":2,"revision":3');
    assert.throws(
      () => parseDevicePresenceChangedFrameJsonText(dupKeyJson),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
    const crlfUuid = makePresenceFrame({ eventId: '00000000-0000-4000-8000-000000000601\r\n' });
    assert.throws(
      () => parseDevicePresenceChangedFrame(crlfUuid),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
  },
);

test('presence snapshot parsers separate strict v1 from versioned v2 clock-bearing snapshot and treat clockStatus as nullable opaque metadata',
  /** Kiểm tra v1 snapshot từ chối `clockStatus`, bản v2 khớp fixture `clockSnapshotDraft` dùng `clockStatus` làm discriminator không có `schemaVersion`, null hiển thị UNKNOWN và phát hiện unsafe `presenceVersion`. */
  () => {
    const fixtureRaw = readFileSync(
      new URL('../../contracts/fixtures/messaging/device-presence-changed.v1.json', import.meta.url),
      'utf8',
    );
    const fixture = JSON.parse(fixtureRaw);
    const orderingScenario = fixture.scenarios.find((s) => s.id === 'CT-PRESENCE-001-ORDERING-STALE-AND-GAP');
    assert.ok(orderingScenario);
    const legacyFromFixture = orderingScenario.given.snapshotRefetchResponse;

    const v1FromFixture = parseDevicePresenceSnapshot(legacyFromFixture);
    assert.equal(v1FromFixture.presenceVersion, 3);
    const v1FromText = parseDevicePresenceSnapshotJsonText(JSON.stringify(legacyFromFixture));
    assert.equal('clockStatus' in v1FromText, false);

    const v1 = parseDevicePresenceSnapshot(makePresenceSnapshot({ lastSeen: null, connectivity: 'UNKNOWN' }));
    assert.equal(v1.connectivity, 'UNKNOWN');
    assert.equal(v1.lastSeen, null);

    // V1 không được phép chứa `clockStatus` trực tiếp nếu chưa nâng version schema riêng.
    assert.throws(
      () => parseDevicePresenceSnapshot(makePresenceSnapshot({ clockStatus: 'SYNCED' })),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    // Đối chiếu toàn bộ case `clockSnapshot` (hoặc `clockSnapshotDraft` trên baseline cũ) trong shared fixture.
    const clockCases = (fixture.clockSnapshot ?? fixture.clockSnapshotDraft)?.cases ?? [];
    assert.ok(clockCases.length > 0);
    for (const draftCase of clockCases) {
      const candidate = { ...legacyFromFixture, clockStatus: draftCase.clockStatus };
      assert.throws(
        () => parseDevicePresenceSnapshot(candidate),
        (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
        `v1 must reject ${draftCase.id}`,
      );
      if (draftCase.valid) {
        const parsedObj = parseClockBearingDevicePresenceSnapshot(candidate);
        const parsedText = parseDevicePresenceSnapshotJsonText(JSON.stringify(candidate));
        assert.equal(parsedObj.clockStatus, draftCase.clockStatus);
        assert.equal('clockStatus' in parsedText && parsedText.clockStatus, draftCase.clockStatus);
      } else {
        assert.throws(
          () => parseClockBearingDevicePresenceSnapshot(candidate),
          (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
          `v2 must reject ${draftCase.id}`,
        );
        assert.throws(
          () => parseDevicePresenceSnapshotJsonText(JSON.stringify(candidate)),
          (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
          `v2 text must reject ${draftCase.id}`,
        );
      }
    }

    // `DevicePresenceSnapshotV2Draft` đặt `additionalProperties: false` và không có `schemaVersion` trên wire.
    assert.throws(
      () => parseClockBearingDevicePresenceSnapshot({
        schemaVersion: 2,
        ...legacyFromFixture,
        clockStatus: 'UNSYNCED',
      }),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
    assert.throws(
      () => parseDevicePresenceSnapshotJsonText(JSON.stringify({
        schemaVersion: 2,
        ...legacyFromFixture,
        clockStatus: 'UNSYNCED',
      })),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
    assert.throws(
      () => parseClockBearingDevicePresenceSnapshot(legacyFromFixture),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    const v2Null = parseClockBearingDevicePresenceSnapshot({
      ...makePresenceSnapshot(),
      clockStatus: null,
    });
    assert.equal(v2Null.clockStatus, null);
    assert.equal(formatDeviceClockStatus(v2Null.clockStatus), 'UNKNOWN');

    const longOpaqueStatus = `SYNCED_${'A'.repeat(70)}`;
    const v2LongOpaque = parseClockBearingDevicePresenceSnapshot({
      ...makePresenceSnapshot({ presenceVersion: 0 }),
      clockStatus: longOpaqueStatus,
    });
    assert.equal(v2LongOpaque.presenceVersion, 0);
    assert.equal(v2LongOpaque.clockStatus, longOpaqueStatus);
    assert.equal(formatDeviceClockStatus(v2LongOpaque.clockStatus), longOpaqueStatus);

    const v2SyncedZero = parseClockBearingDevicePresenceSnapshot({
      ...makePresenceSnapshot({ presenceVersion: 0 }),
      clockStatus: 'SYNCED',
    });
    assert.equal(v2SyncedZero.presenceVersion, 0);
    assert.equal(v2SyncedZero.clockStatus, 'SYNCED');

    const unsafeSnapshotText = JSON.stringify(makePresenceSnapshot()).replace(
      '"presenceVersion":1',
      '"presenceVersion":9007199254740993',
    );
    assert.throws(
      () => parseDevicePresenceSnapshotJsonText(unsafeSnapshotText),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
  },
);

test('client presence state keys by authGeneration/workspace/device, enforces contiguous ordering, gap refetch, stale drops, and delayed-fetch isolation',
  /** Kiểm tra state máy khách khóa theo (authGeneration, workspaceId, deviceId), dedupe eventId, drop stale <= appliedVersion, refetch khi gap/prior mismatch/unsafe revision/reconnect và bỏ fetch cũ. */
  () => {
    const ctx1 = { authGeneration: 1, workspaceId: WORKSPACE_A, deviceId: DEVICE_A };
    assert.equal(buildDevicePresenceStateKey(ctx1), `1:${WORKSPACE_A}:${DEVICE_A}`);

    let state = createDevicePresenceClientState(ctx1, { wsReady: false });
    assert.equal(state.requiresSnapshotRefetch, true);
    assert.equal(formatDeviceClockStatus(state.clockStatus), 'UNKNOWN');

    // Trước AUTHENTICATED / subscription ack phải drop frame mà không đổi state.
    const preAuth = applyDevicePresenceWsFrame(state, makePresenceFrame({ revision: 2 }));
    assert.equal(preAuth.outcome, 'TRANSPORT_NOT_READY_DROPPED');
    assert.equal(preAuth.state.appliedVersion, null);

    state = setDevicePresenceTransportReady(state, true);

    // Chưa có snapshot ban đầu -> yêu cầu fetch snapshot trước khi áp dụng transition.
    const beforeSnap = applyDevicePresenceWsFrame(state, makePresenceFrame({ revision: 2 }));
    assert.equal(beforeSnap.outcome, 'SNAPSHOT_REFETCH_PENDING_DROPPED');
    assert.equal(beforeSnap.shouldRefetchSnapshot, true);

    // Áp dụng snapshot v2 bản 1 với clockStatus='SYNCED' tại revision 1, connectivity='ONLINE'.
    const snapInit = applyDevicePresenceSnapshot(state, ctx1, {
      ...makePresenceSnapshot({ connectivity: 'ONLINE', presenceVersion: 1 }),
      clockStatus: 'SYNCED',
    });
    assert.equal(snapInit.outcome, 'SNAPSHOT_APPLIED');
    state = snapInit.state;
    assert.equal(state.appliedVersion, 1);
    assert.equal(state.clockStatus, 'SYNCED');
    assert.equal(state.clockSnapshotInvalidated, false);

    // Gap (nhận revision 3 khi đang ở 1) -> giữ nguyên revision=1 & connectivity='ONLINE', bật requiresSnapshotRefetch.
    const gapRes = applyDevicePresenceWsFrame(state, makePresenceFrame({
      eventId: '00000000-0000-4000-8000-000000000603',
      revision: 3,
      data: {
        transitionId: '00000000-0000-4000-8000-000000000703',
        from: 'OFFLINE',
        to: 'ONLINE',
      },
    }));
    assert.equal(gapRes.outcome, 'GAP_DETECTED_REFETCH_SNAPSHOT');
    assert.equal(gapRes.shouldRefetchSnapshot, true);
    assert.equal(gapRes.state.appliedVersion, 1);
    assert.equal(gapRes.state.connectivity, 'ONLINE');
    state = gapRes.state;

    // Fetch snapshot từ context cũ (authGeneration 0 hoặc workspace B) phải bị bỏ qua hoàn toàn.
    const staleCtxFetch = applyDevicePresenceSnapshot(
      state,
      { authGeneration: 0, workspaceId: WORKSPACE_A, deviceId: DEVICE_A },
      makePresenceSnapshot({ connectivity: 'OFFLINE', presenceVersion: 5 }),
    );
    assert.equal(staleCtxFetch.outcome, 'STALE_CONTEXT_FETCH_IGNORED');
    assert.equal(staleCtxFetch.state.appliedVersion, 1);

    // Fetch snapshot đúng ngữ cảnh tại presenceVersion 3 (ONLINE) -> áp dụng và xóa gap flag.
    const snap3 = applyDevicePresenceSnapshot(
      state,
      ctx1,
      makePresenceSnapshot({ connectivity: 'ONLINE', presenceVersion: 3 }),
    );
    assert.equal(snap3.outcome, 'SNAPSHOT_APPLIED');
    state = snap3.state;
    assert.equal(state.appliedVersion, 3);
    assert.equal(state.requiresSnapshotRefetch, false);
    assert.equal(state.clockStatus, null);

    // Frame revision 2 đến muộn sau snapshot 3 -> drop không hạ cấp state.
    const staleFrame = applyDevicePresenceWsFrame(state, makePresenceFrame({ revision: 2 }));
    assert.equal(staleFrame.outcome, 'STALE_REVISION_DROPPED');
    assert.equal(staleFrame.shouldRefetchSnapshot, false);
    assert.equal(staleFrame.state.appliedVersion, 3);
    assert.equal(staleFrame.state.connectivity, 'ONLINE');

    // Frame từ workspace/device khác hoặc authGeneration khác -> từ chối, không mutate state, không trigger refetch.
    const foreignDevice = applyDevicePresenceWsFrame(state, makePresenceFrame({
      resourceId: DEVICE_B,
      revision: 4,
    }));
    assert.equal(foreignDevice.outcome, 'FOREIGN_SCOPE_REJECTED');
    assert.equal(foreignDevice.shouldRefetchSnapshot, false);

    const foreignWorkspace = applyDevicePresenceWsFrame(state, makePresenceFrame({
      workspaceId: WORKSPACE_B,
      revision: 4,
    }));
    assert.equal(foreignWorkspace.outcome, 'FOREIGN_SCOPE_REJECTED');
    assert.equal(foreignWorkspace.shouldRefetchSnapshot, false);

    const staleAuthContextFrame = applyDevicePresenceWsFrame(
      state,
      makePresenceFrame({ revision: 4 }),
      { authGeneration: 0, workspaceId: WORKSPACE_A, deviceId: DEVICE_A },
    );
    assert.equal(staleAuthContextFrame.outcome, 'STALE_CONTEXT_REJECTED');
    assert.equal(staleAuthContextFrame.shouldRefetchSnapshot, false);

    // Nạp snapshot v2 có clockStatus='UNSYNCED' tại version 3 để xác nhận clockStatus không chặn ordering/liveness.
    const snapClock = applyDevicePresenceSnapshot(state, ctx1, {
      ...makePresenceSnapshot({ connectivity: 'ONLINE', presenceVersion: 3 }),
      clockStatus: 'UNSYNCED',
    });
    state = snapClock.state;

    // Transition liên tiếp revision 4 (ONLINE -> OFFLINE, OTA_MAINTENANCE) -> hợp lệ, giữ nguyên lifecycle ACTIVE, đánh dấu clockSnapshotInvalidated.
    const jobId = '00000000-0000-4000-8000-000000000888';
    const nextTransition = applyDevicePresenceWsFrame(state, makePresenceFrame({
      eventId: '00000000-0000-4000-8000-000000000604',
      revision: 4,
      data: {
        transitionId: '00000000-0000-4000-8000-000000000704',
        from: 'ONLINE',
        to: 'OFFLINE',
        reason: 'OTA_MAINTENANCE',
        lastSeen: '2026-12-02T09:05:00Z',
        maintenanceJobId: jobId,
      },
    }));
    assert.equal(nextTransition.outcome, 'TRANSITION_APPLIED');
    state = nextTransition.state;
    assert.equal(state.appliedVersion, 4);
    assert.equal(state.connectivity, 'OFFLINE');
    assert.equal(state.lifecycle, 'ACTIVE');
    assert.equal(state.lastTransitionReason, 'OTA_MAINTENANCE');
    assert.equal(state.lastMaintenanceJobId, jobId);
    assert.equal(state.clockSnapshotInvalidated, true);

    // Redelivery cùng eventId -> dedupe drop.
    const dupEvent = applyDevicePresenceWsFrame(state, makePresenceFrame({
      eventId: '00000000-0000-4000-8000-000000000604',
      revision: 4,
    }));
    assert.equal(dupEvent.outcome, 'DUPLICATE_EVENT_ID_DROPPED');

    // Prior state không khớp (revision 5 nhưng `from: 'ONLINE'` khi client đang `OFFLINE`) -> refetch snapshot.
    const inconsistentPrior = applyDevicePresenceWsFrame(state, makePresenceFrame({
      eventId: '00000000-0000-4000-8000-000000000605',
      revision: 5,
      data: {
        transitionId: '00000000-0000-4000-8000-000000000705',
        from: 'ONLINE',
        to: 'OFFLINE',
      },
    }));
    assert.equal(inconsistentPrior.outcome, 'INCONSISTENT_PRIOR_STATE_REFETCH_SNAPSHOT');
    assert.equal(inconsistentPrior.shouldRefetchSnapshot, true);
    assert.equal(inconsistentPrior.state.appliedVersion, 4);

    // Unsafe numeric revision trong raw JSON text thuộc current context -> bắt refetch snapshot và giữ state an toàn.
    const unsafeRevRaw = JSON.stringify(makePresenceFrame({
      eventId: '00000000-0000-4000-8000-000000000606',
    })).replace('"revision":2', '"revision":9007199254740993');
    const unsafeRes = applyDevicePresenceWsFrame(state, unsafeRevRaw);
    assert.equal(unsafeRes.outcome, 'UNSAFE_REVISION_REFETCH_SNAPSHOT');
    assert.equal(unsafeRes.shouldRefetchSnapshot, true);
    assert.equal(unsafeRes.state.appliedVersion, 4);

    // Reconnect đánh dấu cần refetch snapshot và chặn transition kế tiếp cho tới khi đồng bộ snapshot mới.
    const reconnected = markDevicePresenceReconnect(snapClock.state);
    assert.equal(reconnected.requiresSnapshotRefetch, true);
    const afterReconnect = applyDevicePresenceWsFrame(reconnected, makePresenceFrame({
      eventId: '00000000-0000-4000-8000-000000000607',
      revision: 4,
    }));
    assert.equal(afterReconnect.outcome, 'SNAPSHOT_REFETCH_PENDING_DROPPED');
    assert.equal(afterReconnect.shouldRefetchSnapshot, true);

    // Snapshot cũ hơn appliedVersion hiện tại không được rollback state.
    const olderSnap = applyDevicePresenceSnapshot(state, ctx1, makePresenceSnapshot({
      connectivity: 'ONLINE',
      presenceVersion: 3,
    }));
    assert.equal(olderSnap.outcome, 'STALE_SNAPSHOT_IGNORED');
    assert.equal(olderSnap.state.appliedVersion, 4);
    assert.equal(olderSnap.state.connectivity, 'OFFLINE');
  },
);

test('presence recovery retains highest valid scoped revision observed while pending and rejects stale snapshots that would clear the gap',
  /** Kiểm tra khi phát hiện gap ở revision 3 và frame 4 tới trong lúc chờ HTTP snapshot, state giữ revision 4, bỏ qua snapshot 3 để không xóa gap trước khi snapshot 4 tới. */
  () => {
    const fixtureRaw = readFileSync(
      new URL('../../contracts/fixtures/messaging/device-presence-changed.v1.json', import.meta.url),
      'utf8',
    );
    const fixture = JSON.parse(fixtureRaw);
    const ordering = fixture.scenarios.find((s) => s.id === 'CT-PRESENCE-001-ORDERING-STALE-AND-GAP');
    assert.ok(ordering);

    const ctx = { authGeneration: 1, workspaceId: WORKSPACE_A, deviceId: DEVICE_A };
    let state = createDevicePresenceClientState(ctx, { wsReady: true });
    state = applyDevicePresenceSnapshot(
      state,
      ctx,
      makePresenceSnapshot({ connectivity: 'ONLINE', presenceVersion: 1 }),
    ).state;
    assert.equal(state.appliedVersion, 1);

    // Frame revision 3 gây gap -> requiresSnapshotRefetch=true, ghi nhận đã thấy revision 3.
    const gap3 = applyDevicePresenceWsFrame(state, ordering.given.committedSequence[1]);
    assert.equal(gap3.outcome, 'GAP_DETECTED_REFETCH_SNAPSHOT');
    assert.equal(gap3.shouldRefetchSnapshot, true);
    state = gap3.state;
    assert.equal(state.requiresSnapshotRefetch, true);
    assert.equal(state.highestObservedRevision, 3);

    // Trong lúc chờ HTTP snapshot, frame revision 4 hợp lệ cùng scope tới -> giữ highestObservedRevision=4.
    const pending4 = applyDevicePresenceWsFrame(state, makePresenceFrame({
      eventId: '00000000-0000-4000-8000-000000000604',
      revision: 4,
      data: {
        transitionId: '00000000-0000-4000-8000-000000000704',
        from: 'ONLINE',
        to: 'OFFLINE',
      },
    }));
    assert.equal(pending4.outcome, 'SNAPSHOT_REFETCH_PENDING_DROPPED');
    assert.equal(pending4.shouldRefetchSnapshot, true);
    state = pending4.state;
    assert.equal(state.highestObservedRevision, 4);

    // Frame revision thấp hơn (2) hoặc frame ngoại lai/không hợp lệ không được hạ hoặc làm nhiễm highestObservedRevision.
    const pending2 = applyDevicePresenceWsFrame(state, ordering.given.committedSequence[0]);
    assert.equal(pending2.outcome, 'SNAPSHOT_REFETCH_PENDING_DROPPED');
    assert.equal(pending2.state.highestObservedRevision, 4);

    const foreign5 = applyDevicePresenceWsFrame(state, makePresenceFrame({
      eventId: '00000000-0000-4000-8000-000000000605',
      resourceId: DEVICE_B,
      revision: 5,
    }));
    assert.equal(foreign5.outcome, 'FOREIGN_SCOPE_REJECTED');
    assert.equal(foreign5.state.highestObservedRevision, 4);

    // Snapshot revision 3 từ fixture (bắt được trước khi revision 4 tới) không đủ phủ revision 4 -> phải bị từ chối và giữ nguyên gap.
    const staleSnap3 = applyDevicePresenceSnapshot(state, ctx, ordering.given.snapshotRefetchResponse);
    assert.equal(staleSnap3.outcome, 'STALE_SNAPSHOT_IGNORED');
    assert.equal(staleSnap3.state.appliedVersion, 1);
    assert.equal(staleSnap3.state.requiresSnapshotRefetch, true);
    assert.equal(staleSnap3.state.highestObservedRevision, 4);

    // Snapshot revision 4 mới đủ phủ highestObservedRevision và xóa cờ chờ refetch.
    const coveringSnap4 = applyDevicePresenceSnapshot(
      state,
      ctx,
      {
        ...makePresenceSnapshot({
          connectivity: 'OFFLINE',
          presenceVersion: 4,
          snapshotTime: '2026-12-02T09:02:00Z',
        }),
        clockStatus: 'UNSYNCED',
      },
    );
    assert.equal(coveringSnap4.outcome, 'SNAPSHOT_APPLIED');
    assert.equal(coveringSnap4.state.appliedVersion, 4);
    assert.equal(coveringSnap4.state.highestObservedRevision, 4);
    assert.equal(coveringSnap4.state.requiresSnapshotRefetch, false);
    assert.equal(coveringSnap4.state.connectivity, 'OFFLINE');
    assert.equal(coveringSnap4.state.clockStatus, 'UNSYNCED');
  },
);

test('presence snapshot rejects older snapshotTime at equal presenceVersion so stale clock evidence cannot overwrite newer projection',
  /** Kiểm tra ở cùng `presenceVersion`, snapshot có `snapshotTime` cũ hơn (kể cả chênh dưới 1 ms) bị từ chối để không ghi đè `clockStatus: null` bằng `SYNCED` cũ. */
  () => {
    const ctx = { authGeneration: 1, workspaceId: WORKSPACE_A, deviceId: DEVICE_A };
    let state = createDevicePresenceClientState(ctx, { wsReady: true });

    // Nhận trước snapshot mới hơn ở revision 4 với clockStatus=null (bằng chứng cũ đã bị thay thế).
    const newerSnap = applyDevicePresenceSnapshot(state, ctx, {
      ...makePresenceSnapshot({
        presenceVersion: 4,
        snapshotTime: '2026-12-02T09:05:10.000000200Z',
      }),
      clockStatus: null,
    });
    assert.equal(newerSnap.outcome, 'SNAPSHOT_APPLIED');
    state = newerSnap.state;
    assert.equal(state.clockStatus, null);

    // Snapshot đến muộn ở cùng revision 4 nhưng snapshotTime cũ hơn (kể cả mức nanosecond hoặc giây) -> bị bỏ qua.
    const olderNanoSnap = applyDevicePresenceSnapshot(state, ctx, {
      ...makePresenceSnapshot({
        presenceVersion: 4,
        snapshotTime: '2026-12-02T09:05:10.000000100Z',
      }),
      clockStatus: 'SYNCED',
    });
    assert.equal(olderNanoSnap.outcome, 'STALE_SNAPSHOT_IGNORED');
    assert.equal(olderNanoSnap.state.clockStatus, null);
    assert.equal(olderNanoSnap.state.snapshotTime, '2026-12-02T09:05:10.000000200Z');

    const olderSecSnap = applyDevicePresenceSnapshot(state, ctx, {
      ...makePresenceSnapshot({
        presenceVersion: 4,
        snapshotTime: '2026-12-02T09:05:05Z',
      }),
      clockStatus: 'SYNCED',
    });
    assert.equal(olderSecSnap.outcome, 'STALE_SNAPSHOT_IGNORED');
    assert.equal(olderSecSnap.state.clockStatus, null);

    // Snapshot mới hơn thực sự ở cùng revision 4 -> được áp dụng để cập nhật clockStatus.
    const fresherClockSnap = applyDevicePresenceSnapshot(state, ctx, {
      ...makePresenceSnapshot({
        presenceVersion: 4,
        snapshotTime: '2026-12-02T09:05:11Z',
      }),
      clockStatus: 'UNSYNCED',
    });
    assert.equal(fresherClockSnap.outcome, 'SNAPSHOT_APPLIED');
    assert.equal(fresherClockSnap.state.clockStatus, 'UNSYNCED');
    assert.equal(fresherClockSnap.state.snapshotTime, '2026-12-02T09:05:11Z');
  },
);

test('presence state defaults wsReady to false, gates unsafe revisions before transport ready, fences pre-reconnect fetches, and invalidates nullable V2 clock projections on transitions',
  /** Kiểm tra 3 bảo vệ mới: wsReady mặc định false (chặn cả unsafe revision trước AUTHENTICATED/ack), recoveryGeneration chặn snapshot trước reconnect và transition làm mất hiệu lực V2 clockStatus=null. */
  () => {
    const ctx = { authGeneration: 1, workspaceId: WORKSPACE_A, deviceId: DEVICE_A };

    // (1) Mặc định wsReady phải là false; kể cả sau khi có snapshot, frame hợp lệ hay unsafe revision đều phải bị drop trước khi mở transport.
    let state = createDevicePresenceClientState(ctx);
    assert.equal(state.wsReady, false);
    assert.equal(state.requiresSnapshotRefetch, true);
    assert.equal(state.recoveryGeneration, 0);

    // Áp dụng V2 snapshot offline với clockStatus: null rõ ràng (có trường clockStatus nên hasClockProjection=true).
    const initialSnap = applyDevicePresenceSnapshot(state, captureDevicePresenceSnapshotFetchContext(state), {
      ...makePresenceSnapshot({
        connectivity: 'OFFLINE',
        presenceVersion: 1,
        snapshotTime: '2026-12-02T09:00:00Z',
      }),
      clockStatus: null,
    });
    assert.equal(initialSnap.outcome, 'SNAPSHOT_APPLIED');
    state = initialSnap.state;
    assert.equal(state.requiresSnapshotRefetch, false);
    assert.equal(state.hasClockProjection, true);
    assert.equal(state.clockStatus, null);
    assert.equal(state.clockSnapshotInvalidated, false);

    // Khi wsReady=false, frame liên tiếp hoặc frame mang unsafe numeric revision không được đổi state hay bật requiresSnapshotRefetch.
    const gatedValidFrame = applyDevicePresenceWsFrame(state, makePresenceFrame({
      eventId: '00000000-0000-4000-8000-000000000611',
      revision: 2,
      data: {
        transitionId: '00000000-0000-4000-8000-000000000711',
        from: 'OFFLINE',
        to: 'ONLINE',
      },
    }));
    assert.equal(gatedValidFrame.outcome, 'TRANSPORT_NOT_READY_DROPPED');
    assert.equal(gatedValidFrame.shouldRefetchSnapshot, false);
    assert.equal(gatedValidFrame.state.appliedVersion, 1);
    assert.equal(gatedValidFrame.state.requiresSnapshotRefetch, false);

    const gatedUnsafeRaw = JSON.stringify(makePresenceFrame({
      eventId: '00000000-0000-4000-8000-000000000612',
    })).replace('"revision":2', '"revision":9007199254740993');
    const gatedUnsafeRes = applyDevicePresenceWsFrame(state, gatedUnsafeRaw);
    assert.equal(gatedUnsafeRes.outcome, 'TRANSPORT_NOT_READY_DROPPED');
    assert.equal(gatedUnsafeRes.shouldRefetchSnapshot, false);
    assert.equal(gatedUnsafeRes.state.requiresSnapshotRefetch, false);

    // Chỉ sau khi transport được đánh dấu sẵn sàng mới xử lý frame hoặc yêu cầu refetch với unsafe revision.
    state = setDevicePresenceTransportReady(state, true);

    // Frame đúng scope nhưng thiếu eventId/occurredAt/data với revision: 0 phải bị loại như INVALID_FRAME_REJECTED, không bật recovery hay chặn transition hợp lệ kế tiếp.
    const malformedRevZero = applyDevicePresenceWsFrame(state, {
      type: 'device.presence.changed',
      workspaceId: WORKSPACE_A,
      resourceId: DEVICE_A,
      revision: 0,
    });
    assert.equal(malformedRevZero.outcome, 'INVALID_FRAME_REJECTED');
    assert.equal(malformedRevZero.shouldRefetchSnapshot, false);
    assert.equal(malformedRevZero.state.requiresSnapshotRefetch, false);
    state = malformedRevZero.state;

    // Frame đúng scope có unsafe revision nhưng transition data sai hợp đồng (OFFLINE -> OFFLINE) cũng phải bị loại như INVALID_FRAME_REJECTED.
    const malformedUnsafeDataRaw = JSON.stringify(makePresenceFrame({
      eventId: '00000000-0000-4000-8000-000000000615',
      data: {
        transitionId: '00000000-0000-4000-8000-000000000715',
        from: 'OFFLINE',
        to: 'OFFLINE',
      },
    })).replace('"revision":2', '"revision":9007199254740993');
    const malformedUnsafeRes = applyDevicePresenceWsFrame(state, malformedUnsafeDataRaw);
    assert.equal(malformedUnsafeRes.outcome, 'INVALID_FRAME_REJECTED');
    assert.equal(malformedUnsafeRes.shouldRefetchSnapshot, false);
    assert.equal(malformedUnsafeRes.state.requiresSnapshotRefetch, false);
    state = malformedUnsafeRes.state;

    // Ngược lại, frame có envelope và transition data hợp lệ nhưng mang unsafe numeric revision (hoặc revision 0) vẫn phải yêu cầu refetch snapshot.
    const unsafeWhenReady = applyDevicePresenceWsFrame(state, gatedUnsafeRaw);
    assert.equal(unsafeWhenReady.outcome, 'UNSAFE_REVISION_REFETCH_SNAPSHOT');
    assert.equal(unsafeWhenReady.shouldRefetchSnapshot, true);
    assert.equal(unsafeWhenReady.state.requiresSnapshotRefetch, true);

    const revZeroValidEnvelope = applyDevicePresenceWsFrame(state, makePresenceFrame({
      eventId: '00000000-0000-4000-8000-000000000616',
      revision: 0,
      data: {
        transitionId: '00000000-0000-4000-8000-000000000716',
        from: 'OFFLINE',
        to: 'ONLINE',
      },
    }));
    assert.equal(revZeroValidEnvelope.outcome, 'UNSAFE_REVISION_REFETCH_SNAPSHOT');
    assert.equal(revZeroValidEnvelope.shouldRefetchSnapshot, true);
    assert.equal(revZeroValidEnvelope.state.requiresSnapshotRefetch, true);

    // (3) Transition hợp lệ từ V2 snapshot có `clockStatus: null` phải đánh dấu `clockSnapshotInvalidated: true`.
    const onlineTransition = applyDevicePresenceWsFrame(state, makePresenceFrame({
      eventId: '00000000-0000-4000-8000-000000000613',
      revision: 2,
      data: {
        transitionId: '00000000-0000-4000-8000-000000000713',
        from: 'OFFLINE',
        to: 'ONLINE',
        lastSeen: '2026-12-02T09:01:00Z',
      },
    }));
    assert.equal(onlineTransition.outcome, 'TRANSITION_APPLIED');
    state = onlineTransition.state;
    assert.equal(state.connectivity, 'ONLINE');
    assert.equal(state.appliedVersion, 2);
    assert.equal(state.clockStatus, null);
    assert.equal(state.clockSnapshotInvalidated, true);

    // Snapshot không đủ điều kiện (ví dụ version cũ hơn hoặc snapshotTime cũ hơn ở cùng version) không được xóa cờ invalidation.
    const ineligibleOldTime = applyDevicePresenceSnapshot(state, captureDevicePresenceSnapshotFetchContext(state), {
      ...makePresenceSnapshot({
        connectivity: 'ONLINE',
        presenceVersion: 2,
        snapshotTime: '2026-12-02T08:59:00Z',
      }),
      clockStatus: 'SYNCED',
    });
    assert.equal(ineligibleOldTime.outcome, 'STALE_SNAPSHOT_IGNORED');
    assert.equal(ineligibleOldTime.state.clockSnapshotInvalidated, true);
    assert.equal(ineligibleOldTime.state.clockStatus, null);

    // (2) Chụp fetch context trước khi reconnect, rồi gọi markDevicePresenceReconnect -> tăng recoveryGeneration.
    const preReconnectFetch = captureDevicePresenceSnapshotFetchContext(state);
    assert.equal(preReconnectFetch.recoveryGeneration, 0);

    const reconnected = markDevicePresenceReconnect(state);
    assert.equal(reconnected.requiresSnapshotRefetch, true);
    assert.equal(reconnected.recoveryGeneration, 1);

    // Snapshot từ trước reconnect dù có presenceVersion và snapshotTime mới hơn vẫn bị từ chối và giữ nguyên recovery pending.
    const delayedPreReconnect = applyDevicePresenceSnapshot(reconnected, preReconnectFetch, {
      ...makePresenceSnapshot({
        connectivity: 'ONLINE',
        presenceVersion: 2,
        snapshotTime: '2026-12-02T09:02:00Z',
      }),
      clockStatus: 'SYNCED',
    });
    assert.equal(delayedPreReconnect.outcome, 'STALE_CONTEXT_FETCH_IGNORED');
    assert.equal(delayedPreReconnect.state.requiresSnapshotRefetch, true);
    assert.equal(delayedPreReconnect.state.clockSnapshotInvalidated, true);
    assert.equal(delayedPreReconnect.state.clockStatus, null);

    // Omitting recoveryGeneration after reconnect also fails closed against recoveryGeneration > 0.
    const missingGenAfterReconnect = applyDevicePresenceSnapshot(reconnected, ctx, {
      ...makePresenceSnapshot({
        connectivity: 'ONLINE',
        presenceVersion: 3,
        snapshotTime: '2026-12-02T09:03:00Z',
      }),
      clockStatus: 'SYNCED',
    });
    assert.equal(missingGenAfterReconnect.outcome, 'STALE_CONTEXT_FETCH_IGNORED');
    assert.equal(missingGenAfterReconnect.state.requiresSnapshotRefetch, true);

    // Snapshot hợp lệ thuộc recoveryGeneration hiện tại mới xóa cờ refetch và cập nhật clockStatus mới.
    const postReconnectFetch = captureDevicePresenceSnapshotFetchContext(reconnected);
    assert.equal(postReconnectFetch.recoveryGeneration, 1);
    const recovered = applyDevicePresenceSnapshot(reconnected, postReconnectFetch, {
      ...makePresenceSnapshot({
        connectivity: 'ONLINE',
        presenceVersion: 2,
        snapshotTime: '2026-12-02T09:02:30Z',
      }),
      clockStatus: 'SYNCED',
    });
    assert.equal(recovered.outcome, 'SNAPSHOT_APPLIED');
    assert.equal(recovered.state.requiresSnapshotRefetch, false);
    assert.equal(recovered.state.clockSnapshotInvalidated, false);
    assert.equal(recovered.state.clockStatus, 'SYNCED');
    assert.equal(recovered.state.hasClockProjection, true);

    // Nếu snapshot V1 (không mang trường clockStatus) được áp dụng sau đó, transition kế tiếp không đánh dấu clockSnapshotInvalidated.
    const v1State = applyDevicePresenceSnapshot(
      recovered.state,
      captureDevicePresenceSnapshotFetchContext(recovered.state),
      makePresenceSnapshot({
        connectivity: 'ONLINE',
        presenceVersion: 3,
        snapshotTime: '2026-12-02T09:04:00Z',
      }),
    ).state;
    assert.equal(v1State.hasClockProjection, false);
    const afterV1Transition = applyDevicePresenceWsFrame(v1State, makePresenceFrame({
      eventId: '00000000-0000-4000-8000-000000000614',
      revision: 4,
      data: {
        transitionId: '00000000-0000-4000-8000-000000000714',
        from: 'ONLINE',
        to: 'OFFLINE',
      },
    })).state;
    assert.equal(afterV1Transition.clockSnapshotInvalidated, false);
  },
);

test('credential bundle accepts canonical UUID credentialId, opaque 22-char clientId alias, and legacy non-UUID username while retaining metadata-only poll',
  /** Kiểm tra quyết định mục C: `credentialId` UUID chuẩn, `clientId` opaque 22 ký tự CSPRNG, `username` UUID hoặc legacy metadata và poll chỉ trả metadata. */
  () => {
    const bundle = parseCredentialBundle({
      deviceId: DEVICE_A,
      credentialId: CRED_UUID,
      brokerHost: 'broker.example.test',
      brokerPort: 8883,
      clientId: 'A1b2C3d4E5f6G7h8I9j0K1',
      username: CRED_UUID,
      password: '<synthetic-placeholder>',
      templateVersion: VERSION_UUID,
      expiresAt: '2026-12-02T09:10:00Z',
    });
    assert.equal(bundle.clientId.length, 22);
    assert.equal(bundle.username, CRED_UUID);

    const legacyUsernameBundle = parseCredentialBundle({
      deviceId: DEVICE_A,
      credentialId: CRED_UUID,
      brokerHost: 'broker.example.test',
      brokerPort: 8883,
      clientId: 'Z9y8X7w6V5u4T3s2R1q0P9',
      username: 'legacy-device-user-01',
      password: '<synthetic-placeholder>',
      templateVersion: VERSION_UUID,
      expiresAt: '2026-12-02T09:10:00Z',
    });
    assert.equal(legacyUsernameBundle.username, 'legacy-device-user-01');

    const poll = parseProvisioningPollResponse({
      kind: 'STATUS',
      operation: {
        kind: 'CREDENTIAL',
        operationId: OP_UUID,
        deviceId: DEVICE_A,
        deliveryMode: 'USB_ONE_TIME',
        status: 'READY',
        deliveryStatus: 'AVAILABLE',
        secretAvailable: true,
        escrowExpiresAt: '2026-12-02T09:10:00Z',
        claimedAt: null,
        errorCode: null,
        retryCount: 0,
      },
    });
    assert.equal(canClaimUsbCredential(poll.operation), true);

    const createPending = parseCreateCredentialResponse(202, {
      kind: 'PENDING',
      operation: {
        kind: 'CREDENTIAL',
        operationId: OP_UUID,
        deviceId: DEVICE_A,
        deliveryMode: 'USB_ONE_TIME',
        status: 'PENDING',
        deliveryStatus: 'PENDING',
        secretAvailable: false,
        escrowExpiresAt: '2026-12-02T09:10:00Z',
        claimedAt: null,
        errorCode: null,
        retryCount: 0,
      },
    });
    assert.equal(createPending.kind, 'PENDING');

    const claimReplay = parseClaimCredentialResponse({
      kind: 'STATUS',
      operation: {
        kind: 'CREDENTIAL',
        operationId: OP_UUID,
        deviceId: DEVICE_A,
        deliveryMode: 'USB_ONE_TIME',
        status: 'READY',
        deliveryStatus: 'CLAIMED',
        secretAvailable: false,
        escrowExpiresAt: '2026-12-02T09:10:00Z',
        claimedAt: '2026-12-02T09:02:00Z',
        errorCode: null,
        retryCount: 0,
      },
    });
    assert.equal(claimReplay.kind, 'STATUS');
  },
);

test('UsbCredentialPanel retains disabled issue/claim, authorized metadata polling, zero socket startup, and no storage/console leaks',
  /** Kiểm tra tĩnh `UsbCredentialPanel.tsx` và `deviceContract.ts`: giữ nguyên nút cấp/claim disabled, giữ poll metadata, không mở WebSocket và không dùng storage/console. */
  () => {
    const panelSource = readFileSync(
      new URL('../src/features/devices/UsbCredentialPanel.tsx', import.meta.url),
      'utf8',
    );
    const contractSource = readFileSync(
      new URL('../src/features/devices/deviceContract.ts', import.meta.url),
      'utf8',
    );

    // Giữ nguyên vô hiệu hóa cấp mới và claim một lần trên giao diện Web hiện hành.
    assert.match(panelSource, /Cấp credential USB \(Chưa khả dụng\)/);
    assert.match(panelSource, /Nhận gói credential một lần \/ Claim \(Chưa khả dụng\)/);
    assert.match(panelSource, /pollProvisioningOperationApi/);
    assert.equal(/issueDeviceCredentialApi|claimUsbCredentialApi/.test(panelSource), false);

    // Không khởi tạo WebSocket, không fake API, không persistent storage hoặc console log trong phạm vi adapter Web.
    for (const src of [panelSource, contractSource]) {
      assert.equal(/new\s+WebSocket\s*\(/.test(src), false);
      assert.equal(/(window\.)?(localStorage|sessionStorage)\s*[.\[]|console\.(log|info|debug|warn|error)\s*\(/.test(src), false);
    }
  },
);

test('589 decision accepts presenceVersion=0 on GET snapshot, treats v1 as display-only, and enforces snapshotTime + monotonic elapsed window',
  /** Kiểm tra quy tắc 589: snapshot presenceVersion=0 hợp lệ (còn WS v1 revision=0 vẫn không an toàn), v1 không cấp quyền SYNCED và đo tuổi theo snapshotTime + monotonic. */
  () => {
    const ctx = { authGeneration: 1, workspaceId: WORKSPACE_A, deviceId: DEVICE_A };
    let state = createDevicePresenceClientState(ctx, { wsReady: true });

    // (1) GET /devices/{id}/presence cho phép presenceVersion = 0 (khác với WS v1 revision >= 1).
    const v2Rev0 = applyDevicePresenceSnapshot(
      state,
      captureDevicePresenceSnapshotFetchContext(state),
      makePresenceSnapshot({
        presenceVersion: 0,
        lastSeen: '2026-12-02T09:00:00Z',
        snapshotTime: '2026-12-02T09:00:10Z',
        clockStatus: 'SYNCED',
      }),
      1_000,
    );
    assert.equal(v2Rev0.outcome, 'SNAPSHOT_APPLIED');
    state = v2Rev0.state;
    assert.equal(state.appliedVersion, 0);
    assert.equal(state.hasClockProjection, true);
    assert.equal(state.clockStatus, 'SYNCED');
    assert.equal(state.snapshotReceivedMonotonicMs, 1_000);
    assert.equal(
      estimatePresenceServerNowMs(state, 1_000 + 20_000),
      Date.parse('2026-12-02T09:00:30Z'),
    );

    // (2) WS v1 với revision=0 trên frame đầy đủ -> coi là UNSAFE_REVISION_REFETCH_SNAPSHOT và buộc refetch snapshot.
    const invalidWsZero = applyDevicePresenceWsFrame(state, makePresenceFrame({ revision: 0 }));
    assert.equal(invalidWsZero.outcome, 'UNSAFE_REVISION_REFETCH_SNAPSHOT');
    assert.equal(invalidWsZero.shouldRefetchSnapshot, true);
    assert.equal(invalidWsZero.state.requiresSnapshotRefetch, true);

    // (3) Snapshot v1 (thiếu trường clockStatus) chỉ hiển thị (`hasClockProjection=false`), không mang trạng thái SYNCED.
    const v1DisplayOnly = applyDevicePresenceSnapshot(
      createDevicePresenceClientState(ctx, { wsReady: true }),
      { authGeneration: 1, workspaceId: WORKSPACE_A, deviceId: DEVICE_A, recoveryGeneration: 0 },
      makePresenceSnapshot({ presenceVersion: 0 }),
      2_000,
    );
    assert.equal(v1DisplayOnly.outcome, 'SNAPSHOT_APPLIED');
    assert.equal(v1DisplayOnly.state.hasClockProjection, false);
    assert.equal(v1DisplayOnly.state.clockStatus, null);

    // (4) invalidateDevicePresenceSnapshotReadiness xóa quyền điều khiển ngay lập tức khi có lỗi/reject 409 hoặc mất kết nối.
    const invalidated = invalidateDevicePresenceSnapshotReadiness(state, false);
    assert.equal(invalidated.requiresSnapshotRefetch, true);
    assert.equal(invalidated.clockSnapshotInvalidated, true);
    assert.equal(invalidated.clockStatus, null);

    // (5) markDevicePresenceReconnect tăng recoveryGeneration để chặn fetch snapshot khởi tạo trước khi reconnect.
    const preReconnectCtx = captureDevicePresenceSnapshotFetchContext(state);
    const reconnected = markDevicePresenceReconnect(state, false);
    assert.equal(reconnected.recoveryGeneration, state.recoveryGeneration + 1);
    const staleBeforeReconnect = applyDevicePresenceSnapshot(
      reconnected,
      preReconnectCtx,
      makePresenceSnapshot({ presenceVersion: 5, clockStatus: 'SYNCED' }),
      5_000,
    );
    assert.equal(staleBeforeReconnect.outcome, 'STALE_CONTEXT_FETCH_IGNORED');
  },
);
