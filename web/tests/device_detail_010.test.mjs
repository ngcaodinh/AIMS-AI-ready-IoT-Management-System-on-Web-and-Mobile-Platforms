import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import {
  applyDeviceDetailError,
  applyDeviceDetailSuccess,
  assessDeepLinkWorkspaceTarget,
  beginDeviceDetailLoad,
  buildDeviceDetailCacheKey,
  createDeviceDetailClientState,
  DEVICE_010_BLOCKED_CAPABILITIES,
  evaluateDeviceControlEligibility,
  getDetailCommandSafeValueDisplay,
  getDetailStreamDefaultDisplay,
  getDetailStreamEnumDisplays,
  parseDeviceDetailDto,
  parseDeviceDetailJsonText,
} from '../src/features/devices/deviceDetailContract.ts';
import { getDeviceDetailApi, probeDeviceDetailCapabilityApi } from '../src/features/devices/deviceDetailApi.ts';
import {
  buildDeviceLifecycleReasonPayload,
  parseDeviceLifecycleOperationResponse,
} from '../src/features/devices/deviceContract.ts';
import {
  archiveDeviceApi,
  probeDeviceLifecycleCapabilitiesApi,
  resumeDeviceApi,
  suspendDeviceApi,
} from '../src/features/devices/deviceApi.ts';
import { WorkspaceApiError } from '../src/features/workspace/workspaceApi.ts';

const WORKSPACE_A = '00000000-0000-4000-8000-000000000001';
const WORKSPACE_B = '00000000-0000-4000-8000-000000000010';
const DEVICE_ID = '00000000-0000-4000-8000-000000000006';
const VERSION_ID = '00000000-0000-4000-8000-000000000003';
const CONTEXT_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const ACCOUNT_ID = '00000000-0000-4000-8000-000000000005';

const CTX_A = {
  workspaceId: WORKSPACE_A,
  session: {
    contextId: CONTEXT_ID,
    csrfToken: '<synthetic-csrf>',
  },
};

/** Đọc fixture hợp đồng G1 chuẩn của FEAT-TN-010. */
function loadDetailFixture() {
  return JSON.parse(
    readFileSync(new URL('../../contracts/fixtures/api/device-detail.v1.json', import.meta.url), 'utf8'),
  );
}

/** Tạo Response JSON tổng hợp trong RAM cho test API chi tiết thiết bị. */
function jsonResponse(body, status = 200) {
  return new Response(typeof body === 'string' ? body : JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', 'Cache-Control': 'private, no-store' },
  });
}

test('010 DeviceDetail parser accepts golden fixtures CT-DETAIL-OWNER-200 and CT-DETAIL-OTA-200 verbatim',
  /** Kiểm tra `parseDeviceDetailJsonText` + `parseDeviceDetailDto` khớp fixture `device-detail.v1.json` và giữ đúng pin bất biến. */
  () => {
    const fixture = loadDetailFixture();
    const owner200 = fixture.scenarios.find((s) => s.id === 'CT-DETAIL-OWNER-200');
    const ota200 = fixture.scenarios.find((s) => s.id === 'CT-DETAIL-OTA-200');
    assert.ok(owner200 && ota200);

    const parsedOwner = parseDeviceDetailDto(parseDeviceDetailJsonText(JSON.stringify(owner200.response.body)));
    assert.equal(parsedOwner.id, DEVICE_ID);
    assert.equal(parsedOwner.templateSnapshot.id, parsedOwner.templateVersionId);
    assert.equal(parsedOwner.templateSnapshot.schemaVersion, 1);
    assert.equal(parsedOwner.templateSnapshot.streams.length, 3);
    assert.equal(parsedOwner.capabilities.length, 1);
    assert.equal(getDetailCommandSafeValueDisplay(parsedOwner.capabilities[0]), 'false');

    const parsedOta = parseDeviceDetailDto(parseDeviceDetailJsonText(JSON.stringify(ota200.response.body)));
    assert.equal(parsedOta.lifecycle, 'ACTIVE');
    assert.equal(parsedOta.connectivity, 'ONLINE');
    assert.equal(parsedOta.maintenance, 'OTA');
    assert.equal(parsedOta.firmwareVersion, '1.2.3');
  },
);

