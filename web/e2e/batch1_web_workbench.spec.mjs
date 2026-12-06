/**
 * Bộ kiểm thử giao diện trình duyệt bằng route giả lập (UI mock regression) cho Batch 1 Web (`014`–`020`, `067`).
 * Lưu ý: đây là bằng chứng kiểm thử hiển thị/hành vi client trên Chrome, KHÔNG thay thế kiểm thử tích hợp backend/DB/MQTT thật.
 */
import { expect, test } from '@playwright/test';

const USER_ID = '11111111-1111-4111-8111-111111111111';
const WS_A_ID = '33333333-3333-4333-8333-333333333333';
const WS_B_ID = '44444444-4444-4444-8444-444444444444';
const DEVICE_A_ID = '55555555-5555-4555-8555-555555555555';
const TEMPLATE_VER_ID = '66666666-6666-4666-8666-666666666666';
const DASHBOARD_ID = '77777777-7777-4777-8777-777777777777';
const CMD_ID = '88888888-8888-4888-8888-888888888888';
const CONTEXT_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

/** Tạo bản ghi thiết bị chi tiết chuẩn `device-detail.v1.json` với `lastSeen` tươi. */
function makeDeviceDetail(workspaceId) {
  const freshLastSeen = new Date(Date.now() - 4000).toISOString();
  return {
    id: DEVICE_A_ID,
    workspaceId,
    ownerId: USER_ID,
    templateVersionId: TEMPLATE_VER_ID,
    serial: 'SN-BATCH1-001',
    name: 'Tủ Điều Khiển A1',
    model: 'NX-CTRL-1',
    room: 'Lab 1',
    tags: ['batch1'],
    lifecycle: 'ACTIVE',
    connectivity: 'ONLINE',
    lastSeen: freshLastSeen,
    firmwareVersion: '1.0.0',
    firmwareDigest: 'sha256:0123456789abcdef',
    hardwareRevision: 'rev-a',
    credentialStatus: 'ACTIVE',
    maintenance: 'NONE',
    capabilities: [{ type: 'SET_VALUE', stream: 'fan', safeValue: false }],
    revision: 2,
    createdAt: '2026-12-01T00:00:00.000Z',
    updatedAt: freshLastSeen,
    snapshotAt: freshLastSeen,
    templateSnapshot: {
      id: TEMPLATE_VER_ID,
      schemaVersion: 1,
      model: 'NX-CTRL-1',
      streams: [
        { key: 'temp', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: '°C', min: 0, max: 50 },
        { key: 'fan', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
        { key: 'mode', type: 'ENUM', channelKind: 'STATE', direction: 'READ_WRITE', enumValues: ['AUTO', 'MANUAL'] },
      ],
      commands: [{ type: 'SET_VALUE', stream: 'fan', safeValue: false }],
    },
  };
}

/** Tạo dashboard mẫu chứa đủ 6 loại widget `020` kèm thứ tự `mobileOrder` thưa. */
function makeSixWidgetDashboard(workspaceId, revision = 1, name = 'Dashboard Vận Hành') {
  return {
    id: DASHBOARD_ID,
    workspaceId,
    ownerId: USER_ID,
    revision,
    createdAt: '2026-12-03T01:00:00.000Z',
    updatedAt: '2026-12-03T02:00:00.000Z',
    name,
    schemaVersion: 1,
    widgets: [
      {
        id: '99999999-9999-4999-8999-999999999901',
        type: 'VALUE',
        binding: { deviceId: DEVICE_A_ID, stream: 'temp' },
        layout: { x: 0, y: 0, w: 4, h: 2 },
        mobileOrder: 30,
      },
      {
        id: '99999999-9999-4999-8999-999999999902',
        type: 'GAUGE',
        binding: { deviceId: DEVICE_A_ID, stream: 'temp' },
        layout: { x: 4, y: 0, w: 4, h: 2 },
        mobileOrder: 10,
        config: { min: 0, max: 50 },
      },
      {
        id: '99999999-9999-4999-8999-999999999903',
        type: 'STATUS',
        binding: { deviceId: DEVICE_A_ID },
        layout: { x: 8, y: 0, w: 4, h: 2 },
        mobileOrder: 20,
        config: { source: 'PRESENCE' },
      },
      {
        id: '99999999-9999-4999-8999-999999999904',
        type: 'SWITCH',
        binding: { deviceId: DEVICE_A_ID, stream: 'fan' },
        layout: { x: 0, y: 2, w: 4, h: 2 },
        mobileOrder: 40,
      },
      {
        id: '99999999-9999-4999-8999-999999999905',
        type: 'BUTTON',
        binding: { deviceId: DEVICE_A_ID, stream: 'mode' },
        layout: { x: 4, y: 2, w: 4, h: 2 },
        mobileOrder: 50,
        config: { value: 'AUTO' },
      },
      {
        id: '99999999-9999-4999-8999-999999999906',
        type: 'CHART',
        binding: { deviceId: DEVICE_A_ID, stream: 'temp' },
        layout: { x: 0, y: 4, w: 12, h: 3 },
        mobileOrder: 60,
        config: { windowSeconds: 3600, resolution: 'MINUTE', aggregate: 'avg' },
      },
    ],
  };
}

/** Thiết lập route giả lập Auth/Workspace A (ADMIN) + Workspace B (USER) và kênh WS realtime trên Playwright page. */
async function setupAuthRoutes(page, apiHandler, wsOptions = {}) {
  let loggedIn = false;
  let ticketCounter = 0;
  let latestTicket = '';
  const capturedWsTickets = [];
  const capturedWsFrames = [];
  const activeWsRoutes = [];

  await page.route('https://fonts.googleapis.com/**', (route) => route.fulfill({ status: 200, contentType: 'text/css', body: '' }));
  await page.route('https://fonts.gstatic.com/**', (route) => route.abort());
  await page.routeWebSocket('**/api/v1/realtime', (ws) => {
    activeWsRoutes.push(ws);
    let authed = false;
    ws.onMessage((message) => {
      if (typeof message !== 'string') return;
      if (!authed) {
        capturedWsTickets.push(message);
        if (/^[0-9a-f]{64}$/.test(message) && message === latestTicket) {
          authed = true;
          ws.send('AUTHENTICATED');
        } else {
          ws.close({ code: 1008, reason: 'INVALID_TICKET' });
        }
        return;
      }
      capturedWsFrames.push(JSON.parse(message));
      const frame = JSON.parse(message);
      if (wsOptions.onClientFrame) {
        const handled = wsOptions.onClientFrame(ws, frame);
        if (handled === true) return;
      }
      if (frame.type === 'subscribe') {
        ws.send(JSON.stringify({
          type: 'subscribe.ack',
          requestId: frame.requestId,
          resources: frame.resources,
        }));
      } else if (frame.type === 'unsubscribe') {
        ws.send(JSON.stringify({
          type: 'unsubscribe.ack',
          requestId: frame.requestId,
          resources: frame.resources,
        }));
      }
    });
  });
  await page.route('**/api/v1/**', async (route) => {
    const req = route.request();
    const url = new URL(req.url());
    const pathname = url.pathname;

    if (pathname === '/api/v1/auth/login' && req.method() === 'POST') {
      loggedIn = true;
      return route.fulfill({
        status: 200,
        headers: {
          'Content-Type': 'application/json',
          'Cache-Control': 'no-store',
          'X-Auth-Context-Id': CONTEXT_ID,
          'X-CSRF-Token': 'synthetic-csrf-token',
        },
        body: JSON.stringify({
          me: {
            id: USER_ID,
            email: 'operator@nexa.test',
            mustChangePassword: false,
          },
          expiresAt: new Date(Date.now() + 3600_000).toISOString(),
          limited: false,
        }),
      });
    }

    if (pathname === '/api/v1/me') {
      if (!loggedIn) {
        return route.fulfill({
          status: 401,
          headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
          body: JSON.stringify({
            error: {
              code: 'SESSION_EXPIRED',
              message: 'Phiên đăng nhập không hợp lệ hoặc đã hết hạn.',
              details: {},
              correlationId: 'corr_mock_readiness',
            },
          }),
        });
      }
      return route.fulfill({
        status: 200,
        headers: {
          'Content-Type': 'application/json',
          'Cache-Control': 'no-store',
          'X-Auth-Context-Id': CONTEXT_ID,
          'X-CSRF-Token': 'synthetic-csrf-token',
        },
        body: JSON.stringify({
          id: USER_ID,
          email: 'operator@nexa.test',
          mustChangePassword: false,
          displayTimezone: 'Asia/Bangkok',
          preferencesRevision: 1,
        }),
      });
    }

    if (pathname === '/api/v1/workspaces' && req.method() === 'GET') {
      return route.fulfill({
        status: 200,
        headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
        body: JSON.stringify({
          items: [
            { id: WS_A_ID, name: 'Workspace A', status: 'ACTIVE', role: 'ADMIN', revision: 1 },
            { id: WS_B_ID, name: 'Workspace B', status: 'ACTIVE', role: 'USER', revision: 1 },
          ],
          nextCursor: null,
        }),
      });
    }

    if (pathname === `/api/v1/workspaces/${WS_A_ID}`) {
      return route.fulfill({
        status: 200,
        headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
        body: JSON.stringify({
          id: WS_A_ID,
          name: 'Workspace A',
          description: null,
          defaultTimezone: 'Asia/Bangkok',
          status: 'ACTIVE',
          revision: 1,
          role: 'ADMIN',
          creatorId: USER_ID,
          membershipStatus: 'ACTIVE',
          authzVersion: 1,
          membershipRevision: 1,
          membershipAuthzVersion: 1,
          createdAt: '2026-12-01T00:00:00Z',
          archivedAt: null,
        }),
      });
    }

    if (pathname === `/api/v1/workspaces/${WS_B_ID}`) {
      return route.fulfill({
        status: 200,
        headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
        body: JSON.stringify({
          id: WS_B_ID,
          name: 'Workspace B',
          description: null,
          defaultTimezone: 'UTC',
          status: 'ACTIVE',
          revision: 1,
          role: 'USER',
          creatorId: USER_ID,
          membershipStatus: 'ACTIVE',
          authzVersion: 1,
          membershipRevision: 1,
          membershipAuthzVersion: 1,
          createdAt: '2026-12-01T00:00:00Z',
          archivedAt: null,
        }),
      });
    }

    if (pathname === '/api/v1/realtime/tickets' && req.method() === 'POST') {
      ticketCounter += 1;
      latestTicket = ticketCounter.toString(16).padStart(64, 'a');
      return route.fulfill({
        status: 201,
        headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
        body: JSON.stringify({
          ticket: latestTicket,
          expiresAt: new Date(Date.now() + 30_000).toISOString(),
        }),
      });
    }

    if (apiHandler) {
      const handled = await apiHandler(route, req, url);
      if (handled !== false) return;
    }

    return route.fulfill({
      status: 404,
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ error: { code: 'RESOURCE_NOT_FOUND', message: 'Not mocked' } }),
    });
  });

  return {
    capturedWsTickets,
    capturedWsFrames,
    getActiveSockets: () => activeWsRoutes,
  };
}

