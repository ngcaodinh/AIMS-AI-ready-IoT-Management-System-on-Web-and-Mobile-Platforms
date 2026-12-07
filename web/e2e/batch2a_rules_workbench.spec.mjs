/**
 * Kiểm thử trình duyệt Chrome (Playwright) cho luồng Web RuleDraft 023-B..F + CAS 022 trên route `/login` -> `AuthPage`.
 * Dùng route giả lập cho các endpoint auth + rules + devices; xác nhận UI thật, a11y, mobile 320px, không lỗi console và không mở WS RULE.
 */
import { expect, test } from '@playwright/test';

const USER_ID = '11111111-1111-4111-8111-111111111111';
const WS_A_ID = '33333333-3333-4333-8333-333333333333';
const WS_B_ID = '44444444-4444-4444-8444-444444444444';
const DEVICE_A_ID = '55555555-5555-4555-8555-555555555555';
const TEMPLATE_VER_ID = '66666666-6666-4666-8666-666666666666';
const RULE_ID = '77777777-7777-4777-8777-777777777777';
const PUB_VER_ID = '88888888-8888-4888-8888-888888888888';
const ACT_VER_ID = '99999999-9999-4999-8999-999999999999';
const CONTEXT_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const RESTORED_CSRF_TOKEN = 'synthetic-csrf-token';

/** Tạo bản ghi chi tiết thiết bị chuẩn `device-detail.v1.json` cho catalog RuleDraft. */
function makeDeviceDetail(workspaceId) {
  const freshLastSeen = new Date(Date.now() - 4000).toISOString();
  return {
    id: DEVICE_A_ID,
    workspaceId,
    ownerId: USER_ID,
    templateVersionId: TEMPLATE_VER_ID,
    serial: 'SN-RULE-001',
    name: 'Cảm biến & Quạt A1',
    model: 'NX-CTRL-1',
    room: 'Nhà kính 1',
    tags: ['rule'],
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
        { key: 'temperature', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: '°C', min: 0, max: 60 },
        { key: 'fan', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
      ],
      commands: [{ type: 'SET_VALUE', stream: 'fan', safeValue: false }],
    },
  };
}