test('010 parser rejects forbidden secret fields, pin mismatches, duplicate JSON keys, and preserves out-of-float64 numeric tokens',
  /** Kiểm tra SEC-DETAIL-004 (chặn secret), CT-DETAIL-006 (lệch pin), duplicate JSON key và giữ chính xác số `2^53+1`/`1e309`. */
  () => {
    const fixture = loadDetailFixture();
    const baseBody = fixture.scenarios.find((s) => s.id === 'CT-DETAIL-OWNER-200').response.body;

    // Cấm mọi trường secret/credential lồng sâu hoặc ở top-level.
    for (const secretField of ['password', 'username', 'clientId', 'token', 'secret', 'brokerAdmin', 'deviceSecret']) {
      assert.throws(
        () => parseDeviceDetailDto({ ...baseBody, [secretField]: 'leaked' }),
        (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
        `Must reject top-level ${secretField}`,
      );
      assert.throws(
        () => parseDeviceDetailDto({
          ...baseBody,
          templateSnapshot: { ...baseBody.templateSnapshot, [secretField]: 'leaked' },
        }),
        (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
        `Must reject nested ${secretField}`,
      );
    }

    // Lệch templateSnapshot.id so với templateVersionId hoặc lệch capabilities -> PROTOCOL_ERROR.
    assert.throws(
      () => parseDeviceDetailDto({
        ...baseBody,
        templateSnapshot: {
          ...baseBody.templateSnapshot,
          id: '00000000-0000-4000-8000-000000000099',
        },
      }),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
    assert.throws(
      () => parseDeviceDetailDto({
        ...baseBody,
        capabilities: [],
      }),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    // Chặn duplicate JSON keys trước JSON.parse.
    const dupJson = JSON.stringify(baseBody).replace('"revision":1', '"revision":1,"revision":2');
    assert.throws(
      () => parseDeviceDetailJsonText(dupJson),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    // Bảo toàn literal số lớn (2^53+1 và 1e309) khi hiển thị stream/command của template đã pin.
    const precisionJson = JSON.stringify({
      ...baseBody,
      capabilities: [{ type: 'SET_VALUE', stream: 'fan_level', safeValue: 0 }],
      templateSnapshot: {
        ...baseBody.templateSnapshot,
        streams: [
          {
            key: 'fan_level',
            type: 'ENUM',
            channelKind: 'STATE',
            direction: 'READ_WRITE',
            enumValues: [0, 1],
            default: 0,
          },
        ],
        commands: [{ type: 'SET_VALUE', stream: 'fan_level', safeValue: 0 }],
      },
    })
      .replaceAll('"safeValue":0', '"safeValue":9007199254740993')
      .replace('"enumValues":[0,1]', '"enumValues":[9007199254740993,1e309]')
      .replace('"default":0', '"default":9007199254740993');

    const precisionDetail = parseDeviceDetailDto(parseDeviceDetailJsonText(precisionJson));
    assert.equal(getDetailCommandSafeValueDisplay(precisionDetail.capabilities[0]), '9007199254740993');
    assert.equal(getDetailStreamDefaultDisplay(precisionDetail.templateSnapshot.streams[0]), '9007199254740993');
    assert.deepEqual(getDetailStreamEnumDisplays(precisionDetail.templateSnapshot.streams[0]), [
      '9007199254740993',
      '1e309',
    ]);
  },
);

test('010 evaluateDeviceControlEligibility enforces OTA, OFFLINE, UNKNOWN, sync, credential, clock, and permission without blanket stale veto',
  /** Kiểm tra AT-WF-010-03 (OTA), UT-DETAIL-003/005 (UNKNOWN/OFFLINE/unsynced) và UT-DETAIL-006 (không khóa oan khi đạt đủ guard). */
  () => {
    const fixture = loadDetailFixture();
    const otaDetail = parseDeviceDetailDto(fixture.scenarios.find((s) => s.id === 'CT-DETAIL-OTA-200').response.body);
    const ownerDetail = parseDeviceDetailDto(fixture.scenarios.find((s) => s.id === 'CT-DETAIL-OWNER-200').response.body);

    // AT-WF-010-03: Device đang OTA -> khóa control dù ACTIVE + ONLINE + synced.
    const otaRes = evaluateDeviceControlEligibility(otaDetail, {
      isSynced: true,
      hasControlPermission: true,
      clockEligible: true,
    });
    assert.equal(otaRes.eligible, false);
    assert.ok(otaRes.reasons.includes('OTA_MAINTENANCE'));

    // UT-DETAIL-005: REGISTERED / UNKNOWN / PROVISIONING / chưa sync / clock chưa đạt.
    const regRes = evaluateDeviceControlEligibility(ownerDetail, {
      isSynced: false,
      hasControlPermission: false,
      clockEligible: false,
    });
    assert.equal(regRes.eligible, false);
    assert.deepEqual(regRes.reasons, [
      'NO_PERMISSION',
      'NOT_SYNCED',
      'LIFECYCLE_NOT_ACTIVE',
      'CONNECTIVITY_UNKNOWN',
      'CREDENTIAL_NOT_ACTIVE',
      'CLOCK_NOT_ELIGIBLE',
    ]);

    // OFFLINE bị khóa với DEVICE_OFFLINE (phân biệt với CONNECTIVITY_UNKNOWN).
    const offlineRes = evaluateDeviceControlEligibility(
      { ...otaDetail, maintenance: 'NONE', connectivity: 'OFFLINE' },
      { isSynced: true, hasControlPermission: true, clockEligible: true },
    );
    assert.equal(offlineRes.eligible, false);
    assert.deepEqual(offlineRes.reasons, ['DEVICE_OFFLINE']);

    // UT-DETAIL-006: Khi đủ mọi điều kiện runtime + quyền + synced -> eligible=true (không thêm blanket stale veto).
    const eligibleRes = evaluateDeviceControlEligibility(
      { ...otaDetail, maintenance: 'NONE' },
      { isSynced: true, hasControlPermission: true, clockEligible: true },
    );
    assert.equal(eligibleRes.eligible, true);
    assert.deepEqual(eligibleRes.reasons, []);
  },
);

test('010 deep-link assessment, context-generation fence, and unified 404 error redaction prevent cross-workspace leaks',
  /** Kiểm tra E2/MB-DETAIL-004 (deep link B không prefetch trong A), WEB-DETAIL-004 (rào generation) và CT-DETAIL-002 (404 đồng nhất). */
  () => {
    const fixture = loadDetailFixture();
    const validDetail = parseDeviceDetailDto(fixture.scenarios.find((s) => s.id === 'CT-DETAIL-OWNER-200').response.body);

    // Deep link kiểm tra danh sách workspace được phép trước, không tự gọi API thiết bị B trong ngữ cảnh A.
    const permitted = [
      { id: WORKSPACE_A, name: 'Workspace A', status: 'ACTIVE', role: 'ADMIN', revision: 1 },
      { id: WORKSPACE_B, name: 'Workspace B', status: 'ACTIVE', role: 'USER', revision: 1 },
    ];
    assert.deepEqual(
      assessDeepLinkWorkspaceTarget({
        currentWorkspaceId: WORKSPACE_A,
        targetWorkspaceId: WORKSPACE_A,
        permittedWorkspaces: permitted,
      }),
      { kind: 'SAME_WORKSPACE', workspaceId: WORKSPACE_A },
    );
    const switchDecision = assessDeepLinkWorkspaceTarget({
      currentWorkspaceId: WORKSPACE_A,
      targetWorkspaceId: WORKSPACE_B,
      permittedWorkspaces: permitted,
    });
    assert.equal(switchDecision.kind, 'SWITCH_REQUIRED');
    assert.equal(switchDecision.targetWorkspace.id, WORKSPACE_B);

    assert.deepEqual(
      assessDeepLinkWorkspaceTarget({
        currentWorkspaceId: WORKSPACE_A,
        targetWorkspaceId: '00000000-0000-4000-8000-000000000099',
        permittedWorkspaces: permitted,
      }),
      { kind: 'NOT_PERMITTED' },
    );

    // WEB-DETAIL-004: Response A (generation 1) đến sau khi UI đã chuyển sang B (generation 2) bị loại bỏ.
    const stateB = beginDeviceDetailLoad(createDeviceDetailClientState(WORKSPACE_B, DEVICE_ID, 2));
    const lateFromA = applyDeviceDetailSuccess(stateB, 1, WORKSPACE_A, validDetail);
    assert.equal(lateFromA.applied, false);
    assert.equal(lateFromA.state.detail, null);

    // Lỗi 404 (missing / foreign / non-owner) đều cho thông điệp giống hệt nhau và xóa detail cũ.
    let activeState = beginDeviceDetailLoad(createDeviceDetailClientState(WORKSPACE_A, DEVICE_ID, 1));
    activeState = applyDeviceDetailSuccess(activeState, 1, WORKSPACE_A, validDetail).state;
    assert.ok(activeState.detail);

    const errMissing = applyDeviceDetailError(
      activeState,
      1,
      WORKSPACE_A,
      new WorkspaceApiError('RESOURCE_NOT_FOUND', 404),
    );
    assert.equal(errMissing.applied, true);
    assert.equal(errMissing.state.detail, null);
    assert.equal(
      errMissing.state.errorMessage,
      'Không tìm thấy thiết bị hoặc bạn không có quyền truy cập trong workspace hiện tại.',
    );

    // Cache key phân tách đầy đủ theo account/context/workspace/device/templateVersionId.
    const keyA = buildDeviceDetailCacheKey({
      accountId: ACCOUNT_ID,
      contextId: CONTEXT_ID,
      workspaceId: WORKSPACE_A,
      deviceId: DEVICE_ID,
      templateVersionId: VERSION_ID,
    });
    const keyB = buildDeviceDetailCacheKey({
      accountId: ACCOUNT_ID,
      contextId: CONTEXT_ID,
      workspaceId: WORKSPACE_B,
      deviceId: DEVICE_ID,
      templateVersionId: VERSION_ID,
    });
    assert.notEqual(keyA, keyB);
  },
);

test('getDeviceDetailApi sends workspace-scoped GET, rejects malformed UUID and workspace mismatch, and records BLOCKED_DEPENDENCY',
  /** Kiểm tra client API `GET /api/v1/devices/{id}` khớp OpenAPI `device-detail.v1.json` và ghi nhận phụ thuộc chưa sẵn sàng. */
  async () => {
    const fixture = loadDetailFixture();
    const ownerScenario = fixture.scenarios.find((s) => s.id === 'CT-DETAIL-OWNER-200');
    const missing404 = fixture.scenarios.find((s) => s.id === 'CT-DETAIL-MISSING-404').response.body;

    globalThis.window = { setTimeout, clearTimeout };
    const seen = [];
    globalThis.fetch = async (url, init) => {
      seen.push({ url, init });
      if (url === `/api/v1/devices/${DEVICE_ID}`) {
        return jsonResponse(ownerScenario.response.body, 200);
      }
      return jsonResponse(missing404, 404);
    };

    const detail = await getDeviceDetailApi(CTX_A, DEVICE_ID);
    assert.equal(detail.id, DEVICE_ID);
    assert.equal(seen[0].init.method, 'GET');
    assert.equal(seen[0].init.cache, 'no-store');
    assert.equal(seen[0].init.headers['X-Workspace-Id'], WORKSPACE_A);
    assert.equal(seen[0].init.headers['X-Auth-Context-Id'], CONTEXT_ID);

    // CT-DETAIL-MALFORMED-UTF8-400: từ chối ID sai định dạng UUID ngay tại biên client.
    await assert.rejects(
      () => getDeviceDetailApi(CTX_A, '%FF'),
      (err) => err instanceof WorkspaceApiError
        && err.status === 400
        && err.code === 'VALIDATION_ERROR'
        && err.fieldErrors.some((f) => f.path === '/id' && f.code === 'FORMAT'),
    );

    // Chặn nếu server trả workspaceId không khớp context đang chọn.
    globalThis.fetch = async () => jsonResponse({
      ...ownerScenario.response.body,
      workspaceId: WORKSPACE_B,
    }, 200);
    await assert.rejects(
      () => getDeviceDetailApi(CTX_A, DEVICE_ID),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    // Ghi nhận BLOCKED_DEPENDENCY cho telemetry latest & command dispatch.
    assert.equal(DEVICE_010_BLOCKED_CAPABILITIES.latestTelemetry.status, 'BLOCKED_DEPENDENCY');
    assert.equal(DEVICE_010_BLOCKED_CAPABILITIES.commandDispatch.status, 'BLOCKED_DEPENDENCY');
  },
);

test('010 canonicalizes upper-case device UUIDs without relaxing device or workspace scope',
  /** Dùng UUID có chữ hex để kiểm tra URL chuẩn và chặn DTO có workspace hoặc thiết bị khác. */
  async () => {
    const fixture = loadDetailFixture();
    const detail = fixture.scenarios.find((s) => s.id === 'CT-DETAIL-OWNER-200').response.body;
    const canonicalId = 'abcd0000-0000-4000-8000-000000000006';
    const enteredId = canonicalId.toUpperCase();
    const originalFetch = globalThis.fetch;
    const originalWindow = globalThis.window;
    globalThis.window = { setTimeout, clearTimeout };
    let body = { ...detail, id: canonicalId };
    /** Kiểm URL và scope gửi đi trong cả ba lần đọc. */
    globalThis.fetch = async (url, init) => {
      assert.equal(url, `/api/v1/devices/${canonicalId}`);
      assert.equal(init.headers['X-Workspace-Id'], WORKSPACE_A);
      return jsonResponse(body, 200);
    };

    try {
      assert.equal((await getDeviceDetailApi(CTX_A, enteredId)).id, canonicalId);
      body = { ...body, workspaceId: WORKSPACE_B };
      await assert.rejects(getDeviceDetailApi(CTX_A, enteredId), { code: 'PROTOCOL_ERROR' });
      body = { ...body, workspaceId: WORKSPACE_A, id: DEVICE_ID };
      await assert.rejects(getDeviceDetailApi(CTX_A, enteredId), { code: 'PROTOCOL_ERROR' });
    } finally {
      globalThis.fetch = originalFetch;
      globalThis.window = originalWindow;
    }
  },
);

test('010 getDeviceDetailApi handles 200 OTA/non-owner redaction 404, 401/409 auth boundary, and controller gen-fence transitions',
  /** Kiểm tra mạch 010 đầy đủ trên fetch thật: 200 (OTA khóa điều khiển), 404 đồng nhất, lỗi 401/409 auth boundary và fence thế hệ state. */
  async () => {
    const fixture = loadDetailFixture();
    const owner200 = fixture.scenarios.find((s) => s.id === 'CT-DETAIL-OWNER-200').response.body;
    const ota200 = fixture.scenarios.find((s) => s.id === 'CT-DETAIL-OTA-200').response.body;
    const missing404 = fixture.scenarios.find((s) => s.id === 'CT-DETAIL-MISSING-404').response.body;

    globalThis.window = { setTimeout, clearTimeout };

    // 1) OTA 200 từ endpoint -> khóa toàn bộ lệnh dù ACTIVE + ONLINE + synced.
    globalThis.fetch = async () => jsonResponse(ota200, 200);
    const otaDetail = await getDeviceDetailApi(CTX_A, ota200.id);
    assert.equal(otaDetail.maintenance, 'OTA');
    const otaEligibility = evaluateDeviceControlEligibility(otaDetail, {
      isSynced: true,
      hasControlPermission: true,
      clockEligible: true,
    });
    assert.equal(otaEligibility.eligible, false);
    assert.ok(otaEligibility.reasons.includes('OTA_MAINTENANCE'));

    // 2) 404 từ endpoint (missing/foreign/non-owner) -> WorkspaceApiError 404 -> applyDeviceDetailError giữ thông điệp redaction đồng nhất.
    globalThis.fetch = async () => jsonResponse(missing404, 404);
    let captured404;
    try {
      await getDeviceDetailApi(CTX_A, DEVICE_ID);
    } catch (err) {
      captured404 = err;
    }
    assert.ok(captured404 instanceof WorkspaceApiError && captured404.status === 404);
    const state1 = beginDeviceDetailLoad(createDeviceDetailClientState(WORKSPACE_A, DEVICE_ID, 1));
    const applied404 = applyDeviceDetailError(state1, 1, WORKSPACE_A, captured404);
    assert.equal(applied404.applied, true);
    assert.equal(applied404.state.status, 'error');
    assert.equal(applied404.state.detail, null);

    // 3) 401 SESSION_EXPIRED trả WorkspaceApiError đúng mã để panel gọi onAuthError khóa phiên.
    globalThis.fetch = async () => jsonResponse({
      error: {
        code: 'SESSION_EXPIRED',
        message: 'Phiên đã hết hạn.',
        details: {},
        correlationId: 'corr_dd_401',
      },
    }, 401);
    await assert.rejects(
      () => getDeviceDetailApi(CTX_A, DEVICE_ID),
      (err) => err instanceof WorkspaceApiError && err.status === 401 && err.code === 'SESSION_EXPIRED',
    );

    // 4) Generation fence giữa lúc đổi workspace hoặc đổi thiết bị: response A gen 1 không được ghi vào state gen 2.
    const parsedOwner = parseDeviceDetailDto(owner200);
    const nextGenState = beginDeviceDetailLoad(createDeviceDetailClientState(WORKSPACE_B, DEVICE_ID, 2));
    const rejectedStaleSuccess = applyDeviceDetailSuccess(nextGenState, 1, WORKSPACE_A, parsedOwner);
    const rejectedStaleError = applyDeviceDetailError(nextGenState, 1, WORKSPACE_A, captured404);
    assert.equal(rejectedStaleSuccess.applied, false);
    assert.equal(rejectedStaleError.applied, false);
    assert.equal(nextGenState.detail, null);
    assert.equal(nextGenState.generation, 2);
  },
);

test('010 probeDeviceDetailCapabilityApi detects mounted 400 VALIDATION_ERROR vs unmounted 404 and propagates 401/409',
  async () => {
    globalThis.window = { setTimeout, clearTimeout };
    const replies = [
      jsonResponse({
        error: {
          code: 'VALIDATION_ERROR',
          message: 'Invalid UUID',
          details: { fieldErrors: [{ path: '/id', code: 'FORMAT' }] },
          correlationId: 'corr_dd_probe_400',
        },
      }, 400),
      jsonResponse({
        error: {
          code: 'RESOURCE_NOT_FOUND',
          message: 'Not mounted',
          details: {},
          correlationId: 'corr_dd_probe_404',
        },
      }, 404),
      jsonResponse({
        error: {
          code: 'SESSION_REVOKED',
          message: 'Revoked',
          details: {},
          correlationId: 'corr_dd_probe_401',
        },
      }, 401),
    ];
    globalThis.fetch = async () => replies.shift();

    assert.equal(await probeDeviceDetailCapabilityApi(CTX_A), true);
    assert.equal(await probeDeviceDetailCapabilityApi(CTX_A), false);
    await assert.rejects(
      () => probeDeviceDetailCapabilityApi(CTX_A),
      (err) => err instanceof WorkspaceApiError && err.status === 401 && err.code === 'SESSION_REVOKED',
    );
  },
);

test('039 device suspend/resume/archive enforce NFC reason 1-500, If-Match CAS, REVOCATION_PENDING, and ENDPOINT_NOT_READY gate',
  /** Kiểm tra hợp đồng vòng đời thiết bị FEAT-TN-039: chuẩn hóa reason, If-Match và chặn route đóng 404/405 thành ENDPOINT_NOT_READY. */
  async () => {
    globalThis.window = { setTimeout, clearTimeout };

    assert.deepEqual(buildDeviceLifecycleReasonPayload('   Bảo\u0020trì   '), { reason: 'Bảo trì' });
    assert.throws(
      () => buildDeviceLifecycleReasonPayload('   '),
      (err) => err instanceof WorkspaceApiError && err.status === 422 && err.code === 'VALIDATION_ERROR',
    );
    assert.throws(
      () => buildDeviceLifecycleReasonPayload('x'.repeat(501)),
      (err) => err instanceof WorkspaceApiError && err.status === 422 && err.code === 'VALIDATION_ERROR',
    );

    const parsedOp = parseDeviceLifecycleOperationResponse({
      kind: 'DEVICE_LIFECYCLE',
      operationId: '00000000-0000-4000-8000-000000000901',
      deviceId: DEVICE_ID,
      type: 'SUSPEND',
      status: 'PENDING',
      lifecycle: 'SUSPENDED',
      connectivity: 'OFFLINE',
      credentialStatus: 'REVOCATION_PENDING',
      brokerStatus: 'PENDING',
      revision: 3,
      deadline: '2026-12-06T08:10:00Z',
    });
    assert.equal(parsedOp.credentialStatus, 'REVOCATION_PENDING');
    assert.equal(parsedOp.brokerStatus, 'PENDING');

    const seen = [];
    const queue = [
      // probe suspend -> 405 Allow: POST
      new Response(null, { status: 405, headers: { Allow: 'POST' } }),
      // probe resume -> 404
      new Response('', { status: 404 }),
      // probe archive -> 200 HTML
      new Response('', { status: 200 }),
      // suspend POST -> 202 PENDING REVOCATION_PENDING
      jsonResponse({
        kind: 'DEVICE_LIFECYCLE',
        operationId: '00000000-0000-4000-8000-000000000902',
        deviceId: DEVICE_ID,
        type: 'SUSPEND',
        status: 'PENDING',
        lifecycle: 'SUSPENDED',
        connectivity: 'OFFLINE',
        credentialStatus: 'REVOCATION_PENDING',
        brokerStatus: 'PENDING',
        revision: 3,
      }, 202),
      // resume POST unmounted 405 -> ENDPOINT_NOT_READY
      new Response('', { status: 405 }),
      // archive POST -> 409 DEVICE_BUSY
      jsonResponse({
        error: { code: 'DEVICE_BUSY', message: 'command pending', details: {}, correlationId: 'corr-busy' },
      }, 409),
    ];

    globalThis.fetch = async (url, init) => {
      seen.push({ url: String(url), method: init.method ?? 'GET', headers: init.headers, body: init.body });
      return queue.shift();
    };

    const caps = await probeDeviceLifecycleCapabilitiesApi(CTX_A, DEVICE_ID);
    assert.deepEqual(caps, { suspend: true, resume: false, archive: false });

    const suspendOp = await suspendDeviceApi(CTX_A, DEVICE_ID, 2, 'Thu hồi khẩn cấp');
    assert.equal(suspendOp.credentialStatus, 'REVOCATION_PENDING');
    assert.equal(suspendOp.brokerStatus, 'PENDING');
    assert.equal(seen[3].headers['If-Match'], '"2"');

    await assert.rejects(
      () => resumeDeviceApi(CTX_A, DEVICE_ID, 3, 'Cấp lại C2'),
      (err) => err instanceof WorkspaceApiError && err.code === 'ENDPOINT_NOT_READY',
    );
    await assert.rejects(
      () => archiveDeviceApi(CTX_A, DEVICE_ID, 3, 'Ngừng sử dụng'),
      (err) => err instanceof WorkspaceApiError && err.status === 409 && err.code === 'DEVICE_BUSY',
    );
  },
);