/** Đăng nhập qua biểu mẫu chuẩn và chọn đúng nút workspace trên AuthPage. */
async function loginAndSelectWorkspace(page, workspaceName) {
  await page.goto('/login', { waitUntil: 'domcontentloaded' });
  await page.locator('#email').fill('operator@nexa.test');
  await page.locator('#password').fill('ValidPass!2026');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();
  await page.getByRole('button', { name: `Chọn workspace ${workspaceName}` }).click();
}

test('014/015 mock regression: distinguishes 0 vs null vs gap buckets, keeps UTC parity across timezone switches, and handles CSV 0-row vs 422',
  async ({ page }) => {
    let exportMode = 'empty';
    await setupAuthRoutes(page, async (route, _req, url) => {
      const p = url.pathname;
      if (p === '/api/v1/templates' || p === '/api/v1/dashboards') {
        await route.fulfill({ status: 200, body: JSON.stringify({ items: [], nextCursor: null }) });
        return true;
      }
      if (p === '/api/v1/devices') {
        await route.fulfill({ status: 200, body: JSON.stringify({ items: [], nextCursor: null }) });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}`) {
        await route.fulfill({ status: 200, body: JSON.stringify(makeDeviceDetail(WS_A_ID)) });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/presence`) {
        await route.fulfill({
          status: 200,
          body: JSON.stringify({
            workspaceId: WS_A_ID,
            deviceId: DEVICE_A_ID,
            lifecycle: 'ACTIVE',
            connectivity: 'ONLINE',
            lastSeen: new Date(Date.now() - 4000).toISOString(),
            presenceVersion: 2,
            snapshotTime: new Date().toISOString(),
            clockStatus: 'SYNCED',
          }),
        });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/telemetry`) {
        const res = url.searchParams.get('resolution') ?? 'RAW';
        if (res === 'RAW') {
          await route.fulfill({
            status: 200,
            body: JSON.stringify({
              deviceId: DEVICE_A_ID,
              stream: 'temp',
              unit: '°C',
              resolution: 'RAW',
              aggregate: null,
              requestedRange: { from: '2026-12-03T00:00:00Z', to: '2026-12-03T01:00:00Z' },
              coverageRange: { from: '2026-12-03T00:00:00Z', to: '2026-12-03T01:00:00Z' },
              retentionTruncated: false,
              snapshotAt: '2026-12-03T01:00:00Z',
              totalItems: 2,
              items: [
                {
                  pointId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa01',
                  effectiveAt: '2026-12-03T00:10:00Z',
                  observedAt: '2026-12-03T00:10:00Z',
                  receivedAt: '2026-12-03T00:10:01Z',
                  value: 0,
                  quality: 'GOOD',
                  timeBasis: 'DEVICE',
                },
                {
                  pointId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa02',
                  effectiveAt: '2026-12-03T00:20:00Z',
                  observedAt: null,
                  receivedAt: '2026-12-03T00:20:00Z',
                  value: null,
                  quality: 'NULL',
                  timeBasis: 'SERVER',
                },
              ],
              nextCursor: null,
            }),
          });
          return true;
        }
        await route.fulfill({
          status: 200,
          body: JSON.stringify({
            deviceId: DEVICE_A_ID,
            stream: 'temp',
            unit: '°C',
            resolution: 'MINUTE',
            aggregate: 'avg',
            requestedRange: { from: '2026-12-03T00:00:00Z', to: '2026-12-03T01:00:00Z' },
            coverageRange: { from: '2026-12-03T00:00:00Z', to: '2026-12-03T01:00:00Z' },
            retentionTruncated: true,
            snapshotAt: '2026-12-03T01:00:00Z',
            totalItems: 3,
            items: [
              {
                bucketStart: '2026-12-03T00:00:00Z',
                bucketEnd: '2026-12-03T00:01:00Z',
                value: 0,
                min: 0,
                max: 0,
                avg: 0,
                count: 1,
                nullCount: 0,
                gap: false,
                qualityCounts: { GOOD: 1, NULL: 0, SERVER_TIME: 0 },
                partial: false,
              },
              {
                bucketStart: '2026-12-03T00:01:00Z',
                bucketEnd: '2026-12-03T00:02:00Z',
                value: null,
                min: null,
                max: null,
                avg: null,
                count: 0,
                nullCount: 1,
                gap: false,
                qualityCounts: { GOOD: 0, NULL: 1, SERVER_TIME: 0 },
                partial: true,
              },
              {
                bucketStart: '2026-12-03T00:02:00Z',
                bucketEnd: '2026-12-03T00:03:00Z',
                value: null,
                min: null,
                max: null,
                avg: null,
                count: 0,
                nullCount: 0,
                gap: true,
                qualityCounts: { GOOD: 0, NULL: 0, SERVER_TIME: 0 },
                partial: true,
              },
            ],
            nextCursor: null,
          }),
        });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/telemetry/export`) {
        if (exportMode === 'empty') {
          await route.fulfill({
            status: 200,
            headers: {
              'Content-Type': 'text/csv; charset=utf-8',
              'Content-Disposition': 'attachment; filename="empty-export.csv"',
              'X-Export-Requested-Range': '2026-12-03T00:00:00Z/2026-12-03T01:00:00Z',
              'X-Export-Coverage-Range': 'none',
              'X-Export-Retention-Truncated': 'false',
              'X-Export-Row-Count': '0',
            },
            body: 'timestamp_utc,temp\r\n',
          });
        } else {
          await route.fulfill({
            status: 422,
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({ error: { code: 'QUERY_TOO_LARGE', message: 'Too many rows' } }),
          });
        }
        return true;
      }
      return false;
    });

    await loginAndSelectWorkspace(page, 'Workspace A');
    await page.getByRole('button', { name: 'Vận hành & Lịch sử (014–019)' }).click();

    await page.getByPlaceholder('Nhập UUID thiết bị').fill(DEVICE_A_ID);
    await page.getByRole('button', { name: 'Mở thiết bị' }).click();

    await expect(page.locator('[data-telemetry-state="value"]').first()).toHaveText('0');
    await expect(page.locator('[data-telemetry-state="null"]').first()).toHaveText('null');
    await expect(page.locator('[data-telemetry-state="gap"]').first()).toHaveText('— (gap)');
    await expect(page.getByText('retentionTruncated=true')).toBeVisible();

    await page.getByLabel('Múi giờ hiển thị').selectOption('UTC');
    await expect(page.getByText('Hiển thị tương ứng (UTC):')).toBeVisible();

    const downloadPromise = page.waitForEvent('download');
    await page.getByRole('button', { name: /Xuất CSV/ }).click();
    const dl = await downloadPromise;
    expect(dl.suggestedFilename()).toBe('empty-export.csv');
    await expect(page.getByText(/0 dòng dữ liệu — chỉ gồm dòng tiêu đề CSV/)).toBeVisible();

    exportMode = 'too-large';
    await page.getByRole('button', { name: /Xuất CSV/ }).click();
    await expect(page.getByRole('alert')).toContainText('422 QUERY_TOO_LARGE');
  },
);

