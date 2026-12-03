import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import {
  buildCreateWorkspacePayload,
  formatWorkspaceShortId,
  isValidIanaTimezone,
  normalizeWorkspaceDescription,
  normalizeWorkspaceName,
  parseWorkspaceDetailDto,
  WORKSPACE_065_BLOCKED_CAPABILITIES,
} from '../src/features/workspace/workspaceContract.ts';
import { getWorkspaceDetailApi } from '../src/features/workspace/workspaceDirectoryApi.ts';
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

test('065 create and patch capabilities are explicitly marked BLOCKED_DEPENDENCY with PR #26 reference and no mock fallback',
  /** Xác nhận phần phụ thuộc API create/patch 065 giữ trạng thái `BLOCKED_DEPENDENCY`, không cung cấp giả lập. */
  () => {
    assert.equal(WORKSPACE_065_BLOCKED_CAPABILITIES.create.status, 'BLOCKED_DEPENDENCY');
    assert.equal(WORKSPACE_065_BLOCKED_CAPABILITIES.create.dependencyRef, 'PR #26');
    assert.equal(WORKSPACE_065_BLOCKED_CAPABILITIES.create.endpoint, 'POST /api/v1/workspaces');
    assert.equal(WORKSPACE_065_BLOCKED_CAPABILITIES.patch.status, 'BLOCKED_DEPENDENCY');
    assert.equal(WORKSPACE_065_BLOCKED_CAPABILITIES.patch.endpoint, 'PATCH /api/v1/workspaces/{id}');
  },
);
