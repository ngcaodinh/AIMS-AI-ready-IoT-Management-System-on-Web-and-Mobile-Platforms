import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import {
  applyDevicePresenceSnapshot,
  applyDevicePresenceWsFrame,
  buildDevicePresenceStateKey,
  canClaimUsbCredential,
  createDevicePresenceClientState,
  formatDeviceClockStatus,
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
  /** Kiểm tra v1 snapshot từ chối `clockStatus`, bản v2 (`schemaVersion: 2`) giữ `clockStatus` nullable/opaque, null hiển thị UNKNOWN và phát hiện unsafe `presenceVersion`. */
  () => {
    const v1 = parseDevicePresenceSnapshot(makePresenceSnapshot({ lastSeen: null, connectivity: 'UNKNOWN' }));
    assert.equal(v1.connectivity, 'UNKNOWN');
    assert.equal(v1.lastSeen, null);

    // V1 không được phép chứa `clockStatus` trực tiếp nếu chưa nâng version schema riêng.
    assert.throws(
      () => parseDevicePresenceSnapshot(makePresenceSnapshot({ clockStatus: 'SYNCED' })),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    const v2Null = parseClockBearingDevicePresenceSnapshot({
      schemaVersion: 2,
      ...makePresenceSnapshot(),
      clockStatus: null,
    });
    assert.equal(v2Null.clockStatus, null);
    assert.equal(formatDeviceClockStatus(v2Null.clockStatus), 'UNKNOWN');

    const v2Opaque = parseClockBearingDevicePresenceSnapshot({
      schemaVersion: 2,
      ...makePresenceSnapshot(),
      clockStatus: 'UNSYNCED',
    });
    assert.equal(v2Opaque.clockStatus, 'UNSYNCED');
    assert.equal(formatDeviceClockStatus(v2Opaque.clockStatus), 'UNSYNCED');

    // JSON text parser phân nhánh đúng v1/v2 và chặn `presenceVersion` vượt safe integer.
    const parsedV2FromText = parseDevicePresenceSnapshotJsonText(JSON.stringify(v2Opaque));
    assert.equal('clockStatus' in parsedV2FromText && parsedV2FromText.clockStatus, 'UNSYNCED');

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
      schemaVersion: 2,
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
      schemaVersion: 2,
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