test('016–019 mock regression: lost 202 recovery via GET lookup/manual retry, TIMED_OUT/UNKNOWN late evidence & acknowledge-unknown',
  async ({ page }) => {
    let postAttempts = 0;
    let firstIdemKey = null;
    let currentCommandState = null;

    await setupAuthRoutes(page, async (route, req, url) => {
      const p = url.pathname;
      if (p === '/api/v1/templates' || p === '/api/v1/dashboards' || p === '/api/v1/devices') {
        await route.fulfill({ status: 200, body: JSON.stringify({ items: [], nextCursor: null }) });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}`) {
        await route.fulfill({ status: 200, body: JSON.stringify(makeDeviceDetail(WS_A_ID)) });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/presence`) {
        await route.fulfill({
          status: 200,
          body: JSON.stringify({
            workspaceId: WS_A_ID,
            deviceId: DEVICE_A_ID,
            lifecycle: 'ACTIVE',
            connectivity: 'ONLINE',
            lastSeen: new Date(Date.now() - 3000).toISOString(),
            presenceVersion: 2,
            snapshotTime: new Date().toISOString(),
            clockStatus: 'SYNCED',
          }),
        });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/commands` && req.method() === 'POST') {
        postAttempts += 1;
        const idemKey = await req.headerValue('idempotency-key');
        if (postAttempts === 1) {
          firstIdemKey = idemKey;
          await route.fulfill({
            status: 503,
            body: JSON.stringify({ error: { code: 'SERVICE_UNAVAILABLE', message: 'timeout' } }),
          });
          return true;
        }
        expect(idemKey).toBe(firstIdemKey);
        currentCommandState = {
          id: CMD_ID,
          workspaceId: WS_A_ID,
          deviceId: DEVICE_A_ID,
          actuatorKey: 'fan',
          type: 'SET_VALUE',
          source: 'MANUAL',
          state: 'TIMED_OUT',
          outcome: 'UNKNOWN',
          requestedValue: false,
          reported: null,
          issuedAt: '2026-12-03T10:00:00Z',
          expiresAt: '2026-12-03T10:00:10Z',
          revision: 3,
          resultCode: null,
          acceptedAt: '2026-12-03T10:00:01Z',
          completedAt: '2026-12-03T10:00:10Z',
          resultReceivedAt: null,
          observedAt: null,
          provenance: null,
          resolutionStatus: 'UNRESOLVED',
          resolutionReason: null,
          resolvedBy: null,
          resolvedAt: null,
          manualObservation: null,
          lateEvidence: [],
        };
        await route.fulfill({ status: 202, body: JSON.stringify(currentCommandState) });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/commands/lookup` && req.method() === 'GET') {
        await route.fulfill({
          status: 404,
          body: JSON.stringify({ error: { code: 'COMMAND_INTENT_NOT_FOUND', message: 'not found' } }),
        });
        return true;
      }
      if (p === `/api/v1/commands/${CMD_ID}` && req.method() === 'GET') {
        await route.fulfill({ status: 200, body: JSON.stringify(currentCommandState) });
        return true;
      }
      if (p === `/api/v1/commands/${CMD_ID}/acknowledge-unknown` && req.method() === 'POST') {
        const ifMatch = await req.headerValue('if-match');
        expect(ifMatch).toBe('"3"');
        currentCommandState = {
          ...currentCommandState,
          revision: 4,
          resolutionStatus: 'ACKNOWLEDGED_UNKNOWN',
          resolutionReason: 'Đã kiểm tra công tắc cơ trực tiếp',
          resolvedBy: USER_ID,
          resolvedAt: '2026-12-03T10:01:00Z',
          manualObservation: {
            source: 'MANUAL_OBSERVATION',
            value: true,
            actorId: USER_ID,
            recordedAt: '2026-12-03T10:01:00Z',
          },
        };
        await route.fulfill({ status: 200, body: JSON.stringify(currentCommandState) });
        return true;
      }
      return false;
    });

    await loginAndSelectWorkspace(page, 'Workspace A');
    await page.getByRole('button', { name: 'Vận hành & Lịch sử (014–019)' }).click();
    await page.getByPlaceholder('Nhập UUID thiết bị').fill(DEVICE_A_ID);
    await page.getByRole('button', { name: 'Mở thiết bị' }).click();

    await page.getByRole('button', { name: 'Gửi SET_VALUE (fan)' }).click();
    await expect(page.getByRole('button', { name: 'Đối soát GET /lookup' })).toBeVisible();
    // Bảo đảm không tự gửi lại POST trong nền khi vừa gặp 503.
    expect(postAttempts).toBe(1);

    await page.getByRole('button', { name: 'Đối soát GET /lookup' }).click();
    await expect(page.getByText(/404 \(COMMAND_INTENT_NOT_FOUND\)/)).toBeVisible();

    await page.getByRole('button', { name: 'Thử lại thủ công cùng Idempotency-Key' }).click();
    await expect(page.getByText('TIMED_OUT / UNKNOWN (rev 3)')).toBeVisible();
    expect(postAttempts).toBe(2);
    await expect(page.locator('[data-reported-stream="fan"]')).toHaveText('Chưa có');

    await page.getByLabel('Lý do kiểm tra (1–1000 ký tự, bắt buộc)').fill('Đã kiểm tra công tắc cơ trực tiếp');
    await page.getByLabel('Giá trị quan sát thủ công (tùy chọn)').selectOption('true');
    await page.getByRole('button', { name: 'Gửi Acknowledge Unknown' }).click();

    await expect(page.getByText('Quan sát thủ công (MANUAL_OBSERVATION):')).toBeVisible();
    await expect(page.getByText('TIMED_OUT / UNKNOWN (rev 4)')).toBeVisible();
  },
);