/** Thiết lập route giả lập cho luồng login/picker và API `/rules`, `/devices`; theo dõi WS RULE và cho phép mở rộng từng kịch bản. */
async function setupRuleRoutes(page, options = {}) {
  let loggedIn = false;
  let rulesById = new Map();
  let wsAttempted = 0;
  const activeSockets = [];

  await page.route('https://fonts.googleapis.com/**', (route) => route.fulfill({ status: 200, contentType: 'text/css', body: '' }));
  await page.route('https://fonts.gstatic.com/**', (route) => route.fulfill({ status: 200, contentType: 'font/woff2', body: '' }));

  await page.routeWebSocket('**/api/v1/realtime*', (ws) => {
    activeSockets.push(ws);
    ws.onMessage((raw) => {
      const text = String(raw);
      if (/^[0-9a-f]{64}$/.test(text)) {
        if (options.enableWsProtocol) {
          ws.send('AUTHENTICATED');
        }
        return;
      }
      try {
        const frame = JSON.parse(text);
        if (Array.isArray(frame.resources) && frame.resources.some((r) => r.resourceType === 'RULE')) {
          wsAttempted += 1;
        }
        if (options.enableWsProtocol && frame.type === 'subscribe' && typeof frame.requestId === 'string') {
          ws.send(JSON.stringify({
            type: 'subscribe.ack',
            requestId: frame.requestId,
            resources: frame.resources,
          }));
          options.onSubscribe?.(frame.resources);
        }
      } catch {
        // Bỏ qua frame không phải JSON.
      }
    });
  });

  await page.route('**/api/v1/**', async (route) => {
    const req = route.request();
    const url = new URL(req.url());
    const pathname = url.pathname;
    const method = req.method();
    const workspaceId = req.headers()['x-workspace-id'];

    if (pathname === '/api/v1/auth/login' && method === 'POST') {
      loggedIn = true;
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        headers: {
          'Cache-Control': 'no-store',
          'X-Auth-Context-Id': CONTEXT_ID,
          'X-CSRF-Token': 'csrf-rule-test',
        },
        body: JSON.stringify({
          me: {
            id: USER_ID,
            email: 'owner@nexa.local',
            mustChangePassword: false,
          },
          expiresAt: new Date(Date.now() + 3600_000).toISOString(),
          limited: false,
        }),
      });
      return;
    }

    if (pathname === '/api/v1/me' && method === 'GET') {
      if (!loggedIn) {
        await route.fulfill({
          status: 401,
          contentType: 'application/json',
          body: JSON.stringify({
            error: { code: 'SESSION_EXPIRED', message: 'unauth', details: {}, correlationId: USER_ID },
          }),
        });
        return;
      }
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        headers: {
          'Cache-Control': 'no-store',
          'X-Auth-Context-Id': CONTEXT_ID,
          'X-CSRF-Token': RESTORED_CSRF_TOKEN,
        },
        body: JSON.stringify({
          id: USER_ID,
          email: 'owner@nexa.local',
          mustChangePassword: false,
          displayTimezone: 'Asia/Bangkok',
          preferencesRevision: 1,
        }),
      });
      return;
    }

    if (pathname === '/api/v1/workspaces' && method === 'GET') {
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        headers: { 'Cache-Control': 'no-store' },
        body: JSON.stringify({
          items: [
            { id: WS_A_ID, name: 'Nhà kính A', status: 'ACTIVE', role: options.roleA ?? 'USER', revision: 1 },
            { id: WS_B_ID, name: 'Kho B', status: 'ACTIVE', role: 'USER', revision: 1 },
          ],
          nextCursor: null,
        }),
      });
      return;
    }

    if (pathname === `/api/v1/workspaces/${WS_A_ID}` || pathname === `/api/v1/workspaces/${WS_B_ID}`) {
      const id = pathname.endsWith(WS_B_ID) ? WS_B_ID : WS_A_ID;
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        body: JSON.stringify({
          id,
          name: id === WS_B_ID ? 'Kho B' : 'Nhà kính A',
          description: null,
          defaultTimezone: 'Asia/Bangkok',
          status: 'ACTIVE',
          revision: 1,
          role: id === WS_A_ID ? (options.roleA ?? 'USER') : 'USER',
          creatorId: USER_ID,
          membershipStatus: 'ACTIVE',
          authzVersion: 1,
          membershipRevision: 1,
          membershipAuthzVersion: 1,
          createdAt: '2026-12-01T00:00:00Z',
          archivedAt: null,
        }),
      });
      return;
    }

    if (options.customHandler && (await options.customHandler(route, req, url, { workspaceId, rulesById }))) {
      return;
    }

    if (pathname === '/api/v1/dashboards') {
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        body: JSON.stringify({ items: [], nextCursor: null }),
      });
      return;
    }

    if (pathname === '/api/v1/devices/runtime-availability-probe' && method === 'GET') {
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        body: JSON.stringify({}),
      });
      return;
    }

    if (pathname === '/api/v1/me/preferences' && method === 'GET') {
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        body: JSON.stringify({
          displayTimezone: 'Asia/Bangkok',
          preferencesRevision: 1,
        }),
      });
      return;
    }

    if (pathname === '/api/v1/me/workspace-notification-preferences' && method === 'GET') {
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        body: JSON.stringify({
          workspaceId: workspaceId ?? WS_A_ID,
          pushEnabled: false,
          minSeverity: 'INFO',
          revision: 0,
          effectiveAt: null,
        }),
      });
      return;
    }

    if ((pathname === '/api/v1/notifications' || pathname === '/api/v1/events') && method === 'GET') {
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        body: JSON.stringify({ items: [], nextCursor: null }),
      });
      return;
    }

    if (pathname === `/api/v1/devices/${DEVICE_A_ID}` && method === 'GET') {
      if (workspaceId !== WS_A_ID) {
        await route.fulfill({
          status: 404,
          contentType: 'application/json',
          body: JSON.stringify({ error: { code: 'RESOURCE_NOT_FOUND', message: 'not found', details: {}, correlationId: USER_ID } }),
        });
        return;
      }
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        body: JSON.stringify(makeDeviceDetail(WS_A_ID)),
      });
      return;
    }

    if (pathname === '/api/v1/rules' && method === 'GET') {
      const items = Array.from(rulesById.values())
        .filter((rule) => rule.workspaceId === workspaceId)
        .map(({ schemaVersion, trigger, conditions, actions, policy, ...summary }) => summary);
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        body: JSON.stringify({ items, nextCursor: null }),
      });
      return;
    }

    if (pathname === '/api/v1/rules' && method === 'POST') {
      const body = req.postDataJSON();
      const created = {
        id: RULE_ID,
        workspaceId,
        ownerId: USER_ID,
        name: body.name,
        status: options.initialStatus ?? 'DRAFT',
        publishedVersionId: options.initialStatus === 'ENABLED' ? PUB_VER_ID : null,
        activeVersionId: options.initialStatus === 'ENABLED' ? ACT_VER_ID : null,
        nextRunAt: options.initialStatus === 'ENABLED' ? '2026-12-04T09:00:00Z' : null,
        revision: 1,
        draftRevision: 1,
        createdAt: '2026-12-03T10:00:00Z',
        updatedAt: '2026-12-03T10:00:00Z',
        schemaVersion: body.schemaVersion,
        trigger: body.trigger,
        conditions: body.conditions,
        actions: body.actions,
        policy: body.policy,
      };
      rulesById.set(RULE_ID, created);
      await route.fulfill({
        status: 201,
        contentType: 'application/json',
        headers: { ETag: '"1"' },
        body: JSON.stringify(created),
      });
      return;
    }

    if (pathname === `/api/v1/rules/${RULE_ID}/draft` && method === 'GET') {
      const rule = rulesById.get(RULE_ID);
      if (!rule || rule.workspaceId !== workspaceId) {
        await route.fulfill({
          status: 404,
          contentType: 'application/json',
          body: JSON.stringify({ error: { code: 'RULE_NOT_FOUND', message: 'not found', details: {}, correlationId: RULE_ID } }),
        });
        return;
      }
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        headers: { ETag: `"${rule.revision}"` },
        body: JSON.stringify(rule),
      });
      return;
    }

    if (pathname === `/api/v1/rules/${RULE_ID}/draft` && method === 'PATCH') {
      const rule = rulesById.get(RULE_ID);
      if (!rule || rule.workspaceId !== workspaceId) {
        await route.fulfill({
          status: 404,
          contentType: 'application/json',
          body: JSON.stringify({ error: { code: 'RULE_NOT_FOUND', message: 'not found', details: {}, correlationId: RULE_ID } }),
        });
        return;
      }
      const ifMatch = req.headers()['if-match'];
      if (!ifMatch) {
        await route.fulfill({
          status: 428,
          contentType: 'application/json',
          body: JSON.stringify({ error: { code: 'PRECONDITION_REQUIRED', message: 'missing', details: {}, correlationId: RULE_ID } }),
        });
        return;
      }
      if (ifMatch !== `"${rule.revision}"`) {
        await route.fulfill({
          status: 412,
          contentType: 'application/json',
          body: JSON.stringify({
            error: {
              code: 'VERSION_CONFLICT',
              message: 'stale',
              details: { currentRevision: rule.revision },
              correlationId: RULE_ID,
            },
          }),
        });
        return;
      }
      if (options.onPatch) {
        const override = options.onPatch(rule, req.postDataJSON());
        if (override) {
          await route.fulfill({
            status: override.status,
            contentType: 'application/json',
            body: JSON.stringify(override.body),
          });
          return;
        }
      }
      const patch = req.postDataJSON();
      const updated = {
        ...rule,
        ...patch,
        revision: rule.revision + 1,
        draftRevision: rule.draftRevision + 1,
        updatedAt: '2026-12-03T10:05:00Z',
      };
      rulesById.set(RULE_ID, updated);
      await route.fulfill({
        status: 200,
        contentType: 'application/json',
        headers: { ETag: `"${updated.revision}"` },
        body: JSON.stringify(updated),
      });
      return;
    }

    if (pathname === '/api/v1/realtime/tickets' && method === 'POST' && options.enableWsProtocol) {
      await route.fulfill({
        status: 201,
        contentType: 'application/json',
        body: JSON.stringify({
          ticket: 'a'.repeat(64),
          expiresAt: new Date(Date.now() + 60_000).toISOString(),
          workspaceId,
        }),
      });
      return;
    }

    await route.fulfill({ status: 404, contentType: 'application/json', body: JSON.stringify({ error: { code: 'NOT_FOUND', message: 'unmapped', details: {}, correlationId: USER_ID } }) });
  });

  return {
    simulateRemoteEdit: (patch) => {
      const current = rulesById.get(RULE_ID);
      if (!current) return;
      rulesById.set(RULE_ID, {
        ...current,
        ...patch,
        revision: current.revision + 1,
        draftRevision: current.draftRevision + 1,
      });
    },
    getActiveSockets: () => activeSockets,
    getWsRuleAttempts: () => wsAttempted,
  };
}

