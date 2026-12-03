import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import {
  AuthCoordinator,
} from '../src/features/auth/coordinator.ts';
import {
  buildCreateWorkspacePayload,
  formatWorkspaceShortId,
  generateWorkspaceIdempotencyKey,
  isValidIanaTimezone,
  normalizeWorkspaceDescription,
  normalizeWorkspaceName,
  parseWorkspaceDetailDto,
  WORKSPACE_065_BLOCKED_CAPABILITIES,
  WORKSPACE_IDEMPOTENCY_KEY_PATTERN,
} from '../src/features/workspace/workspaceContract.ts';
import {
  createWorkspaceApi,
  getWorkspaceDetailApi,
} from '../src/features/workspace/workspaceDirectoryApi.ts';
import { WorkspaceApiError } from '../src/features/workspace/workspaceApi.ts';

const CONTEXT_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const WORKSPACE_A_ID = '33333333-3333-4333-8333-333333333333';
const WORKSPACE_B_ID = '44444444-4444-4444-8444-444444444444';

/** Tạo Response JSON tổng hợp trong RAM phục vụ test hợp đồng 065. */
function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
  });
}

test('065 create payload validation enforces NFC/trim, 1-100 code points, <=500 description, strict IANA timezone, and rejects forbidden fields',
  /** Kiểm tra ranh giới tên, mô tả, múi giờ IANA và chặn tiêm field quyền/scope khi tạo workspace (UT-WSCRT-001, RC-WSCRT-004). */
  () => {
    const valid = buildCreateWorkspacePayload({
      name: '  Phòng\u0020Lab\u0020IoT  ',
      description: '   ',
      defaultTimezone: 'Asia/Bangkok',
    });
    assert.deepEqual(valid, {
      name: 'Phòng Lab IoT',
      description: null,
      defaultTimezone: 'Asia/Bangkok',
    });

    // Chuẩn hóa NFC: chữ e + dấu sắc tổ hợp thành ký tự dựng sẵn và vẫn đếm theo Unicode code points.
    const decomposed = 'e\u0301'.repeat(100);
    assert.equal(normalizeWorkspaceName(decomposed)?.length, 100);
    const astral = '😀'.repeat(61);
    assert.equal(buildCreateWorkspacePayload({ name: astral, defaultTimezone: 'UTC' }).name, astral);
    const maximumAstral = '😀'.repeat(100);
    assert.equal(normalizeWorkspaceName(maximumAstral), maximumAstral);
    assert.equal(normalizeWorkspaceName('😀'.repeat(101)), null);
    assert.equal(normalizeWorkspaceName('a'.repeat(101)), null);
    assert.equal(normalizeWorkspaceName('   \t  '), null);
    assert.equal(normalizeWorkspaceName('Lab\u0007'), null);

    // Mô tả tối đa 500 Unicode code points; rỗng/null/omit chuẩn hóa thành null.
    assert.deepEqual(normalizeWorkspaceDescription(undefined), { ok: true, value: null });
    assert.deepEqual(normalizeWorkspaceDescription(''), { ok: true, value: null });
    assert.deepEqual(normalizeWorkspaceDescription('😀'.repeat(500)), {
      ok: true,
      value: '😀'.repeat(500),
    });
    assert.deepEqual(normalizeWorkspaceDescription('a'.repeat(501)), {
      ok: false,
      code: 'LENGTH',
    });

    // IANA timezone hợp lệ gồm Asia/Bangkok, Asia/Ho_Chi_Minh (link tới Asia/Saigon trong ICU), Etc/UTC và UTC;
    // từ chối khoảng trắng biên, offset (+07:00), viết thường sai chuẩn (asia/bangkok) và tên giả (Mars/Olympus).
    assert.equal(isValidIanaTimezone('Asia/Bangkok'), true);
    assert.equal(isValidIanaTimezone('Asia/Ho_Chi_Minh'), true);
    assert.equal(isValidIanaTimezone('Etc/UTC'), true);
    assert.equal(isValidIanaTimezone('UTC'), true);
    assert.equal(isValidIanaTimezone(' Asia/Bangkok'), false);
    assert.equal(isValidIanaTimezone('asia/bangkok'), false);
    assert.equal(isValidIanaTimezone('+07:00'), false);
    assert.equal(isValidIanaTimezone('GMT+7'), false);
    assert.equal(isValidIanaTimezone('Mars/Olympus'), false);
    assert.equal(isValidIanaTimezone(`Asia/${'a'.repeat(96)}`), false);
    assert.equal(isValidIanaTimezone(''), false);

    assert.deepEqual(
      buildCreateWorkspacePayload({
        name: 'Chi nhánh HCM',
        defaultTimezone: 'Asia/Ho_Chi_Minh',
      }),
      {
        name: 'Chi nhánh HCM',
        description: null,
        defaultTimezone: 'Asia/Ho_Chi_Minh',
      },
    );

    // Từ chối tiêm workspaceId / role / creatorId / status.
    assert.throws(
      () => buildCreateWorkspacePayload({
        name: 'Lab',
        defaultTimezone: 'UTC',
        workspaceId: WORKSPACE_A_ID,
      }),
      (err) => err instanceof WorkspaceApiError
        && err.status === 422
        && err.fieldErrors.some((item) => item.path === '/workspaceId' && item.code === 'UNKNOWN_FIELD'),
    );
  },
);