test('020 + 067 mock regression: USER role opens 6-widget dashboard, checks GAUGE out-of-range, mobileOrder preview, CAS 412 conflict, workspace isolation and responsive layout',
  async ({ page }) => {
    let dashboardRecord = makeSixWidgetDashboard(WS_B_ID, 1, 'Bảng Giám Sát USER');
    let patchCount = 0;

    await setupAuthRoutes(page, async (route, req, url) => {
      const p = url.pathname;
      if (p === '/api/v1/dashboards' && req.method() === 'GET') {
        const wsHeader = await req.headerValue('x-workspace-id');
        if (wsHeader === WS_B_ID && dashboardRecord) {
          await route.fulfill({
            status: 200,
            body: JSON.stringify({
              items: [
                {
                  id: dashboardRecord.id,
                  workspaceId: dashboardRecord.workspaceId,
                  ownerId: dashboardRecord.ownerId,
                  name: dashboardRecord.name,
                  schemaVersion: 1,
                  revision: dashboardRecord.revision,
                  createdAt: dashboardRecord.createdAt,
                  updatedAt: dashboardRecord.updatedAt,
                },
              ],
              nextCursor: null,
            }),
          });
        } else {
          await route.fulfill({ status: 200, body: JSON.stringify({ items: [], nextCursor: null }) });
        }
        return true;
      }
      if (p === `/api/v1/dashboards/${DASHBOARD_ID}` && req.method() === 'GET') {
        const wsHeader = await req.headerValue('x-workspace-id');
        if (wsHeader !== WS_B_ID || !dashboardRecord) {
          await route.fulfill({ status: 404, body: JSON.stringify({ error: { code: 'DASHBOARD_NOT_FOUND' } }) });
          return true;
        }
        await route.fulfill({
          status: 200,
          headers: { 'Content-Type': 'application/json', ETag: `"${dashboardRecord.revision}"` },
          body: JSON.stringify(dashboardRecord),
        });
        return true;
      }
      if (p === `/api/v1/dashboards/${DASHBOARD_ID}` && req.method() === 'PATCH') {
        patchCount += 1;
        if (patchCount === 1) {
          await route.fulfill({
            status: 412,
            body: JSON.stringify({
              error: { code: 'VERSION_CONFLICT', message: 'conflict', details: { currentRevision: 2 } },
            }),
          });
          return true;
        }
        const body = req.postDataJSON();
        dashboardRecord = {
          ...dashboardRecord,
          name: body.name ?? dashboardRecord.name,
          widgets: body.widgets ?? dashboardRecord.widgets,
          revision: dashboardRecord.revision + 1,
        };
        await route.fulfill({
          status: 200,
          headers: { 'Content-Type': 'application/json', ETag: `"${dashboardRecord.revision}"` },
          body: JSON.stringify(dashboardRecord),
        });
        return true;
      }
      if (p === `/api/v1/dashboards/${DASHBOARD_ID}` && req.method() === 'DELETE') {
        dashboardRecord = null;
        await route.fulfill({ status: 204, body: '' });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}`) {
        await route.fulfill({ status: 200, body: JSON.stringify(makeDeviceDetail(WS_B_ID)) });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/telemetry`) {
        await route.fulfill({
          status: 200,
          body: JSON.stringify({
            deviceId: DEVICE_A_ID,
            stream: 'temp',
            unit: '°C',
            resolution: 'RAW',
            aggregate: null,
            requestedRange: { from: '2026-12-03T00:00:00Z', to: '2026-12-03T01:00:00Z' },
            coverageRange: { from: '2026-12-03T00:00:00Z', to: '2026-12-03T01:00:00Z' },
            retentionTruncated: false,
            snapshotAt: '2026-12-03T01:00:00Z',
            totalItems: 1,
            items: [
              {
                pointId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa99',
                effectiveAt: '2026-12-03T00:59:58Z',
                observedAt: '2026-12-03T00:59:58Z',
                receivedAt: '2026-12-03T00:59:59Z',
                value: 75,
                quality: 'GOOD',
                timeBasis: 'DEVICE',
              },
            ],
            nextCursor: null,
          }),
        });
        return true;
      }
      return false;
    });

    // Chọn Workspace B (vai trò USER) -> không hiển thị Templates (WB-03), vẫn mở được Dashboards (WB-08).
    await loginAndSelectWorkspace(page, 'Workspace B');
    await expect(page.getByRole('button', { name: 'Templates (WB-03)' })).toHaveCount(0);
    await page.getByRole('button', { name: 'Dashboards (WB-08)' }).click();

    await expect(page.locator('[data-widget-type="GAUGE"]')).toContainText('Ngoài thang đo [0, 50]');
    await page.getByRole('button', { name: /App 1 cột/ }).click();
    const firstMobileWidgetType = await page
      .locator('.db-canvas-mobile [data-widget-type]')
      .first()
      .getAttribute('data-widget-type');
    expect(firstMobileWidgetType).toBe('GAUGE');

    await page.getByRole('button', { name: 'Mở Builder' }).click();
    await page.getByLabel('Tên Dashboard (nháp)').fill('Bảng Giám Sát Mới');
    await page.getByRole('button', { name: /Lưu Dashboard/ }).click();
    // Lần 1 gặp 412: bản nháp tên mới vẫn còn nguyên trên ô nhập.
    await expect(page.getByText(/Xung đột phiên bản \(412 VERSION_CONFLICT\)/)).toBeVisible();
    await expect(page.getByLabel('Tên Dashboard (nháp)')).toHaveValue('Bảng Giám Sát Mới');

    // Lần 2 lưu thành công revision 2.
    await page.getByRole('button', { name: /Lưu Dashboard/ }).click();
    await expect(page.getByText('Đã lưu dashboard "Bảng Giám Sát Mới" (revision 2).')).toBeVisible();

    // Kiểm tra responsive không tràn ngang ở 320, 768, 1024, 1440px.
    for (const width of [320, 768, 1024, 1440]) {
      await page.setViewportSize({ width, height: 800 });
      const overflow = await page.evaluate(
        () => document.documentElement.scrollWidth > window.innerWidth + 1,
      );
      expect(overflow).toBe(false);
    }

    // Kiểm tra Xóa Dashboard qua modal xác nhận.
    await page.getByRole('button', { name: 'Xóa Dashboard' }).click();
    await page.getByRole('button', { name: 'Xác nhận xóa vĩnh viễn' }).click();
    await expect(page.getByText('Chưa có dashboard nào trong workspace này.')).toBeVisible();

    // Chuyển từ Workspace B sang Workspace A -> không còn dashboard của Workspace B.
    await page.getByRole('button', { name: 'Chuyển workspace' }).click();
    await page.getByRole('button', { name: 'Chọn workspace Workspace A' }).click();
    await expect(page.getByText('Bảng Giám Sát Mới')).toHaveCount(0);
  },
);