test('023-B..F Web RuleDraft create, threshold+AST+actions edit, no-op, 412 compare/reapply, and workspace purge in Chrome', async ({ page }) => {
  const consoleErrors = [];
  page.on('console', (msg) => {
    if (msg.type() === 'error') {
      const text = msg.text();
      if (!/^Failed to load resource: the server responded with a status of (401|412)\b/.test(text)) {
        consoleErrors.push(text);
      }
    }
  });
  page.on('pageerror', (err) => consoleErrors.push(String(err)));

  const harness = await setupRuleRoutes(page, { initialStatus: 'ENABLED' });
  await page.setViewportSize({ width: 1280, height: 900 });
  await page.goto('/login');

  await page.getByRole('textbox', { name: 'Email' }).fill('owner@nexa.local');
  await page.getByRole('textbox', { name: 'Mật khẩu' }).fill('ValidPass!2026');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();

  await page.getByRole('button', { name: 'Chọn workspace Nhà kính A' }).click();
  await page.getByRole('button', { name: 'Luật tự động (WB-09)' }).click();

  // 023-B: tạo mới Rule với MANUAL + NOTIFY mặc định.
  await page.getByLabel('Tên Rule').fill('Rule Nhà kính A');
  await page.getByRole('button', { name: 'Tạo Rule mới (POST)' }).click();
  await expect(page.getByText(/Đã tạo mới Rule "Rule Nhà kính A"/)).toBeVisible();
  await expect(page.getByText(ACT_VER_ID)).toBeVisible();

  // Nạp thiết bị theo UUID và nâng cấp lên THRESHOLD + lá VALUE + SET_VALUE -> WAIT -> NOTIFY.
  await page.getByLabel('UUID thiết bị cần nạp').fill(DEVICE_A_ID);
  await page.getByRole('button', { name: 'Nạp UUID' }).click();
  await expect(page.getByText(/Cảm biến & Quạt A1/)).toBeVisible();

  await page.getByLabel('Loại trigger').selectOption('THRESHOLD');
  // Kiểm tra xác nhận khi chuyển từ trigger đã có cấu hình (THRESHOLD) sang loại khác rồi hủy giữ nguyên.
  await page.getByLabel('Loại trigger').selectOption('SCHEDULE');
  await page.getByRole('button', { name: 'Giữ trigger hiện tại' }).click();
  await expect(page.getByLabel('Loại trigger')).toHaveValue('THRESHOLD');

  await page.getByRole('button', { name: '+ Lá VALUE' }).click();
  await page.getByRole('button', { name: '+ SET_VALUE' }).click();
  await page.getByRole('button', { name: '+ WAIT' }).click();

  await page.getByRole('button', { name: /Lưu nháp \(PATCH If-Match "1"\)/ }).click();
  await expect(page.getByText(/revision 2, draftRevision 2/)).toBeVisible();
  // Kiểm tra activeVersionId vẫn giữ nguyên khi lưu nháp trên Rule ENABLED.
  await expect(page.getByText(ACT_VER_ID)).toBeVisible();

  // Lưu no-op hợp lệ (revision 2 -> 3).
  await page.getByRole('button', { name: /Lưu nháp \(PATCH If-Match "2"\)/ }).click();
  await expect(page.getByText(/revision 3, draftRevision 3/)).toBeVisible();

  // Mô phỏng tab khác lưu revision 4 -> tab hiện tại sửa và gặp 412 -> giữ draft, so sánh, reapply -> lưu rev 5.
  harness.simulateRemoteEdit({ name: 'Rule Nhà kính A (Server Rev 4)' });
  await page.getByLabel('Tên Rule').fill('Rule Nhà kính A (Local Draft)');
  await page.getByRole('button', { name: /Lưu nháp \(PATCH If-Match "3"\)/ }).click();

  await expect(page.getByRole('region', { name: 'Đối chiếu xung đột revision 412' })).toBeVisible();
  await expect(page.getByLabel('Tên Rule')).toHaveValue('Rule Nhà kính A (Local Draft)');
  await page.getByRole('button', { name: 'Áp dụng bản nháp lên revision 4' }).click();
  await page.getByRole('button', { name: /Lưu nháp \(PATCH If-Match "4"\)/ }).click();
  await expect(page.getByText(/revision 5, draftRevision 5/)).toBeVisible();

  // Kiểm tra responsive tại 320px không tràn ngang.
  await page.setViewportSize({ width: 320, height: 800 });
  const hasHorizontalOverflow = await page.evaluate(
    () => document.documentElement.scrollWidth > document.documentElement.clientWidth + 1,
  );
  expect(hasHorizontalOverflow).toBe(false);

  // Chuyển workspace sang Kho B -> danh sách/bản nháp Nhà kính A bị xóa sạch khỏi màn hình.
  await page.getByRole('button', { name: 'Chuyển workspace' }).click();
  await page.getByRole('button', { name: 'Chọn workspace Kho B' }).click();
  await page.getByRole('button', { name: 'Luật tự động (WB-09)' }).click();
  await expect(page.getByText('Chưa có Rule nào thuộc quyền sở hữu của bạn trong workspace này.')).toBeVisible();
  await expect(page.getByLabel('Tên Rule')).not.toHaveValue('Rule Nhà kính A (Local Draft)');

  expect(harness.getWsRuleAttempts()).toBe(0);
  expect(consoleErrors).toEqual([]);
});

