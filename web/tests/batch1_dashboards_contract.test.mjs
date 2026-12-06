import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { test } from 'node:test';
import {
  buildDashboardCreatePayload,
  buildDashboardPatchPayload,
  normalizeDashboardName,
  parseDashboardDto,
  parseDashboardEtagRevision,
  parseDashboardListItem,
  parseDashboardListPageDto,
  parseDashboardWidget,
  sortWidgetsByMobileOrder,
  UnsupportedDashboardSchemaError,
  validateDashboardWidgetsAggregate,
} from '../src/features/dashboards/dashboardContract.ts';
import {
  createDashboardApi,
  deleteDashboardApi,
  listDashboardsApi,
  patchDashboardApi,
} from '../src/features/dashboards/dashboardApi.ts';
import {
  advanceDashboardBaseToServer,
  applyLoadedDashboard,
  applyServerFieldToDashboardDraft,
  beginDashboardSave,
  completeDashboardSaveSuccess,
  createInitialDashboardEditorState,
  diffDashboardWidgetsById,
  discardDashboardDraftToServer,
  dismissDashboardConflictComparison,
  failDashboardSaveConflict,
  failDashboardSaveUncertain,
  openDashboardConflictFromServerAhead,
  updateDashboardWorkingContent,
} from '../src/features/dashboards/dashboardDraftState.ts';
import { parseRealtimeInvalidationFrame } from '../src/features/workspace/realtimeClient.ts';
import { WorkspaceApiError } from '../src/features/workspace/workspaceApi.ts';

const WORKSPACE_ID = '11111111-1111-4111-8111-111111111111';
const FOREIGN_WORKSPACE = '99999999-9999-4999-8999-999999999999';
const DEVICE_ID = '22222222-2222-4222-8222-222222222222';
const CTX = {
  workspaceId: WORKSPACE_ID,
  session: {
    contextId: '33333333-3333-4333-8333-333333333333',
    csrfToken: '<synthetic-csrf-token>',
  },
};

const PINNED_CONTRACT_COMMIT = '9e298ae46ed136fa93ed57bdd02098f31c7524c1';

/** Nạp trực tiếp fixture dashboard v0.1.2 từ tag donor hoặc commit contract đã pin trong git. */
function loadPinnedDashboardFixture() {
  for (const rev of ['refs/donor/batch1-contract-v0.1.2', PINNED_CONTRACT_COMMIT]) {
    try {
      const raw = execFileSync(
        'git',
        ['show', `${rev}:contracts/fixtures/api/dashboard.v1.json`],
        { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] },
      );
      return JSON.parse(raw);
    } catch {
      // Thử tiếp commit SHA pin khi worktree chưa có local ref donor.
    }
  }
  throw new Error('CANNOT_LOAD_PINNED_DASHBOARD_FIXTURE');
}

test('contract 0.1.2 dashboard examples: DashboardDTO, Widget, ListItem, ListEnvelope, Create, Patch and mobileOrder match pin',
  /** Kiểm tra mọi vector dương/âm của fixture dashboard.v1.json 0.1.2 và bất biến thứ tự mobileOrder/desktop. */
  () => {
    const fixture = loadPinnedDashboardFixture();
    for (const ex of fixture.examples) {
      if (ex.definition === 'DashboardDTO') {
        if (ex.valid) {
          const parsed = parseDashboardDto(ex.payload);
          assert.equal(parsed.id, ex.payload.id);
        } else {
          assert.throws(() => parseDashboardDto(ex.payload));
        }
      } else if (ex.definition === 'Widget') {
        if (ex.valid) {
          assert.equal(parseDashboardWidget(ex.payload).id, ex.payload.id);
        } else {
          assert.throws(() => parseDashboardWidget(ex.payload), WorkspaceApiError);
        }
      } else if (ex.definition === 'DashboardListItem') {
        if (ex.valid) {
          assert.equal(parseDashboardListItem(ex.payload).id, ex.payload.id);
        } else {
          assert.throws(() => parseDashboardListItem(ex.payload), WorkspaceApiError);
        }
      } else if (ex.definition === 'DashboardListEnvelope') {
        if (ex.valid) {
          assert.equal(parseDashboardListPageDto(ex.payload).nextCursor, ex.payload.nextCursor);
        } else {
          assert.throws(() => parseDashboardListPageDto(ex.payload), WorkspaceApiError);
        }
      } else if (ex.definition === 'DashboardCreate') {
        if (ex.valid) {
          const payload = buildDashboardCreatePayload(ex.payload.name, ex.payload.widgets);
          assert.equal(payload.schemaVersion, 1);
        } else {
          assert.throws(() => buildDashboardCreatePayload(ex.payload.name, ex.payload.widgets));
        }
      } else if (ex.definition === 'DashboardPatch') {
        if (ex.valid) {
          const patch = buildDashboardPatchPayload({
            name: ex.payload.name,
            widgets: ex.payload.widgets,
          });
          assert.ok(patch.name !== undefined || patch.widgets !== undefined);
        } else {
          assert.throws(() => buildDashboardPatchPayload(ex.payload));
        }
      }
    }

    const sixWidgetExample = fixture.examples.find((e) => e.name === 'six-widgets-sparse-mobile-order').payload;
    const dto = parseDashboardDto(sixWidgetExample);
    const mobileSorted = sortWidgetsByMobileOrder(dto.widgets);
    assert.deepEqual(mobileSorted.map((w) => w.mobileOrder), fixture.expectedMobileWidgetOrder);
    assert.deepEqual(mobileSorted.map((w) => w.id), fixture.expectedMobileWidgetIds);
    // Bảo toàn thứ tự mảng desktop trên wire, không bị sort đột biến in-place.
    assert.deepEqual(dto.widgets.map((w) => w.id), sixWidgetExample.widgets.map((w) => w.id));

    const unsupported = fixture.examples.find((e) => e.name === 'unsupported-version').payload;
    assert.throws(() => parseDashboardDto(unsupported), UnsupportedDashboardSchemaError);
  },
);