test('067/042–043 WS subscribe/ACK: gates SWITCH until subscribe.ack + post-ACK GET, refreshes on telemetry.stored, handles DELETED',
  async ({ page }) => {
    let dashboardRecord = makeSixWidgetDashboard(WS_B_ID);
    let telemetryValue = 25;
    let releaseAck = null;
    const ackHeldPromise = new Promise((resolve) => {
      releaseAck = resolve;
    });

    const wsTracker = await setupAuthRoutes(
      page,
      async (route, req, url) => {
        const p = url.pathname;
        if (p === '/api/v1/dashboards' && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            body: JSON.stringify({
              items: dashboardRecord
                ? [{
                    id: dashboardRecord.id,
                    workspaceId: dashboardRecord.workspaceId,
                    ownerId: dashboardRecord.ownerId,
                    name: dashboardRecord.name,
                    schemaVersion: dashboardRecord.schemaVersion,
                    revision: dashboardRecord.revision,
                    createdAt: dashboardRecord.createdAt,
                    updatedAt: dashboardRecord.updatedAt,
                  }]
                : [],
              nextCursor: null,
            }),
          });
          return true;
        }
        if (p === `/api/v1/dashboards/${DASHBOARD_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'Content-Type': 'application/json', ETag: `"${dashboardRecord.revision}"` },
            body: JSON.stringify(dashboardRecord),
          });
          return true;
        }
        if (p === `/api/v1/devices/${DEVICE_A_ID}` && req.method() === 'GET') {
          await route.fulfill({ status: 200, body: JSON.stringify(makeDeviceDetail(WS_B_ID)) });
          return true;
        }
        if (p === `/api/v1/devices/${DEVICE_A_ID}/presence` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            body: JSON.stringify({
              workspaceId: WS_B_ID,
              deviceId: DEVICE_A_ID,
              lifecycle: 'ACTIVE',
              connectivity: 'ONLINE',
              lastSeen: new Date(Date.now() - 2000).toISOString(),
              presenceVersion: 4,
              snapshotTime: new Date().toISOString(),
              clockStatus: 'SYNCED',
            }),
          });
          return true;
        }
        if (p === `/api/v1/devices/${DEVICE_A_ID}/telemetry` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            body: JSON.stringify({
              deviceId: DEVICE_A_ID,
              stream: 'temp',
              unit: '°C',
              resolution: 'RAW',
              aggregate: null,
              requestedRange: { from: '2026-12-03T00:00:00Z', to: '2026-12-03T01:00:00Z' },
              coverageRange: { from: '2026-12-03T00:00:00Z', to: '2026-12-03T01:00:00Z' },
              retentionTruncated: false,
              snapshotAt: '2026-12-03T01:00:00Z',
              totalItems: 1,
              items: [
                {
                  pointId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa99',
                  effectiveAt: '2026-12-03T00:59:58Z',
                  observedAt: '2026-12-03T00:59:58Z',
                  receivedAt: '2026-12-03T00:59:59Z',
                  value: telemetryValue,
                  quality: 'GOOD',
                  timeBasis: 'DEVICE',
                },
              ],
              nextCursor: null,
            }),
          });
          return true;
        }
        return false;
      },
      {
        onClientFrame: (ws, frame) => {
          if (frame.type === 'subscribe' && wsTracker.capturedWsFrames.length === 1) {
            void ackHeldPromise.then(() => {
              ws.send(JSON.stringify({
                type: 'subscribe.ack',
                requestId: frame.requestId,
                resources: frame.resources,
              }));
            });
            return true;
          }
          return false;
        },
      },
    );

    await loginAndSelectWorkspace(page, 'Workspace B');
    await page.getByRole('button', { name: 'Dashboards (WB-08)' }).click();

    // Trước khi subscribe.ack về, SWITCH và BUTTON đều bị khóa dù thiết bị ONLINE + clock SYNCED.
    const switchCard = page.locator('[data-widget-type="SWITCH"]');
    const switchOnButton = switchCard.locator('button', { hasText: 'BẬT (true)' });
    await expect(switchOnButton).toBeDisabled();
    await expect(switchCard.getByText('Chờ WebSocket subscribe.ack & đồng bộ hậu ACK trước khi điều khiển.')).toBeVisible();
    await expect(page.locator('[data-widget-type="BUTTON"] button', { hasText: /Thực thi nút nhấn/ })).toBeDisabled();

    // Giải phóng subscribe.ack -> refetch hậu ACK hoàn tất -> badge chuyển `WS: ready` và mở khóa nút điều khiển.
    releaseAck();
    await expect(page.getByText('WS: ready')).toBeVisible();
    await expect(switchOnButton).toBeEnabled();
    expect(wsTracker.capturedWsTickets.length).toBeGreaterThanOrEqual(1);
    expect(wsTracker.capturedWsTickets[0]).toMatch(/^[0-9a-f]{64}$/);
    expect(wsTracker.capturedWsFrames[0].resources).toEqual([
      { resourceType: 'DASHBOARD', resourceId: DASHBOARD_ID },
      { resourceType: 'DEVICE', resourceId: DEVICE_A_ID },
    ]);

    // Server đẩy `telemetry.stored` với `revision: null` -> tự động refetch VALUE widget.
    telemetryValue = 88;
    const activeSocket = wsTracker.getActiveSockets().at(-1);
    activeSocket.send(JSON.stringify({
      eventId: 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeee1',
      type: 'telemetry.stored',
      workspaceId: WS_B_ID,
      resourceId: DEVICE_A_ID,
      revision: null,
      occurredAt: '2026-12-03T10:15:00Z',
      data: {},
    }));
    await expect(page.locator('[data-widget-type="VALUE"]')).toContainText('88');

    // Server đẩy `config.updated` DELETED -> gỡ dashboard khỏi phiên mở hiện tại.
    activeSocket.send(JSON.stringify({
      eventId: 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeeee2',
      type: 'config.updated',
      workspaceId: WS_B_ID,
      resourceId: DASHBOARD_ID,
      revision: 9,
      occurredAt: '2026-12-03T10:16:00Z',
      data: { resourceType: 'DASHBOARD', changeKind: 'DELETED' },
    }));
    await expect(page.getByText(/config\.updated DELETED rev 9/)).toBeVisible();
  },
);

test('589 UI regression: v1 display-only / UNSYNCED / stale >30s stay locked; preflight failure aborts POST; 409 CLOCK_UNSYNCED relocks without auto-retry',
  async ({ page }) => {
    let presenceCalls = 0;
    let postCmdCalls = 0;
    let presenceMode = 'V1_DISPLAY_ONLY';

    await setupAuthRoutes(page, async (route, req, url) => {
      const p = url.pathname;
      if (p === '/api/v1/templates' || p === '/api/v1/dashboards' || p === '/api/v1/devices') {
        await route.fulfill({ status: 200, body: JSON.stringify({ items: [], nextCursor: null }) });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}` && req.method() === 'GET') {
        await route.fulfill({ status: 200, body: JSON.stringify(makeDeviceDetail(WS_A_ID)) });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/presence` && req.method() === 'GET') {
        presenceCalls += 1;
        const now = Date.now();
        if (presenceMode === 'V1_DISPLAY_ONLY') {
          await route.fulfill({
            status: 200,
            body: JSON.stringify({
              workspaceId: WS_A_ID,
              deviceId: DEVICE_A_ID,
              lifecycle: 'ACTIVE',
              connectivity: 'ONLINE',
              lastSeen: new Date(now - 2000).toISOString(),
              presenceVersion: presenceCalls - 1,
              snapshotTime: new Date(now).toISOString(),
            }),
          });
          return true;
        }
        if (presenceMode === 'V2_UNSYNCED') {
          await route.fulfill({
            status: 200,
            body: JSON.stringify({
              workspaceId: WS_A_ID,
              deviceId: DEVICE_A_ID,
              lifecycle: 'ACTIVE',
              connectivity: 'ONLINE',
              lastSeen: new Date(now - 2000).toISOString(),
              presenceVersion: presenceCalls,
              snapshotTime: new Date(now).toISOString(),
              clockStatus: 'UNSYNCED',
            }),
          });
          return true;
        }
        if (presenceMode === 'V2_STALE') {
          await route.fulfill({
            status: 200,
            body: JSON.stringify({
              workspaceId: WS_A_ID,
              deviceId: DEVICE_A_ID,
              lifecycle: 'ACTIVE',
              connectivity: 'ONLINE',
              lastSeen: new Date(now - 35_000).toISOString(),
              presenceVersion: presenceCalls,
              snapshotTime: new Date(now).toISOString(),
              clockStatus: 'SYNCED',
            }),
          });
          return true;
        }
        if (presenceMode === 'V2_PREFLIGHT_DROP') {
          await route.fulfill({
            status: 200,
            body: JSON.stringify({
              workspaceId: WS_A_ID,
              deviceId: DEVICE_A_ID,
              lifecycle: 'ACTIVE',
              connectivity: 'ONLINE',
              lastSeen: new Date(now - 1000).toISOString(),
              presenceVersion: presenceCalls,
              snapshotTime: new Date(now).toISOString(),
              clockStatus: 'UNSYNCED',
            }),
          });
          return true;
        }
        await route.fulfill({
          status: 200,
          body: JSON.stringify({
            workspaceId: WS_A_ID,
            deviceId: DEVICE_A_ID,
            lifecycle: 'ACTIVE',
            connectivity: 'ONLINE',
            lastSeen: new Date(now - 2000).toISOString(),
            presenceVersion: presenceCalls,
            snapshotTime: new Date(now).toISOString(),
            clockStatus: 'SYNCED',
          }),
        });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/commands` && req.method() === 'POST') {
        postCmdCalls += 1;
        presenceMode = 'V2_UNSYNCED';
        await route.fulfill({
          status: 409,
          body: JSON.stringify({ error: { code: 'CLOCK_UNSYNCED', message: 'clock drifted' } }),
        });
        return true;
      }
      return false;
    });

    await loginAndSelectWorkspace(page, 'Workspace A');
    await page.getByRole('button', { name: 'Vận hành & Lịch sử (014–019)' }).click();
    await page.getByPlaceholder('Nhập UUID thiết bị').fill(DEVICE_A_ID);
    await page.getByRole('button', { name: 'Mở thiết bị' }).click();

    const sendFanBtn = page.getByRole('button', { name: 'Gửi SET_VALUE (fan)' });

    // (1) v1 display-only (không clockStatus): khóa điều khiển.
    await expect(sendFanBtn).toBeDisabled();
    await expect(page.getByText(/v1 chỉ-hiển-thị/i)).toBeVisible();

    // (2) v2 UNSYNCED: vẫn khóa.
    presenceMode = 'V2_UNSYNCED';
    await page.getByRole('button', { name: 'Mở thiết bị' }).click();
    await expect(sendFanBtn).toBeDisabled();
    await expect(page.getByText(/SYNCED \(UNSYNCED\)/)).toBeVisible();

    // (3) v2 SYNCED nhưng lastSeen cũ hơn snapshotTime 35s (>30s): vẫn khóa.
    presenceMode = 'V2_STALE';
    await page.getByRole('button', { name: 'Mở thiết bị' }).click();
    await expect(sendFanBtn).toBeDisabled();
    await expect(page.getByText(/0–30 giây/)).toBeVisible();

    // (4) v2 SYNCED tươi: mở khóa; nhưng khi preflight ngay trước POST trả về UNSYNCED thì chặn không gọi POST /commands.
    presenceMode = 'V2_SYNCED_FRESH';
    await page.getByRole('button', { name: 'Mở thiết bị' }).click();
    await expect(sendFanBtn).toBeEnabled();

    presenceMode = 'V2_PREFLIGHT_DROP';
    await sendFanBtn.click();
    await expect(sendFanBtn).toBeDisabled();
    expect(postCmdCalls).toBe(0);

    // (5) Khi server trả 409 CLOCK_UNSYNCED trong POST /commands: relock + resync ngay, tuyệt đối không auto-retry.
    presenceMode = 'V2_SYNCED_FRESH';
    await page.getByRole('button', { name: 'Mở thiết bị' }).click();
    await expect(sendFanBtn).toBeEnabled();
    const callsBeforePost = presenceCalls;
    await sendFanBtn.click();
    await expect(page.getByText(/409 CLOCK_UNSYNCED/)).toBeVisible();
    expect(postCmdCalls).toBe(1);
    await expect.poll(() => presenceCalls).toBeGreaterThan(callsBeforePost);
    await expect(sendFanBtn).toBeDisabled();
  },
);