/** Kiểm tra WB-10 và WB-11 trong ứng dụng thật bằng route HTTP/WS hợp đồng Batch 2B. */
test('Batch 2B history and inbox reconcile committed changes without rewriting outcomes', async ({ page }) => {
  const timestamp = '2026-12-04T02:00:00Z';
  const executionId = '10000000-0000-4000-8000-000000000001';
  const eventId = '10000000-0000-4000-8000-000000000002';
  const notificationId = '10000000-0000-4000-8000-000000000003';
  const occurrenceId = '10000000-0000-4000-8000-000000000004';
  const newNotificationId = '10000000-0000-4000-8000-000000000005';
  const creationOccurrenceId = '10000000-0000-4000-8000-000000000006';
  const newEventId = '10000000-0000-4000-8000-000000000007';
  const summary = {
    schemaVersion: 1, executionId, ruleVersionId: PUB_VER_ID, triggerId: 'test-trigger',
    createdAt: timestamp, startedAt: timestamp, completedAt: timestamp, updatedAt: timestamp,
    status: 'NEEDS_ATTENTION', terminalReason: 'UNKNOWN', summary: { terminalActionIndex: 0 }, revision: 1,
  };
  let detail = {
    ...summary, deadline: timestamp, ruleVersion: { ruleVersionId: PUB_VER_ID, policy: { onFailure: 'CONTINUE' } },
    trigger: { type: 'MANUAL' }, inputSnapshot: {}, conditionTrace: {
      rootTruth: 'TRUE', nodes: [{ path: '/0', kind: 'VALUE', truth: 'TRUE', reasonCode: 'VALUE_MATCHED' }],
    },
    actionTimeline: [{
      index: 0, stableActionId: 'a'.repeat(64), type: 'SET_VALUE', status: 'NEEDS_ATTENTION',
      startedAt: timestamp, completedAt: timestamp, dueAt: null, commandId: null, resultCode: 'UNKNOWN',
      reason: null, lateEvidence: [],
    }],
  };
  let event = {
    schemaVersion: 1, eventType: 'RULE_RATE_LIMITED', workspaceId: WS_A_ID, eventId,
    episodeKey: `DIAGNOSTIC:${WS_A_ID}:${RULE_ID}:RULE_RATE_LIMITED:EXECUTION:1`,
    payloadHash: 'a'.repeat(64), severity: 'WARNING', state: 'OPEN', ruleId: RULE_ID, deviceId: null,
    createdAt: timestamp, updatedAt: timestamp, revision: 1,
    acknowledgedAt: null, acknowledgedBy: null, resolvedAt: null, resolvedBy: null, resolutionReason: null,
  };
  let notification = {
    schemaVersion: 1, kind: 'EVENT', eventId, notificationId, workspaceId: WS_A_ID, recipientId: USER_ID,
    text: 'Thông báo chẩn đoán', target: { type: 'EVENT', id: eventId },
    createdAt: timestamp, updatedAt: timestamp, readAt: null, revision: 1,
  };
  let newNotification = null;
  let requestedStatus = null;
  let inboxRevoked = false;
  const subscribedTypes = new Set();

  const harness = await setupRuleRoutes(page, {
    initialStatus: 'ERROR_DISABLED',
    enableWsProtocol: true,
    /** Theo dõi ACK của cả ba loại đăng ký do Web mở. */
    onSubscribe: (resources) => {
      for (const resource of resources) {
        if (resource.resourceType === 'NOTIFICATION_FEED') expect(resource.resourceId).toBe(USER_ID);
        subscribedTypes.add(resource.resourceType);
      }
    },
    /** Mô phỏng các projection đã commit và kiểm tra scope của request. */
    customHandler: async (route, request, url, { workspaceId }) => {
      const path = url.pathname;
      for (const [endpoint, projection] of [
        [`/api/v1/rules/${RULE_ID}/executions`, { items: [{ ...summary, revision: detail.revision }], nextCursor: null }],
        [`/api/v1/executions/${executionId}`, detail],
        ['/api/v1/notifications', { items: newNotification ? [newNotification, notification] : [notification], nextCursor: null }],
        ['/api/v1/events', { items: newNotification ? [
          { ...event, eventType: 'RULE_NOTIFICATION', eventId: newEventId, episodeKey: `RULE:${WS_A_ID}:${PUB_VER_ID}:second` },
          event,
        ] : [event], nextCursor: null }],
      ]) {
        if (path !== endpoint) continue;
        expect(workspaceId).toBe(WS_A_ID);
        if (endpoint.endsWith('/executions')) requestedStatus = url.searchParams.get('status');
        if (inboxRevoked && (endpoint.endsWith('/events') || endpoint.endsWith('/notifications'))) {
          await route.fulfill({ status: 403, json: { error: { code: 'ACCESS_DENIED', message: 'denied' } } });
        } else {
          await route.fulfill({ json: projection });
        }
        return true;
      }
      if (path === `/api/v1/notifications/${newNotificationId}/read` && newNotification) {
        expect(request.method()).toBe('POST');
        expect(request.headers()['x-csrf-token']).toBe(RESTORED_CSRF_TOKEN);
        newNotification = { ...newNotification, readAt: timestamp, revision: 2 };
        await route.fulfill({ json: newNotification });
        return true;
      }
      if (path !== `/api/v1/events/${eventId}/ack` && path !== `/api/v1/events/${eventId}/resolve`) return false;
      expect(request.method()).toBe('POST');
      expect(request.headers()['x-csrf-token']).toBe(RESTORED_CSRF_TOKEN);
      const resolve = path.endsWith('/resolve');
      event = {
        ...event, revision: event.revision + 1, state: resolve ? 'RESOLVED' : 'ACKNOWLEDGED',
        acknowledgedAt: timestamp, acknowledgedBy: USER_ID,
        resolvedAt: resolve ? timestamp : null, resolvedBy: resolve ? USER_ID : null,
        resolutionReason: resolve ? request.postDataJSON().reason : null,
      };
      const { state, revision, updatedAt, acknowledgedAt, acknowledgedBy, resolvedAt, resolvedBy, resolutionReason } = event;
      await route.fulfill({ json: {
        schemaVersion: 1, eventId, state, revision, updatedAt, acknowledgedAt, acknowledgedBy, resolvedAt, resolvedBy,
        resolutionReason, correlationId: occurrenceId, idempotent: false,
      } });
      return true;
    },
  });

  await page.goto('/login');
  await page.getByRole('textbox', { name: 'Email' }).fill('owner@nexa.local');
  await page.getByRole('textbox', { name: 'Mật khẩu' }).fill('ValidPass!2026');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();
  await page.getByRole('button', { name: 'Chọn workspace Nhà kính A' }).click();
  await page.getByRole('button', { name: 'Luật tự động (WB-09)' }).click();
  await page.getByLabel('Tên Rule').fill('Rule lịch sử');
  await page.getByRole('button', { name: 'Tạo Rule mới (POST)' }).click();
  await expect(page.getByText(/Giới hạn 5 lần chạy trong 60 giây/)).toBeVisible();
  await page.getByRole('button', { name: 'Xem lịch sử thực thi' }).click();
  const history = page.getByRole('region', { name: 'Lịch sử thực thi' });
  await history.getByLabel('Trạng thái').selectOption('NEEDS_ATTENTION');
  await history.getByRole('button', { name: 'Áp dụng bộ lọc' }).click();
  await expect.poll(() => requestedStatus).toBe('NEEDS_ATTENTION');
  await history.getByRole('button', { name: /NEEDS_ATTENTION/ }).click();
  await expect(history.getByText('CONTINUE', { exact: true })).toBeVisible();
  await expect(history.getByRole('listitem').filter({ hasText: 'VALUE_MATCHED' })).toBeVisible();
  await expect.poll(() => subscribedTypes.has('EXECUTION')).toBe(true);
  await expect(history.getByText(/Lần chạy đã dừng/)).toBeVisible();

  detail = { ...detail, revision: 2, actionTimeline: [{
    ...detail.actionTimeline[0], lateEvidence: [{ evidenceId: occurrenceId, receivedAt: timestamp }],
  }] };
  harness.getActiveSockets().at(-1).send(JSON.stringify({
    eventId: occurrenceId, type: 'execution.updated', workspaceId: WS_A_ID,
    resourceId: executionId, revision: 2, occurredAt: timestamp, data: { ruleId: RULE_ID },
  }));
  await expect(history.getByText(/Bằng chứng đến muộn ·/)).toBeVisible();
  await expect(history.getByText(/Lần chạy đã dừng/)).toBeVisible();

  await page.getByRole('button', { name: 'Hộp thư & Sự kiện (WB-11)' }).click();
  const notificationCard = page.getByRole('listitem').filter({ hasText: 'Thông báo chẩn đoán' });
  const eventCard = page.getByRole('listitem').filter({ hasText: 'RULE_RATE_LIMITED' });
  await expect(notificationCard).toContainText('Chưa đọc');
  await expect(eventCard.getByText('OPEN', { exact: true })).toBeVisible();
  await expect.poll(() => subscribedTypes.has('NOTIFICATION_FEED') && subscribedTypes.has('EVENT')).toBe(true);
  notification = { ...notification, readAt: timestamp, revision: 2 };
  const frame = JSON.stringify({
    eventId: occurrenceId, type: 'notification.updated', workspaceId: WS_A_ID, resourceId: notificationId,
    revision: 2, occurredAt: timestamp,
    data: { schemaVersion: 1, notificationId, eventId, kind: 'EVENT', readAt: timestamp, revision: 2, updatedAt: timestamp },
  });
  harness.getActiveSockets().at(-1).send(frame);
  harness.getActiveSockets().at(-1).send(frame);
  await expect(notificationCard).toContainText('Đã đọc');
  await expect(notificationCard).toHaveCount(1);
  newNotification = {
    ...notification, notificationId: newNotificationId, eventId: newEventId,
    target: { type: 'EVENT', id: newEventId }, text: 'Thông báo mới từ feed', readAt: null, revision: 1,
  };
  const creationFrame = JSON.stringify({
    eventId: creationOccurrenceId, type: 'notification.created', workspaceId: WS_A_ID, resourceId: newNotificationId,
    revision: 1, occurredAt: timestamp,
    data: { schemaVersion: 1, notificationId: newNotificationId, eventId: newEventId, kind: 'EVENT' },
  });
  harness.getActiveSockets().at(-1).send(creationFrame);
  harness.getActiveSockets().at(-1).send(creationFrame);
  const newCard = page.getByRole('listitem').filter({ hasText: 'Thông báo mới từ feed' });
  await expect(newCard).toHaveCount(1);
  await newCard.getByRole('button', { name: 'Đánh dấu đã đọc' }).click();
  await expect(newCard).toContainText('Đã đọc');
  await expect(eventCard.getByText('OPEN', { exact: true })).toBeVisible();
  await eventCard.getByRole('button', { name: 'Xác nhận (ACK)' }).click();
  await expect(eventCard).toContainText('ACKNOWLEDGED');
  await eventCard.getByLabel(/Lý do đóng sự kiện/).fill('Đã kiểm tra giới hạn.');
  await eventCard.getByRole('button', { name: 'Đóng sự kiện (Resolve)' }).click();
  await expect(eventCard).toContainText('RESOLVED');
  await expect(eventCard).toContainText('Đã kiểm tra giới hạn.');
  inboxRevoked = true;
  await harness.getActiveSockets().at(-1).close({ code: 1008, reason: 'POLICY_VIOLATION' });
  await expect(notificationCard).toHaveCount(0);
  await expect(newCard).toHaveCount(0);
  await expect(eventCard).toHaveCount(0);
});

