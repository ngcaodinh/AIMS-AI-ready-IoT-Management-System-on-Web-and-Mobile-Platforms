import { expect, test } from '@playwright/test';

const CONTEXT_ID = '11111111-1111-4111-8111-111111111111';
const USER_ID = '22222222-2222-4222-8222-222222222222';
const OWNER_ID = '33333333-3333-4333-8333-333333333333';
const WORKSPACE_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const TEMPLATE_ID = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
const TEMPLATE_2_ID = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb2';
const VERSION_V1_ID = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
const DEVICE_ID = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd';
const OPERATION_ID = 'ffffffff-ffff-4fff-8fff-ffffffffffff';
const CSRF_TOKEN = 'mock-csrf-token-for-component-test';

const AUTH_HEADERS = {
  'content-type': 'application/json',
  'x-auth-context-id': CONTEXT_ID,
  'x-csrf-token': CSRF_TOKEN,
};

const BASE_STREAM = {
  key: 'speed',
  type: 'NUMBER',
  channelKind: 'STATE',
  direction: 'READ_WRITE',
  unit: '%',
  min: 0,
  max: 100,
  default: 20,
};

const BASE_COMMAND = {
  type: 'SET_VALUE',
  stream: 'speed',
  safeValue: 0,
};

/**
 * Tạo snapshot TemplateVersion G1 hoàn chỉnh theo `parseTemplateVersionDto`.
 * Input
 * Param: publishedAt — dấu thời gian UTC công bố phiên bản.
 * Param: sourceRevision — revision draft nguồn dương hoặc null cho snapshot lịch sử.
 * Output: object JSON khớp schema `TemplateVersion`.
 */
function makeVersionV1(publishedAt = '2026-11-26T02:00:00Z', sourceRevision = 1) {
  return {
    id: VERSION_V1_ID,
    workspaceId: WORKSPACE_ID,
    templateId: TEMPLATE_ID,
    version: 1,
    schemaVersion: 1,
    status: 'PUBLISHED',
    name: 'Quạt Lab Chuẩn',
    model: 'FAN_LAB_V1',
    streams: [BASE_STREAM],
    commands: [BASE_COMMAND],
    sourceRevision,
    publishedAt,
  };
}

/**
 * Tạo object Device G1 chuẩn cho recovery hoặc sau đăng ký.
 * Input
 * Param: serial — chuỗi serial canonical của thiết bị.
 * Param: name — tên thiết bị.
 * Param: model — mã model khớp TemplateVersion.
 * Param: templateVersionId — UUID của TemplateVersion đã pin.
 * Param: ownerId — UUID thành viên ACTIVE.
 * Output: object JSON khớp schema `Device`.
 */
function makeDevice(serial, name, model, templateVersionId, ownerId) {
  return {
    id: DEVICE_ID,
    workspaceId: WORKSPACE_ID,
    ownerId,
    templateVersionId,
    serial,
    name,
    model,
    room: null,
    tags: [],
    lifecycle: 'REGISTERED',
    connectivity: 'UNKNOWN',
    lastSeen: null,
    firmwareVersion: null,
    firmwareDigest: null,
    hardwareRevision: null,
    credentialStatus: 'PROVISIONING',
    maintenance: 'NONE',
    capabilities: [BASE_COMMAND],
    revision: 1,
    createdAt: '2026-11-26T04:00:00Z',
    updatedAt: '2026-11-26T04:00:00Z',
  };
}

/**
 * Cài đặt route API giả lập theo hợp đồng G1 cho kiểm thử component trình duyệt cô lập (không thay thế kiểm thử live backend).
 * Input
 * Param: page — đối tượng Page của Playwright.
 * Param: options — tùy chọn gắn runtime routes, lỗi mất response POST và trạng thái template ban đầu.
 * Output: bộ đếm request để kiểm tra header bảo mật, payload và contract từ FE.
 * Side effects: chặn toàn bộ `/api/v1/**` và trả JSON G1 mô phỏng trong bộ nhớ.
 */
async function installG1MockApi(page, options = {}) {
  const {
    mountRuntimeWorkbenches = true,
    abortCreatePostAfterCommit = false,
    initialStatus = 'DRAFT',
    initialLatestPublishedVersionId = null,
    legacyVersionSourceRevision = 1,
  } = options;
  let loggedIn = false;
  let templateStatus = initialStatus;
  let templateRevision = 1;
  const latestPublishedVersionId = initialLatestPublishedVersionId;
  let streamsState = [BASE_STREAM];
  let commandsState = [BASE_COMMAND];
  let pollCount = 0;
  let deviceRegistered = null;
  const createdDrafts = [];
  const requests = [];

  await page.route('**/api/v1/**',
    /** Điều phối mock response theo path/method G1 cho UI workbench 005/006/007/008. */
    async (route) => {
      const req = route.request();
      const url = new URL(req.url());
      const path = url.pathname;
      const method = req.method();
      const postBody = method === 'POST' || method === 'PATCH' ? req.postDataJSON() : null;
      requests.push({ method, path, headers: req.headers(), body: postBody });

      const currentTemplate = {
        id: TEMPLATE_ID,
        workspaceId: WORKSPACE_ID,
        name: 'Quạt Lab Chuẩn',
        model: 'FAN_LAB_V1',
        status: templateStatus,
        schemaVersion: 1,
        revision: templateRevision,
        latestPublishedVersionId,
        streams: streamsState,
        commands: commandsState,
        createdAt: '2026-11-26T00:00:00Z',
        updatedAt: '2026-11-26T01:00:00Z',
      };

      if (path === '/api/v1/auth/login' && method === 'POST') {
        loggedIn = true;
        await route.fulfill({
          status: 200,
          headers: AUTH_HEADERS,
          body: JSON.stringify({
            me: {
              id: USER_ID,
              email: 'admin@nexa.local',
              mustChangePassword: false,
            },
            limited: false,
            expiresAt: '2026-11-27T12:00:00Z',
          }),
        });
        return;
      }

      if (path === '/api/v1/me' && method === 'GET') {
        if (!loggedIn || !req.headers()['x-auth-context-id']) {
          await route.fulfill({
            status: 401,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({
              error: {
                code: 'SESSION_EXPIRED',
                message: 'Chưa đăng nhập.',
                details: {},
                correlationId: 'corr-mock-001',
              },
            }),
          });
          return;
        }
        await route.fulfill({
          status: 200,
          headers: AUTH_HEADERS,
          body: JSON.stringify({
            id: USER_ID,
            email: 'admin@nexa.local',
            mustChangePassword: false,
            displayTimezone: 'Asia/Ho_Chi_Minh',
            preferencesRevision: 1,
          }),
        });
        return;
      }

      if (path === '/api/v1/workspaces' && method === 'GET') {
        await route.fulfill({
          status: 200,
          headers: AUTH_HEADERS,
          body: JSON.stringify({
            items: [{ id: WORKSPACE_ID, name: 'Lab Alpha', status: 'ACTIVE', role: 'ADMIN', revision: 1 }],
            nextCursor: null,
          }),
        });
        return;
      }

      if (path === `/api/v1/workspaces/${WORKSPACE_ID}` && method === 'GET') {
        await route.fulfill({
          status: 200,
          headers: AUTH_HEADERS,
          body: JSON.stringify({
            id: WORKSPACE_ID,
            name: 'Lab Alpha',
            status: 'ACTIVE',
            membershipStatus: 'ACTIVE',
            role: 'ADMIN',
            revision: 1,
          }),
        });
        return;
      }

      if (!mountRuntimeWorkbenches) {
        await route.fulfill({ status: 404, body: '{}' });
        return;
      }

      if (path === `/api/v1/workspaces/${WORKSPACE_ID}/members` && method === 'GET') {
        await route.fulfill({
          status: 200,
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({
            items: [
              {
                workspaceId: WORKSPACE_ID,
                userId: OWNER_ID,
                email: 'operator@nexa.local',
                alias: 'Kỹ thuật viên A',
                role: 'USER',
                status: 'ACTIVE',
                updatedAt: '2026-11-26T00:00:00Z',
              },
            ],
            nextCursor: null,
          }),
        });
        return;
      }

      if (path === '/api/v1/templates' && method === 'POST') {
        const committedDraft = {
          id: TEMPLATE_2_ID,
          workspaceId: WORKSPACE_ID,
          name: postBody.name,
          model: postBody.model,
          status: 'DRAFT',
          schemaVersion: 1,
          revision: 1,
          latestPublishedVersionId: null,
          streams: postBody.streams ?? [],
          commands: postBody.commands ?? [],
          createdAt: '2026-11-27T05:00:00Z',
          updatedAt: '2026-11-27T05:00:00Z',
        };
        createdDrafts.push(committedDraft);
        if (abortCreatePostAfterCommit) {
          await route.abort('connectionreset');
          return;
        }
        await route.fulfill({
          status: 201,
          headers: { 'content-type': 'application/json', etag: '"1"' },
          body: JSON.stringify(committedDraft),
        });
        return;
      }

      if (path === '/api/v1/templates' && method === 'GET') {
        const statusFilter = url.searchParams.get('status');
        const allTemplates = [currentTemplate, ...createdDrafts];
        const items = statusFilter
          ? allTemplates.filter(
            /** Lọc theo trạng thái DRAFT/PUBLISHED giống endpoint danh sách G1. */
            (item) => item.status === statusFilter,
          )
          : allTemplates;
        await route.fulfill({
          status: 200,
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({ items, nextCursor: null }),
        });
        return;
      }

      if (path === `/api/v1/templates/${TEMPLATE_2_ID}` && method === 'PATCH') {
        const draft = createdDrafts.find(
          /** Tìm bản nháp vừa tạo theo đúng UUID để cập nhật revision. */
          (item) => item.id === TEMPLATE_2_ID,
        );
        if (!draft) {
          await route.fulfill({ status: 404, body: '{}' });
          return;
        }
        draft.name = postBody.name ?? draft.name;
        draft.model = postBody.model ?? draft.model;
        draft.streams = postBody.streams ?? draft.streams;
        draft.commands = postBody.commands ?? draft.commands;
        draft.revision += 1;
        draft.updatedAt = '2026-11-27T05:05:00Z';
        await route.fulfill({
          status: 200,
          headers: { 'content-type': 'application/json', etag: `"${draft.revision}"` },
          body: JSON.stringify(draft),
        });
        return;
      }

      if (path === `/api/v1/templates/${TEMPLATE_ID}` && method === 'PATCH') {
        streamsState = postBody.streams ?? streamsState;
        commandsState = postBody.commands ?? commandsState;
        templateRevision += 1;
        await route.fulfill({
          status: 200,
          headers: { 'content-type': 'application/json', etag: `"${templateRevision}"` },
          body: JSON.stringify({
            ...currentTemplate,
            name: postBody.name ?? currentTemplate.name,
            model: postBody.model ?? currentTemplate.model,
            streams: streamsState,
            commands: commandsState,
            revision: templateRevision,
            updatedAt: '2026-11-27T05:10:00Z',
          }),
        });
        return;
      }

      if (path === `/api/v1/templates/${TEMPLATE_2_ID}/versions` && method === 'GET') {
        await route.fulfill({
          status: 200,
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({ items: [], nextCursor: null }),
        });
        return;
      }

      if (path === `/api/v1/templates/${TEMPLATE_ID}` && method === 'GET') {
        await route.fulfill({
          status: 200,
          headers: { 'content-type': 'application/json', etag: `"${templateRevision}"` },
          body: JSON.stringify(currentTemplate),
        });
        return;
      }

      if (path === `/api/v1/templates/${TEMPLATE_ID}/versions` && method === 'GET') {
        const versions = latestPublishedVersionId
          ? [makeVersionV1('2026-11-26T02:00:00Z', legacyVersionSourceRevision)]
          : [];
        await route.fulfill({
          status: 200,
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({ items: versions, nextCursor: null }),
        });
        return;
      }

      if (path === `/api/v1/templates/${TEMPLATE_ID}/versions/${VERSION_V1_ID}` && method === 'GET') {
        await route.fulfill({
          status: 200,
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify(makeVersionV1('2026-11-26T02:00:00Z', legacyVersionSourceRevision)),
        });
        return;
      }

      if (path === `/api/v1/templates/${TEMPLATE_ID}/draft` && method === 'POST') {
        templateStatus = 'DRAFT';
        templateRevision = 3;
        await route.fulfill({
          status: 201,
          headers: { 'content-type': 'application/json', etag: '"3"' },
          body: JSON.stringify({
            ...currentTemplate,
            status: 'DRAFT',
            revision: 3,
            latestPublishedVersionId: VERSION_V1_ID,
            updatedAt: '2026-11-26T03:00:00Z',
          }),
        });
        return;
      }

      if (path === '/api/v1/devices' && method === 'POST') {
        deviceRegistered = makeDevice(postBody.serial, postBody.name, postBody.model, postBody.templateVersionId, postBody.ownerId);
        await route.fulfill({
          status: 201,
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({
            ...deviceRegistered,
            nextStep: {
              type: 'SELECT_SETUP_METHOD',
              methods: ['USB', 'QR_BLE'],
            },
          }),
        });
        return;
      }

      if (path === '/api/v1/devices' && method === 'GET') {
        const serial = url.searchParams.get('serial');
        await route.fulfill({
          status: 200,
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({
            items: deviceRegistered && serial === deviceRegistered.serial ? [deviceRegistered] : [],
            nextCursor: null,
          }),
        });
        return;
      }

      if (path === `/api/v1/provisioning-operations/${OPERATION_ID}` && method === 'GET') {
        pollCount += 1;
        await route.fulfill({
          status: 200,
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({
            kind: 'STATUS',
            operation: {
              kind: 'CREDENTIAL',
              operationId: OPERATION_ID,
              deviceId: DEVICE_ID,
              deliveryMode: 'USB_ONE_TIME',
              status: 'READY',
              deliveryStatus: 'AVAILABLE',
              secretAvailable: true,
              escrowExpiresAt: '2026-11-26T04:11:00Z',
              claimedAt: null,
              errorCode: null,
              retryCount: 1,
            },
          }),
        });
        return;
      }

      await route.fulfill({ status: 404, body: '{}' });
    },
  );

  return {
    requests,
    /** Trả về số lần poll metadata operation đã thực thi. */
    getPollCount: () => pollCount,
  };
}

test(
  'preserves dev summary-only AuthPage when template and device runtime routes return 404',
  /** Kiểm tra khi runtime chỉ mount auth routes (404 ở /templates và /devices), UI giữ nguyên thẻ tổng quan tối giản như dev 95d35c0c. */
  async ({ page }) => {
    await installG1MockApi(page, { mountRuntimeWorkbenches: false });

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await expect(page.getByText('Đã xác minh quyền quản trị viên của bạn.')).toBeVisible();

    // Đợi probe 404 hoàn tất rồi xác nhận không lộ tab workbench ngoài phạm vi runtime.
    await page.waitForTimeout(150);
    await expect(page.getByRole('navigation', { name: 'Chức năng quản trị workspace' })).toHaveCount(0);
    await expect(page.getByRole('button', { name: 'Templates (WB-03)' })).toHaveCount(0);
    await expect(page.getByRole('button', { name: 'Thiết bị & USB (WB-04)' })).toHaveCount(0);
  },
);