test('020 UI regression: CAS 412 conflict snapshot comparison + reapply, edit existing CHART widget, mobileOrder=0',
  async ({ page }) => {
    let dashboardRecord = makeSixWidgetDashboard(WS_B_ID, 1, 'Dashboard Gốc Rev1');
    let patchCount = 0;

    await setupAuthRoutes(page, async (route, req, url) => {
      const p = url.pathname;
      if (p === '/api/v1/dashboards' && req.method() === 'GET') {
        await route.fulfill({
          status: 200,
          body: JSON.stringify({
            items: [{
              id: dashboardRecord.id,
              workspaceId: dashboardRecord.workspaceId,
              ownerId: dashboardRecord.ownerId,
              name: dashboardRecord.name,
              schemaVersion: 1,
              revision: dashboardRecord.revision,
              createdAt: dashboardRecord.createdAt,
              updatedAt: dashboardRecord.updatedAt,
            }],
            nextCursor: null,
          }),
        });
        return true;
      }
      if (p === `/api/v1/dashboards/${DASHBOARD_ID}` && req.method() === 'GET') {
        await route.fulfill({
          status: 200,
          headers: { 'Content-Type': 'application/json', ETag: `"${dashboardRecord.revision}"` },
          body: JSON.stringify(dashboardRecord),
        });
        return true;
      }
      if (p === `/api/v1/dashboards/${DASHBOARD_ID}` && req.method() === 'PATCH') {
        patchCount += 1;
        if (patchCount === 1) {
          dashboardRecord = { ...dashboardRecord, revision: 2, name: 'Server Đã Sửa Rev2' };
          await route.fulfill({
            status: 412,
            body: JSON.stringify({ error: { code: 'VERSION_CONFLICT', message: 'stale' } }),
          });
          return true;
        }
        const ifMatch = await req.headerValue('if-match');
        expect(ifMatch).toBe('"2"');
        const body = req.postDataJSON();
        dashboardRecord = {
          ...dashboardRecord,
          name: body.name ?? dashboardRecord.name,
          widgets: body.widgets ?? dashboardRecord.widgets,
          revision: 3,
        };
        await route.fulfill({
          status: 200,
          headers: { 'Content-Type': 'application/json', ETag: '"3"' },
          body: JSON.stringify(dashboardRecord),
        });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}` && req.method() === 'GET') {
        await route.fulfill({ status: 200, body: JSON.stringify(makeDeviceDetail(WS_B_ID)) });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/presence` && req.method() === 'GET') {
        await route.fulfill({
          status: 200,
          body: JSON.stringify({
            workspaceId: WS_B_ID,
            deviceId: DEVICE_A_ID,
            lifecycle: 'ACTIVE',
            connectivity: 'ONLINE',
            lastSeen: new Date(Date.now() - 2000).toISOString(),
            presenceVersion: 1,
            snapshotTime: new Date().toISOString(),
            clockStatus: 'SYNCED',
          }),
        });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/presence` && req.method() === 'GET') {
        await route.fulfill({
          status: 200,
          body: JSON.stringify({
            workspaceId: WS_B_ID,
            deviceId: DEVICE_A_ID,
            lifecycle: 'ACTIVE',
            connectivity: 'ONLINE',
            lastSeen: new Date(Date.now() - 2000).toISOString(),
            presenceVersion: 2,
            snapshotTime: new Date().toISOString(),
            clockStatus: 'SYNCED',
          }),
        });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/telemetry` && req.method() === 'GET') {
        await route.fulfill({
          status: 200,
          body: JSON.stringify({
            deviceId: DEVICE_A_ID,
            stream: 'temp',
            unit: '°C',
            resolution: 'MINUTE',
            aggregate: 'avg',
            requestedRange: { from: '2026-12-03T00:00:00Z', to: '2026-12-03T01:00:00Z' },
            coverageRange: null,
            retentionTruncated: false,
            snapshotAt: '2026-12-03T01:00:00Z',
            totalItems: 0,
            items: [],
            nextCursor: null,
          }),
        });
        return true;
      }
      return false;
    });

    await loginAndSelectWorkspace(page, 'Workspace B');
    await page.getByRole('button', { name: 'Dashboards (WB-08)' }).click();
    await page.getByRole('button', { name: 'Mở Builder' }).click();

    // Cho phép mobileOrder = 0 và sửa widget CHART hiện có.
    const chartEditBtns = page.getByRole('button', { name: 'Sửa cấu hình' });
    await chartEditBtns.last().click();
    await page.getByLabel('Cửa sổ CHART (giây)').fill('7200');
    await page.getByRole('button', { name: /Cập nhật widget đang sửa/ }).click();

    await page.getByLabel('mobileOrder').first().fill('0');
    await page.getByLabel('Tên Dashboard (nháp)').fill('Dashboard Nháp Reapply');
    await page.getByRole('button', { name: /Lưu Dashboard/ }).click();

    // Gặp 412 -> hiển thị bản server rev 2 để so sánh và cho phép áp nháp lên rev 2.
    await expect(page.getByText(/Server rev 2:/)).toBeVisible();
    await page.getByRole('button', { name: /Áp nháp lên rev 2/ }).click();
    await page.getByRole('button', { name: /Lưu Dashboard \(If-Match rev 2\)/ }).click();

    await expect(page.getByText('Đã lưu dashboard "Dashboard Nháp Reapply" (revision 3).')).toBeVisible();
  },
);

