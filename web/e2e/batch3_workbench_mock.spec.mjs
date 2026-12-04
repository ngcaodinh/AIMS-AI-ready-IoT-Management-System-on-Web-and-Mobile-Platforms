/**
 * Kiểm thử trình duyệt cô lập (mock route) cho Batch 3 workbench gating trên AuthPage:
 * - Ẩn hoàn toàn thanh điều hướng khi các endpoint Batch 1/Batch 3/G1 trả 404 (summary-only fallback).
 * - Hiển thị đúng các tab WB-12, WB-15, WB-11 cho ADMIN và USER khi backend Batch 3 khả dụng,
 *   đồng thời giữ nguyên picker WB-12, scope workspace A→B và khóa phiên khi gặp 401.
 */
import { expect, test } from '@playwright/test';

const CONTEXT_ID = '11111111-1111-4111-8111-111111111111';
const USER_ID = '22222222-2222-4222-8222-222222222222';
const WS_A_ID = '33333333-3333-4333-8333-333333333333';
const WS_B_ID = '44444444-4444-4444-8444-444444444444';
const CSRF_TOKEN = 'synthetic-batch3-csrf';

const AUTH_HEADERS = {
  'content-type': 'application/json',
  'cache-control': 'no-store',
  'x-auth-context-id': CONTEXT_ID,
  'x-csrf-token': CSRF_TOKEN,
};