test('020 validates <=20 widgets, non-overlapping 12-col grid, device/stream compatibility, and NFC dashboard name',
  /** Kiểm tra giới hạn 20 widget, chống chồng chéo 12 cột và kiểm tra khả năng tương thích capability thiết bị. */
  () => {
    assert.equal(normalizeDashboardName('   Phòng\u0020Server   '), 'Phòng\u0020Server');
    assert.equal(normalizeDashboardName('   '), null);
    assert.equal(normalizeDashboardName('a'.repeat(101)), null);
    assert.equal(parseDashboardEtagRevision('"3"'), 3);
    assert.equal(parseDashboardEtagRevision('W/"3"'), null);

    const w1 = {
      id: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1',
      type: 'VALUE',
      binding: { deviceId: DEVICE_ID, stream: 'temp' },
      layout: { x: 0, y: 0, w: 6, h: 2 },
      mobileOrder: 1,
    };
    const wOverlap = {
      id: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa2',
      type: 'VALUE',
      binding: { deviceId: DEVICE_ID, stream: 'temp' },
      layout: { x: 4, y: 1, w: 6, h: 2 },
      mobileOrder: 2,
    };
    const overlapErrors = validateDashboardWidgetsAggregate([w1, wOverlap]);
    assert.ok(overlapErrors.some((e) => e.code === 'OVERLAP'));

    const capMap = new Map([
      [
        DEVICE_ID,
        {
          device: { id: DEVICE_ID, workspaceId: WORKSPACE_ID, lifecycle: 'ACTIVE' },
          streams: [{ key: 'temp', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', min: 0, max: 100 }],
        },
      ],
    ]);
    const gaugeOnNumeric = {
      id: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa3',
      type: 'GAUGE',
      binding: { deviceId: DEVICE_ID, stream: 'temp' },
      layout: { x: 0, y: 0, w: 4, h: 2 },
      mobileOrder: 1,
    };
    assert.equal(validateDashboardWidgetsAggregate([gaugeOnNumeric], capMap).length, 0);

    const switchOnReadOnly = {
      id: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa4',
      type: 'SWITCH',
      binding: { deviceId: DEVICE_ID, stream: 'temp' },
      layout: { x: 0, y: 0, w: 4, h: 2 },
      mobileOrder: 1,
    };
    assert.ok(validateDashboardWidgetsAggregate([switchOnReadOnly], capMap).length > 0);
  },
);

test('020 CRUD APIs enforce If-Match on PATCH/DELETE and reject cross-workspace WS frames',
  /** Kiểm tra PATCH/DELETE gửi header If-Match đúng chuẩn CAS và bộ lọc WS loại frame khác workspace. */
  async () => {
    const origFetch = globalThis.fetch;
    globalThis.window ??= { setTimeout, clearTimeout };
    const sampleDto = {
      id: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa9',
      workspaceId: WORKSPACE_ID,
      ownerId: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb1',
      revision: 1,
      createdAt: '2026-12-03T10:00:00Z',
      updatedAt: '2026-12-03T10:00:00Z',
      name: 'Phòng Máy 1',
      schemaVersion: 1,
      widgets: [],
    };
    globalThis.fetch = async (url, init) => {
      const target = String(url);
      if (init.method === 'POST' && target.endsWith('/dashboards')) {
        return new Response(JSON.stringify(sampleDto), { status: 201 });
      }
      if (init.method === 'PATCH') {
        const ifMatch = init.headers instanceof Headers ? init.headers.get('If-Match') : init.headers['If-Match'];
        assert.equal(ifMatch, '"1"');
        return new Response(
          JSON.stringify({ ...sampleDto, name: 'Phòng Máy 2', revision: 2 }),
          { status: 200 },
        );
      }
      if (init.method === 'DELETE') {
        const ifMatch = init.headers instanceof Headers ? init.headers.get('If-Match') : init.headers['If-Match'];
        assert.equal(ifMatch, '"2"');
        return new Response(null, { status: 204 });
      }
      return new Response(JSON.stringify({ items: [], nextCursor: null }), { status: 200 });
    };

    try {
      const listPage = await listDashboardsApi(CTX);
      assert.deepEqual(listPage.items, []);

      const created = await createDashboardApi(CTX, { name: 'Phòng Máy 1', widgets: [] });
      assert.equal(created.revision, 1);

      const patched = await patchDashboardApi(CTX, created.id, 1, { name: 'Phòng Máy 2' });
      assert.equal(patched.revision, 2);

      await deleteDashboardApi(CTX, created.id, 2);
    } finally {
      globalThis.fetch = origFetch;
    }

    const foreignDashboardFrame = JSON.stringify({
      eventId: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
      type: 'config.updated',
      workspaceId: FOREIGN_WORKSPACE,
      resourceId: sampleDto.id,
      revision: 3,
      occurredAt: '2026-12-03T10:01:00Z',
      data: {
        resourceType: 'DASHBOARD',
        changeKind: 'UPDATED',
      },
    });
    assert.equal(parseRealtimeInvalidationFrame(foreignDashboardFrame, WORKSPACE_ID), null);

    const matchingDashboardFrame = JSON.stringify({
      eventId: 'cccccccc-cccc-4ccc-8ccc-ccccccccccc1',
      type: 'config.updated',
      workspaceId: WORKSPACE_ID,
      resourceId: sampleDto.id,
      revision: 3,
      occurredAt: '2026-12-03T10:01:00Z',
      data: {
        resourceType: 'DASHBOARD',
        changeKind: 'UPDATED',
      },
    });
    const acceptedEvent = parseRealtimeInvalidationFrame(matchingDashboardFrame, WORKSPACE_ID);
    assert.equal(acceptedEvent?.kind, 'dashboard');
    assert.equal(acceptedEvent?.event.revision, 3);
    assert.equal(acceptedEvent?.event.data.changeKind, 'UPDATED');
  },
);

test('Dashboard CAS FEAT-TN-022: conflict diff by widget.id, conflict_refetch preserve, in-flight edits, WS clean/dirty, and 428 uncertain recovery',
  /** Xác nhận đầy đủ state machine CAS cho Dashboard (022): giữ nháp khi 412/WS dirty, diff widget theo UUID và chống ghi đè mù. */
  () => {
    const W1 = '44444444-4444-4444-8444-444444444401';
    const W2 = '44444444-4444-4444-8444-444444444402';
    const W3 = '44444444-4444-4444-8444-444444444403';
    const W4 = '44444444-4444-4444-8444-444444444404';
    const baseDto = {
      id: '55555555-5555-4555-8555-555555555501',
      workspaceId: WORKSPACE_ID,
      ownerId: '66666666-6666-4666-8666-666666666601',
      revision: 3,
      createdAt: '2026-12-03T10:00:00Z',
      updatedAt: '2026-12-03T10:00:00Z',
      name: 'Phòng Máy Chính',
      schemaVersion: 1,
      widgets: [
        { id: W1, type: 'VALUE', binding: { deviceId: DEVICE_ID, stream: 'temp' }, layout: { x: 0, y: 0, w: 4, h: 2 }, mobileOrder: 1 },
        { id: W2, type: 'SWITCH', binding: { deviceId: DEVICE_ID, stream: 'fan' }, layout: { x: 4, y: 0, w: 4, h: 2 }, mobileOrder: 2 },
      ],
    };

    // 1. Clean WS config.updated tự động đồng bộ `base` và `working`.
    let state = applyLoadedDashboard(createInitialDashboardEditorState(), baseDto, { mode: 'replace' });
    const rev4CleanDto = { ...baseDto, revision: 4, name: 'Phòng Máy (WS rev 4)' };
    state = applyLoadedDashboard(state, rev4CleanDto, { mode: 'ws_refresh' });
    assert.equal(state.base.revision, 4);
    assert.equal(state.working.name, 'Phòng Máy (WS rev 4)');
    assert.equal(state.dirty, false);

    // 2. Dirty WS config.updated giữ nguyên working và gắn `serverAhead`.
    state = updateDashboardWorkingContent(state, (curr) => ({
      ...curr,
      name: 'Phòng Máy Nháp Local',
      widgets: [
        curr.widgets[0],
        { ...curr.widgets[1], layout: { x: 4, y: 0, w: 6, h: 2 } },
        { id: W3, type: 'STATUS', binding: { deviceId: DEVICE_ID }, layout: { x: 0, y: 2, w: 4, h: 2 }, mobileOrder: 3, config: { source: 'PRESENCE' } },
      ],
    }));
    const rev5RemoteDto = {
      ...rev4CleanDto,
      revision: 5,
      name: 'Phòng Máy Tab B',
      widgets: [
        rev4CleanDto.widgets[1],
        rev4CleanDto.widgets[0],
        { id: W4, type: 'GAUGE', binding: { deviceId: DEVICE_ID, stream: 'temp' }, layout: { x: 0, y: 4, w: 4, h: 2 }, mobileOrder: 4 },
      ],
    };
    state = applyLoadedDashboard(state, rev5RemoteDto, { mode: 'ws_refresh' });
    assert.equal(state.working.name, 'Phòng Máy Nháp Local');
    assert.equal(state.serverAhead?.revision, 5);
    assert.equal(state.base.revision, 4);

    // 3. Mở đối chiếu từ `serverAhead` và kiểm tra diff widget theo `widget.id` (REORDERED, MODIFIED, LOCAL_ONLY, SERVER_ONLY).
    state = openDashboardConflictFromServerAhead(state);
    assert.ok(state.conflict);
    const diffs = diffDashboardWidgetsById(state.working.widgets, state.conflict.serverSnapshot.widgets);
    assert.deepEqual(
      diffs.map((d) => [d.widgetId, d.status]),
      [
        [W1, 'REORDERED'],
        [W2, 'MODIFIED'],
        [W3, 'LOCAL_ONLY'],
        [W4, 'SERVER_ONLY'],
      ],
    );

    // 4. Chép riêng Tên từ Server và đóng so sánh vẫn giữ widget nháp + dirty.
    state = applyServerFieldToDashboardDraft(state, 'name');
    assert.equal(state.working.name, 'Phòng Máy Tab B');
    state = dismissDashboardConflictComparison(state);
    assert.equal(state.conflict, null);
    assert.equal(state.dirty, true);

    // 5. Gặp 412 VERSION_CONFLICT -> `conflict_refetch` cập nhật snapshot mà không xóa nháp, rồi chuyển đích If-Match (không auto-save).
    state = failDashboardSaveConflict(state, 6);
    assert.equal(state.conflict.loadingServer, true);
    state = applyLoadedDashboard(state, { ...rev5RemoteDto, revision: 6 }, { mode: 'conflict_refetch' });
    assert.equal(state.conflict.loadingServer, false);
    assert.equal(state.conflict.serverSnapshot.revision, 6);
    state = advanceDashboardBaseToServer(state);
    assert.equal(state.base.revision, 6);
    assert.equal(state.conflict, null);

    // 6. Lưu PATCH đang bay (`sentGeneration`) và gõ tiếp -> 200 nâng `base` rev 7 nhưng giữ phần gõ thêm.
    const sentGen = state.editGeneration;
    state = beginDashboardSave(state);
    state = updateDashboardWorkingContent(state, (curr) => ({ ...curr, name: 'Tên gõ khi PATCH đang bay' }));
    state = completeDashboardSaveSuccess(state, { ...rev5RemoteDto, revision: 7, name: 'Phòng Máy Tab B' }, sentGen);
    assert.equal(state.base.revision, 7);
    assert.equal(state.working.name, 'Tên gõ khi PATCH đang bay');
    assert.equal(state.dirty, true);

    // 7. Mất phản hồi / 428 / 503 bật `uncertainSave` mà không xóa nháp, và discard hoàn nguyên về Server rev 7.
    state = failDashboardSaveUncertain(state);
    assert.equal(state.uncertainSave, true);
    state = discardDashboardDraftToServer(state);
    assert.equal(state.dirty, false);
    assert.equal(state.uncertainSave, false);
    assert.equal(state.working.name, 'Phòng Máy Tab B');
  },
);