test(
  'scoped runtime batch verifies 005 stream default, 006 V4 clone/disabled publish, 007 registration, and 008 metadata-only poll',
  /** Kiểm thử đầy đủ các capability thật được nạp: stream.default round-trip, clone V4, khóa publish/issue/claim và poll metadata operation. */
  async ({ page }) => {
    const tracker = await installG1MockApi(page, {
      initialStatus: 'PUBLISHED',
      initialLatestPublishedVersionId: VERSION_V1_ID,
    });

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await expect(page.getByText('Đã xác minh quyền quản trị viên của bạn.')).toBeVisible();

    // 1. WB-03 + 006 V4: Clone bản nháp từ v1, giữ stream.default và khóa nút Publish
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();
    await expect(page.getByRole('heading', { name: /Templates \(WB-03/i })).toBeVisible();
    await page.getByRole('button', { name: 'Xem & Công bố / Tạo draft' }).click();

    await expect(page.locator('#tpl-stream-0-default')).toHaveValue('20');
    await page.getByRole('button', { name: 'Mở bản nháp mới từ v1' }).click();
    await expect(page.getByText('Công bố bản nháp hiện hành (Revision #3)')).toBeVisible();
    const publishBtn = page.getByRole('button', { name: 'Công bố phiên bản (Chưa khả dụng)' });
    await expect(publishBtn).toBeDisabled();

    // Sửa default và PATCH bản nháp giữ đúng typed scalar default
    await page.locator('#tpl-stream-0-default').fill('42');
    await page.getByRole('button', { name: 'Lưu cập nhật nháp' }).click();
    await expect(page.locator('#tpl-stream-0-default')).toHaveValue('42');

    const patchReq = tracker.requests.find((r) => r.method === 'PATCH' && r.path === `/api/v1/templates/${TEMPLATE_ID}`);
    expect(patchReq?.headers['if-match']).toBe('"3"');
    expect(patchReq?.body?.streams?.[0]?.default).toBe(42);
    expect(tracker.requests.filter((r) => r.path.endsWith('/publish'))).toHaveLength(0);

    // 2. WB-04 + 007 D4 + 008 metadata-only poll (cấp mới & claim bị khóa)
    await page.getByRole('button', { name: 'Thiết bị & USB (WB-04)' }).click();
    await expect(page.getByRole('heading', { name: /Đăng ký thiết bị mới/i })).toBeVisible();

    await page.locator('#dev-field-serial').fill('synthetic-room-001');
    await page.locator('#dev-field-name').fill('Quạt phòng lab');
    await page.locator('#dev-field-version').selectOption(VERSION_V1_ID);
    await expect(page.locator('#dev-field-model')).toHaveValue('FAN_LAB_V1');
    await page.locator('#dev-field-owner').selectOption(OWNER_ID);
    await page.getByRole('button', { name: 'Đăng ký thiết bị' }).click();

    await expect(page.getByText('Lifecycle: REGISTERED')).toBeVisible();
    await expect(page.getByText('Connectivity: UNKNOWN')).toBeVisible();
    await expect(page.getByText('Credential: PROVISIONING (Chưa cấp credential)')).toBeVisible();

    await expect(page.getByRole('button', { name: 'Cấp credential USB (Chưa khả dụng)' })).toBeDisabled();

    await page.locator('#dev-poll-op-id').fill(OPERATION_ID);
    await page.getByRole('button', { name: 'Thăm dò metadata operation' }).click();

    await expect.poll(tracker.getPollCount).toBeGreaterThanOrEqual(1);
    await expect(page.getByText('Kind: CREDENTIAL')).toBeVisible();
    await expect(page.getByText('Operation: READY')).toBeVisible();
    await expect(page.getByRole('button', { name: /Claim \(Chưa khả dụng\)/i })).toBeDisabled();

    expect(tracker.requests.filter((r) => r.path.endsWith('/credentials'))).toHaveLength(0);
    expect(tracker.requests.filter((r) => r.path.endsWith('/claim-credential'))).toHaveLength(0);

    // Xác minh không rò rỉ secret/token vào localStorage hoặc sessionStorage
    const storageDump = await page.evaluate(() => ({
      local: Object.entries(window.localStorage),
      session: Object.entries(window.sessionStorage),
    }));
    const serializedStorage = JSON.stringify(storageDump).toLowerCase();
    expect(serializedStorage).not.toContain('mqtt');
    expect(serializedStorage).not.toContain('secret');
    expect(serializedStorage).not.toContain('password');
  },
);

test(
  'WEB-TEMPLATE-005 regression: selects newly committed same-name candidate absent from initial cache after lost POST response',
  /** Kiểm tra sau khi POST create mất response dù backend đã commit, người dùng chọn đúng draft mới chưa có trong cache ban đầu để mở editor và PATCH được. */
  async ({ page }) => {
    const tracker = await installG1MockApi(page, { abortCreatePostAfterCommit: true });

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await expect(page.getByText('Đã xác minh quyền quản trị viên của bạn.')).toBeVisible();

    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();
    await expect(page.getByRole('heading', { name: /Templates \(WB-03/i })).toBeVisible();
    await expect(page.locator('.tpl-list-item')).toHaveCount(1);

    await page.getByRole('button', { name: 'Tạo template' }).click();
    await page.locator('#tpl-field-name').fill('Quạt Lab Chuẩn');
    await page.locator('#tpl-field-model').fill('FAN_LAB_V1');
    await page.getByRole('button', { name: 'Tạo bản nháp' }).click();

    const unknownNotice = page.getByRole('alert');
    await expect(unknownNotice).toContainText('Chưa nhận được xác nhận sau khi tạo template');
    const candidateRows = unknownNotice.locator('li');
    await expect(candidateRows).toHaveCount(2);
    await expect(candidateRows.filter({ hasText: TEMPLATE_ID })).toHaveCount(1);
    const newCandidateRow = candidateRows.filter({ hasText: TEMPLATE_2_ID });
    await expect(newCandidateRow).toHaveCount(1);

    // Không tự gửi lại POST và không tự publish trong lúc hiển thị danh sách đối chiếu.
    expect(tracker.requests.filter((r) => r.method === 'POST' && r.path === '/api/v1/templates')).toHaveLength(1);
    expect(tracker.requests.filter((r) => r.method === 'POST' && r.path.endsWith('/publish'))).toHaveLength(0);

    await newCandidateRow.getByRole('button', { name: 'Mở bản nháp này' }).click();

    await expect(page.getByRole('alert')).toHaveCount(0);
    await expect(page.getByText('Revision #1', { exact: true })).toBeVisible();
    await expect(page.getByText('Công bố bản nháp hiện hành (Revision #1)')).toBeVisible();
    await expect(page.locator('#tpl-field-name')).toHaveValue('Quạt Lab Chuẩn');
    const patchButton = page.getByRole('button', { name: 'Lưu cập nhật nháp' });
    await expect(patchButton).toBeVisible();

    await page.locator('#tpl-field-name').fill('Quạt Lab Chuẩn (Mới)');
    await patchButton.click();

    const saveStatus = page.getByRole('status').filter({ hasText: 'Đã lưu bản nháp trên máy chủ.' });
    await expect(saveStatus).toContainText(TEMPLATE_2_ID);
    await expect(saveStatus).toContainText('Revision #2');

    const patchReq = tracker.requests.find((r) => r.method === 'PATCH' && r.path === `/api/v1/templates/${TEMPLATE_2_ID}`);
    expect(patchReq?.headers['if-match']).toBe('"1"');
    expect(tracker.requests.filter((r) => r.method === 'POST' && r.path === '/api/v1/templates')).toHaveLength(1);
  },
);

test(
  'FEAT-TN-006 V4 legacy back-compat: renders historical sourceRevision null without #null',
  /** Kiểm tra TemplatePublishPanel đọc và hiển thị snapshot lịch sử có sourceRevision null mà không in #null hay báo PROTOCOL_ERROR. */
  async ({ page }) => {
    await installG1MockApi(page, {
      initialStatus: 'PUBLISHED',
      initialLatestPublishedVersionId: VERSION_V1_ID,
      legacyVersionSourceRevision: null,
    });

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await expect(page.getByText('Đã xác minh quyền quản trị viên của bạn.')).toBeVisible();

    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();
    await page.getByRole('button', { name: 'Xem & Công bố / Tạo draft' }).click();

    const versionSelect = page.locator('#tpl-version-select');
    await expect(versionSelect).toHaveValue(VERSION_V1_ID);
    const selectedOptionText = await versionSelect.locator(`option[value="${VERSION_V1_ID}"]`).textContent();
    expect(selectedOptionText).toContain('chưa rõ revision gốc');
    expect(selectedOptionText).not.toContain('#null');

    const detailBox = page.locator('.tpl-version-detail');
    await expect(detailBox).toContainText('sourceRevision: Chưa ghi (bản lịch sử)');
    await expect(detailBox).not.toContainText('#null');
    await expect(page.getByRole('button', { name: 'Mở bản nháp mới từ v1' })).toBeVisible();
  },
);

test(
  'INT-0508-RENAME-DATA-PRESERVATION + INT-0508-ENUM-JSON-PRECISION: locks legacy numeric ENUM schema read-only, preserves 2^53 vs 2^53+1 on list/detail/versions, and allows name-only PATCH',
  /** Hồi quy #150 cho bản nháp có ENUM số lịch sử: đọc raw token 2^53 vs 2^53+1 trên danh sách/chi tiết/snapshot lịch sử, khóa nút sửa schema/capability và chỉ cho PATCH đổi tên. */
  async ({ page }) => {
    await installG1MockApi(page);

    let draftName = 'Cảm biến gốc';
    let draftRevision = 1;
    const makeRawLegacyDraft = () => `{
      "id": "${TEMPLATE_ID}",
      "workspaceId": "${WORKSPACE_ID}",
      "status": "DRAFT",
      "schemaVersion": 1,
      "revision": ${draftRevision},
      "latestPublishedVersionId": "${VERSION_V1_ID}",
      "name": ${JSON.stringify(draftName)},
      "model": "FAN_LAB_V1",
      "streams": [
        {
          "key": "fan_mode",
          "type": "ENUM",
          "channelKind": "STATE",
          "direction": "READ_WRITE",
          "enumValues": [9007199254740992, 9007199254740993, "1", 1],
          "default": 9007199254740993
        }
      ],
      "commands": [
        { "type": "SET_VALUE", "stream": "fan_mode", "safeValue": 9007199254740993 }
      ],
      "createdAt": "2026-11-26T00:00:00Z",
      "updatedAt": "2026-11-26T01:00:00Z"
    }`;

    const rawHistoricalVersion = `{
      "id": "${VERSION_V1_ID}",
      "workspaceId": "${WORKSPACE_ID}",
      "templateId": "${TEMPLATE_ID}",
      "version": 1,
      "schemaVersion": 1,
      "status": "PUBLISHED",
      "name": "Cảm biến gốc",
      "model": "FAN_LAB_V1",
      "streams": [
        {
          "key": "fan_mode",
          "type": "ENUM",
          "channelKind": "STATE",
          "direction": "READ_WRITE",
          "enumValues": [9007199254740992, 9007199254740993],
          "default": 9007199254740992
        }
      ],
      "commands": [
        { "type": "SET_VALUE", "stream": "fan_mode", "safeValue": 9007199254740992 }
      ],
      "sourceRevision": null,
      "publishedAt": "2026-11-26T02:00:00Z"
    }`;

    const capturedPatches = [];
    await page.route('**/api/v1/templates**',
      /** Phục vụ danh sách, chi tiết và snapshot lịch sử bằng chuỗi JSON thô giữ nguyên số 2^53 và 2^53+1. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        if (url.pathname === '/api/v1/templates' && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: `{"items":[${makeRawLegacyDraft()}],"nextCursor":null}`,
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: `"${draftRevision}"` },
            body: makeRawLegacyDraft(),
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}` && req.method() === 'PATCH') {
          const patchBody = req.postDataJSON();
          capturedPatches.push({ headers: req.headers(), body: patchBody });
          draftName = patchBody.name ?? draftName;
          draftRevision += 1;
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: `"${draftRevision}"` },
            body: makeRawLegacyDraft(),
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}/versions` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: `{"items":[${rawHistoricalVersion}],"nextCursor":null}`,
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}/versions/${VERSION_V1_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: rawHistoricalVersion,
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();
    await page.getByRole('button', { name: 'Mở bản nháp' }).click();

    // 1. Bảo toàn độ chính xác 2^53 vs 2^53 + 1 trên form và snapshot lịch sử V4.
    await expect(page.locator('#tpl-stream-0-enumValues-0')).toHaveValue('9007199254740992');
    await expect(page.locator('#tpl-stream-0-enumValues-1')).toHaveValue('9007199254740993');
    await expect(page.locator('#tpl-stream-0-default')).toHaveValue('9007199254740993');
    await expect(page.locator('.tpl-version-detail')).toContainText('9007199254740992, 9007199254740993');
    await expect(page.locator('#tpl-legacy-enum-lock-notice')).toBeVisible();

    // 2. Điều khiển sửa model, schema và capability đều bị khóa chỉ đọc, còn tên template vẫn sửa được.
    await expect(page.locator('#tpl-field-name')).toBeEditable();
    await expect(page.locator('#tpl-field-model')).not.toBeEditable();
    await expect(page.locator('#tpl-streams-add')).toBeDisabled();
    await expect(page.locator('#tpl-stream-0-key')).not.toBeEditable();
    await expect(page.locator('#tpl-stream-0-type')).toBeDisabled();
    await expect(page.locator('#tpl-stream-0-enumValues-add')).toBeDisabled();
    await expect(page.locator('#tpl-stream-0-enumValues-0')).not.toBeEditable();
    await expect(page.locator('#tpl-stream-0-default')).toBeDisabled();
    await expect(page.locator('#tpl-commands-add')).toBeDisabled();

    // 3. Đổi tên thuần túy chỉ gửi { name } với If-Match, không gửi mảng streams/commands.
    await page.locator('#tpl-field-name').fill('Cảm biến đã đổi tên');
    await page.getByRole('button', { name: 'Lưu cập nhật nháp' }).click();
    await expect(page.getByRole('status').filter({ hasText: 'Đã lưu bản nháp trên máy chủ.' })).toContainText('Revision #2');

    expect(capturedPatches).toHaveLength(1);
    expect(capturedPatches[0].headers['if-match']).toBe('"1"');
    expect(capturedPatches[0].body).toEqual({ name: 'Cảm biến đã đổi tên' });
    await expect(page.locator('#tpl-stream-0-enumValues-1')).toHaveValue('9007199254740993');
  },
);

test(
  'INT-0508-RENAME-DATA-PRESERVATION (writable): fresh explicit empty "", whitespace "   ", absent default, and exact untouched 2^53+1 scalars survive across other-stream edit',
  /** Hồi quy #150 cho bản nháp có thể ghi: mở mới bản nháp mang default "", default "   ", default vắng mặt và số 2^53+1, sửa một kênh khác nhưng giữ nguyên toàn bộ giá trị không đụng tới. */
  async ({ page }) => {
    await installG1MockApi(page);

    let savedRevision = 1;
    let currentWritableJson = `{
      "id": "${TEMPLATE_ID}",
      "workspaceId": "${WORKSPACE_ID}",
      "status": "DRAFT",
      "schemaVersion": 1,
      "revision": 1,
      "latestPublishedVersionId": null,
      "name": "Writable Precision Draft",
      "model": "FAN_LAB_V1",
      "streams": [
        { "key": "empty_note", "type": "STRING", "channelKind": "STATE", "direction": "READ", "default": "" },
        { "key": "blank_note", "type": "STRING", "channelKind": "STATE", "direction": "READ", "default": "   " },
        { "key": "counter", "type": "NUMBER", "channelKind": "STATE", "direction": "READ_WRITE", "unit": "cnt", "min": 0, "max": 1e20, "default": 9007199254740993 },
        { "key": "absent_note", "type": "STRING", "channelKind": "STATE", "direction": "READ" }
      ],
      "commands": [
        { "type": "SET_VALUE", "stream": "counter", "safeValue": 9007199254740993 }
      ],
      "createdAt": "2026-11-26T00:00:00Z",
      "updatedAt": "2026-11-26T01:00:00Z"
    }`;

    const capturedRawPatches = [];
    await page.route('**/api/v1/templates**',
      /** Trả JSON thô và bắt nguyên văn chuỗi PATCH body do trình duyệt gửi. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        if (url.pathname === '/api/v1/templates' && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: `{"items":[${currentWritableJson}],"nextCursor":null}`,
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: `"${savedRevision}"` },
            body: currentWritableJson,
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}` && req.method() === 'PATCH') {
          const rawBody = req.postData() ?? '';
          const patchBody = req.postDataJSON();
          capturedRawPatches.push(rawBody);
          savedRevision += 1;
          const prevParsed = JSON.parse(
            currentWritableJson.replace(/:\s*9007199254740993/g, ':"__EXACT_2P53P1__"'),
          );
          const nextStreams = patchBody.streams
            ? JSON.parse(rawBody.replace(/:\s*9007199254740993/g, ':"__EXACT_2P53P1__"')).streams
            : prevParsed.streams;
          const nextCommands = patchBody.commands
            ? JSON.parse(rawBody.replace(/:\s*9007199254740993/g, ':"__EXACT_2P53P1__"')).commands
            : prevParsed.commands;
          currentWritableJson = `{
            "id": "${TEMPLATE_ID}",
            "workspaceId": "${WORKSPACE_ID}",
            "status": "DRAFT",
            "schemaVersion": 1,
            "revision": ${savedRevision},
            "latestPublishedVersionId": null,
            "name": ${JSON.stringify(patchBody.name ?? prevParsed.name)},
            "model": ${JSON.stringify(patchBody.model ?? prevParsed.model)},
            "streams": ${JSON.stringify(nextStreams).replace(/"__EXACT_2P53P1__"/g, '9007199254740993')},
            "commands": ${JSON.stringify(nextCommands).replace(/"__EXACT_2P53P1__"/g, '9007199254740993')},
            "createdAt": "2026-11-26T00:00:00Z",
            "updatedAt": "2026-11-26T01:00:00Z"
          }`;
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: `"${savedRevision}"` },
            body: currentWritableJson,
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}/versions` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: '{"items":[],"nextCursor":null}',
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();
    await page.getByRole('button', { name: 'Mở bản nháp' }).click();

    await expect(page.locator('#tpl-stream-0-default')).toHaveValue('');
    await expect(page.locator('#tpl-stream-0-default-present')).toBeChecked();
    await expect(page.locator('#tpl-stream-1-default')).toHaveValue('   ');
    await expect(page.locator('#tpl-stream-2-default')).toHaveValue('9007199254740993');
    await expect(page.locator('#tpl-stream-3-default-present')).not.toBeChecked();

    // 1. Chỉ sửa key của kênh thứ 4 (absent_note); các kênh 0/1/2 và command giữ nguyên không chạm tới.
    await page.locator('#tpl-stream-3-key').fill('absent_note_v2');
    await page.getByRole('button', { name: 'Lưu cập nhật nháp' }).click();
    await expect(page.getByRole('status').filter({ hasText: 'Đã lưu bản nháp trên máy chủ.' })).toContainText('Revision #2');

    expect(capturedRawPatches).toHaveLength(1);
    const rawPatch1 = capturedRawPatches[0];
    expect(rawPatch1).toContain('"key":"empty_note"');
    expect(rawPatch1).toContain('"default":""');
    expect(rawPatch1).toContain('"default":"   "');
    expect(rawPatch1).toContain('"default":9007199254740993');
    const parsedPatch1 = JSON.parse(rawPatch1);
    expect(Object.hasOwn(parsedPatch1.streams[3], 'default')).toBe(false);
    expect(parsedPatch1.commands).toBeUndefined();
    await expect(page.locator('#tpl-command-0-safeValue')).toHaveValue('9007199254740993');

    // 2. Thêm kênh + capability mới mà không sửa command 0 -> mảng commands gửi lên vẫn giữ nguyên safeValue 9007199254740993.
    await page.locator('#tpl-streams-add').click();
    await page.locator('#tpl-stream-4-key').fill('led');
    await page.locator('#tpl-stream-4-type').selectOption('BOOLEAN');
    await page.locator('#tpl-stream-4-direction').selectOption('WRITE');
    await page.getByRole('button', { name: /Tạo SET_VALUE cho/i }).click();
    await page.locator('#tpl-command-1-safeValue').selectOption('false');
    await page.getByRole('button', { name: 'Lưu cập nhật nháp' }).click();
    await expect(page.getByRole('status').filter({ hasText: 'Đã lưu bản nháp trên máy chủ.' })).toContainText('Revision #3');

    expect(capturedRawPatches).toHaveLength(2);
    expect(capturedRawPatches[1]).toContain('"safeValue":9007199254740993');
  },
);

test(
  'INT-0508-REG-PAGINATION + LOOKUP_RACE + ERROR_FEEDBACK: paginates deps across cursors, survives lookup race, and renders 422 without fieldErrors',
  /** Hồi quy 3 lỗi WB-04: nạp đủ nhiều trang version/owner, tra cứu serial song song không hủy load phụ thuộc, và hiển thị lỗi 422 OWNER_INVALID không có details.fieldErrors. */
  async ({ page }) => {
    await installG1MockApi(page, {
      initialStatus: 'PUBLISHED',
      initialLatestPublishedVersionId: VERSION_V1_ID,
    });

    const VERSION_V2_ID = 'cccccccc-cccc-4ccc-8ccc-ccccccccccc2';
    const OWNER_P2_ID = '33333333-3333-4333-8333-333333333334';
    let releaseMembersPage2;
    const membersPage2Gate = new Promise((resolve) => {
      releaseMembersPage2 = resolve;
    });

    await page.route(`**/api/v1/templates/${TEMPLATE_ID}/versions**`,
      /** Phân trang 2 trang cho danh sách TemplateVersion đã công bố. */
      async (route) => {
        const url = new URL(route.request().url());
        const cursor = url.searchParams.get('cursor');
        if (!cursor) {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [makeVersionV1()], nextCursor: 'ver-next-page' }),
          });
          return;
        }
        await route.fulfill({
          status: 200,
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({
            items: [{ ...makeVersionV1(), id: VERSION_V2_ID, version: 2, name: 'Quạt Lab Trang 2', sourceRevision: 2 }],
            nextCursor: null,
          }),
        });
      },
    );

    await page.route(`**/api/v1/workspaces/${WORKSPACE_ID}/members**`,
      /** Phân trang 2 trang cho thành viên ACTIVE và tạm giữ trang 2 để kích hoạt race với lookup serial. */
      async (route) => {
        const url = new URL(route.request().url());
        const cursor = url.searchParams.get('cursor');
        if (!cursor) {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({
              items: [{
                workspaceId: WORKSPACE_ID,
                userId: OWNER_ID,
                email: 'operator@nexa.local',
                alias: 'Kỹ thuật viên A',
                role: 'USER',
                status: 'ACTIVE',
                updatedAt: '2026-11-26T00:00:00Z',
              }],
              nextCursor: 'mem-next-page',
            }),
          });
          return;
        }
        await membersPage2Gate;
        await route.fulfill({
          status: 200,
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({
            items: [{
              workspaceId: WORKSPACE_ID,
              userId: OWNER_P2_ID,
              email: 'owner2@nexa.local',
              alias: 'Quản trị Trang 2',
              role: 'ADMIN',
              status: 'ACTIVE',
              updatedAt: '2026-11-26T00:00:00Z',
            }],
            nextCursor: null,
          }),
        });
      },
    );

    await page.route('**/api/v1/devices',
      /** Trả 422 OWNER_INVALID không kèm fieldErrors cho POST đăng ký thiết bị. */
      async (route) => {
        if (route.request().method() === 'POST') {
          await route.fulfill({
            status: 422,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({
              error: {
                code: 'OWNER_INVALID',
                message: 'Owner is not active in this workspace.',
                details: {},
                correlationId: 'corr-owner-invalid-422',
              },
            }),
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await page.getByRole('button', { name: 'Thiết bị & USB (WB-04)' }).click();

    // Khi trang 2 members vẫn đang tải, thực hiện tra cứu serial song song (race).
    await expect(page.locator('#dev-field-owner')).toBeDisabled();
    await page.locator('#dev-lookup-serial').fill('missing-serial-01');
    await page.getByRole('button', { name: 'Tra cứu theo serial' }).click();
    await expect(page.getByText('Không tìm thấy thiết bị có serial này trong workspace hiện tại.')).toBeVisible();

    // Mở cổng cho trang 2 members hoàn tất -> đăng ký không bị treo disabled và có đủ item trang 2.
    releaseMembersPage2();
    await expect(page.locator('#dev-field-version')).toBeEnabled();
    await expect(page.locator('#dev-field-owner')).toBeEnabled();
    await expect(page.getByRole('button', { name: 'Đăng ký thiết bị' })).toBeEnabled();

    await page.locator('#dev-field-serial').fill('synthetic-room-page2');
    await page.locator('#dev-field-name').fill('Thiết bị trang 2');
    await page.locator('#dev-field-version').selectOption(VERSION_V2_ID);
    await page.locator('#dev-field-owner').selectOption(OWNER_P2_ID);
    await page.getByRole('button', { name: 'Đăng ký thiết bị' }).click();

    // Lỗi nghiệp vụ 422 OWNER_INVALID không có details.fieldErrors vẫn phải hiển thị rõ ràng và nhận focus.
    const alertSummary = page.locator('#dev-error-summary');
    await expect(alertSummary).toBeVisible();
    await expect(alertSummary).toContainText('Đăng ký bị từ chối (OWNER_INVALID).');
    await expect(alertSummary).toBeFocused();
  },
);

test(
  'INT-0508-REG-ARCHIVED-PIN: excludes ARCHIVED family pins while retaining PUBLISHED and DRAFT-root historical pins across pages',
  /** Kiểm tra picker #dev-field-version loại bỏ template ARCHIVED, không gọi /versions của family ARCHIVED, nhưng giữ nguyên version của family PUBLISHED và DRAFT có bản công bố cũ. */
  async ({ page }) => {
    await installG1MockApi(page, {
      initialStatus: 'PUBLISHED',
      initialLatestPublishedVersionId: VERSION_V1_ID,
    });

    const TEMPLATE_ARCHIVED_ID = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb3';
    const TEMPLATE_DRAFT_PIN_ID = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb4';
    const VER_ARCHIVED_ID = 'cccccccc-cccc-4ccc-8ccc-ccccccccccc3';
    const VER_DRAFT_HIST_ID = 'cccccccc-cccc-4ccc-8ccc-ccccccccccc4';
    const fetchedVersionPaths = [];

    await page.route('**/api/v1/templates**',
      /** Mô phỏng phân trang danh sách template gồm PUBLISHED, ARCHIVED và DRAFT từng công bố version. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        if (url.pathname === '/api/v1/templates' && req.method() === 'GET') {
          const cursor = url.searchParams.get('cursor');
          if (!cursor) {
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({
                items: [
                  {
                    id: TEMPLATE_ID,
                    workspaceId: WORKSPACE_ID,
                    name: 'Quạt Lab Chuẩn',
                    model: 'FAN_LAB_V1',
                    status: 'PUBLISHED',
                    schemaVersion: 1,
                    revision: 1,
                    latestPublishedVersionId: VERSION_V1_ID,
                    streams: [BASE_STREAM],
                    commands: [BASE_COMMAND],
                    createdAt: '2026-11-26T00:00:00Z',
                    updatedAt: '2026-11-26T01:00:00Z',
                  },
                  {
                    id: TEMPLATE_ARCHIVED_ID,
                    workspaceId: WORKSPACE_ID,
                    name: 'Cảm biến đã lưu trữ',
                    model: 'FAN_ARCHIVED',
                    status: 'ARCHIVED',
                    schemaVersion: 1,
                    revision: 2,
                    latestPublishedVersionId: VER_ARCHIVED_ID,
                    streams: [BASE_STREAM],
                    commands: [BASE_COMMAND],
                    createdAt: '2026-11-26T00:00:00Z',
                    updatedAt: '2026-11-26T01:00:00Z',
                  },
                ],
                nextCursor: 'tpl-page-2',
              }),
            });
            return;
          }
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({
              items: [
                {
                  id: TEMPLATE_DRAFT_PIN_ID,
                  workspaceId: WORKSPACE_ID,
                  name: 'Quạt Lab Draft Mới',
                  model: 'FAN_DRAFT_HIST',
                  status: 'DRAFT',
                  schemaVersion: 1,
                  revision: 3,
                  latestPublishedVersionId: VER_DRAFT_HIST_ID,
                  streams: [BASE_STREAM],
                  commands: [BASE_COMMAND],
                  createdAt: '2026-11-26T00:00:00Z',
                  updatedAt: '2026-11-26T01:00:00Z',
                },
              ],
              nextCursor: null,
            }),
          });
          return;
        }
        if (url.pathname.endsWith('/versions') && req.method() === 'GET') {
          fetchedVersionPaths.push(url.pathname);
          if (url.pathname === `/api/v1/templates/${TEMPLATE_DRAFT_PIN_ID}/versions`) {
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({
                items: [{
                  ...makeVersionV1(),
                  id: VER_DRAFT_HIST_ID,
                  templateId: TEMPLATE_DRAFT_PIN_ID,
                  version: 1,
                  name: 'Quạt Lab Draft Mới',
                  model: 'FAN_DRAFT_HIST',
                }],
                nextCursor: null,
              }),
            });
            return;
          }
        }
        await route.fallback();
      },
    );

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await page.getByRole('button', { name: 'Thiết bị & USB (WB-04)' }).click();

    const versionSelect = page.locator('#dev-field-version');
    await expect(versionSelect).toBeEnabled();
    await expect(versionSelect.locator(`option[value="${VERSION_V1_ID}"]`)).toHaveCount(1);
    await expect(versionSelect.locator(`option[value="${VER_DRAFT_HIST_ID}"]`)).toHaveCount(1);
    await expect(versionSelect.locator(`option[value="${VER_ARCHIVED_ID}"]`)).toHaveCount(0);
    expect(fetchedVersionPaths).not.toContain(`/api/v1/templates/${TEMPLATE_ARCHIVED_ID}/versions`);
  },
);

test(
  'INT-0508-ENUM-JSON-PRECISION (1e309): loads list, detail, and version history containing 1e309/"1e309"/2e309, locks structure read-only, and renames via { name } PATCH',
  /** Hồi quy trình duyệt cho ENUM số lịch sử vượt biên float64 (1e309): không làm hỏng trang template/version, phân biệt rõ số vs chuỗi, khóa sửa cấu trúc và chỉ gửi {name} khi đổi tên. */
  async ({ page }) => {
    await installG1MockApi(page);

    let savedRevision = 1;
    let savedName = 'Cảm biến 1e309 Lịch sử';
    /** Tạo raw JSON template mang ENUM 1e309 và 2e309 chưa làm tròn. */
    function buildRawDraft() {
      return `{
        "id": "${TEMPLATE_ID}",
        "workspaceId": "${WORKSPACE_ID}",
        "status": "DRAFT",
        "schemaVersion": 1,
        "revision": ${savedRevision},
        "latestPublishedVersionId": "${VERSION_V1_ID}",
        "name": ${JSON.stringify(savedName)},
        "model": "FAN_LEGACY_EXP",
        "streams": [
          {
            "key": "exp_mode",
            "type": "ENUM",
            "channelKind": "STATE",
            "direction": "READ",
            "enumValues": [1e309, "1e309", 2e309],
            "default": 1e309
          }
        ],
        "commands": [],
        "createdAt": "2026-11-26T00:00:00Z",
        "updatedAt": "2026-11-26T01:00:00Z"
      }`;
    }

    const rawHistoricalVersion = `{
      "id": "${VERSION_V1_ID}",
      "workspaceId": "${WORKSPACE_ID}",
      "templateId": "${TEMPLATE_ID}",
      "version": 1,
      "schemaVersion": 1,
      "status": "PUBLISHED",
      "name": "Cảm biến 1e309 Lịch sử",
      "model": "FAN_LEGACY_EXP",
      "streams": [
        {
          "key": "exp_mode",
          "type": "ENUM",
          "channelKind": "STATE",
          "direction": "READ",
          "enumValues": [1e309, "1e309", 2e309],
          "default": 1e309
        }
      ],
      "commands": [],
      "sourceRevision": null,
      "publishedAt": "2026-11-25T10:00:00Z"
    }`;

    const capturedPatches = [];
    await page.route('**/api/v1/templates**',
      /** Cung cấp JSON thô có literal 1e309/2e309 và ghi nhận PATCH body. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        if (url.pathname === '/api/v1/templates' && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: `{"items":[${buildRawDraft()}],"nextCursor":null}`,
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: `"${savedRevision}"` },
            body: buildRawDraft(),
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}` && req.method() === 'PATCH') {
          const patchBody = req.postDataJSON();
          capturedPatches.push({ headers: req.headers(), body: patchBody });
          savedRevision += 1;
          if (typeof patchBody.name === 'string') savedName = patchBody.name;
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: `"${savedRevision}"` },
            body: buildRawDraft(),
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}/versions` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: `{"items":[${rawHistoricalVersion}],"nextCursor":null}`,
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}/versions/${VERSION_V1_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: rawHistoricalVersion,
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();
    await page.getByRole('button', { name: 'Mở bản nháp' }).click();

    await expect(page.locator('#tpl-stream-0-enumValues-0')).toHaveValue('1e309');
    await expect(page.locator('#tpl-stream-0-enumValues-1')).toHaveValue('1e309');
    await expect(page.locator('#tpl-stream-0-enumValues-2')).toHaveValue('2e309');
    await expect(page.locator('#tpl-stream-0-default')).toHaveValue('1e309');
    await expect(page.locator('.tpl-version-detail')).toContainText('1e309, "1e309", 2e309');
    await expect(page.locator('#tpl-legacy-enum-lock-notice')).toBeVisible();
    await expect(page.locator('#tpl-field-name')).toBeEditable();
    await expect(page.locator('#tpl-field-model')).not.toBeEditable();
    await expect(page.locator('#tpl-streams-add')).toBeDisabled();

    await page.locator('#tpl-field-name').fill('Cảm biến 1e309 Đã đổi tên');
    await page.getByRole('button', { name: 'Lưu cập nhật nháp' }).click();
    await expect(page.getByRole('status').filter({ hasText: 'Đã lưu bản nháp trên máy chủ.' })).toContainText('Revision #2');

    expect(capturedPatches).toHaveLength(1);
    expect(capturedPatches[0].headers['if-match']).toBe('"1"');
    expect(capturedPatches[0].body).toEqual({ name: 'Cảm biến 1e309 Đã đổi tên' });
  },
);

test(
  'PR7 regression (edits during save): locks live editor mutations and prevents double submit while PATCH is pending, preserves local edits on 422/412, and resets cleanly on workspace switch',
  /** Hồi quy PR7 edits mất khi save: giữ PATCH bằng barrier, kiểm khóa toàn bộ control sửa + single-flight + 422/412 + đổi workspace khi request treo. */
  async ({ page }) => {
    const WORKSPACE_B_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaab';
    const TEMPLATE_B_ID = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbc';
    const tracker = await installG1MockApi(page);

    let patchMode = 'hold_success';
    let releasePendingPatch;
    let patchPendingGate = new Promise((resolve) => {
      releasePendingPatch = resolve;
    });
    let patchCallCount = 0;

    await page.route('**/api/v1/workspaces**',
      /** Hỗ trợ hai workspace Lab Alpha và Lab Beta để kiểm chứng chuyển ngữ cảnh khi save đang treo. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        if (url.pathname === '/api/v1/workspaces' && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              items: [
                { id: WORKSPACE_ID, name: 'Lab Alpha', status: 'ACTIVE', role: 'ADMIN', revision: 1 },
                { id: WORKSPACE_B_ID, name: 'Lab Beta', status: 'ACTIVE', role: 'ADMIN', revision: 1 },
              ],
              nextCursor: null,
            }),
          });
          return;
        }
        if (url.pathname === `/api/v1/workspaces/${WORKSPACE_B_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              id: WORKSPACE_B_ID,
              name: 'Lab Beta',
              status: 'ACTIVE',
              membershipStatus: 'ACTIVE',
              role: 'ADMIN',
              revision: 1,
            }),
          });
          return;
        }
        if (url.pathname === `/api/v1/workspaces/${WORKSPACE_B_ID}/members` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [], nextCursor: null }),
          });
          return;
        }
        await route.fallback();
      },
    );

    let revisionState = 1;
    let nameState = 'Quạt Lab Chuẩn';
    await page.route('**/api/v1/templates**',
      /** Điều phối dữ liệu hai workspace và giữ PATCH ACK theo barrier có kiểm soát. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        const wsId = req.headers()['x-workspace-id'];
        if (wsId === WORKSPACE_B_ID && url.pathname === '/api/v1/templates' && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({
              items: [{
                id: TEMPLATE_B_ID,
                workspaceId: WORKSPACE_B_ID,
                name: 'Template Beta Riêng',
                model: 'BETA_MODEL_V1',
                status: 'DRAFT',
                schemaVersion: 1,
                revision: 1,
                latestPublishedVersionId: null,
                streams: [BASE_STREAM],
                commands: [BASE_COMMAND],
                createdAt: '2026-11-26T00:00:00Z',
                updatedAt: '2026-11-26T01:00:00Z',
              }],
              nextCursor: null,
            }),
          });
          return;
        }
        if (wsId === WORKSPACE_B_ID && url.pathname === `/api/v1/templates/${TEMPLATE_B_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: '"1"' },
            body: JSON.stringify({
              id: TEMPLATE_B_ID,
              workspaceId: WORKSPACE_B_ID,
              name: 'Template Beta Riêng',
              model: 'BETA_MODEL_V1',
              status: 'DRAFT',
              schemaVersion: 1,
              revision: 1,
              latestPublishedVersionId: null,
              streams: [BASE_STREAM],
              commands: [BASE_COMMAND],
              createdAt: '2026-11-26T00:00:00Z',
              updatedAt: '2026-11-26T01:00:00Z',
            }),
          });
          return;
        }
        if (wsId === WORKSPACE_B_ID && url.pathname === `/api/v1/templates/${TEMPLATE_B_ID}/versions` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [], nextCursor: null }),
          });
          return;
        }
        if (wsId === WORKSPACE_ID && url.pathname === `/api/v1/templates/${TEMPLATE_ID}` && req.method() === 'PATCH') {
          patchCallCount += 1;
          const body = req.postDataJSON();
          await patchPendingGate;
          if (patchMode === 'error_422') {
            await route.fulfill({
              status: 422,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({
                error: {
                  code: 'STREAM_INVALID',
                  message: 'Invalid template.',
                  details: { fieldErrors: [{ path: '/name', code: 'FORMAT' }] },
                  correlationId: 'corr-422-edit-lock',
                },
              }),
            });
            return;
          }
          if (patchMode === 'error_412') {
            revisionState = 2;
            nameState = 'Bản trên server #2';
            await route.fulfill({
              status: 412,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({
                error: {
                  code: 'VERSION_CONFLICT',
                  message: 'Stale revision.',
                  details: { currentRevision: 2 },
                  correlationId: 'corr-412-edit-lock',
                },
              }),
            });
            return;
          }
          revisionState += 1;
          nameState = body.name ?? nameState;
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: `"${revisionState}"` },
            body: JSON.stringify({
              id: TEMPLATE_ID,
              workspaceId: WORKSPACE_ID,
              name: nameState,
              model: body.model ?? 'FAN_LAB_V1',
              status: 'DRAFT',
              schemaVersion: 1,
              revision: revisionState,
              latestPublishedVersionId: null,
              streams: body.streams ?? [BASE_STREAM],
              commands: body.commands ?? [BASE_COMMAND],
              createdAt: '2026-11-26T00:00:00Z',
              updatedAt: '2026-11-27T06:00:00Z',
            }),
          });
          return;
        }
        if (wsId === WORKSPACE_ID && url.pathname === `/api/v1/templates/${TEMPLATE_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: `"${revisionState}"` },
            body: JSON.stringify({
              id: TEMPLATE_ID,
              workspaceId: WORKSPACE_ID,
              name: nameState,
              model: 'FAN_LAB_V1',
              status: 'DRAFT',
              schemaVersion: 1,
              revision: revisionState,
              latestPublishedVersionId: null,
              streams: [BASE_STREAM],
              commands: [BASE_COMMAND],
              createdAt: '2026-11-26T00:00:00Z',
              updatedAt: '2026-11-27T06:00:00Z',
            }),
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();
    await page.getByRole('button', { name: 'Mở bản nháp' }).click();

    await page.locator('#tpl-field-name').fill('Tên đã lưu v2');
    const saveBtn = page.getByRole('button', { name: 'Lưu cập nhật nháp' });
    // Nhấn lưu và Enter liên tiếp trước khi server ACK -> chỉ được gửi 1 PATCH.
    await saveBtn.click();
    await page.locator('#tpl-field-name').press('Enter');

    expect(patchCallCount).toBe(1);
    await expect(page.getByRole('status').filter({ hasText: 'Đang lưu bản nháp' })).toBeVisible();
    await expect(page.locator('#tpl-field-name')).not.toBeEditable();
    await expect(page.locator('#tpl-field-model')).not.toBeEditable();
    await expect(page.locator('#tpl-stream-0-key')).not.toBeEditable();
    await expect(page.locator('#tpl-stream-0-type')).toBeDisabled();
    await expect(page.locator('#tpl-stream-0-channelKind')).toBeDisabled();
    await expect(page.locator('#tpl-stream-0-direction')).toBeDisabled();
    await expect(page.locator('#tpl-stream-0-default')).toBeDisabled();
    await expect(page.locator('#tpl-command-0-stream')).toBeDisabled();
    await expect(page.locator('#tpl-command-0-safeValue')).not.toBeEditable();
    await expect(page.locator('#tpl-streams-add')).toBeDisabled();
    await expect(page.locator('#tpl-commands-add')).toBeDisabled();
    await expect(page.getByRole('button', { name: /Xóa kênh 1/i })).toBeDisabled();
    await expect(page.getByRole('button', { name: /Xóa capability SET_VALUE 1/i })).toBeDisabled();

    // Thử gửi sự kiện gõ phím trực tiếp khi đang khóa: giá trị không thay đổi.
    await page.locator('#tpl-field-name').press('KeyX');
    await expect(page.locator('#tpl-field-name')).toHaveValue('Tên đã lưu v2');

    // Mở barrier -> form mở khóa, baseline khớp response.
    releasePendingPatch();
    await expect(page.getByRole('status').filter({ hasText: 'Đã lưu bản nháp trên máy chủ.' })).toContainText('Revision #2');
    await expect(page.locator('#tpl-field-name')).toBeEditable();
    await expect(page.locator('#tpl-field-name')).toHaveValue('Tên đã lưu v2');
    await expect(page.locator('#tpl-streams-add')).toBeEnabled();

    // Biến thể 422 giữ nguyên dữ liệu vừa sửa và focus error summary.
    patchMode = 'error_422';
    patchPendingGate = new Promise((resolve) => {
      releasePendingPatch = resolve;
    });
    await page.locator('#tpl-field-name').fill('Tên giữ lại sau 422');
    await page.getByRole('button', { name: 'Lưu cập nhật nháp' }).click();
    releasePendingPatch();
    await expect(page.locator('#tpl-error-summary')).toBeVisible();
    await expect(page.locator('#tpl-error-summary')).toBeFocused();
    await expect(page.locator('#tpl-field-name')).toHaveValue('Tên giữ lại sau 422');

    // Biến thể 412 giữ nguyên bản cục bộ để reapply.
    patchMode = 'error_412';
    patchPendingGate = new Promise((resolve) => {
      releasePendingPatch = resolve;
    });
    await page.getByRole('button', { name: 'Lưu cập nhật nháp' }).click();
    releasePendingPatch();
    const conflictAlert = page.getByRole('alert').filter({ hasText: '412 VERSION_CONFLICT' });
    await expect(conflictAlert).toBeVisible();
    await expect(page.locator('#tpl-field-name')).toHaveValue('Tên giữ lại sau 422');

    // Chuyển workspace trong khi PATCH ở workspace A đang treo -> không kẹt busy hoặc rò dữ liệu A vào workspace B.
    patchMode = 'hold_success';
    patchPendingGate = new Promise((resolve) => {
      releasePendingPatch = resolve;
    });
    await page.getByRole('button', { name: /Giữ bản cục bộ/i }).click();
    await page.getByRole('button', { name: 'Lưu cập nhật nháp' }).click();
    await expect(page.getByRole('status').filter({ hasText: 'Đang lưu bản nháp' })).toBeVisible();

    await page.getByRole('button', { name: 'Chuyển workspace' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Beta/i }).click();
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();
    await expect(page.getByText('Template Beta Riêng')).toBeVisible();
    await expect(page.getByText('Quạt Lab Chuẩn')).toHaveCount(0);
    await page.getByRole('button', { name: 'Mở bản nháp' }).click();
    await expect(page.locator('#tpl-field-name')).toHaveValue('Template Beta Riêng');
    await expect(page.locator('#tpl-field-name')).toBeEditable();
    await expect(page.getByRole('button', { name: 'Lưu cập nhật nháp' })).toBeEnabled();

    releasePendingPatch();
    await expect(page.locator('#tpl-field-name')).toHaveValue('Template Beta Riêng');
    expect(tracker.requests.some((r) => r.headers['x-workspace-id'] === WORKSPACE_B_ID)).toBe(true);
  },
);

test(
  'PR7 regression (lost-create recovery pagination): loads next pages only via explicit button, dedupes UUIDs, blocks implicit submit/Enter, handles errors/cycles/scope switch, and keeps explicit create separate',
  /** Hồi quy PR7 lost-create recovery nhiều trang: phân trang theo cursor do người dùng bấm, chặn Enter/submit ngầm, dedupe UUID, xử lý lỗi/cycle/đổi scope và tách biệt CTA tạo mới chủ động. */
  async ({ page }) => {
    const WORKSPACE_B_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaab';
    const TEMPLATE_3_ID = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb3';
    const tracker = await installG1MockApi(page);

    let postCalls = 0;
    let page2Mode = 'fail_once_then_match';
    let page2Attempt = 0;
    let releaseHeldPage2;
    const heldPage2Gate = new Promise((resolve) => {
      releaseHeldPage2 = resolve;
    });

    await page.route('**/api/v1/workspaces**',
      /** Mở thêm workspace Lab Beta cho kiểm thử đổi scope khi page 2 đang chờ. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        if (url.pathname === '/api/v1/workspaces' && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              items: [
                { id: WORKSPACE_ID, name: 'Lab Alpha', status: 'ACTIVE', role: 'ADMIN', revision: 1 },
                { id: WORKSPACE_B_ID, name: 'Lab Beta', status: 'ACTIVE', role: 'ADMIN', revision: 1 },
              ],
              nextCursor: null,
            }),
          });
          return;
        }
        if (url.pathname === `/api/v1/workspaces/${WORKSPACE_B_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              id: WORKSPACE_B_ID,
              name: 'Lab Beta',
              status: 'ACTIVE',
              membershipStatus: 'ACTIVE',
              role: 'ADMIN',
              revision: 1,
            }),
          });
          return;
        }
        if (url.pathname === `/api/v1/workspaces/${WORKSPACE_B_ID}/members` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [], nextCursor: null }),
          });
          return;
        }
        await route.fallback();
      },
    );

    const committedDraft2 = {
      id: TEMPLATE_2_ID,
      workspaceId: WORKSPACE_ID,
      name: 'Quạt Lab Chuẩn',
      model: 'FAN_LAB_V1',
      status: 'DRAFT',
      schemaVersion: 1,
      revision: 1,
      latestPublishedVersionId: null,
      streams: [],
      commands: [],
      createdAt: '2026-11-27T05:00:00Z',
      updatedAt: '2026-11-27T05:00:00Z',
    };
    const existingDraft1 = {
      id: TEMPLATE_ID,
      workspaceId: WORKSPACE_ID,
      name: 'Quạt Lab Chuẩn',
      model: 'FAN_LAB_V1',
      status: 'DRAFT',
      schemaVersion: 1,
      revision: 1,
      latestPublishedVersionId: null,
      streams: [BASE_STREAM],
      commands: [BASE_COMMAND],
      createdAt: '2026-11-26T00:00:00Z',
      updatedAt: '2026-11-26T01:00:00Z',
    };
    const committedDraft3 = {
      ...committedDraft2,
      id: TEMPLATE_3_ID,
      name: 'Bản nháp mới khác',
      model: 'FAN_LAB_V2',
    };

    const draftListQueries = [];
    const capturedPatches = [];
    await page.route('**/api/v1/templates**',
      /** Mô phỏng POST mất ACK, danh sách DRAFT phân trang cursor (page 1/2/cycle/empty) và PATCH cho draft trang 2. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        const wsId = req.headers()['x-workspace-id'];
        if (wsId === WORKSPACE_B_ID && url.pathname === '/api/v1/templates' && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [], nextCursor: null }),
          });
          return;
        }
        if (url.pathname === '/api/v1/templates' && req.method() === 'POST') {
          postCalls += 1;
          if (postCalls === 1) {
            await route.abort('connectionreset');
            return;
          }
          await route.fulfill({
            status: 201,
            headers: { 'content-type': 'application/json', etag: '"1"' },
            body: JSON.stringify(committedDraft3),
          });
          return;
        }
        if (url.pathname === '/api/v1/templates' && req.method() === 'GET') {
          const status = url.searchParams.get('status');
          const cursor = url.searchParams.get('cursor');
          if (status === 'DRAFT') {
            draftListQueries.push({ status, cursor });
            if (!cursor) {
              await route.fulfill({
                status: 200,
                headers: { 'content-type': 'application/json' },
                body: JSON.stringify({
                  items: page2Mode === 'exhausted_empty' ? [] : [existingDraft1],
                  nextCursor: page2Mode === 'exhausted_empty' ? null : 'draft-p2',
                }),
              });
              return;
            }
            if (cursor === 'draft-p2') {
              page2Attempt += 1;
              if (page2Mode === 'fail_once_then_match' && page2Attempt === 1) {
                await route.fulfill({ status: 503, body: '{}' });
                return;
              }
              if (page2Mode === 'cursor_cycle') {
                await route.fulfill({
                  status: 200,
                  headers: { 'content-type': 'application/json' },
                  body: JSON.stringify({ items: [existingDraft1], nextCursor: 'draft-p2' }),
                });
                return;
              }
              if (page2Mode === 'hold_for_switch') {
                await heldPage2Gate;
              }
              await route.fulfill({
                status: 200,
                headers: { 'content-type': 'application/json' },
                // Trả trùng TEMPLATE_ID từ trang 1 cùng với TEMPLATE_2_ID mới ở trang 2 để kiểm tra dedupe.
                body: JSON.stringify({ items: [existingDraft1, committedDraft2], nextCursor: null }),
              });
              return;
            }
          }
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [existingDraft1], nextCursor: null }),
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_2_ID}` && req.method() === 'PATCH') {
          const body = req.postDataJSON();
          capturedPatches.push({ path: url.pathname, headers: req.headers(), body });
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: '"2"' },
            body: JSON.stringify({
              ...committedDraft2,
              name: body.name ?? committedDraft2.name,
              revision: 2,
              updatedAt: '2026-11-27T05:10:00Z',
            }),
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_2_ID}/versions` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [], nextCursor: null }),
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();

    await page.getByRole('button', { name: 'Tạo template' }).click();
    await page.locator('#tpl-field-name').fill('Quạt Lab Chuẩn');
    await page.locator('#tpl-field-model').fill('FAN_LAB_V1');
    await page.getByRole('button', { name: 'Tạo bản nháp' }).click();

    const unknownAlert = page.getByRole('alert');
    await expect(unknownAlert).toContainText('Chưa nhận được xác nhận sau khi tạo template');
    await expect(unknownAlert.locator('li')).toHaveCount(1);
    await expect(unknownAlert.locator('li')).toContainText(TEMPLATE_ID);

    // Không tự GET trang 2, không tự POST lại; Enter hoặc nút submit thường bị chặn trong UNKNOWN.
    expect(draftListQueries).toEqual([{ status: 'DRAFT', cursor: null }]);
    expect(postCalls).toBe(1);
    await page.locator('#tpl-field-name').press('Enter');
    await expect(page.getByRole('button', { name: 'Tạo bản nháp', exact: true })).toBeDisabled();
    expect(postCalls).toBe(1);

    // Lỗi ở trang 2 giữ nguyên kết quả trang 1 và cung cấp nút thử tải lại GET (không phải POST).
    await page.getByRole('button', { name: 'Tải thêm bản nháp' }).click();
    await expect(unknownAlert.locator('li')).toHaveCount(1);
    await expect(unknownAlert).toContainText('Không thể tải thêm bản nháp');
    expect(postCalls).toBe(1);

    await page.getByRole('button', { name: 'Thử tải lại danh sách bản nháp' }).click();
    await expect(unknownAlert.locator('li')).toHaveCount(2);
    await expect(unknownAlert.locator('li').filter({ hasText: TEMPLATE_2_ID })).toHaveCount(1);
    expect(draftListQueries).toEqual([
      { status: 'DRAFT', cursor: null },
      { status: 'DRAFT', cursor: 'draft-p2' },
      { status: 'DRAFT', cursor: 'draft-p2' },
    ]);
    expect(postCalls).toBe(1);

    // Chọn đúng UUID trang 2 để mở editor và PATCH thành công với If-Match "1".
    await unknownAlert.locator('li').filter({ hasText: TEMPLATE_2_ID }).getByRole('button', { name: 'Mở bản nháp này' }).click();
    await expect(page.locator('#tpl-field-name')).toHaveValue('Quạt Lab Chuẩn');
    await page.locator('#tpl-field-name').fill('Quạt Lab Trang 2 Đã Sửa');
    await page.getByRole('button', { name: 'Lưu cập nhật nháp' }).click();
    await expect(page.getByRole('status').filter({ hasText: 'Đã lưu bản nháp trên máy chủ.' })).toContainText('Revision #2');
    const patchReq = capturedPatches.find((r) => r.path === `/api/v1/templates/${TEMPLATE_2_ID}`);
    expect(patchReq?.headers['if-match']).toBe('"1"');
    expect(postCalls).toBe(1);

    // Kiểm tra cursor lặp dừng an toàn + exhausted pages giữ UNKNOWN + CTA tạo mới chỉ gửi 1 POST.
    await page.getByRole('button', { name: 'Quay lại danh sách' }).click();
    await page.getByRole('button', { name: 'Tạo template' }).click();
    postCalls = 0;
    page2Mode = 'cursor_cycle';
    await page.locator('#tpl-field-name').fill('Bản nháp kiểm tra cycle');
    await page.locator('#tpl-field-model').fill('FAN_LAB_V2');
    await page.getByRole('button', { name: 'Tạo bản nháp' }).click();
    await expect(unknownAlert).toBeVisible();
    await page.getByRole('button', { name: 'Tải thêm bản nháp' }).click();
    await expect(unknownAlert).toContainText('con trỏ lặp');
    expect(postCalls).toBe(1);

    // Bấm CTA "Chủ động tạo bản nháp mới khác" gửi đúng 1 POST mới (không publish).
    await page.getByRole('button', { name: 'Chủ động tạo bản nháp mới khác' }).click();
    await expect(page.getByRole('status').filter({ hasText: 'Đã lưu bản nháp trên máy chủ.' })).toContainText(TEMPLATE_3_ID);
    expect(postCalls).toBe(2);
    expect(tracker.requests.filter((r) => r.path.endsWith('/publish'))).toHaveLength(0);

    // Hết trang với 0 ứng viên vẫn giữ UNKNOWN và thông báo thận trọng (không suy workspace trống hoàn toàn).
    await page.getByRole('button', { name: 'Quay lại danh sách' }).click();
    await page.getByRole('button', { name: 'Tạo template' }).click();
    postCalls = 0;
    page2Mode = 'exhausted_empty';
    await page.locator('#tpl-field-name').fill('Bản nháp hết trang rỗng');
    await page.locator('#tpl-field-model').fill('FAN_LAB_V2');
    await page.getByRole('button', { name: 'Tạo bản nháp' }).click();
    await expect(unknownAlert).toContainText('Chưa nhận được xác nhận sau khi tạo template');
    await expect(unknownAlert).toContainText('Chưa thấy bản nháp ứng viên nào trong các kết quả đã tải');
    await expect(unknownAlert).not.toContainText('không có draft trong workspace');
    expect(postCalls).toBe(1);

    // Đổi workspace trong khi page 2 đang giữ -> bỏ qua completion trang 2, không rò vào workspace B.
    await page.getByRole('button', { name: 'Quay lại danh sách' }).click();
    await page.getByRole('button', { name: 'Tạo template' }).click();
    postCalls = 0;
    page2Mode = 'hold_for_switch';
    await page.locator('#tpl-field-name').fill('Bản nháp giữ trang 2');
    await page.locator('#tpl-field-model').fill('FAN_LAB_V2');
    await page.getByRole('button', { name: 'Tạo bản nháp' }).click();
    await page.getByRole('button', { name: 'Tải thêm bản nháp' }).click();
    await page.getByRole('button', { name: 'Chuyển workspace' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Beta/i }).click();
    releaseHeldPage2();
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();
    await expect(page.getByText('Workspace này chưa có template nào')).toBeVisible();
    await expect(page.getByRole('alert')).toHaveCount(0);
  },
);

test(
  'PR7 regression (interrupted 201 body after headers): classifies mid-stream body loss as UNKNOWN for template create and device register without POST retry, and fences device lookup on workspace switch',
  /** Hồi quy PR7 mất body sau header 201: dùng ReadableStream lỗi sau header 201 cho cả create template và register device, xác minh UNKNOWN + single GET scoped + không POST lại + không rò PENDING khi đổi workspace. */
  async ({ page }) => {
    const WORKSPACE_B_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaab';
    // Shim fetch chỉ dùng trong test để làm gãy ReadableStream sau khi browser đã nhận response header 201.
    await page.addInitScript(() => {
      const origFetch = window.fetch.bind(window);
      window.fetch = async (input, init) => {
        const res = await origFetch(input, init);
        if (res.headers.get('x-test-interrupt-body') === 'stream-reset') {
          const brokenStream = new ReadableStream({
            start(controller) {
              controller.enqueue(new TextEncoder().encode('{"id":"00000000'));
              controller.error(new TypeError('synthetic stream reset after 201 headers'));
            },
          });
          return new Response(brokenStream, {
            status: res.status,
            statusText: res.statusText,
            headers: res.headers,
          });
        }
        return res;
      };
    });

    const tracker = await installG1MockApi(page, {
      initialStatus: 'PUBLISHED',
      initialLatestPublishedVersionId: VERSION_V1_ID,
    });

    let templatePostCalls = 0;
    let templateDraftGetCalls = 0;
    let devicePostCalls = 0;
    const deviceLookupCalls = [];
    let holdDeviceLookup = false;
    let releaseDeviceLookup;
    const deviceLookupGate = new Promise((resolve) => {
      releaseDeviceLookup = resolve;
    });

    const committedTemplate2 = {
      id: TEMPLATE_2_ID,
      workspaceId: WORKSPACE_ID,
      name: 'Quạt Lab Mất Body 201',
      model: 'FAN_LAB_V1',
      status: 'DRAFT',
      schemaVersion: 1,
      revision: 1,
      latestPublishedVersionId: null,
      streams: [],
      commands: [],
      createdAt: '2026-11-27T05:00:00Z',
      updatedAt: '2026-11-27T05:00:00Z',
    };
    let committedDevice = null;

    await page.route('**/api/v1/workspaces**',
      /** Mở thêm workspace Lab Beta để kiểm chứng đổi scope khi lookup device recovery đang treo. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        if (url.pathname === '/api/v1/workspaces' && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              items: [
                { id: WORKSPACE_ID, name: 'Lab Alpha', status: 'ACTIVE', role: 'ADMIN', revision: 1 },
                { id: WORKSPACE_B_ID, name: 'Lab Beta', status: 'ACTIVE', role: 'ADMIN', revision: 1 },
              ],
              nextCursor: null,
            }),
          });
          return;
        }
        if (url.pathname === `/api/v1/workspaces/${WORKSPACE_B_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              id: WORKSPACE_B_ID,
              name: 'Lab Beta',
              status: 'ACTIVE',
              membershipStatus: 'ACTIVE',
              role: 'ADMIN',
              revision: 1,
            }),
          });
          return;
        }
        if (url.pathname === `/api/v1/workspaces/${WORKSPACE_B_ID}/members` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [], nextCursor: null }),
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.route('**/api/v1/templates**',
      /** Mô phỏng POST /templates trả header 201 nhưng stream body bị reset ngay sau header, và GET DRAFT scoped theo workspace. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        const wsId = req.headers()['x-workspace-id'];
        if (wsId === WORKSPACE_B_ID && url.pathname === '/api/v1/templates' && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [], nextCursor: null }),
          });
          return;
        }
        if (url.pathname === '/api/v1/templates' && req.method() === 'POST') {
          templatePostCalls += 1;
          await route.fulfill({
            status: 201,
            headers: {
              'content-type': 'application/json',
              'x-test-interrupt-body': 'stream-reset',
            },
            body: JSON.stringify(committedTemplate2),
          });
          return;
        }
        if (url.pathname === '/api/v1/templates' && req.method() === 'GET' && url.searchParams.get('status') === 'DRAFT') {
          templateDraftGetCalls += 1;
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [committedTemplate2], nextCursor: null }),
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_2_ID}` && req.method() === 'PATCH') {
          const patchBody = req.postDataJSON();
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: '"2"' },
            body: JSON.stringify({
              ...committedTemplate2,
              name: patchBody.name ?? committedTemplate2.name,
              revision: 2,
              updatedAt: '2026-11-27T05:10:00Z',
            }),
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.route('**/api/v1/devices**',
      /** Mô phỏng POST /devices mất body sau header 201 và exact serial recovery GET theo workspace. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        const wsId = req.headers()['x-workspace-id'];
        if (url.pathname === '/api/v1/devices' && req.method() === 'POST') {
          devicePostCalls += 1;
          const body = req.postDataJSON();
          committedDevice = makeDevice(body.serial, body.name, body.model, body.templateVersionId, body.ownerId);
          await route.fulfill({
            status: 201,
            headers: {
              'content-type': 'application/json',
              'x-test-interrupt-body': 'stream-reset',
            },
            body: JSON.stringify({
              ...committedDevice,
              nextStep: { type: 'SELECT_SETUP_METHOD', methods: ['USB', 'QR_BLE'] },
            }),
          });
          return;
        }
        if (url.pathname === '/api/v1/devices' && req.method() === 'GET') {
          const serial = url.searchParams.get('serial');
          if (serial !== 'runtime-availability-probe') {
            deviceLookupCalls.push({ wsId, serial });
            if (holdDeviceLookup) {
              await deviceLookupGate;
              await route.fulfill({ status: 503, body: '{}' });
              return;
            }
          }
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({
              items: committedDevice && serial === committedDevice.serial && wsId === WORKSPACE_ID
                ? [committedDevice]
                : [],
              nextCursor: null,
            }),
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();

    // 1. Template create mất body sau 201 -> UNKNOWN + đúng 1 scoped DRAFT GET, chặn Enter/POST lại, giữ form và mở được candidate.
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();
    await page.getByRole('button', { name: 'Tạo template' }).click();
    await page.locator('#tpl-field-name').fill('Quạt Lab Mất Body 201');
    await page.locator('#tpl-field-model').fill('FAN_LAB_V1');
    await page.getByRole('button', { name: 'Tạo bản nháp' }).click();

    const tplUnknownAlert = page.getByRole('alert');
    await expect(tplUnknownAlert).toContainText('Chưa nhận được xác nhận sau khi tạo template');
    await expect(tplUnknownAlert.locator('li')).toHaveCount(1);
    await expect(tplUnknownAlert.locator('li')).toContainText(TEMPLATE_2_ID);
    expect(templatePostCalls).toBe(1);
    expect(templateDraftGetCalls).toBe(1);

    await page.locator('#tpl-field-name').press('Enter');
    await expect(page.locator('#tpl-field-name')).toHaveValue('Quạt Lab Mất Body 201');
    expect(templatePostCalls).toBe(1);

    await tplUnknownAlert.locator('li').filter({ hasText: TEMPLATE_2_ID }).getByRole('button', { name: 'Mở bản nháp này' }).click();
    await expect(page.locator('#tpl-field-name')).toHaveValue('Quạt Lab Mất Body 201');
    await page.locator('#tpl-field-name').fill('Quạt Lab Mất Body 201 (Đã sửa)');
    await page.getByRole('button', { name: 'Lưu cập nhật nháp' }).click();
    await expect(page.getByRole('status').filter({ hasText: 'Đã lưu bản nháp trên máy chủ.' })).toContainText('Revision #2');
    expect(templatePostCalls).toBe(1);

    // 2. Device register mất body sau 201 -> đúng 1 POST, 1 exact serial GET cùng workspace, không provisioning.
    await page.getByRole('button', { name: 'Thiết bị & USB (WB-04)' }).click();
    await page.locator('#dev-field-serial').fill('synthetic-lost-body-01');
    await page.locator('#dev-field-name').fill('Thiết bị mất body 201');
    await page.locator('#dev-field-version').selectOption(VERSION_V1_ID);
    await page.locator('#dev-field-owner').selectOption(OWNER_ID);
    await page.getByRole('button', { name: 'Đăng ký thiết bị' }).click();

    await expect(page.getByRole('alert')).toContainText('đã đối soát bằng exact serial trong workspace hiện tại');
    await expect(page.getByRole('alert')).toContainText('synthetic-lost-body-01');
    expect(devicePostCalls).toBe(1);
    expect(deviceLookupCalls).toEqual([{ wsId: WORKSPACE_ID, serial: 'synthetic-lost-body-01' }]);
    expect(tracker.requests.filter((r) => r.path.endsWith('/credentials') || r.path.endsWith('/claim-credential'))).toHaveLength(0);

    // 3. Đổi workspace khi recovery lookup của body interruption đang treo -> không dựng PENDING cho workspace mới.
    holdDeviceLookup = true;
    await page.locator('#dev-field-serial').fill('synthetic-lost-body-02');
    await page.locator('#dev-field-name').fill('Thiết bị race scope');
    await page.getByRole('button', { name: 'Đăng ký thiết bị' }).click();
    await expect.poll(() => deviceLookupCalls.length).toBe(2);

    await page.getByRole('button', { name: 'Chuyển workspace' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Beta/i }).click();
    await page.getByRole('button', { name: 'Thiết bị & USB (WB-04)' }).click();
    releaseDeviceLookup();
    await expect(page.getByRole('heading', { name: /Đăng ký thiết bị mới/i })).toBeVisible();
    await expect(page.getByRole('alert')).toHaveCount(0);
  },
);

test(
  'PR7 regression (out-of-order version detail reads): keeps latest user intent across out-of-order responses, stale error/finally, off-page preferred ID, pagination, identity mismatch, and root/workspace switch',
  /** Hồi quy PR7 race đọc chi tiết version: latest intent giữ đúng requested/confirmed/diff/Clone UUID khi v1 trả sau v2 hoặc lỗi v1 đến khi v2 pending, tách spinner list/detail, phân trang và fail-closed khi sai UUID/family hoặc đổi root/workspace. */
  async ({ page }) => {
    const WORKSPACE_B_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaab';
    const TEMPLATE_B_ID = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbc';
    const VERSION_V2_ID = 'cccccccc-cccc-4ccc-8ccc-ccccccccccc2';
    const VERSION_V3_ID = 'cccccccc-cccc-4ccc-8ccc-ccccccccccc3';
    const WRONG_FAMILY_ID = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb99';

    await installG1MockApi(page, {
      initialStatus: 'PUBLISHED',
      initialLatestPublishedVersionId: VERSION_V1_ID,
    });

    const versionV1 = makeVersionV1('2026-11-26T02:00:00Z', 1);
    const versionV2 = {
      ...versionV1,
      id: VERSION_V2_ID,
      version: 2,
      name: 'Quạt Lab V2 Mới',
      streams: [{ ...BASE_STREAM, default: 55 }],
      sourceRevision: 2,
      publishedAt: '2026-11-26T03:00:00Z',
    };
    const versionV3 = {
      ...versionV1,
      id: VERSION_V3_ID,
      version: 3,
      name: 'Quạt Lab V3 Trang 1',
      streams: [{ ...BASE_STREAM, default: 75 }],
      sourceRevision: 3,
      publishedAt: '2026-11-26T04:00:00Z',
    };

    const templateRoot1 = {
      id: TEMPLATE_ID,
      workspaceId: WORKSPACE_ID,
      name: 'Quạt Lab Chuẩn',
      model: 'FAN_LAB_V1',
      status: 'PUBLISHED',
      schemaVersion: 1,
      revision: 4,
      latestPublishedVersionId: VERSION_V1_ID,
      streams: [BASE_STREAM],
      commands: [BASE_COMMAND],
      createdAt: '2026-11-26T00:00:00Z',
      updatedAt: '2026-11-26T04:00:00Z',
    };
    const templateRoot2 = {
      ...templateRoot1,
      id: TEMPLATE_2_ID,
      name: 'Cảm biến Nhiệt Ẩm T2',
      model: 'TEMP_LAB_V2',
      status: 'DRAFT',
      revision: 1,
      latestPublishedVersionId: null,
    };
    const templateBeta = {
      ...templateRoot1,
      id: TEMPLATE_B_ID,
      workspaceId: WORKSPACE_B_ID,
      name: 'Template Lab Beta',
      model: 'BETA_LAB_V1',
      status: 'DRAFT',
      revision: 1,
      latestPublishedVersionId: null,
    };

    let releaseV1Detail = null;
    let holdV1Detail = false;
    let v1DetailMode = 'ok';
    let v1DetailGate = Promise.resolve();
    let releaseV2Detail = null;
    let holdV2Detail = false;
    let v2DetailMode = 'ok';
    let v2DetailGate = Promise.resolve();
    let listVersionsMode = 'normal_two';
    let cloneMode = 'conflict_409_then_ok';
    let cloneCalls = 0;
    const capturedCloneBodies = [];

    /** Tạo barrier điều khiển thứ tự trả lời GET detail của một phiên bản bất biến. */
    function armV1Gate(mode = 'ok') {
      holdV1Detail = true;
      v1DetailMode = mode;
      v1DetailGate = new Promise((resolve) => {
        releaseV1Detail = resolve;
      });
    }

    /** Tạo barrier điều khiển thứ tự trả lời GET detail cho phiên bản V2. */
    function armV2Gate(mode = 'ok') {
      holdV2Detail = true;
      v2DetailMode = mode;
      v2DetailGate = new Promise((resolve) => {
        releaseV2Detail = resolve;
      });
    }

    await page.route('**/api/v1/workspaces**',
      /** Hỗ trợ hai workspace Lab Alpha và Lab Beta để kiểm chứng race đổi workspace khi GET detail đang chờ. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        if (url.pathname === '/api/v1/workspaces' && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              items: [
                { id: WORKSPACE_ID, name: 'Lab Alpha', status: 'ACTIVE', role: 'ADMIN', revision: 1 },
                { id: WORKSPACE_B_ID, name: 'Lab Beta', status: 'ACTIVE', role: 'ADMIN', revision: 1 },
              ],
              nextCursor: null,
            }),
          });
          return;
        }
        if (url.pathname === `/api/v1/workspaces/${WORKSPACE_B_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              id: WORKSPACE_B_ID,
              name: 'Lab Beta',
              status: 'ACTIVE',
              membershipStatus: 'ACTIVE',
              role: 'ADMIN',
              revision: 1,
            }),
          });
          return;
        }
        if (url.pathname === `/api/v1/workspaces/${WORKSPACE_B_ID}/members` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [], nextCursor: null }),
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.route('**/api/v1/templates**',
      /** Điều phối các ca race GET version list/detail, mismatch family/UUID, off-page preferred ID và clone. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        const wsId = req.headers()['x-workspace-id'];

        if (wsId === WORKSPACE_B_ID && url.pathname === '/api/v1/templates' && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [templateBeta], nextCursor: null }),
          });
          return;
        }
        if (wsId === WORKSPACE_B_ID && url.pathname === `/api/v1/templates/${TEMPLATE_B_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: '"1"' },
            body: JSON.stringify(templateBeta),
          });
          return;
        }
        if (wsId === WORKSPACE_B_ID && url.pathname === `/api/v1/templates/${TEMPLATE_B_ID}/versions` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [], nextCursor: null }),
          });
          return;
        }

        if (url.pathname === '/api/v1/templates' && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [templateRoot1, templateRoot2], nextCursor: null }),
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: '"4"' },
            body: JSON.stringify(templateRoot1),
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_2_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: '"1"' },
            body: JSON.stringify(templateRoot2),
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_2_ID}/versions` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [], nextCursor: null }),
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}/versions` && req.method() === 'GET') {
          const cursor = url.searchParams.get('cursor');
          if (listVersionsMode === 'wrong_family_on_load_more') {
            if (!cursor) {
              await route.fulfill({
                status: 200,
                headers: { 'content-type': 'application/json' },
                body: JSON.stringify({ items: [versionV3, versionV2], nextCursor: 'ver-p2' }),
              });
              return;
            }
            if (cursor === 'ver-p2') {
              await route.fulfill({
                status: 200,
                headers: { 'content-type': 'application/json' },
                body: JSON.stringify({
                  items: [{ ...versionV1, templateId: WRONG_FAMILY_ID }],
                  nextCursor: null,
                }),
              });
              return;
            }
          }
          if (listVersionsMode === 'offpage_preferred') {
            if (!cursor) {
              await route.fulfill({
                status: 200,
                headers: { 'content-type': 'application/json' },
                body: JSON.stringify({ items: [versionV3, versionV2], nextCursor: 'ver-p2' }),
              });
              return;
            }
            if (cursor === 'ver-p2') {
              await route.fulfill({
                status: 200,
                headers: { 'content-type': 'application/json' },
                body: JSON.stringify({ items: [versionV1], nextCursor: null }),
              });
              return;
            }
          }
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [versionV1, versionV2], nextCursor: null }),
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}/versions/${VERSION_V1_ID}` && req.method() === 'GET') {
          if (holdV1Detail) {
            await v1DetailGate;
          }
          if (v1DetailMode === 'error_500') {
            await route.fulfill({ status: 500, body: '{}' });
            return;
          }
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify(versionV1),
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}/versions/${VERSION_V2_ID}` && req.method() === 'GET') {
          if (holdV2Detail) {
            await v2DetailGate;
          }
          if (v2DetailMode === 'wrong_identity') {
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ ...versionV2, templateId: WRONG_FAMILY_ID }),
            });
            return;
          }
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify(versionV2),
          });
          return;
        }
        if (url.pathname === `/api/v1/templates/${TEMPLATE_ID}/draft` && req.method() === 'POST') {
          cloneCalls += 1;
          capturedCloneBodies.push({ headers: req.headers(), body: req.postDataJSON() });
          if (cloneMode === 'conflict_409_then_ok' && cloneCalls === 1) {
            await route.fulfill({
              status: 409,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({
                error: {
                  code: 'DRAFT_EXISTS',
                  message: 'Draft already exists.',
                  details: {},
                  correlationId: 'corr-clone-409',
                },
              }),
            });
            return;
          }
          await route.fulfill({
            status: 201,
            headers: { 'content-type': 'application/json', etag: '"5"' },
            body: JSON.stringify({
              ...templateRoot1,
              status: 'DRAFT',
              revision: 5,
              streams: versionV2.streams,
              updatedAt: '2026-11-26T05:00:00Z',
            }),
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();

    // 1. Default v1 bị giữ bởi barrier -> user chọn v2 -> v2 trả trước -> v1 trả muộn: giữ nguyên requested/confirmed v2, diff & Clone v2.
    armV1Gate('ok');
    await page.locator(`button[data-template-id="${TEMPLATE_ID}"]`).click();
    const versionSelect = page.locator('#tpl-version-select');
    await expect(versionSelect).toHaveValue(VERSION_V1_ID);
    await expect(versionSelect).toBeEnabled();
    await expect(page.getByRole('status').filter({ hasText: `Đang tải chi tiết phiên bản ${VERSION_V1_ID}` })).toBeVisible();
    await expect(page.getByRole('button', { name: /Mở bản nháp mới từ/ })).toHaveCount(0);

    await versionSelect.selectOption(VERSION_V2_ID);
    await expect(versionSelect).toHaveValue(VERSION_V2_ID);
    const detailBox = page.locator('.tpl-version-detail');
    await expect(detailBox).toContainText(`UUID pin: ${VERSION_V2_ID}`);
    await expect(detailBox).toContainText('default=55');
    await expect(page.getByRole('button', { name: 'Mở bản nháp mới từ v2' })).toBeVisible();

    // Thả v1 về muộn -> tuyệt đối không overwrite v2, không đổi select/detail/diff/clone.
    holdV1Detail = false;
    releaseV1Detail?.();
    await expect(versionSelect).toHaveValue(VERSION_V2_ID);
    await expect(detailBox).toContainText(`UUID pin: ${VERSION_V2_ID}`);
    await expect(detailBox).toContainText('default=55');
    await expect(page.getByRole('button', { name: 'Mở bản nháp mới từ v2' })).toBeVisible();
    await expect(page.getByRole('status').filter({ hasText: 'Đang tải chi tiết phiên bản' })).toHaveCount(0);

    // 2. Explicit v1 -> v2 với stale v1 lỗi 500 + finally khi v2 đang chờ: không lộ stale error, không tắt spinner v2, không mở clone cũ.
    armV1Gate('error_500');
    armV2Gate('ok');
    await versionSelect.selectOption(VERSION_V1_ID);
    await expect(versionSelect).toHaveValue(VERSION_V1_ID);
    await versionSelect.selectOption(VERSION_V2_ID);
    await expect(versionSelect).toHaveValue(VERSION_V2_ID);
    const v2LoadingStatus = page.getByRole('status').filter({ hasText: `Đang tải chi tiết phiên bản ${VERSION_V2_ID}` });
    await expect(v2LoadingStatus).toBeVisible();
    await expect(page.getByRole('button', { name: /Mở bản nháp mới từ/ })).toHaveCount(0);

    holdV1Detail = false;
    releaseV1Detail?.();
    await expect(v2LoadingStatus).toBeVisible();
    await expect(page.getByRole('alert')).toHaveCount(0);
    await expect(page.getByRole('button', { name: /Mở bản nháp mới từ/ })).toHaveCount(0);

    holdV2Detail = false;
    releaseV2Detail?.();
    await expect(v2LoadingStatus).toHaveCount(0);
    await expect(detailBox).toContainText(`UUID pin: ${VERSION_V2_ID}`);
    await expect(page.getByRole('button', { name: 'Mở bản nháp mới từ v2' })).toBeVisible();

    // 3. Clone 409 DRAFT_EXISTS giữ panel an toàn, sau đó clone thành công gửi đúng exact sourceVersionId v2 + If-Match.
    await page.getByRole('button', { name: 'Mở bản nháp mới từ v2' }).click();
    await expect(page.getByRole('alert')).toContainText('409 DRAFT_EXISTS');
    await page.getByRole('button', { name: 'Mở bản nháp mới từ v2' }).click();
    await expect(page.getByText('Công bố bản nháp hiện hành (Revision #5)')).toBeVisible();
    expect(capturedCloneBodies[1]?.headers['if-match']).toBe('"4"');
    expect(capturedCloneBodies[1]?.body).toEqual({ sourceVersionId: VERSION_V2_ID });

    // 4. Đổi root cùng workspace khi GET detail đang treo -> payload root cũ không rò vào root mới.
    await page.getByRole('button', { name: 'Quay lại danh sách' }).click();
    v1DetailMode = 'ok';
    armV1Gate('ok');
    await page.locator(`button[data-template-id="${TEMPLATE_ID}"]`).click();
    await expect(page.getByRole('status').filter({ hasText: `Đang tải chi tiết phiên bản ${VERSION_V1_ID}` })).toBeVisible();
    await page.getByRole('button', { name: 'Quay lại danh sách' }).click();
    await page.locator(`button[data-template-id="${TEMPLATE_2_ID}"]`).click();
    holdV1Detail = false;
    releaseV1Detail?.();
    await expect(page.getByText('Template này chưa có snapshot nào được công bố.')).toBeVisible();
    await expect(page.locator('.tpl-version-detail')).toHaveCount(0);

    // 5. Off-page preferred ID + pagination fail-closed khi sai family + pagination ghép đúng root + wrong response family fail-closed.
    await page.getByRole('button', { name: 'Quay lại danh sách' }).click();
    listVersionsMode = 'wrong_family_on_load_more';
    await page.locator(`button[data-template-id="${TEMPLATE_ID}"]`).click();
    await expect(versionSelect).toHaveValue(VERSION_V1_ID);
    await expect(detailBox).toContainText(`UUID pin: ${VERSION_V1_ID}`);
    await page.getByRole('button', { name: 'Tải thêm phiên bản cũ hơn' }).click();
    await expect(page.getByRole('alert')).toContainText('không khớp workspace hoặc template hiện tại');
    await expect(versionSelect.locator(`option[value="${VERSION_V1_ID}"]`)).toHaveCount(1);

    await page.getByRole('button', { name: 'Quay lại danh sách' }).click();
    listVersionsMode = 'offpage_preferred';
    await page.locator(`button[data-template-id="${TEMPLATE_ID}"]`).click();
    await expect(versionSelect).toHaveValue(VERSION_V1_ID);
    await expect(detailBox).toContainText(`UUID pin: ${VERSION_V1_ID}`);

    // Bấm Tải thêm phiên bản cũ hơn -> ghép thêm V1 vào list mà không nhân đôi option và giữ nguyên selection.
    await page.getByRole('button', { name: 'Tải thêm phiên bản cũ hơn' }).click();
    await expect(versionSelect.locator(`option[value="${VERSION_V1_ID}"]`)).toHaveCount(1);
    await expect(versionSelect).toHaveValue(VERSION_V1_ID);

    // Wrong templateId trên GET detail -> fail closed, không render detail/clone giả.
    v2DetailMode = 'wrong_identity';
    await versionSelect.selectOption(VERSION_V2_ID);
    await expect(page.getByRole('alert')).toContainText('không khớp đúng template hoặc phiên bản đã chọn');
    await expect(page.locator('.tpl-version-detail')).toHaveCount(0);
    await expect(page.getByRole('button', { name: /Mở bản nháp mới từ/ })).toHaveCount(0);

    // Đổi workspace khi GET detail đang treo -> Lab Beta sạch, không rò payload hay spinner của Lab Alpha.
    v1DetailMode = 'ok';
    armV1Gate('ok');
    await versionSelect.selectOption(VERSION_V1_ID);
    await expect(page.getByRole('status').filter({ hasText: `Đang tải chi tiết phiên bản ${VERSION_V1_ID}` })).toBeVisible();
    await page.getByRole('button', { name: 'Chuyển workspace' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Beta/i }).click();
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();
    await page.locator(`button[data-template-id="${TEMPLATE_B_ID}"]`).click();
    holdV1Detail = false;
    releaseV1Detail?.();
    await expect(page.getByText('Template này chưa có snapshot nào được công bố.')).toBeVisible();
    await expect(page.getByRole('alert')).toHaveCount(0);
    await expect(page.locator('.tpl-version-detail')).toHaveCount(0);
  },
);

test(
  'PR7 regression (main template list - duplicate clicks, dedupe, cursor chain, cycle stop, append error retry)',
  /** Hồi quy PR7 main template list: click đúp cùng tick chỉ gửi 1 GET cursor c1, giữ rows khi append lỗi và retry thủ công, khử trùng UUID, đi tiếp cursor c2 và dừng an toàn khi lặp cursor. */
  async ({ page }) => {
    const TPL_1 = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbb001';
    const TPL_2 = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbb002';
    const TPL_3 = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbb003';
    const TPL_4 = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbb004';

    /** Tạo TemplateDto hợp lệ thuộc workspace hiện hành cho bài kiểm phân trang danh sách chính. */
    function makeMainTpl(id, name, revision = 1) {
      return {
        id,
        workspaceId: WORKSPACE_ID,
        name,
        model: 'FAN_LAB_V1',
        status: 'DRAFT',
        schemaVersion: 1,
        revision,
        latestPublishedVersionId: null,
        streams: [BASE_STREAM],
        commands: [BASE_COMMAND],
        createdAt: '2026-11-26T00:00:00Z',
        updatedAt: '2026-11-26T01:00:00Z',
      };
    }

    await installG1MockApi(page);

    const mainListCursors = [];
    let c1Calls = 0;
    let c1Mode = 'fail_first';
    let releaseC1;
    let c1Gate = new Promise((resolve) => {
      releaseC1 = resolve;
    });

    await page.route('**/api/v1/templates**',
      /** Phục vụ main list (không có status/limit) qua các trang c1 -> c2 -> cycle c1 và phân biệt probe limit=1. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        if (url.pathname === '/api/v1/templates' && req.method() === 'GET') {
          if (url.searchParams.get('limit') === '1') {
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ items: [], nextCursor: null }),
            });
            return;
          }
          if (url.searchParams.get('status') === 'DRAFT') {
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ items: [], nextCursor: null }),
            });
            return;
          }
          const cursor = url.searchParams.get('cursor');
          mainListCursors.push(cursor);
          if (!cursor) {
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({
                items: [makeMainTpl(TPL_1, 'Mẫu chính 1'), makeMainTpl(TPL_2, 'Mẫu chính 2')],
                nextCursor: 'c1',
              }),
            });
            return;
          }
          if (cursor === 'c1') {
            c1Calls += 1;
            await c1Gate;
            if (c1Mode === 'fail_first' && c1Calls === 1) {
              await route.fulfill({ status: 503, body: '{}' });
              return;
            }
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              // Trả trùng TPL_2 ở ranh giới trang để kiểm tra khử trùng UUID.
              body: JSON.stringify({
                items: [makeMainTpl(TPL_2, 'Mẫu chính 2 (Trùng không hạ cấp)', 9), makeMainTpl(TPL_3, 'Mẫu chính 3')],
                nextCursor: 'c2',
              }),
            });
            return;
          }
          if (cursor === 'c2') {
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              // Trả nextCursor='c1' (đã tiêu thụ) để kiểm chứng dừng vòng lặp cursor.
              body: JSON.stringify({
                items: [makeMainTpl(TPL_4, 'Mẫu chính 4')],
                nextCursor: 'c1',
              }),
            });
            return;
          }
        }
        await route.fallback();
      },
    );

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();

    await expect(page.locator('.tpl-list-item')).toHaveCount(2);
    const loadMoreBtn = page.getByRole('button', { name: 'Tải thêm template' });
    await expect(loadMoreBtn).toBeVisible();

    // Đưa 2 click liên tiếp trong cùng tick JS trước khi React re-render -> chỉ được gửi đúng 1 GET cursor=c1.
    await loadMoreBtn.evaluate((el) => {
      el.focus();
      el.click();
      el.click();
    });
    await expect(page.getByRole('status').filter({ hasText: 'Đang tải thêm danh sách template' })).toBeVisible();
    await expect(page.getByRole('button', { name: 'Đang tải thêm template…' })).toBeDisabled();
    await expect(page.getByRole('button', { name: 'Tải lại danh sách' })).toBeEnabled();
    await expect(page.locator('.tpl-list-item')).toHaveCount(2);
    expect(mainListCursors.filter((c) => c !== null)).toEqual(['c1']);

    // Release lỗi 503 ở trang c1 -> giữ nguyên rows đã tải, hiện alert scoped và giữ cursor c1 cho lần retry thủ công.
    releaseC1();
    await expect(page.getByRole('alert')).toContainText('Không thể tải thêm template');
    await expect(page.locator('.tpl-list-item')).toHaveCount(2);
    await expect(loadMoreBtn).toBeEnabled();

    // Retry thủ công 1 lần -> nối thêm TPL_3 (không nhân đôi TPL_2) và cập nhật cursor sang c2.
    c1Mode = 'ok';
    c1Gate = Promise.resolve();
    await loadMoreBtn.click();
    await expect(page.getByRole('alert')).toHaveCount(0);
    await expect(page.locator('.tpl-list-item')).toHaveCount(3);
    await expect(page.getByText('Mẫu chính 2 (Trùng không hạ cấp)')).toHaveCount(0);
    await expect(page.getByText('Mẫu chính 3')).toBeVisible();
    expect(mainListCursors.filter((c) => c !== null)).toEqual(['c1', 'c1']);

    // Bấm tiếp với cursor c2 -> nhận TPL_4 và nextCursor='c1' (lặp) -> dừng Load More an toàn, không tự lặp GET.
    await loadMoreBtn.click();
    await expect(page.locator('.tpl-list-item')).toHaveCount(4);
    await expect(page.getByText('Mẫu chính 4')).toBeVisible();
    await expect(page.getByRole('alert')).toContainText('con trỏ lặp');
    await expect(page.getByRole('button', { name: /Tải thêm template/ })).toHaveCount(0);
    expect(mainListCursors.filter((c) => c !== null)).toEqual(['c1', 'c1', 'c2']);
  },
);

test(
  'PR7 regression (main template list - refresh supersede with AbortSignal-ignoring shim)',
  /** Hồi quy PR7 main template list: giữ append c1-stale bằng barrier và bỏ qua AbortSignal trong shim, bấm Tải lại danh sách -> stale append hoàn tất sau không trộn rows hay khôi phục cursor cũ. */
  async ({ page }) => {
    const TPL_OLD_1 = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbb101';
    const TPL_STALE_P2 = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbb102';
    const TPL_FRESH_1 = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbb201';
    const TPL_FRESH_2 = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbb202';

    /** Tạo TemplateDto hợp lệ cho bài kiểm refresh supersede. */
    function makeTpl(id, name) {
      return {
        id,
        workspaceId: WORKSPACE_ID,
        name,
        model: 'FAN_LAB_V1',
        status: 'DRAFT',
        schemaVersion: 1,
        revision: 1,
        latestPublishedVersionId: null,
        streams: [BASE_STREAM],
        commands: [BASE_COMMAND],
        createdAt: '2026-11-26T00:00:00Z',
        updatedAt: '2026-11-26T01:00:00Z',
      };
    }

    // Shim test-only scoped cho `cursor=c1-stale`: bỏ qua AbortSignal để chứng minh owner/epoch fence vẫn chặn stale response.
    await page.addInitScript(() => {
      const origFetch = window.fetch.bind(window);
      window.fetch = (input, init) => {
        const urlStr = typeof input === 'string' ? input : input instanceof Request ? input.url : String(input);
        if (urlStr.includes('/api/v1/templates') && urlStr.includes('cursor=c1-stale') && init) {
          const nextInit = { ...init };
          delete nextInit.signal;
          return origFetch(input, nextInit);
        }
        return origFetch(input, init);
      };
    });

    await installG1MockApi(page);

    let refreshed = false;
    const listCursors = [];
    let releaseStaleAppend;
    const staleAppendGate = new Promise((resolve) => {
      releaseStaleAppend = resolve;
    });

    await page.route('**/api/v1/templates**',
      /** Phục vụ trang đầu trước/sau refresh và giữ c1-stale sau refresh để kiểm chứng fence không dựa vào AbortSignal. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        if (url.pathname === '/api/v1/templates' && req.method() === 'GET') {
          if (url.searchParams.get('limit') === '1') {
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ items: [], nextCursor: null }),
            });
            return;
          }
          const cursor = url.searchParams.get('cursor');
          listCursors.push(cursor);
          if (!cursor) {
            if (!refreshed) {
              await route.fulfill({
                status: 200,
                headers: { 'content-type': 'application/json' },
                body: JSON.stringify({ items: [makeTpl(TPL_OLD_1, 'Bản cũ Trang 1')], nextCursor: 'c1-stale' }),
              });
              return;
            }
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ items: [makeTpl(TPL_FRESH_1, 'Bản mới Sau Refresh')], nextCursor: 'c2-fresh' }),
            });
            return;
          }
          if (cursor === 'c1-stale') {
            await staleAppendGate;
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ items: [makeTpl(TPL_STALE_P2, 'Dữ liệu cũ rò sau refresh')], nextCursor: 'c1-restored' }),
            });
            return;
          }
          if (cursor === 'c2-fresh') {
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ items: [makeTpl(TPL_FRESH_2, 'Bản mới Trang 2')], nextCursor: null }),
            });
            return;
          }
        }
        await route.fallback();
      },
    );

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();

    await expect(page.getByText('Bản cũ Trang 1')).toBeVisible();
    await page.getByRole('button', { name: 'Tải thêm template' }).click();
    await expect(page.getByRole('status').filter({ hasText: 'Đang tải thêm danh sách template' })).toBeVisible();

    // Bấm Tải lại danh sách trong khi c1-stale đang treo -> nạp trang đầu mới (c2-fresh).
    refreshed = true;
    await page.getByRole('button', { name: 'Tải lại danh sách' }).click();
    await expect(page.getByText('Bản mới Sau Refresh')).toBeVisible();
    await expect(page.getByText('Bản cũ Trang 1')).toHaveCount(0);

    // Thả response cũ c1-stale (AbortSignal bị bỏ qua) -> tuyệt đối không trộn rows cũ hay ghi đè cursor c2-fresh.
    releaseStaleAppend();
    await page.getByRole('button', { name: 'Tải thêm template' }).click();
    await expect(page.getByText('Bản mới Trang 2')).toBeVisible();
    await expect(page.getByText('Dữ liệu cũ rò sau refresh')).toHaveCount(0);
    expect(listCursors.filter((c) => c !== null)).toEqual(['c1-stale', 'c2-fresh']);
  },
);

test(
  'PR7 regression (main template list - stale error/finally, workspace switch A->B, root open and back-to-list fresh reload)',
  /** Hồi quy PR7 main template list: stale 401/finally ở workspace A khi workspace B đang tải không kích hoạt auth boundary hay tắt skeleton B; mở template khi append đang treo và quay lại danh sách nạp lại dữ liệu mới nhất. */
  async ({ page }) => {
    const WORKSPACE_B_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaab';
    const TPL_A1 = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbb301';
    const TPL_B1 = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbb401';
    const TPL_B_STALE_2 = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbb402';

    /** Tạo TemplateDto hợp lệ theo workspace đích để kiểm tra cô lập A -> B. */
    function makeScopedTpl(wsId, id, name) {
      return {
        id,
        workspaceId: wsId,
        name,
        model: 'FAN_LAB_V1',
        status: 'DRAFT',
        schemaVersion: 1,
        revision: 1,
        latestPublishedVersionId: null,
        streams: [BASE_STREAM],
        commands: [BASE_COMMAND],
        createdAt: '2026-11-26T00:00:00Z',
        updatedAt: '2026-11-26T01:00:00Z',
      };
    }

    // Shim test-only bỏ qua AbortSignal cho cA-stale và cB-pend để kiểm tra fence khi response/lỗi cũ vẫn về.
    await page.addInitScript(() => {
      const origFetch = window.fetch.bind(window);
      window.fetch = (input, init) => {
        const urlStr = typeof input === 'string' ? input : input instanceof Request ? input.url : String(input);
        if (
          urlStr.includes('/api/v1/templates')
          && (urlStr.includes('cursor=cA-stale') || urlStr.includes('cursor=cB-pend'))
          && init
        ) {
          const nextInit = { ...init };
          delete nextInit.signal;
          return origFetch(input, nextInit);
        }
        return origFetch(input, init);
      };
    });

    await installG1MockApi(page);

    let releaseAlphaAppend;
    const alphaAppendGate = new Promise((resolve) => {
      releaseAlphaAppend = resolve;
    });
    let releaseBetaInitial;
    const betaInitialGate = new Promise((resolve) => {
      releaseBetaInitial = resolve;
    });
    let releaseBetaAppend;
    const betaAppendGate = new Promise((resolve) => {
      releaseBetaAppend = resolve;
    });
    let betaPhase = 'initial';

    await page.route('**/api/v1/workspaces**',
      /** Hỗ trợ chuyển đổi workspace từ Lab Alpha sang Lab Beta. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        if (url.pathname === '/api/v1/workspaces' && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              items: [
                { id: WORKSPACE_ID, name: 'Lab Alpha', status: 'ACTIVE', role: 'ADMIN', revision: 1 },
                { id: WORKSPACE_B_ID, name: 'Lab Beta', status: 'ACTIVE', role: 'ADMIN', revision: 1 },
              ],
              nextCursor: null,
            }),
          });
          return;
        }
        if (url.pathname === `/api/v1/workspaces/${WORKSPACE_B_ID}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              id: WORKSPACE_B_ID,
              name: 'Lab Beta',
              status: 'ACTIVE',
              membershipStatus: 'ACTIVE',
              role: 'ADMIN',
              revision: 1,
            }),
          });
          return;
        }
        if (url.pathname === `/api/v1/workspaces/${WORKSPACE_B_ID}/members` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [], nextCursor: null }),
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.route('**/api/v1/templates**',
      /** Điều phối danh sách Lab Alpha (cA-stale lỗi 401), Lab Beta (giữ initial + append) và mở/quay lại root. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        const wsId = req.headers()['x-workspace-id'];

        if (url.pathname === '/api/v1/templates' && req.method() === 'GET') {
          if (url.searchParams.get('limit') === '1') {
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ items: [], nextCursor: null }),
            });
            return;
          }
          const cursor = url.searchParams.get('cursor');
          if (wsId === WORKSPACE_ID) {
            if (!cursor) {
              await route.fulfill({
                status: 200,
                headers: { 'content-type': 'application/json' },
                body: JSON.stringify({ items: [makeScopedTpl(WORKSPACE_ID, TPL_A1, 'Mẫu Alpha 1')], nextCursor: 'cA-stale' }),
              });
              return;
            }
            if (cursor === 'cA-stale') {
              await alphaAppendGate;
              await route.fulfill({
                status: 401,
                headers: { 'content-type': 'application/json' },
                body: JSON.stringify({
                  error: {
                    code: 'SESSION_EXPIRED',
                    message: 'Synthetic stale 401',
                    details: {},
                    correlationId: 'corr-stale-alpha-401',
                  },
                }),
              });
              return;
            }
          }
          if (wsId === WORKSPACE_B_ID) {
            if (!cursor) {
              if (betaPhase === 'initial') {
                await betaInitialGate;
                await route.fulfill({
                  status: 200,
                  headers: { 'content-type': 'application/json' },
                  body: JSON.stringify({ items: [makeScopedTpl(WORKSPACE_B_ID, TPL_B1, 'Mẫu Beta 1')], nextCursor: 'cB-pend' }),
                });
                return;
              }
              await route.fulfill({
                status: 200,
                headers: { 'content-type': 'application/json' },
                body: JSON.stringify({ items: [makeScopedTpl(WORKSPACE_B_ID, TPL_B1, 'Mẫu Beta Sau Reload')], nextCursor: null }),
              });
              return;
            }
            if (cursor === 'cB-pend') {
              await betaAppendGate;
              await route.fulfill({
                status: 200,
                headers: { 'content-type': 'application/json' },
                body: JSON.stringify({ items: [makeScopedTpl(WORKSPACE_B_ID, TPL_B_STALE_2, 'Mẫu Beta Cũ Trang 2')], nextCursor: null }),
              });
              return;
            }
          }
        }
        if (wsId === WORKSPACE_B_ID && url.pathname === `/api/v1/templates/${TPL_B1}` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: '"1"' },
            body: JSON.stringify(makeScopedTpl(WORKSPACE_B_ID, TPL_B1, 'Mẫu Beta 1')),
          });
          return;
        }
        if (wsId === WORKSPACE_B_ID && url.pathname === `/api/v1/templates/${TPL_B1}/versions` && req.method() === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [], nextCursor: null }),
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();

    await expect(page.getByText('Mẫu Alpha 1')).toBeVisible();
    await page.getByRole('button', { name: 'Tải thêm template' }).click();

    // Đổi sang Lab Beta trong khi cA-stale đang chờ -> Lab Beta đang loading skeleton, không thấy row Alpha.
    await page.getByRole('button', { name: 'Chuyển workspace' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Beta/i }).click();
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();
    const betaLoadingStatus = page.getByRole('status').filter({ hasText: 'Đang tải danh sách template từ API…' });
    await expect(betaLoadingStatus).toBeVisible();
    await expect(page.getByText('Mẫu Alpha 1')).toHaveCount(0);

    // Thả lỗi 401 + finally từ Alpha khi Beta đang pending -> không logout, không alert, không tắt skeleton Beta.
    releaseAlphaAppend();
    await expect(betaLoadingStatus).toBeVisible();
    await expect(page.getByRole('alert')).toHaveCount(0);
    await expect(page.getByRole('heading', { name: /Templates \(WB-03/i })).toBeVisible();

    // Thả danh sách đầu tiên của Lab Beta -> chỉ hiện Mẫu Beta 1.
    releaseBetaInitial();
    await expect(page.getByText('Mẫu Beta 1')).toBeVisible();
    await expect(page.getByText('Mẫu Alpha 1')).toHaveCount(0);

    // Bấm Tải thêm trên Beta (cB-pend đang giữ), rồi bấm Mở bản nháp -> hủy owner append và mở editor sạch.
    await page.getByRole('button', { name: 'Tải thêm template' }).click();
    await page.locator(`button[data-template-id="${TPL_B1}"]`).click();
    await expect(page.locator('#tpl-field-name')).toHaveValue('Mẫu Beta 1');

    // Thả response cũ cB-pend lúc đang ở editor -> quay lại danh sách luôn tải lại bản mới nhất, không rò trang cũ.
    betaPhase = 'reloaded';
    releaseBetaAppend();
    await page.getByRole('button', { name: 'Quay lại danh sách' }).click();
    await expect(page.getByText('Mẫu Beta Sau Reload')).toBeVisible();
    await expect(page.getByText('Mẫu Beta Cũ Trang 2')).toHaveCount(0);
    await expect(page.getByRole('alert')).toHaveCount(0);
  },
);

test('WB-03 state and validation gaps: 422 fallback/field focus, 412 reapply baseline sync, 412 published guard, and 409 IMMUTABLE_SCHEMA read-only transition',
  /** Kiểm tra các luồng sửa lỗi WB-03 trên Playwright fixture: ánh xạ path 422, reapply 412 bám revision N, chặn reapply khi server đã PUBLISHED, và chuyển 409 sang chỉ đọc kèm nút clone. */
  async ({ page }) => {
    const TPL_DRAFT_REAPPLY = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb11';
    const TPL_DRAFT_IMMUTABLE = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb12';
    const EXTRA_STREAM = {
      key: 'humidity',
      type: 'NUMBER',
      channelKind: 'TELEMETRY',
      direction: 'READ',
      unit: '%',
      min: 0,
      max: 100,
    };

    const patchPayloads = [];
    const patchIfMatches = [];
    let loggedIn = false;
    let reapplyPhase = 'rev1';
    let immutablePhase = 'draft';

    await page.route('**/api/v1/**',
      /** Giả lập luồng WB-03 cho 422 path focus, 412 conflict/published, và 409 IMMUTABLE_SCHEMA. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        const path = url.pathname;
        const method = req.method();
        const body = method === 'PATCH' || method === 'POST' ? req.postDataJSON() : null;

        if (path === '/api/v1/auth/login' && method === 'POST') {
          loggedIn = true;
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              me: { id: USER_ID, email: 'admin@nexa.local', mustChangePassword: false },
              limited: false,
              expiresAt: '2026-11-27T12:00:00Z',
            }),
          });
          return;
        }
        if (path === '/api/v1/me' && method === 'GET') {
          if (!loggedIn || !req.headers()['x-auth-context-id']) {
            await route.fulfill({
              status: 401,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({
                error: {
                  code: 'SESSION_EXPIRED',
                  message: 'Chưa đăng nhập.',
                  details: {},
                  correlationId: 'corr-mock-001',
                },
              }),
            });
            return;
          }
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              id: USER_ID,
              email: 'admin@nexa.local',
              mustChangePassword: false,
              displayTimezone: 'Asia/Ho_Chi_Minh',
              preferencesRevision: 1,
            }),
          });
          return;
        }
        if (path === '/api/v1/workspaces' && method === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              items: [{ id: WORKSPACE_ID, name: 'Lab Alpha', status: 'ACTIVE', role: 'ADMIN', revision: 1 }],
              nextCursor: null,
            }),
          });
          return;
        }
        if (path === `/api/v1/workspaces/${WORKSPACE_ID}` && method === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              id: WORKSPACE_ID,
              name: 'Lab Alpha',
              status: 'ACTIVE',
              membershipStatus: 'ACTIVE',
              role: 'ADMIN',
              revision: 1,
            }),
          });
          return;
        }

        const reapplyTemplateRev1 = {
          id: TPL_DRAFT_REAPPLY,
          workspaceId: WORKSPACE_ID,
          name: 'Quạt 412 Ban Đầu',
          model: 'FAN_412_V1',
          status: 'DRAFT',
          schemaVersion: 1,
          revision: 1,
          latestPublishedVersionId: null,
          streams: [BASE_STREAM],
          commands: [BASE_COMMAND],
          createdAt: '2026-11-26T00:00:00Z',
          updatedAt: '2026-11-26T01:00:00Z',
        };
        const reapplyTemplateRev2 = {
          ...reapplyTemplateRev1,
          name: 'Quạt 412 Máy Chủ v2',
          revision: 2,
          streams: [BASE_STREAM, EXTRA_STREAM],
          updatedAt: '2026-11-26T01:30:00Z',
        };
        const immutableDraft = {
          id: TPL_DRAFT_IMMUTABLE,
          workspaceId: WORKSPACE_ID,
          name: 'Cảm Biến Sắp Công Bố',
          model: 'SENSOR_IMMUT_V1',
          status: 'DRAFT',
          schemaVersion: 1,
          revision: 1,
          latestPublishedVersionId: null,
          streams: [BASE_STREAM],
          commands: [BASE_COMMAND],
          createdAt: '2026-11-26T00:00:00Z',
          updatedAt: '2026-11-26T01:00:00Z',
        };
        const immutablePublished = {
          ...immutableDraft,
          status: 'PUBLISHED',
          revision: 2,
          latestPublishedVersionId: VERSION_V1_ID,
          updatedAt: '2026-11-26T02:00:00Z',
        };

        if (path === '/api/v1/templates' && method === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [reapplyTemplateRev1, immutableDraft], nextCursor: null }),
          });
          return;
        }
        if (path === `/api/v1/templates/${TPL_DRAFT_REAPPLY}` && method === 'GET') {
          const dto = reapplyPhase === 'rev2' ? reapplyTemplateRev2 : reapplyTemplateRev1;
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: `"${dto.revision}"` },
            body: JSON.stringify(dto),
          });
          return;
        }
        if (path === `/api/v1/templates/${TPL_DRAFT_REAPPLY}` && method === 'PATCH') {
          patchIfMatches.push(req.headers()['if-match']);
          patchPayloads.push(body);
          if (patchPayloads.length === 1) {
            await route.fulfill({
              status: 422,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({
                error: {
                  code: 'STREAM_INVALID',
                  message: 'Validation failed',
                  details: {
                    fieldErrors: [
                      { path: '', code: 'SCHEMA_CONFLICT' },
                      { path: '/streams/0/mode', code: 'FORMAT' },
                      { path: '/commands/0/type', code: 'REQUIRED' },
                    ],
                  },
                },
              }),
            });
            return;
          }
          if (req.headers()['if-match'] === '"1"') {
            reapplyPhase = 'rev2';
            await route.fulfill({
              status: 412,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ error: { code: 'VERSION_CONFLICT', message: 'Stale rev', details: {} } }),
            });
            return;
          }
          const savedRev3 = {
            ...reapplyTemplateRev2,
            name: body.name ?? reapplyTemplateRev2.name,
            streams: body.streams ?? reapplyTemplateRev2.streams,
            commands: body.commands ?? reapplyTemplateRev2.commands,
            revision: 3,
            updatedAt: '2026-11-26T03:00:00Z',
          };
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: '"3"' },
            body: JSON.stringify(savedRev3),
          });
          return;
        }
        if (path === `/api/v1/templates/${TPL_DRAFT_IMMUTABLE}` && method === 'GET') {
          const dto = immutablePhase === 'published' ? immutablePublished : immutableDraft;
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json', etag: `"${dto.revision}"` },
            body: JSON.stringify(dto),
          });
          return;
        }
        if (path === `/api/v1/templates/${TPL_DRAFT_IMMUTABLE}` && method === 'PATCH') {
          immutablePhase = 'published';
          await route.fulfill({
            status: 409,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ error: { code: 'IMMUTABLE_SCHEMA', message: 'Already published', details: {} } }),
          });
          return;
        }
        if (
          (path === `/api/v1/templates/${TPL_DRAFT_REAPPLY}/versions` || path === `/api/v1/templates/${TPL_DRAFT_IMMUTABLE}/versions`)
          && method === 'GET'
        ) {
          const items = path.includes(TPL_DRAFT_IMMUTABLE) && immutablePhase === 'published'
            ? [{ ...makeVersionV1('2026-11-26T02:00:00Z', 1), templateId: TPL_DRAFT_IMMUTABLE }]
            : [];
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items, nextCursor: null }),
          });
          return;
        }
        if (path === `/api/v1/templates/${TPL_DRAFT_IMMUTABLE}/versions/${VERSION_V1_ID}` && method === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ ...makeVersionV1('2026-11-26T02:00:00Z', 1), templateId: TPL_DRAFT_IMMUTABLE }),
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await page.getByRole('button', { name: 'Templates (WB-03)' }).click();

    // 1. Mở template 1 -> 422 mapping & focus fallback.
    await page.locator(`button[data-template-id="${TPL_DRAFT_REAPPLY}"]`).click();
    await page.locator('#tpl-field-name').fill('Quạt 412 Cục Bộ');
    await page.getByRole('button', { name: 'Lưu cập nhật nháp' }).click();

    const summary = page.locator('#tpl-error-summary');
    await expect(summary).toBeVisible();
    await expect(summary).toContainText('Lỗi hợp lệ (SCHEMA_CONFLICT) tại /');
    await summary.getByRole('link', { name: /\/streams\/0\/mode/ }).click();
    await expect(page.locator('#tpl-stream-0-direction')).toBeFocused();
    await summary.getByRole('link', { name: /\/commands\/0\/type/ }).click();
    await expect(summary).toBeFocused();
    await summary.getByRole('link', { name: /SCHEMA_CONFLICT/ }).click();
    await expect(summary).toBeFocused();

    // 2. Gửi lại -> gặp 412 -> không còn nhãn (mô phỏng), giữ cục bộ để reapply, PATCH tiếp theo phải gửi If-Match "2" kèm streams diff so với rev 2.
    await page.getByRole('button', { name: 'Lưu cập nhật nháp' }).click();
    await expect(page.getByText('Bản hiện hành trên máy chủ', { exact: true })).toBeVisible();
    await expect(page.getByText('(mô phỏng)')).toHaveCount(0);
    await page.getByRole('button', { name: 'Giữ bản cục bộ để áp dụng lại lên revision #2' }).click();
    await page.getByRole('button', { name: 'Lưu cập nhật nháp' }).click();

    await expect(page.getByText('Đã lưu bản nháp trên máy chủ.')).toBeVisible();
    expect(patchIfMatches).toEqual(['"1"', '"1"', '"2"']);
    expect(patchPayloads[2].streams).toHaveLength(1);
    expect(patchPayloads[2].name).toBe('Quạt 412 Cục Bộ');

    // 3. Mở template 2 -> PATCH gặp 409 IMMUTABLE_SCHEMA -> editor tự chuyển sang PUBLISHED chỉ đọc & hiện nút clone v1.
    await page.getByRole('button', { name: 'Quay lại danh sách' }).click();
    await page.locator(`button[data-template-id="${TPL_DRAFT_IMMUTABLE}"]`).click();
    await page.locator('#tpl-field-name').fill('Sửa Khi Đã Công Bố');
    await page.getByRole('button', { name: 'Lưu cập nhật nháp' }).click();

    await expect(page.getByText(/409 IMMUTABLE_SCHEMA/)).toBeVisible();
    await expect(page.locator('#tpl-field-name')).toHaveAttribute('readonly', '');
    await expect(page.getByRole('button', { name: /Mở bản nháp mới từ v1/i })).toBeVisible();
  },
);

test('WB-04 recovery and lookup UX: deps retry, isolated lookup validation, non-stale selection on error, PENDING retry, CONFLICTS_WITH_INTENT inspect, and ACTIVE credential label',
  /** Kiểm tra các luồng sửa lỗi WB-04 trên Playwright fixture: tải lại deps khi lỗi, cô lập lỗi nhập ô tra cứu serial, xóa thiết bị cũ khi đăng ký thất bại, phục hồi PENDING/CONFLICTS_WITH_INTENT và nhãn ACTIVE credential. */
  async ({ page }) => {
    const VERSION_PIN_ID = VERSION_V1_ID;
    let loggedIn = false;
    let depsFailOnce = true;
    let pendingLookupAttempt = 0;

    const existingActiveDevice = {
      ...makeDevice('dev-active-01', 'Thiết bị Đang Hoạt Động', 'FAN_LAB_V1', VERSION_PIN_ID, OWNER_ID),
      id: 'dddddddd-dddd-4ddd-8ddd-dddddddddd01',
      lifecycle: 'ACTIVE',
      credentialStatus: 'ACTIVE',
    };
    const pendingDevice = {
      ...makeDevice('dev-pend-01', 'Thiết bị Đợi Xác Minh', 'FAN_LAB_V1', VERSION_PIN_ID, OWNER_ID),
      id: 'dddddddd-dddd-4ddd-8ddd-dddddddddd02',
    };
    const conflictDevice = {
      ...makeDevice('dev-conflict-01', 'Thiết bị Đã Tồn Tại Khác Intent', 'OTHER_MODEL_V9', VERSION_PIN_ID, OWNER_ID),
      id: 'dddddddd-dddd-4ddd-8ddd-dddddddddd03',
      lifecycle: 'ACTIVE',
    };

    const requests = [];

    await page.route('**/api/v1/**',
      /** Giả lập các nhánh lỗi/phục hồi WB-04 trên route API thiết bị và phụ thuộc workspace. */
      async (route) => {
        const req = route.request();
        const url = new URL(req.url());
        const path = url.pathname;
        const method = req.method();
        const body = method === 'POST' ? req.postDataJSON() : null;
        requests.push({ method, path, search: url.search });

        if (path === '/api/v1/auth/login' && method === 'POST') {
          loggedIn = true;
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              me: { id: USER_ID, email: 'admin@nexa.local', mustChangePassword: false },
              limited: false,
              expiresAt: '2026-11-27T12:00:00Z',
            }),
          });
          return;
        }
        if (path === '/api/v1/me' && method === 'GET') {
          if (!loggedIn || !req.headers()['x-auth-context-id']) {
            await route.fulfill({
              status: 401,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({
                error: {
                  code: 'SESSION_EXPIRED',
                  message: 'Chưa đăng nhập.',
                  details: {},
                  correlationId: 'corr-mock-001',
                },
              }),
            });
            return;
          }
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              id: USER_ID,
              email: 'admin@nexa.local',
              mustChangePassword: false,
              displayTimezone: 'Asia/Ho_Chi_Minh',
              preferencesRevision: 1,
            }),
          });
          return;
        }
        if (path === '/api/v1/workspaces' && method === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              items: [{ id: WORKSPACE_ID, name: 'Lab Alpha', status: 'ACTIVE', role: 'ADMIN', revision: 1 }],
              nextCursor: null,
            }),
          });
          return;
        }
        if (path === `/api/v1/workspaces/${WORKSPACE_ID}` && method === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              id: WORKSPACE_ID,
              name: 'Lab Alpha',
              status: 'ACTIVE',
              membershipStatus: 'ACTIVE',
              role: 'ADMIN',
              revision: 1,
            }),
          });
          return;
        }
        if (path === `/api/v1/workspaces/${WORKSPACE_ID}/members` && method === 'GET') {
          if (depsFailOnce) {
            await route.fulfill({
              status: 500,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ error: { code: 'INTERNAL_ERROR', message: 'Deps failure', details: {} } }),
            });
            return;
          }
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({
              items: [
                {
                  workspaceId: WORKSPACE_ID,
                  userId: OWNER_ID,
                  email: 'operator@nexa.local',
                  alias: 'Kỹ thuật viên A',
                  role: 'USER',
                  status: 'ACTIVE',
                  updatedAt: '2026-11-26T00:00:00Z',
                },
              ],
              nextCursor: null,
            }),
          });
          return;
        }
        if (path === '/api/v1/templates' && method === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({
              items: [
                {
                  id: TEMPLATE_ID,
                  workspaceId: WORKSPACE_ID,
                  name: 'Quạt Lab Chuẩn',
                  model: 'FAN_LAB_V1',
                  status: 'PUBLISHED',
                  schemaVersion: 1,
                  revision: 2,
                  latestPublishedVersionId: VERSION_PIN_ID,
                  streams: [BASE_STREAM],
                  commands: [BASE_COMMAND],
                  createdAt: '2026-11-26T00:00:00Z',
                  updatedAt: '2026-11-26T02:00:00Z',
                },
              ],
              nextCursor: null,
            }),
          });
          return;
        }
        if (path === `/api/v1/templates/${TEMPLATE_ID}/versions` && method === 'GET') {
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [makeVersionV1('2026-11-26T02:00:00Z', 1)], nextCursor: null }),
          });
          return;
        }
        if (path === '/api/v1/devices' && method === 'POST') {
          if (body.serial === 'dev-dup-01') {
            await route.fulfill({
              status: 409,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ error: { code: 'DEVICE_EXISTS', message: 'Duplicate serial', details: {} } }),
            });
            return;
          }
          if (body.serial === 'dev-pend-01' || body.serial === 'dev-conflict-01') {
            await route.fulfill({
              status: 500,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ error: { code: 'INTERNAL_ERROR', message: 'Dropped', details: {} } }),
            });
            return;
          }
        }
        if (path === '/api/v1/devices' && method === 'GET') {
          const serialParam = url.searchParams.get('serial');
          if (serialParam === 'dev-active-01') {
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ items: [existingActiveDevice], nextCursor: null }),
            });
            return;
          }
          if (serialParam === 'dev-pend-01') {
            pendingLookupAttempt += 1;
            if (pendingLookupAttempt === 1) {
              await route.fulfill({
                status: 500,
                headers: { 'content-type': 'application/json' },
                body: JSON.stringify({ error: { code: 'INTERNAL_ERROR', message: 'Lookup down', details: {} } }),
              });
              return;
            }
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ items: [pendingDevice], nextCursor: null }),
            });
            return;
          }
          if (serialParam === 'dev-conflict-01') {
            await route.fulfill({
              status: 200,
              headers: { 'content-type': 'application/json' },
              body: JSON.stringify({ items: [conflictDevice], nextCursor: null }),
            });
            return;
          }
          await route.fulfill({
            status: 200,
            headers: { 'content-type': 'application/json' },
            body: JSON.stringify({ items: [], nextCursor: null }),
          });
          return;
        }
        await route.fallback();
      },
    );

    await page.goto('/login');
    await page.locator('#email').fill('admin@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: /Chọn workspace Lab Alpha/i }).click();
    await page.getByRole('button', { name: 'Thiết bị & USB (WB-04)' }).click();

    // 1. Lỗi tải phụ thuộc ban đầu -> hiện nút tải lại và nạp thành công khi bấm.
    await expect(page.getByText(/Chưa thể tải danh sách phiên bản\/chủ sở hữu/i)).toBeVisible();
    depsFailOnce = false;
    await page.getByRole('button', { name: 'Tải lại danh sách phiên bản & chủ sở hữu' }).click();
    await expect(page.locator('#dev-field-version option', { hasText: /Quạt Lab Chuẩn/ })).toHaveCount(1);

    // 2. Section 2 validation không được làm bẩn #dev-error-summary của Section 1.
    await page.locator('#dev-lookup-serial').fill('bad serial');
    await page.getByRole('button', { name: 'Tra cứu theo serial' }).click();
    await expect(page.locator('#dev-lookup-serial')).toHaveAttribute('aria-invalid', 'true');
    await expect(page.locator('#dev-lookup-serial')).toBeFocused();
    await expect(page.locator('#dev-lookup-serial-error')).toBeVisible();
    await expect(page.locator('#dev-error-summary')).toHaveCount(0);

    // 3. Tra cứu thiết bị có credentialStatus = ACTIVE -> nhãn chính xác.
    await page.locator('#dev-lookup-serial').fill('dev-active-01');
    await page.getByRole('button', { name: 'Tra cứu theo serial' }).click();
    await expect(page.locator('#dev-status-heading')).toBeVisible();
    await expect(page.getByText('Credential: ACTIVE (Đã kích hoạt credential)')).toBeVisible();
    await expect(page.getByText('(Chưa cấp credential)')).toHaveCount(0);

    // 4. Đăng ký gặp 409 DEVICE_EXISTS phải xóa sạch Section 3 cũ (dev-active-01).
    await page.locator('#dev-field-version').selectOption(VERSION_PIN_ID);
    await page.locator('#dev-field-owner').selectOption(OWNER_ID);
    await page.locator('#dev-field-serial').fill('dev-dup-01');
    await page.locator('#dev-field-name').fill('Thiết bị Trùng');
    await page.getByRole('button', { name: 'Đăng ký thiết bị' }).click();
    await expect(page.getByText(/409 DEVICE_EXISTS/)).toBeVisible();
    await expect(page.locator('#dev-status-heading')).toHaveCount(0);

    // 5. POST + GET đều fail -> PENDING notice + nút Tra cứu lại serial này hoạt động.
    await page.locator('#dev-field-serial').fill('dev-pend-01');
    await page.locator('#dev-field-name').fill('Thiết bị Pending');
    await page.getByRole('button', { name: 'Đăng ký thiết bị' }).click();
    await expect(page.getByText(/chưa được xác nhận \(PENDING\)/i)).toBeVisible();
    await expect(page.getByText(/Không tìm thấy serial này/)).toHaveCount(0);
    await page.getByRole('button', { name: 'Tra cứu lại serial này' }).click();
    await expect(page.locator('#dev-status-heading')).toBeVisible();
    await expect(page.getByText(pendingDevice.id)).toBeVisible();

    // 6. POST fail + GET trả thiết bị khác intent -> CONFLICTS_WITH_INTENT hiển thị detail và nút mở chi tiết chủ động.
    await page.locator('#dev-field-serial').fill('dev-conflict-01');
    await page.locator('#dev-field-name').fill('Thiết bị Conflict');
    await page.getByRole('button', { name: 'Đăng ký thiết bị' }).click();
    await expect(page.getByText(/Cảnh báo xung đột/i)).toBeVisible();
    await expect(page.getByText(conflictDevice.id)).toBeVisible();
    await expect(page.locator('#dev-status-heading')).toHaveCount(0);
    await page.getByRole('button', { name: 'Mở thông tin thiết bị hiện có' }).click();
    await expect(page.locator('#dev-status-heading')).toBeVisible();
    await expect(page.getByRole('definition').filter({ hasText: 'OTHER_MODEL_V9' })).toBeVisible();
    expect(requests.filter((r) => r.method === 'POST' && r.path === '/api/v1/devices')).toHaveLength(3);
  },
);