test('B1-WEB-RAW UI regression: create/edit RAW chart and persisted RAW edit omit aggregate while >604800 windowSeconds is rejected',
  async ({ page }) => {
    const persistedRawWidgetId = '11111111-1111-4111-8111-111111111191';
    let dashboardRecord = {
      id: DASHBOARD_ID,
      workspaceId: WS_B_ID,
      ownerId: USER_ID,
      revision: 1,
      createdAt: '2026-12-03T10:00:00Z',
      updatedAt: '2026-12-03T10:00:00Z',
      name: 'Dashboard RAW Chart',
      schemaVersion: 1,
      widgets: [
        {
          id: persistedRawWidgetId,
          type: 'CHART',
          binding: { deviceId: DEVICE_A_ID, stream: 'temp' },
          layout: { x: 0, y: 0, w: 12, h: 3 },
          mobileOrder: 0,
          config: { windowSeconds: 3600, resolution: 'RAW' },
        },
      ],
    };
    const capturedPatches = [];

    await setupAuthRoutes(page, async (route, req, url) => {
      const p = url.pathname;
      if (p === '/api/v1/dashboards' && req.method() === 'GET') {
        await route.fulfill({
          status: 200,
          body: JSON.stringify({
            items: [{
              id: dashboardRecord.id,
              workspaceId: dashboardRecord.workspaceId,
              ownerId: dashboardRecord.ownerId,
              name: dashboardRecord.name,
              schemaVersion: 1,
              revision: dashboardRecord.revision,
              createdAt: dashboardRecord.createdAt,
              updatedAt: dashboardRecord.updatedAt,
            }],
            nextCursor: null,
          }),
        });
        return true;
      }
      if (p === `/api/v1/dashboards/${DASHBOARD_ID}` && req.method() === 'GET') {
        await route.fulfill({
          status: 200,
          headers: { 'Content-Type': 'application/json', ETag: `"${dashboardRecord.revision}"` },
          body: JSON.stringify(dashboardRecord),
        });
        return true;
      }
      if (p === `/api/v1/dashboards/${DASHBOARD_ID}` && req.method() === 'PATCH') {
        const body = req.postDataJSON();
        capturedPatches.push(body);
        dashboardRecord = {
          ...dashboardRecord,
          name: body.name ?? dashboardRecord.name,
          widgets: body.widgets ?? dashboardRecord.widgets,
          revision: dashboardRecord.revision + 1,
        };
        await route.fulfill({
          status: 200,
          headers: { 'Content-Type': 'application/json', ETag: `"${dashboardRecord.revision}"` },
          body: JSON.stringify(dashboardRecord),
        });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}` && req.method() === 'GET') {
        await route.fulfill({ status: 200, body: JSON.stringify(makeDeviceDetail(WS_B_ID)) });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/presence` && req.method() === 'GET') {
        await route.fulfill({
          status: 200,
          body: JSON.stringify({
            workspaceId: WS_B_ID,
            deviceId: DEVICE_A_ID,
            lifecycle: 'ACTIVE',
            connectivity: 'ONLINE',
            lastSeen: new Date(Date.now() - 2000).toISOString(),
            presenceVersion: 1,
            snapshotTime: new Date().toISOString(),
            clockStatus: 'SYNCED',
          }),
        });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/telemetry` && req.method() === 'GET') {
        const resParam = url.searchParams.get('resolution') ?? 'RAW';
        await route.fulfill({
          status: 200,
          body: JSON.stringify({
            deviceId: DEVICE_A_ID,
            stream: 'temp',
            unit: '°C',
            resolution: resParam,
            aggregate: resParam === 'RAW' ? null : (url.searchParams.get('aggregate') ?? 'avg'),
            requestedRange: { from: '2026-12-03T00:00:00Z', to: '2026-12-03T01:00:00Z' },
            coverageRange: null,
            retentionTruncated: false,
            snapshotAt: '2026-12-03T01:00:00Z',
            totalItems: 0,
            items: [],
            nextCursor: null,
          }),
        });
        return true;
      }
      return false;
    });

    await loginAndSelectWorkspace(page, 'Workspace B');
    await page.getByRole('button', { name: 'Dashboards (WB-08)' }).click();
    await page.getByRole('button', { name: 'Mở Builder' }).click();

    // 1. Mở widget CHART RAW đã lưu: Hàm tổng hợp bị khóa, >604800 bị từ chối và sửa hợp lệ vẫn bỏ aggregate.
    await page.getByRole('button', { name: 'Sửa cấu hình' }).first().click();
    await expect(page.getByLabel('Độ phân giải')).toHaveValue('RAW');
    await expect(page.getByLabel('Hàm tổng hợp')).toBeDisabled();

    const windowInput = page.getByLabel('Cửa sổ CHART (giây)');
    await expect(windowInput).toHaveAttribute('max', '604800');
    await windowInput.fill('604801');
    await page.getByRole('button', { name: /Cập nhật widget đang sửa/ }).click();
    await expect(page.getByText(/1–604800 giây/)).toBeVisible();

    await windowInput.fill('1800');
    await page.getByRole('button', { name: /Cập nhật widget đang sửa/ }).click();
    await page.getByRole('button', { name: /Lưu Dashboard/ }).click();
    await expect(page.getByText(/Đã lưu dashboard .* \(revision 2\)/)).toBeVisible();

    expect(capturedPatches).toHaveLength(1);
    const editedRawWidget = capturedPatches[0].widgets.find((w) => w.id === persistedRawWidgetId);
    expect(editedRawWidget.config).toEqual({ windowSeconds: 1800, resolution: 'RAW' });
    expect(Object.prototype.hasOwnProperty.call(editedRawWidget.config, 'aggregate')).toBe(false);

    // 2. Tạo mới một widget CHART RAW ở đúng biên 604800 giây -> không gửi aggregate.
    await page.getByLabel('Loại widget').selectOption('CHART');
    await page.getByLabel('Cửa sổ CHART (giây)').fill('604800');
    await page.getByLabel('Độ phân giải').selectOption('RAW');
    await expect(page.getByLabel('Hàm tổng hợp')).toBeDisabled();
    await page.getByRole('button', { name: /\+ Thêm widget vào nháp/ }).click();
    await page.getByRole('button', { name: /Lưu Dashboard/ }).click();
    await expect(page.getByText(/Đã lưu dashboard .* \(revision 3\)/)).toBeVisible();

    expect(capturedPatches).toHaveLength(2);
    expect(capturedPatches[1].widgets).toHaveLength(2);
    const createdRawWidget = capturedPatches[1].widgets.find((w) => w.id !== persistedRawWidgetId);
    expect(createdRawWidget.config).toEqual({ windowSeconds: 604800, resolution: 'RAW' });
    expect(Object.prototype.hasOwnProperty.call(createdRawWidget.config, 'aggregate')).toBe(false);

    // 3. Chuyển widget sang HOUR + max vẫn giữ nguyên hành vi aggregate cho non-RAW.
    await page.getByRole('button', { name: 'Sửa cấu hình' }).last().click();
    await page.getByLabel('Độ phân giải').selectOption('HOUR');
    await expect(page.getByLabel('Hàm tổng hợp')).toBeEnabled();
    await page.getByLabel('Hàm tổng hợp').selectOption('max');
    await page.getByLabel('Cửa sổ CHART (giây)').fill('7200');
    await page.getByRole('button', { name: /Cập nhật widget đang sửa/ }).click();
    await page.getByRole('button', { name: /Lưu Dashboard/ }).click();
    await expect(page.getByText(/Đã lưu dashboard .* \(revision 4\)/)).toBeVisible();

    expect(capturedPatches).toHaveLength(3);
    const editedHourWidget = capturedPatches[2].widgets.find((w) => w.id === createdRawWidget.id);
    expect(editedHourWidget.config).toEqual({ windowSeconds: 7200, resolution: 'HOUR', aggregate: 'max' });
  },
);