test('023-E/F SCHEDULE/CONNECTIVITY, nested OR group, 422 invalid binding, 409 ARCHIVED read-only, and dark theme in Chrome', async ({ page }) => {
  const consoleErrors = [];
  page.on('console', (msg) => {
    if (msg.type() === 'error') {
      const text = msg.text();
      if (!/^Failed to load resource: the server responded with a status of (401|409|422)\b/.test(text)) {
        consoleErrors.push(text);
      }
    }
  });
  page.on('pageerror', (err) => consoleErrors.push(String(err)));

  let patchStage = 0;
  const harness = await setupRuleRoutes(page, {
    initialStatus: 'DISABLED',
    onPatch: (rule) => {
      patchStage += 1;
      if (patchStage === 1) {
        return {
          status: 422,
          body: {
            error: {
              code: 'RULE_BINDING_INVALID',
              message: 'binding unavailable',
              details: { fieldErrors: [{ path: '/trigger', code: 'BINDING_UNAVAILABLE' }] },
              correlationId: RULE_ID,
            },
          },
        };
      }
      if (patchStage === 2) {
        rule.status = 'ARCHIVED';
        return {
          status: 409,
          body: {
            error: {
              code: 'RULE_STATE_CONFLICT',
              message: 'archived',
              details: {},
              correlationId: RULE_ID,
            },
          },
        };
      }
      return null;
    },
  });

  await page.setViewportSize({ width: 1280, height: 900 });
  await page.goto('/login');
  await page.getByRole('textbox', { name: 'Email' }).fill('owner@nexa.local');
  await page.getByRole('textbox', { name: 'Mật khẩu' }).fill('ValidPass!2026');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();

  await page.getByRole('button', { name: 'Chọn workspace Nhà kính A' }).click();
  await page.getByRole('button', { name: 'Luật tự động (WB-09)' }).click();

  await page.getByLabel('Tên Rule').fill('Rule Lịch & Kết nối');
  await page.getByRole('button', { name: 'Tạo Rule mới (POST)' }).click();
  await expect(page.getByText(/Đã tạo mới Rule "Rule Lịch & Kết nối"/)).toBeVisible();

  await page.getByLabel('Loại trigger').selectOption('SCHEDULE');
  await page.getByLabel('Chế độ lịch SCHEDULE').selectOption('WEEKLY');
  await page.getByRole('button', { name: '+ Nhóm con (tầng 2)' }).click();
  await page.getByRole('button', { name: '+ Lá TIME_WINDOW' }).first().click();

  // Lưu lần 1: nhận 422 RULE_BINDING_INVALID -> giữ nguyên draft và hiện lỗi rõ ràng.
  await page.getByRole('button', { name: /Lưu nháp \(PATCH If-Match "1"\)/ }).click();
  await expect(page.getByText(/422 RULE_BINDING_INVALID/)).toBeVisible();
  await expect(page.getByLabel('Tên Rule')).toHaveValue('Rule Lịch & Kết nối');

  // Lưu lần 2: server chuyển ARCHIVED trả 409 RULE_STATE_CONFLICT -> tự chuyển chế độ chỉ đọc an toàn.
  await page.getByRole('button', { name: /Lưu nháp \(PATCH If-Match "1"\)/ }).click();
  await expect(page.getByText(/Rule đã ARCHIVED/)).toBeVisible();
  await expect(page.getByLabel('Tên Rule')).toBeDisabled();

  // Bật dark theme để xác nhận tương thích token sáng/tối.
  await page.getByRole('button', { name: 'Chuyển sang giao diện tối' }).click();
  await expect(page.locator('html')).toHaveAttribute('data-theme', 'dark');

  expect(harness.getWsRuleAttempts()).toBe(0);
  expect(consoleErrors).toEqual([]);
});

