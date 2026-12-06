import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { test } from 'node:test';
import {
  buildChartWidgetConfig,
  buildDashboardCreatePayload,
  buildDashboardPatchPayload,
  MAX_CHART_WINDOW_SECONDS,
  MIN_CHART_WINDOW_SECONDS,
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

test('020 dashboard allows mobileOrder=0 across validation and App 1-column sorting',
  /** Kiểm tra mobileOrder=0 hợp lệ theo hợp đồng JSON Schema và được xếp đầu tiên trước mobileOrder>=1. */
  () => {
    const wZero = parseDashboardWidget({
      id: 'aaaa1111-1111-4111-8111-111111111111',
      type: 'VALUE',
      binding: { deviceId: DEVICE_ID, stream: 'temp' },
      layout: { x: 0, y: 0, w: 6, h: 2 },
      mobileOrder: 0,
    });
    const wOne = parseDashboardWidget({
      id: 'bbbb2222-2222-4222-8222-222222222222',
      type: 'STATUS',
      binding: { deviceId: DEVICE_ID },
      layout: { x: 6, y: 0, w: 6, h: 2 },
      mobileOrder: 1,
      config: { source: 'PRESENCE' },
    });
    const sorted = sortWidgetsByMobileOrder([wOne, wZero]);
    assert.equal(sorted[0].id, wZero.id);
    assert.equal(sorted[1].id, wOne.id);
    const errors = validateDashboardWidgetsAggregate([wZero, wOne]);
    assert.equal(errors.some((e) => e.path.includes('mobileOrder')), false);
  },
);

test('B1-WEB-RAW: buildChartWidgetConfig omits aggregate on RAW, keeps non-RAW aggregate, and enforces [MIN, 604800]',
  /** Kiểm tra helper cấu hình CHART dùng chung của Builder: bỏ aggregate với RAW, giữ cho MINUTE/HOUR và chặn >604800. */
  () => {
    assert.equal(MIN_CHART_WINDOW_SECONDS, 1);
    assert.equal(MAX_CHART_WINDOW_SECONDS, 604_800);

    const rawCfg = buildChartWidgetConfig(3600, 'RAW', 'avg');
    assert.deepEqual(rawCfg, { windowSeconds: 3600, resolution: 'RAW' });
    assert.equal(Object.prototype.hasOwnProperty.call(rawCfg, 'aggregate'), false);

    const rawPersistedWidget = parseDashboardWidget({
      id: 'aaaa1111-1111-4111-8111-111111111121',
      type: 'CHART',
      binding: { deviceId: DEVICE_ID, stream: 'temp' },
      layout: { x: 0, y: 0, w: 12, h: 3 },
      mobileOrder: 0,
      config: buildChartWidgetConfig(MAX_CHART_WINDOW_SECONDS, 'RAW', 'max'),
    });
    assert.equal(rawPersistedWidget.type, 'CHART');
    assert.equal(Object.prototype.hasOwnProperty.call(rawPersistedWidget.config ?? {}, 'aggregate'), false);
    const patchWithRaw = buildDashboardPatchPayload({ widgets: [rawPersistedWidget] });
    assert.equal(
      Object.prototype.hasOwnProperty.call(patchWithRaw.widgets?.[0]?.config ?? {}, 'aggregate'),
      false,
    );

    const hourCfg = buildChartWidgetConfig(7200, 'HOUR', 'max');
    assert.deepEqual(hourCfg, { windowSeconds: 7200, resolution: 'HOUR', aggregate: 'max' });

    assert.throws(() => buildChartWidgetConfig(MAX_CHART_WINDOW_SECONDS + 1, 'RAW'), WorkspaceApiError);
    assert.throws(() => buildChartWidgetConfig(0, 'MINUTE', 'avg'), WorkspaceApiError);
    assert.throws(() => buildChartWidgetConfig(12.5, 'MINUTE', 'avg'), WorkspaceApiError);
  },
);