/** Cài đặt route mock tổng hợp cho phiên đăng nhập và hai workspace A (ADMIN) / B (USER). */
async function installBatch3MockApi(page, options = {}) {
  const {
    mountBatch3 = true,
    revokeOnWorkspaceBProbe = false,
  } = options;
  let loggedIn = false;
  let displayTimezone = 'Asia/Ho_Chi_Minh';
  let preferencesRevision = 1;
  const scopedProbeHeaders = [];

  await page.route('**/api/v1/**', async (route) => {
    const req = route.request();
    const url = new URL(req.url());
    const path = url.pathname;
    const method = req.method();
    const workspaceHeader = req.headers()['x-workspace-id'] ?? null;

    if (path === '/api/v1/auth/login' && method === 'POST') {
      loggedIn = true;
      await route.fulfill({
        status: 200,
        headers: AUTH_HEADERS,
        body: JSON.stringify({
          me: { id: USER_ID, email: 'batch3@nexa.local', mustChangePassword: false },
          limited: false,
          expiresAt: '2026-12-30T00:00:00Z',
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
              correlationId: '55555555-5555-4555-8555-555555555551',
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
          email: 'batch3@nexa.local',
          mustChangePassword: false,
          displayTimezone,
          preferencesRevision,
        }),
      });
      return;
    }

    if (path === '/api/v1/workspaces' && method === 'GET') {
      await route.fulfill({
        status: 200,
        headers: AUTH_HEADERS,
        body: JSON.stringify({
          items: [
            { id: WS_A_ID, name: 'Workspace Alpha', status: 'ACTIVE', role: 'ADMIN', revision: 1 },
            { id: WS_B_ID, name: 'Workspace Beta', status: 'ACTIVE', role: 'USER', revision: 1 },
          ],
          nextCursor: null,
        }),
      });
      return;
    }

    if ((path === `/api/v1/workspaces/${WS_A_ID}` || path === `/api/v1/workspaces/${WS_B_ID}`) && method === 'GET') {
      const isA = path.endsWith(WS_A_ID);
      await route.fulfill({
        status: 200,
        headers: AUTH_HEADERS,
        body: JSON.stringify({
          id: isA ? WS_A_ID : WS_B_ID,
          name: isA ? 'Workspace Alpha' : 'Workspace Beta',
          description: null,
          defaultTimezone: 'UTC',
          status: 'ACTIVE',
          revision: 1,
          role: isA ? 'ADMIN' : 'USER',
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

    if (!mountBatch3) {
      await route.fulfill({
        status: 404,
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({
          error: {
            code: 'RESOURCE_NOT_FOUND',
            message: 'Not mounted',
            details: {},
            correlationId: '55555555-5555-4555-8555-555555555552',
          },
        }),
      });
      return;
    }

    if (revokeOnWorkspaceBProbe && workspaceHeader === WS_B_ID && path === '/api/v1/me/workspace-notification-preferences') {
      loggedIn = false;
      await route.fulfill({
        status: 401,
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({
          error: {
            code: 'SESSION_REVOKED',
            message: 'Revoked',
            details: {},
            correlationId: '55555555-5555-4555-8555-555555555553',
          },
        }),
      });
      return;
    }

    if (path === '/api/v1/me/preferences' && method === 'PATCH') {
      const body = req.postDataJSON();
      displayTimezone = body.displayTimezone;
      preferencesRevision += 1;
      await route.fulfill({
        status: 200,
        headers: AUTH_HEADERS,
        body: JSON.stringify({ displayTimezone, preferencesRevision }),
      });
      return;
    }

    if (path === '/api/v1/me/workspace-notification-preferences' && method === 'GET') {
      scopedProbeHeaders.push({ path, workspaceId: workspaceHeader });
      await route.fulfill({
        status: 200,
        headers: AUTH_HEADERS,
        body: JSON.stringify({
          workspaceId: workspaceHeader,
          pushEnabled: true,
          minSeverity: 'WARNING',
          revision: 1,
          effectiveAt: '2026-12-03T10:00:00Z',
        }),
      });
      return;
    }

    if (path === '/api/v1/notifications' && method === 'GET') {
      scopedProbeHeaders.push({ path, workspaceId: workspaceHeader });
      await route.fulfill({
        status: 200,
        headers: AUTH_HEADERS,
        body: JSON.stringify({ items: [], nextCursor: null }),
      });
      return;
    }

    if (path === '/api/v1/events' && method === 'GET') {
      scopedProbeHeaders.push({ path, workspaceId: workspaceHeader });
      await route.fulfill({
        status: 200,
        headers: AUTH_HEADERS,
        body: JSON.stringify({ items: [], nextCursor: null }),
      });
      return;
    }

    if (path === '/api/v1/audit-logs' && method === 'GET') {
      scopedProbeHeaders.push({ path, workspaceId: workspaceHeader });
      await route.fulfill({
        status: 200,
        headers: AUTH_HEADERS,
        body: JSON.stringify({ items: [], nextCursor: null }),
      });
      return;
    }

    if (path === '/api/v1/push-deliveries' && method === 'GET') {
      await route.fulfill({
        status: 200,
        headers: AUTH_HEADERS,
        body: JSON.stringify({ items: [], nextCursor: null }),
      });
      return;
    }

    await route.fulfill({
      status: 404,
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({
        error: {
          code: 'RESOURCE_NOT_FOUND',
          message: 'Not mounted',
          details: {},
          correlationId: '55555555-5555-4555-8555-555555555554',
        },
      }),
    });
  });

  return { scopedProbeHeaders };
}

test('Batch 3 tabs appear when supported, preserve workspace scopes, and update global timezone', async ({ page }) => {
  const tracker = await installBatch3MockApi(page, { mountBatch3: true });

  await page.goto('/login');
  await page.locator('#email').fill('batch3@nexa.local');
  await page.locator('#password').fill('TestPassword123!');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();

  // Picker giữ nút mở cài đặt múi giờ cá nhân WB-12 và đóng gọn trước khi chọn workspace.
  await page.getByRole('button', { name: 'Múi giờ cá nhân (WB-12)' }).click();
  await expect(page.getByRole('heading', { name: 'Hồ sơ & Múi giờ hiển thị cá nhân' })).toBeVisible();
  await page.getByRole('button', { name: 'Ẩn múi giờ cá nhân' }).click();

  // Workspace A (ADMIN): hiện thanh điều hướng với đúng các tab Batch 3 được hỗ trợ, ẩn WB-03/04/06/08 (404).
  await page.getByRole('button', { name: 'Chọn workspace Workspace Alpha' }).click();
  const adminNav = page.getByRole('navigation', { name: 'Chức năng quản trị workspace' });
  await expect(adminNav).toBeVisible();
  await expect(adminNav.getByRole('button', { name: 'Hồ sơ & Audit (WB-12)' })).toBeVisible();
  await expect(adminNav.getByRole('button', { name: 'Push & Chẩn đoán (WB-15)' })).toBeVisible();
  await expect(adminNav.getByRole('button', { name: 'Hộp thư & Sự kiện (WB-11)' })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Templates (WB-03)' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Chi tiết thiết bị (WB-06)' })).toHaveCount(0);

  // Mở WB-12, lưu múi giờ UTC và xác nhận nhãn summary cập nhật đồng bộ.
  await adminNav.getByRole('button', { name: 'Hồ sơ & Audit (WB-12)' }).click();
  await expect(page.getByRole('heading', { name: 'Nhật ký kiểm toán workspace (Workspace Alpha)' })).toBeVisible();
  await page.getByLabel(/Múi giờ hiển thị IANA/).fill('UTC');
  await page.getByRole('button', { name: 'Lưu múi giờ' }).click();
  await expect(page.locator('.auth-session-summary')).toContainText('UTC');

  // Mở WB-15 và WB-11 trên Workspace Alpha.
  await adminNav.getByRole('button', { name: 'Push & Chẩn đoán (WB-15)' }).click();
  await expect(page.getByRole('heading', { name: 'Cài đặt nhận push theo workspace: Workspace Alpha' })).toBeVisible();
  await adminNav.getByRole('button', { name: 'Hộp thư & Sự kiện (WB-11)' }).click();
  await expect(page.getByRole('heading', { name: 'Hộp thư cá nhân & Sự kiện: Workspace Alpha' })).toBeVisible();

  // Chuyển sang Workspace Beta (USER): tab quay về Tổng quan phiên, probes chạy theo scope WS_B_ID.
  await page.getByRole('button', { name: 'Chuyển workspace' }).click();
  await page.getByRole('button', { name: 'Chọn workspace Workspace Beta' }).click();
  const userNav = page.getByRole('navigation', { name: 'Chức năng workspace' });
  await expect(userNav).toBeVisible();
  await expect(userNav.getByRole('button', { name: 'Hồ sơ & Audit (WB-12)' })).toBeVisible();
  await expect(userNav.getByRole('button', { name: 'Push & Chẩn đoán (WB-15)' })).toBeVisible();
  await expect(userNav.getByRole('button', { name: 'Hộp thư & Sự kiện (WB-11)' })).toBeVisible();
  await expect(page.getByRole('heading', { name: 'Chi tiết & cấu hình workspace (065)' })).toBeVisible();
  await expect(page.locator('.ws-meta-grid')).toContainText(WS_B_ID);

  await userNav.getByRole('button', { name: 'Hộp thư & Sự kiện (WB-11)' }).click();
  await expect(page.getByRole('heading', { name: 'Hộp thư cá nhân & Sự kiện: Workspace Beta' })).toBeVisible();
  expect(tracker.scopedProbeHeaders.some((item) => item.workspaceId === WS_B_ID && item.path === '/api/v1/me/workspace-notification-preferences')).toBe(true);
});

test('USER summary-only fallback hides workspace navigation when all capabilities return 404', async ({ page }) => {
  await installBatch3MockApi(page, { mountBatch3: false });

  await page.goto('/login');
  await page.locator('#email').fill('batch3@nexa.local');
  await page.locator('#password').fill('TestPassword123!');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();
  await page.getByRole('button', { name: 'Chọn workspace Workspace Beta' }).click();
  await expect(page.getByText('Đã xác minh quyền thành viên của bạn.')).toBeVisible();

  await page.waitForTimeout(150);
  await expect(page.getByRole('navigation', { name: 'Chức năng workspace' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Hồ sơ & Audit (WB-12)' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Push & Chẩn đoán (WB-15)' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Hộp thư & Sự kiện (WB-11)' })).toHaveCount(0);
});

test('401 SESSION_REVOKED from Batch 3 capability probe locks the single session lifecycle', async ({ page }) => {
  await installBatch3MockApi(page, { mountBatch3: true, revokeOnWorkspaceBProbe: true });

  await page.goto('/login');
  await page.locator('#email').fill('batch3@nexa.local');
  await page.locator('#password').fill('TestPassword123!');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();
  await page.getByRole('button', { name: 'Chọn workspace Workspace Beta' }).click();

  await expect(page.getByRole('heading', { name: 'Xác nhận trạng thái phiên' })).toBeVisible();
  await expect(page.getByRole('alert')).toContainText('Phiên đã hết hạn hoặc bị thu hồi. Vui lòng đăng nhập lại.');
  await expect(page.getByRole('navigation', { name: /Chức năng/ })).toHaveCount(0);
});