test('029/030 + opt-in WS RULE: Publish activate=false, BLOCKED_DEPENDENCY gate, WS config.updated refetch, and SIMULATION Dry-Run', async ({ page }) => {
  const consoleErrors = [];
  page.on('console', (msg) => {
    if (msg.type() === 'error') {
      const text = msg.text();
      if (!/^Failed to load resource: the server responded with a status of (400|401|405)\b/.test(text)) {
        consoleErrors.push(text);
      }
    }
  });
  page.on('pageerror', (err) => consoleErrors.push(String(err)));

  const publishBodies = [];
  const harness = await setupRuleRoutes(page, {
    enableWsProtocol: true,
    customHandler: async (route, req, url, { rulesById }) => {
      const p = url.pathname;
      const m = req.method();
      if (p === `/api/v1/rules/${RULE_ID}/publish` && m === 'POST') {
        const body = req.postDataJSON();
        publishBodies.push({ ifMatch: req.headers()['if-match'], body });
        const cur = rulesById.get(RULE_ID);
        const updated = {
          ...cur,
          status: 'DISABLED',
          publishedVersionId: PUB_VER_ID,
          activeVersionId: null,
          revision: cur.revision + 1,
        };
        rulesById.set(RULE_ID, updated);
        const { schemaVersion, trigger, conditions, actions, policy, ...summary } = updated;
        await route.fulfill({
          status: 200,
          contentType: 'application/json',
          headers: { ETag: `"${updated.revision}"` },
          body: JSON.stringify(summary),
        });
        return true;
      }
      if (m === 'GET' && ['publish', 'dry-run', 'enable', 'disable', 'archive', 'run'].some(
        /** Chỉ giả lập thăm dò route mutation để GET bản nháp vẫn đọc được revision mới. */
        (action) => p === `/api/v1/rules/${RULE_ID}/${action}`,
      )) {
        await route.fulfill({
          status: 405,
          headers: { Allow: 'POST' },
          body: '',
        });
        return true;
      }
      if (p === `/api/v1/rules/${RULE_ID}/dry-run` && m === 'POST') {
        const cur = rulesById.get(RULE_ID);
        await route.fulfill({
          status: 200,
          contentType: 'application/json',
          headers: { 'Cache-Control': 'no-store' },
          body: JSON.stringify({
            schemaVersion: 1,
            traceVersion: 1,
            simulation: true,
            workspaceId: WS_A_ID,
            source: { kind: 'DRAFT', ruleId: RULE_ID, revision: cur.revision },
            input: {
              mode: 'SAMPLES',
              snapshotAt: '2026-12-06T12:00:00Z',
              inputHash: 'b'.repeat(64),
              sampleCount: 1,
              pointRefs: [],
            },
            conditionTrace: {
              traceVersion: 1,
              evaluationAt: '2026-12-06T12:00:00Z',
              rootTruth: 'TRUE',
              nodes: [
                { path: '/conditions', kind: 'AND', truth: 'TRUE', reasonCode: 'EMPTY_GROUP_TRUE' },
              ],
            },
            triggerTrace: {
              type: 'MANUAL',
              outcome: 'ELIGIBLE',
              reasonCode: 'MANUAL_TRIGGER',
            },
            actionTimeline: [
              {
                index: 0,
                type: 'NOTIFY',
                plannedAt: '2026-12-06T12:00:00Z',
                predictedOutcome: 'WOULD_ADMIT',
                reasonCode: 'ACTION_SIMULATED',
              },
            ],
            warnings: [],
            evaluatedAt: '2026-12-06T12:00:00Z',
          }),
        });
        return true;
      }
      return false;
    },
  });

  await page.setViewportSize({ width: 1280, height: 900 });
  await page.goto('/login');
  await page.getByRole('textbox', { name: 'Email' }).fill('owner@nexa.local');
  await page.getByRole('textbox', { name: 'Mật khẩu' }).fill('ValidPass!2026');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();

  await page.getByRole('button', { name: 'Chọn workspace Nhà kính A' }).click();
  await page.getByRole('button', { name: 'Luật tự động (WB-09)' }).click();

  await page.getByLabel('UUID thiết bị cần nạp').fill(DEVICE_A_ID);
  await page.getByRole('button', { name: 'Nạp UUID' }).click();
  await expect(page.getByText(/Cảm biến & Quạt A1/)).toBeVisible();

  await page.getByLabel('Tên Rule').fill('Rule Publish & DryRun');
  await page.getByRole('button', { name: 'Tạo Rule mới (POST)' }).click();
  await expect(page.getByText(/Đã tạo mới Rule "Rule Publish & DryRun"/)).toBeVisible();

  // Mặc định 029 Dry-Run và 030 Enable/RunNow đóng gate; Publish activate=false mở sẵn.
  await expect(page.getByText(/BLOCKED_DEPENDENCY/)).toBeVisible();
  await expect(page.getByRole('button', { name: 'Bật (Enable)' })).toBeDisabled();
  await expect(page.getByRole('button', { name: 'Chạy ngay (RunNow)' })).toBeDisabled();

  await page.getByRole('button', { name: 'Publish phiên bản (activate=false)' }).click();
  await expect(page.getByText(/Đã publish phiên bản bất biến/)).toBeVisible();
  expect(publishBodies).toEqual([{ ifMatch: '"1"', body: { activate: false } }]);
  await expect(page.getByText(PUB_VER_ID, { exact: true })).toBeVisible();

  // Bật WS RULE opt-in -> đẩy config.updated UPDATED rev 3 -> refetch giữ activeVersionId = null.
  await page.getByRole('button', { name: 'Bật đồng bộ WS RULE' }).click();
  await expect.poll(() => harness.getWsRuleAttempts()).toBeGreaterThan(0);
  harness.simulateRemoteEdit({ name: 'Rule Updated Via WS' });
  const ws = harness.getActiveSockets().at(-1);
  ws.send(JSON.stringify({
    eventId: 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee10',
    type: 'config.updated',
    workspaceId: WS_A_ID,
    resourceId: RULE_ID,
    revision: 3,
    occurredAt: '2026-12-06T12:01:00Z',
    data: { resourceType: 'RULE', changeKind: 'UPDATED' },
  }));
  await expect(page.getByText(/Nhận WS config\.updated UPDATED/)).toBeVisible();
  await expect(page.getByLabel('Tên Rule')).toHaveValue('Rule Updated Via WS');

  // Khi editor đang dirty mà có WS config.updated mới hơn -> giữ nguyên nháp và hiện banner So sánh & hợp nhất.
  await page.getByLabel('Tên Rule').fill('Rule Local Dirty Edit');
  harness.simulateRemoteEdit({ name: 'Rule Remote Conflict WS' });
  ws.send(JSON.stringify({
    eventId: 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee11',
    type: 'config.updated',
    workspaceId: WS_A_ID,
    resourceId: RULE_ID,
    revision: 4,
    occurredAt: '2026-12-06T12:02:00Z',
    data: { resourceType: 'RULE', changeKind: 'UPDATED' },
  }));
  await expect(page.getByText(/Server vừa cập nhật Rule lên revision/)).toBeVisible();
  await expect(page.getByLabel('Tên Rule')).toHaveValue('Rule Local Dirty Edit');
  await page.getByRole('button', { name: 'Giữ nháp & ẩn' }).click();

  // Bấm Kiểm tra cổng 029/030 -> mở khóa Dry-Run mô phỏng SIMULATION.
  await page.getByRole('button', { name: 'Kiểm tra cổng 029/030' }).click();
  await expect(page.getByRole('button', { name: /Chạy mô phỏng SIMULATION/ })).toBeEnabled();
  await page.getByRole('button', { name: /Chạy mô phỏng SIMULATION/ }).click();
  await expect(page.getByText('SIMULATION READY')).toBeVisible();
  await expect(page.getByText(/SIMULATION \(DRAFT rev/)).toBeVisible();
  await expect(page.getByText(/WOULD_ADMIT/)).toBeVisible();

  expect(consoleErrors).toEqual([]);
});

test('039 + 040 Admin UI: REVOCATION_PENDING + gated 039 probe/suspend and Rule X-Audit-Coverage UI', async ({ page }) => {
  const consoleErrors = [];
  page.on('console', (msg) => {
    if (msg.type() === 'error') {
      const text = msg.text();
      if (!/^Failed to load resource: the server responded with a status of (400|401|405)\b/.test(text)) {
        consoleErrors.push(text);
      }
    }
  });
  page.on('pageerror', (err) => consoleErrors.push(String(err)));

  let deviceLifecycle = 'ACTIVE';
  let deviceCred = 'ACTIVE';
  let deviceRev = 2;
  let capturedAuditUrl = '';

  await setupRuleRoutes(page, {
    roleA: 'ADMIN',
    enableWsProtocol: true,
    customHandler: async (route, req, url) => {
      const p = url.pathname;
      const m = req.method();
      if ((p === '/api/v1/templates' || p === '/api/v1/devices') && m === 'GET') {
        await route.fulfill({
          status: 200,
          contentType: 'application/json',
          body: JSON.stringify({ items: [], nextCursor: null }),
        });
        return true;
      }
      if (p === '/api/v1/devices/runtime-availability-probe' && m === 'GET') {
        await route.fulfill({
          status: 400,
          contentType: 'application/json',
          body: JSON.stringify({
            error: {
              code: 'VALIDATION_ERROR',
              message: 'Invalid UUID',
              details: { fieldErrors: [{ path: '/id', code: 'FORMAT' }] },
              correlationId: USER_ID,
            },
          }),
        });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}` && m === 'GET') {
        const base = makeDeviceDetail(WS_A_ID);
        await route.fulfill({
          status: 200,
          contentType: 'application/json',
          body: JSON.stringify({
            ...base,
            lifecycle: deviceLifecycle,
            credentialStatus: deviceCred,
            revision: deviceRev,
          }),
        });
        return true;
      }
      if (p.startsWith(`/api/v1/devices/${DEVICE_A_ID}/`) && m === 'GET') {
        await route.fulfill({ status: 405, headers: { Allow: 'POST' }, body: '' });
        return true;
      }
      if (p === `/api/v1/devices/${DEVICE_A_ID}/suspend` && m === 'POST') {
        deviceLifecycle = 'SUSPENDED';
        deviceCred = 'REVOCATION_PENDING';
        deviceRev = 3;
        await route.fulfill({
          status: 202,
          contentType: 'application/json',
          body: JSON.stringify({
            kind: 'DEVICE_LIFECYCLE',
            operationId: '00000000-0000-4000-8000-000000000950',
            deviceId: DEVICE_A_ID,
            type: 'SUSPEND',
            status: 'PENDING',
            lifecycle: 'SUSPENDED',
            connectivity: 'OFFLINE',
            credentialStatus: 'REVOCATION_PENDING',
            brokerStatus: 'PENDING',
            revision: 3,
          }),
        });
        return true;
      }
      if (p === '/api/v1/audit-logs' && m === 'GET') {
        capturedAuditUrl = req.url();
        await route.fulfill({
          status: 200,
          contentType: 'application/json',
          headers: {
            'Cache-Control': 'no-store',
            'X-Audit-Coverage': 'verified-batch3-rule-http-v1',
          },
          body: JSON.stringify({
            items: [
              {
                schemaVersion: 1,
                id: '00000000-0000-4000-8000-000000000960',
                workspaceId: WS_A_ID,
                actorType: 'USER',
                actorId: USER_ID,
                initiatedBy: USER_ID,
                ruleOwnerId: USER_ID,
                action: 'RULE_PUBLISHED',
                resourceType: 'RULE',
                resourceId: RULE_ID,
                phase: 'MUTATION',
                result: 'COMMITTED',
                reasonCode: null,
                revisionBefore: 1,
                revisionAfter: 2,
                changes: [{ field: 'publishedVersionId', before: null, after: PUB_VER_ID }],
                links: [],
                occurredAt: '2026-12-06T12:00:00Z',
                createdAt: '2026-12-06T12:00:00Z',
                correlationId: 'corr_e2e_audit_1',
                entryPoint: 'POST /api/v1/rules/{id}/publish',
              },
            ],
            nextCursor: null,
          }),
        });
        return true;
      }
      return false;
    },
  });

  await page.setViewportSize({ width: 1280, height: 900 });
  await page.goto('/login');
  await page.getByRole('textbox', { name: 'Email' }).fill('owner@nexa.local');
  await page.getByRole('textbox', { name: 'Mật khẩu' }).fill('ValidPass!2026');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();

  await page.getByRole('button', { name: 'Chọn workspace Nhà kính A' }).click();

  // 039: Mở Chi tiết thiết bị WB-06 với vai trò ADMIN.
  await page.getByRole('button', { name: 'Chi tiết thiết bị (WB-06)' }).click();
  await page.getByLabel('UUID thiết bị').fill(DEVICE_A_ID);
  await page.getByRole('button', { name: 'Mở chi tiết thiết bị' }).click();
  await expect(page.getByText('BLOCKED_DEPENDENCY (Broker Proof)')).toBeVisible();

  await page.getByRole('button', { name: 'Kiểm tra cổng 039' }).click();
  await expect(page.getByText('LIFECYCLE READY')).toBeVisible();
  await page.getByLabel(/Lý do thao tác/).fill('Thu hồi chứng chỉ bảo trì định kỳ');
  await page.getByRole('button', { name: 'Tạm ngừng (Suspend)' }).click();
  await expect(page.getByText(/Đã tạm ngừng ở tầng ứng dụng/)).toBeVisible();
  await expect(page.getByText(/Đang chờ xác nhận thu hồi trên Broker MQTT/)).toBeVisible();
  await expect(page.getByText('Credential: REVOCATION_PENDING')).toBeVisible();

  // 040: Mở Hồ sơ & Audit (WB-12) -> kiểm tra verified-batch3-rule-http-v1 + filter actorId/action.
  await page.getByRole('button', { name: 'Hồ sơ & Audit (WB-12)' }).click();
  await expect(page.getByText('verified-batch3-rule-http-v1')).toBeVisible();
  await expect(page.getByText('RULE_PUBLISHED')).toBeVisible();
  await page.getByLabel('Actor UUID (actorId)').fill(USER_ID);
  await page.getByLabel('Hành động (action)').fill('RULE_PUBLISHED');
  await page.getByRole('button', { name: 'Lọc nhật ký' }).click();
  await expect.poll(() => capturedAuditUrl).toContain(`actorId=${USER_ID}`);
  expect(capturedAuditUrl).toContain('action=RULE_PUBLISHED');

  expect(consoleErrors).toEqual([]);
});