test('065 WorkspaceDetail parser matches shared golden fixtures and keeps authzVersion separate from membershipAuthzVersion (CT-WSCRT-001)',
  /** Kiểm tra `parseWorkspaceDetailDto` khớp fixture `workspace-scenarios.json` và giữ độc lập hai trường version quyền. */
  () => {
    const fixture = JSON.parse(
      readFileSync(new URL('../../contracts/fixtures/auth/workspace-scenarios.json', import.meta.url), 'utf8'),
    );
    for (const id of ['CT-WORKSPACE-CREATE-SUCCESS', 'CT-WORKSPACE-SELECT-RECHECK']) {
      const scenario = fixture.scenarios.find((s) => s.id === id);
      assert.ok(scenario, `Missing fixture scenario ${id}`);
      const parsed = parseWorkspaceDetailDto(scenario.response.body);
      assert.equal(parsed.id, scenario.response.body.id);
      assert.equal(parsed.defaultTimezone, scenario.response.body.defaultTimezone);
    }

    // CT-WSCRT-001: Workspace.authzVersion=3 và Membership.authzVersion=9 không được gộp hoặc ghi đè lẫn nhau.
    const base = fixture.scenarios.find((s) => s.id === 'CT-WORKSPACE-SELECT-RECHECK').response.body;
    const distinctVersions = parseWorkspaceDetailDto({
      ...base,
      revision: 4,
      authzVersion: 3,
      membershipRevision: 2,
      membershipAuthzVersion: 9,
    });
    assert.equal(distinctVersions.revision, 4);
    assert.equal(distinctVersions.authzVersion, 3);
    assert.equal(distinctVersions.membershipRevision, 2);
    assert.equal(distinctVersions.membershipAuthzVersion, 9);

    // Hồi quy QA #444: chấp nhận Asia/Ho_Chi_Minh và Asia/Bangkok cho cả ADMIN detail, refresh và USER member detail.
    const adminHcm = parseWorkspaceDetailDto({
      ...base,
      role: 'ADMIN',
      defaultTimezone: 'Asia/Ho_Chi_Minh',
    });
    assert.equal(adminHcm.defaultTimezone, 'Asia/Ho_Chi_Minh');

    const memberHcm = parseWorkspaceDetailDto({
      ...base,
      role: 'USER',
      defaultTimezone: 'Asia/Ho_Chi_Minh',
    });
    assert.equal(memberHcm.defaultTimezone, 'Asia/Ho_Chi_Minh');

    const adminBangkok = parseWorkspaceDetailDto({
      ...base,
      role: 'ADMIN',
      defaultTimezone: 'Asia/Bangkok',
    });
    assert.equal(adminBangkok.defaultTimezone, 'Asia/Bangkok');

    // Từ chối timezone giả/sai chuẩn từ payload server.
    assert.throws(
      () => parseWorkspaceDetailDto({ ...base, defaultTimezone: 'Mars/Olympus' }),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
    assert.throws(
      () => parseWorkspaceDetailDto({ ...base, defaultTimezone: '+07:00' }),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    // Từ chối thiếu membershipAuthzVersion hoặc thêm field lạ.
    const { membershipAuthzVersion: _omitted, ...missingMemberAuthz } = base;
    assert.throws(
      () => parseWorkspaceDetailDto(missingMemberAuthz),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
    assert.throws(
      () => parseWorkspaceDetailDto({ ...base, extraSecret: 'forbidden' }),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
  },
);

test('065 duplicate workspace names are disambiguated by distinct UUID short tags (UI-WSCRT-002)',
  /** Kiểm tra hai workspace trùng tên vẫn phân biệt rạch ròi theo UUID hiển thị ngắn. */
  () => {
    const first = formatWorkspaceShortId(WORKSPACE_A_ID);
    const second = formatWorkspaceShortId(WORKSPACE_B_ID);
    assert.equal(first, '33333333');
    assert.equal(second, '44444444');
    assert.notEqual(first, second);
  },
);

test('getWorkspaceDetailApi uses real GET /api/v1/workspaces/{id} contract, validates identity, and forwards errors cleanly',
  /** Kiểm tra API chi tiết workspace thật gửi đúng header `X-Auth-Context-Id` + `X-Workspace-Id`, `no-store`, xử lý 404/mismatch và abort. */
  async () => {
    const fixture = JSON.parse(
      readFileSync(new URL('../../contracts/fixtures/auth/workspace-scenarios.json', import.meta.url), 'utf8'),
    );
    const validDetail = fixture.scenarios.find((s) => s.id === 'CT-WORKSPACE-SELECT-RECHECK').response.body;
    const removed404 = fixture.scenarios.find((s) => s.id === 'CT-WORKSPACE-SELECT-MEMBERSHIP-REMOVED').response.body;

    globalThis.window = { setTimeout, clearTimeout };
    const seenRequests = [];

    globalThis.fetch = async (url, init) => {
      seenRequests.push({ url, init });
      if (url === `/api/v1/workspaces/${WORKSPACE_A_ID}`) {
        return jsonResponse(validDetail, 200);
      }
      if (url === `/api/v1/workspaces/${WORKSPACE_B_ID}`) {
        return jsonResponse(removed404, 404);
      }
      throw new Error(`Unexpected URL ${url}`);
    };

    const detail = await getWorkspaceDetailApi({
      contextId: CONTEXT_ID,
      workspaceId: WORKSPACE_A_ID,
    });
    assert.equal(detail.id, WORKSPACE_A_ID);
    assert.equal(detail.role, 'ADMIN');
    assert.equal(seenRequests[0].init.method, 'GET');
    assert.equal(seenRequests[0].init.cache, 'no-store');
    assert.equal(seenRequests[0].init.credentials, 'include');
    assert.equal(seenRequests[0].init.headers['X-Auth-Context-Id'], CONTEXT_ID);
    assert.equal(seenRequests[0].init.headers['X-Workspace-Id'], WORKSPACE_A_ID);

    // 404 khi membership đã bị thu hồi sau danh sách picker.
    await assert.rejects(
      () => getWorkspaceDetailApi({ contextId: CONTEXT_ID, workspaceId: WORKSPACE_B_ID }),
      (err) => err instanceof WorkspaceApiError && err.status === 404 && err.code === 'RESOURCE_NOT_FOUND',
    );

    // Chặn ID không khớp nếu response trả về workspace khác với path đã yêu cầu.
    globalThis.fetch = async () => jsonResponse({ ...validDetail, id: WORKSPACE_B_ID }, 200);
    await assert.rejects(
      () => getWorkspaceDetailApi({ contextId: CONTEXT_ID, workspaceId: WORKSPACE_A_ID }),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    // Chặn context hoặc workspaceId sai dạng trước khi mở mạng.
    await assert.rejects(
      () => getWorkspaceDetailApi({ contextId: 'bad-context', workspaceId: WORKSPACE_A_ID }),
      (err) => err instanceof WorkspaceApiError && err.status === 409 && err.code === 'AUTH_CONTEXT_MISMATCH',
    );
    await assert.rejects(
      () => getWorkspaceDetailApi({ contextId: CONTEXT_ID, workspaceId: 'not-a-uuid' }),
      (err) => err instanceof WorkspaceApiError && err.status === 404 && err.code === 'RESOURCE_NOT_FOUND',
    );
  },
);

test('065 patch capability remains BLOCKED_DEPENDENCY with no mock fallback while create idempotency keys match contract',
  /** Xác nhận PATCH 065 vẫn giữ trạng thái `BLOCKED_DEPENDENCY` không giả lập, đồng thời Idempotency-Key đạt chuẩn ASCII 16–128 ký tự. */
  () => {
    assert.equal(WORKSPACE_065_BLOCKED_CAPABILITIES.patch.status, 'BLOCKED_DEPENDENCY');
    assert.equal(WORKSPACE_065_BLOCKED_CAPABILITIES.patch.endpoint, 'PATCH /api/v1/workspaces/{id}');
    const generatedKey = generateWorkspaceIdempotencyKey();
    assert.equal(WORKSPACE_IDEMPOTENCY_KEY_PATTERN.test(generatedKey), true);
  },
);

test('createWorkspaceApi wires POST /api/v1/workspaces for 201 create, idempotent replay, quota 409, conflict 409, and pre-merge 404/405',
  /** Kiểm tra createWorkspaceApi gửi đúng header bắt buộc, không gắn X-Workspace-Id, xử lý 201, replay 201 và các mã lỗi 409/404/422/503. */
  async () => {
    const fixture = JSON.parse(
      readFileSync(new URL('../../contracts/fixtures/auth/workspace-scenarios.json', import.meta.url), 'utf8'),
    );
    const createdBody = fixture.scenarios.find((s) => s.id === 'CT-WORKSPACE-CREATE-SUCCESS').response.body;
    const idemKey = generateWorkspaceIdempotencyKey();
    const seen = [];
    let attempt = 0;

    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async (url, init) => {
      attempt += 1;
      seen.push({ url, init });
      if (attempt <= 2) {
        return jsonResponse(createdBody, 201);
      }
      if (attempt === 3) {
        return jsonResponse({
          error: {
            code: 'WORKSPACE_LIMIT_EXCEEDED',
            message: 'Đã đạt giới hạn 5 workspace tự tạo.',
            details: {},
            correlationId: 'corr_ws_quota_409',
          },
        }, 409);
      }
      if (attempt === 4) {
        return jsonResponse({
          error: {
            code: 'IDEMPOTENCY_CONFLICT',
            message: 'Idempotency-Key đã gắn với payload khác.',
            details: {},
            correlationId: 'corr_ws_idem_409',
          },
        }, 409);
      }
      if (attempt === 5) {
        return jsonResponse({
          error: {
            code: 'RESOURCE_NOT_FOUND',
            message: 'Không còn quyền trên workspace phát lại.',
            details: {},
            correlationId: 'corr_ws_replay_revoked_404',
          },
        }, 404);
      }
      return new Response('Not Found', { status: 404 });
    };

    // Lần 1: 201 Created, không gửi X-Workspace-Id.
    const first = await createWorkspaceApi({
      contextId: CONTEXT_ID,
      csrfToken: '<synthetic-csrf>',
      idempotencyKey: idemKey,
      input: { name: 'Lab IoT 2', description: null, defaultTimezone: 'Asia/Bangkok' },
    });
    assert.equal(first.id, createdBody.id);
    assert.equal(seen[0].url, '/api/v1/workspaces');
    assert.equal(seen[0].init.method, 'POST');
    assert.equal(seen[0].init.headers['X-Auth-Context-Id'], CONTEXT_ID);
    assert.equal(seen[0].init.headers['X-CSRF-Token'], '<synthetic-csrf>');
    assert.equal(seen[0].init.headers['Idempotency-Key'], idemKey);
    assert.equal(seen[0].init.headers['X-Workspace-Id'], undefined);

    // Lần 2: replay 201 dùng lại cùng Idempotency-Key và body chuẩn hóa.
    const replay = await createWorkspaceApi({
      contextId: CONTEXT_ID,
      csrfToken: '<synthetic-csrf>',
      idempotencyKey: idemKey,
      input: { name: '  Lab\u0020IoT 2 ', description: '   ', defaultTimezone: 'Asia/Bangkok' },
    });
    assert.equal(replay.id, first.id);
    assert.equal(seen[1].init.headers['Idempotency-Key'], idemKey);
    assert.equal(seen[1].init.body, seen[0].init.body);

    // Lần 3: 409 WORKSPACE_LIMIT_EXCEEDED (quota 5).
    await assert.rejects(
      () => createWorkspaceApi({
        contextId: CONTEXT_ID,
        csrfToken: '<synthetic-csrf>',
        idempotencyKey: generateWorkspaceIdempotencyKey(),
        input: { name: 'Workspace 6', defaultTimezone: 'UTC' },
      }),
      (err) => err instanceof WorkspaceApiError && err.status === 409 && err.code === 'WORKSPACE_LIMIT_EXCEEDED',
    );

    // Lần 4: 409 IDEMPOTENCY_CONFLICT khi payload khác dùng chung khóa.
    await assert.rejects(
      () => createWorkspaceApi({
        contextId: CONTEXT_ID,
        csrfToken: '<synthetic-csrf>',
        idempotencyKey: idemKey,
        input: { name: 'Payload khac', defaultTimezone: 'UTC' },
      }),
      (err) => err instanceof WorkspaceApiError && err.status === 409 && err.code === 'IDEMPOTENCY_CONFLICT',
    );

    // Lần 5: 404 RESOURCE_NOT_FOUND khi phát lại nhưng creator membership bị thu hồi.
    await assert.rejects(
      () => createWorkspaceApi({
        contextId: CONTEXT_ID,
        csrfToken: '<synthetic-csrf>',
        idempotencyKey: idemKey,
        input: { name: 'Lab IoT 2', defaultTimezone: 'Asia/Bangkok' },
      }),
      (err) => err instanceof WorkspaceApiError && err.status === 404 && err.code === 'RESOURCE_NOT_FOUND',
    );

    // Lần 6: route 404 không có ErrorEnvelope trước khi PR #26 merge -> ENDPOINT_UNAVAILABLE.
    await assert.rejects(
      () => createWorkspaceApi({
        contextId: CONTEXT_ID,
        csrfToken: '<synthetic-csrf>',
        idempotencyKey: generateWorkspaceIdempotencyKey(),
        input: { name: 'Before merge', defaultTimezone: 'UTC' },
      }),
      (err) => err instanceof WorkspaceApiError && err.status === 404 && err.code === 'ENDPOINT_UNAVAILABLE',
    );
  },
);

test('065 interrupted 201 response body is classified as a retryable transport failure',
  /** Phát 201 thật qua Response rồi ngắt stream sau khi client đã bắt đầu đọc JSON. */
  async () => {
    const originalFetch = globalThis.fetch;
    const originalWindow = globalThis.window;
    globalThis.window = { setTimeout, clearTimeout };
    let bodyStream;
    const bodyRead = Promise.withResolvers();
    const response = new Response(new ReadableStream({
      /** Giữ một đoạn JSON trong stream để client bắt đầu đọc trước khi mất kết nối. */
      start(controller) {
        bodyStream = controller;
        controller.enqueue(new TextEncoder().encode('{"id":'));
      },
      /** Báo client đã tiêu thụ đoạn đầu để mô phỏng ngắt sau header. */
      pull() {
        bodyRead.resolve();
      },
    }), { status: 201 });
    /** Trả header 201 ngay và để client đọc body từ stream đang mở. */
    globalThis.fetch = async () => response;

    try {
      const request = createWorkspaceApi({
        contextId: CONTEXT_ID,
        csrfToken: '<synthetic-csrf>',
        idempotencyKey: generateWorkspaceIdempotencyKey(),
        input: { name: 'Workspace with interrupted receipt', defaultTimezone: 'UTC' },
      });
      await bodyRead.promise;
      assert.equal(response.bodyUsed, true);
      bodyStream.error(new TypeError('Connection closed mid-body'));
      await assert.rejects(request, { code: 'NETWORK_ERROR', status: 0 });
    } finally {
      globalThis.fetch = originalFetch;
      globalThis.window = originalWindow;
    }
  },
);

test('AuthCoordinator.selectCreatedWorkspace verifies GET /workspaces/{id}, refreshes list, and enforces generation fence',
  /** Kiểm tra coordinator đối soát GET /workspaces/{id} trước khi mở workspace mới tạo và chặn response trễ sau invalidate/đổi phiên. */
  async (t) => {
    const fixture = JSON.parse(
      readFileSync(new URL('../../contracts/fixtures/auth/workspace-scenarios.json', import.meta.url), 'utf8'),
    );
    const createdDetail = fixture.scenarios.find((s) => s.id === 'CT-WORKSPACE-CREATE-SUCCESS').response.body;
    const storage = new Map();
    const calls = [];
    let latestState;
    let lockTail = Promise.resolve();

    globalThis.window = { setTimeout, clearTimeout };
    globalThis.localStorage = {
      getItem: (key) => storage.get(key) ?? null,
      setItem: (key, value) => storage.set(key, value),
      removeItem: (key) => storage.delete(key),
    };
    Object.defineProperty(globalThis, 'navigator', {
      configurable: true,
      value: {
        locks: {
          async request(_name, fn) {
            const next = lockTail.then(fn);
            lockTail = next.catch(() => undefined);
            return next;
          },
        },
      },
    });

    const profile = {
      id: createdDetail.creatorId,
      email: 'creator@example.test',
      mustChangePassword: false,
    };
    const metaHeaders = { 'X-Auth-Context-Id': CONTEXT_ID, 'X-CSRF-Token': '<synthetic-csrf>' };
    let resolveSlowDetail;
    let phase = 'normal';
    let listError;

    /** Mô phỏng phiên đã xác nhận và cho từng ca điều khiển kết quả GET danh sách sau tạo. */
    globalThis.fetch = async (url, init = {}) => {
      if (url === '/api/v1/me' && init.credentials === 'omit') {
        return jsonResponse({ error: { code: 'SESSION_EXPIRED', message: 'Chưa đăng nhập', details: {}, correlationId: 'c1' } }, 401);
      }
      calls.push({ url, method: init.method ?? 'GET' });
      if (url === '/api/v1/auth/login') {
        return new Response(JSON.stringify({ me: profile, limited: false, expiresAt: '2026-12-31T00:00:00Z' }), { status: 200, headers: metaHeaders });
      }
      if (url === '/api/v1/me') {
        return new Response(JSON.stringify({ ...profile, displayTimezone: 'UTC', preferencesRevision: 1 }), { status: 200, headers: metaHeaders });
      }
      if (url === '/api/v1/workspaces') {
        if (listError?.brokenBody) return new Response('', { status: listError.status });
        if (listError) return jsonResponse({ error: { code: listError.code } }, listError.status);
        const items = phase === 'normal'
          ? []
          : [{ id: createdDetail.id, name: createdDetail.name, status: 'ACTIVE', role: 'ADMIN', revision: 1 }];
        return jsonResponse({ items, nextCursor: null }, 200);
      }
      if (url === `/api/v1/workspaces/${createdDetail.id}`) {
        if (phase === 'slow') {
          return await new Promise((resolve) => { resolveSlowDetail = resolve; });
        }
        return jsonResponse(createdDetail, 200);
      }
      throw new Error(`Unexpected URL ${url}`);
    };

    const coordinator = new AuthCoordinator((next) => { latestState = next; });
    await coordinator.signIn('creator@example.test', 'StrongPassword123!');
    assert.equal(latestState.phase, 'picker');

    // Cho phép hoàn tất selectCreatedWorkspace: gọi GET /workspaces/{id} trước, rồi làm mới danh sách và mở selected.
    phase = 'created';
    await coordinator.selectCreatedWorkspace(createdDetail.id, CONTEXT_ID);
    assert.equal(latestState.phase, 'selected');
    assert.equal(latestState.selected?.id, createdDetail.id);
    assert.equal(latestState.workspaces.length, 1);
    assert.equal(
      calls.slice(-2).map((c) => c.url).join(','),
      `/api/v1/workspaces/${createdDetail.id},/api/v1/workspaces`,
    );

    // Chặn callback sai contextId ngay lập tức.
    await coordinator.restore();
    assert.equal(latestState.phase, 'picker');
    await coordinator.selectCreatedWorkspace(createdDetail.id, WORKSPACE_B_ID);
    assert.equal(latestState.phase, 'picker');

    const authorityFailures = [
      { status: 401, code: 'SESSION_EXPIRED' },
      { status: 409, code: 'AUTH_CONTEXT_MISMATCH' },
      { status: 403, code: 'PASSWORD_CHANGE_REQUIRED' },
      { status: 401, code: 'PROTOCOL_ERROR', brokenBody: true },
    ];
    for (const failure of authorityFailures) {
      await t.test(`list failure ${failure.status} ${failure.code} locks workspace access`,
        /** GET detail 200 không được mở workspace nếu lần đọc quyền kế tiếp bị từ chối. */
        async () => {
          await coordinator.restore();
          listError = failure;
          try {
            const callStart = calls.length;
            assert.equal(await coordinator.selectCreatedWorkspace(createdDetail.id, CONTEXT_ID), false);
            assert.deepEqual(calls.slice(callStart).map(
              /** Giữ thứ tự detail trước list để bắt hồi quy fallback sai. */
              ({ url }) => url,
            ), [`/api/v1/workspaces/${createdDetail.id}`, '/api/v1/workspaces']);
            assert.equal(latestState.phase, 'recovery');
            assert.equal(latestState.error, failure.code);
            assert.equal(latestState.selected, undefined);
            assert.deepEqual(latestState.workspaces, []);
            assert.equal(coordinator.getSessionMetadata(), undefined);
          } finally {
            listError = undefined;
          }
        },
      );
    }

    await t.test('list 503 still allows selection after verified detail',
      /** Lỗi tạm thời cho phép dùng detail hợp lệ của phiên hiện hành. */
      async () => {
        await coordinator.restore();
        listError = { status: 503, code: 'SERVICE_UNAVAILABLE' };
        try {
          assert.equal(await coordinator.selectCreatedWorkspace(createdDetail.id, CONTEXT_ID), true);
          assert.equal(latestState.phase, 'selected');
          assert.equal(latestState.selected?.id, createdDetail.id);
        } finally {
          listError = undefined;
        }
      },
    );
    await coordinator.restore();

    // Generation fence: invalidate trong khi đang chờ GET /workspaces/{id} -> response về trễ không được mở selected.
    phase = 'slow';
    const pendingSelect = coordinator.selectCreatedWorkspace(createdDetail.id, CONTEXT_ID);
    await new Promise((resolve) => setTimeout(resolve, 10));
    coordinator.invalidate();
    resolveSlowDetail(jsonResponse(createdDetail, 200));
    await pendingSelect;
    assert.notEqual(latestState.phase, 'selected');
  },
);
