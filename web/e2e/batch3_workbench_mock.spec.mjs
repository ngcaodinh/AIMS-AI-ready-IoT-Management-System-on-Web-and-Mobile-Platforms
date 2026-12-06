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
    projectPreferences = true,
    onCustomRoute = null,
  } = options;
  let loggedIn = false;
  let displayTimezone = 'Asia/Ho_Chi_Minh';
  let preferencesRevision = 1;
  let meGetCount = 0;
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
      meGetCount += 1;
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
          ...(projectPreferences ? { displayTimezone, preferencesRevision } : {}),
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

    if (onCustomRoute) {
      const handled = await onCustomRoute({
        route,
        req,
        path,
        method,
        workspaceHeader,
        invalidateSession: () => { loggedIn = false; },
      });
      if (handled === true) return;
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

    if (path === '/api/v1/me/preferences' && method === 'GET') {
      await route.fulfill({ status: 405, headers: { allow: 'PATCH' } });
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

  return {
    scopedProbeHeaders,
    getMeGetCount: () => meGetCount,
  };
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

test('DEMO40-01 dashboard-only hides unusable WB-06 device detail tab', async ({ page }) => {
  await installBatch3MockApi(page, {
    mountBatch3: false,
    onCustomRoute: async ({ route, path, method }) => {
      if (path === '/api/v1/dashboards' && method === 'GET') {
        await route.fulfill({ status: 200, headers: AUTH_HEADERS, body: JSON.stringify({ items: [], nextCursor: null }) });
        return true;
      }
      return false;
    },
  });

  await page.goto('/login');
  await page.locator('#email').fill('batch3@nexa.local');
  await page.locator('#password').fill('TestPassword123!');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();
  await page.getByRole('button', { name: 'Chọn workspace Workspace Beta' }).click();

  const userNav = page.getByRole('navigation', { name: 'Chức năng workspace' });
  await expect(userNav.getByRole('button', { name: 'Dashboards (WB-08)' })).toBeVisible();
  await expect(userNav.getByRole('button', { name: 'Vận hành & Lịch sử (014–019)' })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Chi tiết thiết bị (WB-06)' })).toHaveCount(0);
});

test('DEMO40-01 USER detail-only with failing dashboard exposes WB-06 via GET /devices/{id}', async ({ page }) => {
  await installBatch3MockApi(page, {
    mountBatch3: false,
    onCustomRoute: async ({ route, path, method }) => {
      if (path === '/api/v1/dashboards' && method === 'GET') {
        await route.fulfill({
          status: 503,
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({
            error: {
              code: 'SERVICE_UNAVAILABLE',
              message: 'Dashboards down',
              details: {},
              correlationId: '55555555-5555-4555-8555-555555555556',
            },
          }),
        });
        return true;
      }
      if (path === '/api/v1/devices/runtime-availability-probe' && method === 'GET') {
        await route.fulfill({
          status: 400,
          headers: AUTH_HEADERS,
          body: JSON.stringify({
            error: {
              code: 'VALIDATION_ERROR',
              message: 'Invalid UUID',
              details: { fieldErrors: [{ path: '/id', code: 'FORMAT' }] },
              correlationId: '55555555-5555-4555-8555-555555555557',
            },
          }),
        });
        return true;
      }
      return false;
    },
  });

  await page.goto('/login');
  await page.locator('#email').fill('batch3@nexa.local');
  await page.locator('#password').fill('TestPassword123!');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();
  await page.getByRole('button', { name: 'Chọn workspace Workspace Beta' }).click();

  const userNav = page.getByRole('navigation', { name: 'Chức năng workspace' });
  await expect(userNav.getByRole('button', { name: 'Chi tiết thiết bị (WB-06)' })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Dashboards (WB-08)' })).toHaveCount(0);

  await userNav.getByRole('button', { name: 'Chi tiết thiết bị (WB-06)' }).click();
  await expect(page.getByRole('heading', { name: 'Mở chi tiết thiết bị theo UUID' })).toBeVisible();
});

test('DEMO40-02 USER WB-12 profile stays accessible via /me + PATCH /me/preferences (405 probe) when Push/Inbox/Events return 404',
  /** Giữ WB-12 độc lập với Push/Inbox và chỉ ghi sau thao tác lưu của người dùng. */
  async ({ page }) => {
    let patchCount = 0;
    await installBatch3MockApi(page, {
      mountBatch3: false,
      /** Mô phỏng route Axum chỉ cho phép PATCH và ghi nhận số lần cập nhật. */
      onCustomRoute: async ({ route, req, path, method }) => {
        if (path === '/api/v1/me/preferences' && method === 'GET') {
          await route.fulfill({ status: 405, headers: { allow: 'PATCH' } });
          return true;
        }
        if (path === '/api/v1/me/preferences' && method === 'PATCH') {
          patchCount += 1;
          const body = req.postDataJSON();
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({ displayTimezone: body.displayTimezone, preferencesRevision: 2 }),
          });
          return true;
        }
        return false;
      },
    });

    await page.goto('/login');
    await page.locator('#email').fill('batch3@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: 'Chọn workspace Workspace Beta' }).click();

    const userNav = page.getByRole('navigation', { name: 'Chức năng workspace' });
    await expect(userNav.getByRole('button', { name: 'Hồ sơ & Audit (WB-12)' })).toBeVisible();
    await expect(page.getByRole('button', { name: 'Push & Chẩn đoán (WB-15)' })).toHaveCount(0);
    await expect(page.getByRole('button', { name: 'Hộp thư & Sự kiện (WB-11)' })).toHaveCount(0);
    await expect(page.getByRole('button', { name: 'Chi tiết thiết bị (WB-06)' })).toHaveCount(0);

    await userNav.getByRole('button', { name: 'Hồ sơ & Audit (WB-12)' }).click();
    await page.getByLabel(/Múi giờ hiển thị IANA/).fill('UTC');
    expect(patchCount).toBe(0);
    await page.getByRole('button', { name: 'Lưu múi giờ' }).click();
    await expect(page.locator('.auth-session-summary')).toContainText('UTC');
    expect(patchCount).toBe(1);
  });

test('DEMO40-02 ADMIN audit-only runtime keeps WB-12 accessible with read-only preferences',
  /** Giữ audit cho Admin trong khi phản hồi chỉ đọc không được phép mở quyền lưu. */
  async ({ page }) => {
    let patchCount = 0;
    await installBatch3MockApi(page, {
      mountBatch3: false,
      /** Cung cấp audit và phản hồi chỉ đọc; từ chối mọi yêu cầu ghi tùy chọn. */
      onCustomRoute: async ({ route, path, method }) => {
        if (path === '/api/v1/me/preferences' && method === 'GET') {
          await route.fulfill({ json: { displayTimezone: 'Asia/Ho_Chi_Minh', preferencesRevision: 1 } });
          return true;
        }
        if (path === '/api/v1/me/preferences' && method === 'PATCH') {
          patchCount += 1;
          await route.fulfill({ status: 405, headers: { allow: 'GET' } });
          return true;
        }
        if (path === '/api/v1/audit-logs' && method === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({ items: [], nextCursor: null }),
          });
          return true;
        }
        return false;
      },
    });

    await page.goto('/login');
    await page.locator('#email').fill('batch3@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();
    await page.getByRole('button', { name: 'Chọn workspace Workspace Alpha' }).click();

    const adminNav = page.getByRole('navigation', { name: 'Chức năng quản trị workspace' });
    await expect(adminNav.getByRole('button', { name: 'Hồ sơ & Audit (WB-12)' })).toBeVisible();
    await expect(page.getByRole('button', { name: 'Push & Chẩn đoán (WB-15)' })).toHaveCount(0);
    await expect(page.getByRole('button', { name: 'Hộp thư & Sự kiện (WB-11)' })).toHaveCount(0);
    await adminNav.getByRole('button', { name: 'Hồ sơ & Audit (WB-12)' }).click();
    await expect(page.getByRole('heading', { name: 'Nhật ký kiểm toán workspace (Workspace Alpha)' })).toBeVisible();
    await expect(page.getByText('Không có bản ghi kiểm toán nào khớp bộ lọc', { exact: false })).toBeVisible();

    await expect(page.getByLabel(/Múi giờ hiển thị IANA/)).toBeDisabled();
    await expect(page.getByRole('button', { name: 'Lưu múi giờ' })).toBeDisabled();
    expect(patchCount).toBe(0);
  });

test('DEMO40-02 missing /me preferences projection keeps WB-12 nav and stage closed',
  /** Giữ kiểm tra DTO /me; phản hồi thiếu tùy chọn không được mở workspace hay panel audit. */
  async ({ page }) => {
    await installBatch3MockApi(page, { projectPreferences: false });

    await page.goto('/login');
    await page.locator('#email').fill('batch3@nexa.local');
    await page.locator('#password').fill('TestPassword123!');
    await page.getByRole('button', { name: 'Đăng nhập' }).click();

    await expect(page.getByRole('alert')).toContainText('Phản hồi chưa hợp lệ');
    await expect(page.getByRole('button', { name: 'Hồ sơ & Audit (WB-12)' })).toHaveCount(0);
    await expect(page.getByRole('heading', { name: /Nhật ký kiểm toán workspace/ })).toHaveCount(0);
    await expect(page.getByRole('button', { name: 'Lưu múi giờ' })).toHaveCount(0);
  });

test('true Rules-only runtime exposes WB-09 while Dashboard and Batch 3 routes return 404', async ({ page }) => {
  await installBatch3MockApi(page, {
    mountBatch3: false,
    onCustomRoute: async ({ route, path, method }) => {
      if (path === '/api/v1/rules' && method === 'GET') {
        await route.fulfill({
          status: 200,
          headers: AUTH_HEADERS,
          body: JSON.stringify({ items: [], nextCursor: null }),
        });
        return true;
      }
      return false;
    },
  });

  await page.goto('/login');
  await page.locator('#email').fill('batch3@nexa.local');
  await page.locator('#password').fill('TestPassword123!');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();
  await page.getByRole('button', { name: 'Chọn workspace Workspace Beta' }).click();

  const userNav = page.getByRole('navigation', { name: 'Chức năng workspace' });
  await expect(userNav.getByRole('button', { name: 'Luật tự động (WB-09)' })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Dashboards (WB-08)' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Chi tiết thiết bị (WB-06)' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Hồ sơ & Audit (WB-12)' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Push & Chẩn đoán (WB-15)' })).toHaveCount(0);
  await expect(page.getByRole('button', { name: 'Hộp thư & Sự kiện (WB-11)' })).toHaveCount(0);

  await userNav.getByRole('button', { name: 'Luật tự động (WB-09)' }).click();
  await expect(page.getByText('Chưa có Rule nào thuộc quyền sở hữu của bạn trong workspace này.')).toBeVisible();
});

test('DEMO40-03 immediate 409 lock while slow optional probe is held open, invalidating once and aborting siblings', async ({ page }) => {
  let heldDashboardRoute = null;
  let dashboardAborted = false;
  let restoreMeCountAfterLock = 0;
  let lockedAt = false;

  page.on('requestfailed', (failedReq) => {
    if (new URL(failedReq.url()).pathname === '/api/v1/dashboards') {
      dashboardAborted = true;
    }
  });

  const tracker = await installBatch3MockApi(page, {
    mountBatch3: false,
    onCustomRoute: async ({ route, path, method, invalidateSession }) => {
      if (path === '/api/v1/dashboards' && method === 'GET') {
        heldDashboardRoute = route;
        return true;
      }
      if (path === '/api/v1/me/workspace-notification-preferences' && method === 'GET') {
        lockedAt = true;
        invalidateSession();
        await route.fulfill({
          status: 409,
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({
            error: {
              code: 'AUTH_CONTEXT_MISMATCH',
              message: 'Context mismatch',
              details: {},
              correlationId: '55555555-5555-4555-8555-555555555558',
            },
          }),
        });
        return true;
      }
      return false;
    },
  });

  await page.goto('/login');
  await page.locator('#email').fill('batch3@nexa.local');
  await page.locator('#password').fill('TestPassword123!');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();
  await expect(page.getByRole('button', { name: 'Chọn workspace Workspace Beta' })).toBeVisible();
  const meCallsBeforeSelect = tracker.getMeGetCount();
  await page.getByRole('button', { name: 'Chọn workspace Workspace Beta' }).click();

  // Không đợi probe /dashboards đang treo; phiên phải khóa ngay khi /me/workspace-notification-preferences trả 409.
  await expect(page.getByRole('heading', { name: 'Xác nhận trạng thái phiên' })).toBeVisible();
  await expect(page.getByRole('alert')).toContainText('Phiên đã hết hạn hoặc bị thu hồi. Vui lòng đăng nhập lại.');
  await expect(page.getByRole('navigation', { name: /Chức năng/ })).toHaveCount(0);

  restoreMeCountAfterLock = tracker.getMeGetCount() - meCallsBeforeSelect;
  expect(lockedAt).toBe(true);
  expect(restoreMeCountAfterLock).toBe(1);
  expect(Boolean(heldDashboardRoute)).toBe(true);
  await expect.poll(() => dashboardAborted).toBe(true);
});

test('DEMO40-03 scope fencing ignores stale aborted/401 probes from workspace A after switching to workspace B', async ({ page }) => {
  let resolveSlowWorkspaceA = null;
  const slowWorkspaceAPromise = new Promise((resolve) => {
    resolveSlowWorkspaceA = resolve;
  });

  await installBatch3MockApi(page, {
    mountBatch3: false,
    onCustomRoute: async ({ route, path, method, workspaceHeader }) => {
      if (workspaceHeader === WS_A_ID && path === '/api/v1/dashboards' && method === 'GET') {
        await slowWorkspaceAPromise;
        await route.fulfill({
          status: 401,
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({
            error: {
              code: 'SESSION_EXPIRED',
              message: 'Stale scope A error',
              details: {},
              correlationId: '55555555-5555-4555-8555-555555555559',
            },
          }),
        }).catch(() => {});
        return true;
      }
      if (workspaceHeader === WS_B_ID && path === '/api/v1/rules' && method === 'GET') {
        await route.fulfill({ status: 200, headers: AUTH_HEADERS, body: JSON.stringify({ items: [], nextCursor: null }) });
        return true;
      }
      return false;
    },
  });

  await page.goto('/login');
  await page.locator('#email').fill('batch3@nexa.local');
  await page.locator('#password').fill('TestPassword123!');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();
  await page.getByRole('button', { name: 'Chọn workspace Workspace Alpha' }).click();
  await page.getByRole('button', { name: 'Chuyển workspace' }).click();
  await page.getByRole('button', { name: 'Chọn workspace Workspace Beta' }).click();

  resolveSlowWorkspaceA?.();
  const userNav = page.getByRole('navigation', { name: 'Chức năng workspace' });
  await expect(userNav.getByRole('button', { name: 'Luật tự động (WB-09)' })).toBeVisible();
  await expect(page.getByRole('button', { name: 'Dashboards (WB-08)' })).toHaveCount(0);
  await expect(page.getByRole('heading', { name: 'Workspace Beta' })).toBeVisible();
});

test('041/047/048 Web lane parity: displayTimezone syncs to Operations, Inbox cursor pagination + GET /notifications/{id} + GET /events/{id}, and gated 038 ACK', async ({ page }) => {
  const NOTIF_PUSH_TEST_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa01';
  const NOTIF_EVENT_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa02';
  const FOREIGN_NOTIF_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa99';
  const EVENT_ID_1 = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb01';
  const EVENT_ID_2 = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb02';
  const DELIVERY_ID = 'cccccccc-cccc-4ccc-8ccc-ccccccccccc1';

  let pushTestReadAt = null;
  let pushPrefRevision = 0;
  let pushPrefEnabled = false;
  let pushPrefSeverity = 'INFO';
  const notificationUrls = [];
  const consoleErrors = [];

  const notifPushTest = () => ({
    schemaVersion: 1,
    notificationId: NOTIF_PUSH_TEST_ID,
    kind: 'PUSH_TEST',
    eventId: null,
    workspaceId: WS_A_ID,
    recipientId: USER_ID,
    text: 'Thông báo kiểm thử Push Android',
    target: { type: 'NOTIFICATION', id: NOTIF_PUSH_TEST_ID },
    createdAt: '2026-12-06T10:00:00Z',
    readAt: pushTestReadAt,
    revision: pushTestReadAt ? 2 : 1,
    updatedAt: pushTestReadAt ?? '2026-12-06T10:00:00Z',
    pushTestStatus: {
      status: 'ACCEPTED',
      reasonCode: null,
      attemptCount: 1,
      updatedAt: '2026-12-06T10:00:02Z',
    },
  });
  const notifEvent = {
    schemaVersion: 1,
    notificationId: NOTIF_EVENT_ID,
    kind: 'EVENT',
    eventId: EVENT_ID_1,
    workspaceId: WS_A_ID,
    recipientId: USER_ID,
    text: 'Cảnh báo nhiệt độ vượt ngưỡng',
    target: { type: 'EVENT', id: EVENT_ID_1 },
    createdAt: '2026-12-06T09:50:00Z',
    readAt: null,
    revision: 1,
    updatedAt: '2026-12-06T09:50:00Z',
  };
  const event1 = {
    schemaVersion: 1,
    eventType: 'THRESHOLD_CROSSED',
    workspaceId: WS_A_ID,
    eventId: EVENT_ID_1,
    episodeKey: 'ep-1',
    payloadHash: 'hash-1',
    severity: 'WARNING',
    state: 'OPEN',
    ruleId: 'dddddddd-dddd-4ddd-8ddd-dddddddddd01',
    deviceId: 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee01',
    createdAt: '2026-12-06T09:50:00Z',
    acknowledgedAt: null,
    acknowledgedBy: null,
    resolvedAt: null,
    resolvedBy: null,
    resolutionReason: null,
    revision: 1,
    updatedAt: '2026-12-06T09:50:00Z',
  };
  const event2 = {
    ...event1,
    eventId: EVENT_ID_2,
    episodeKey: 'ep-2',
    severity: 'CRITICAL',
    createdAt: '2026-12-06T09:40:00Z',
  };

  await installBatch3MockApi(page, {
    mountBatch3: true,
    onCustomRoute: async ({ route, path, method, req }) => {
      const parsedUrl = new URL(req.url());
      if (path === '/api/v1/dashboards' && method === 'GET') {
        await route.fulfill({ status: 200, headers: AUTH_HEADERS, body: JSON.stringify({ items: [], nextCursor: null }) });
        return true;
      }
      if (path === '/api/v1/me/workspace-notification-preferences') {
        if (method === 'GET') {
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              workspaceId: WS_A_ID,
              pushEnabled: pushPrefEnabled,
              minSeverity: pushPrefSeverity,
              revision: pushPrefRevision,
              effectiveAt: pushPrefRevision > 1 ? '2026-12-06T10:05:00Z' : null,
            }),
          });
          return true;
        }
        if (method === 'PATCH') {
          const body = req.postDataJSON();
          pushPrefEnabled = body.pushEnabled ?? pushPrefEnabled;
          pushPrefSeverity = body.minSeverity ?? pushPrefSeverity;
          pushPrefRevision += 1;
          await route.fulfill({
            status: 200,
            headers: AUTH_HEADERS,
            body: JSON.stringify({
              workspaceId: WS_A_ID,
              pushEnabled: pushPrefEnabled,
              minSeverity: pushPrefSeverity,
              revision: pushPrefRevision,
              effectiveAt: '2026-12-06T10:05:00Z',
            }),
          });
          return true;
        }
      }
      if (path === '/api/v1/push-deliveries' && method === 'GET') {
        await route.fulfill({
          status: 200,
          headers: AUTH_HEADERS,
          body: JSON.stringify({
            items: [
              {
                deliveryId: DELIVERY_ID,
                workspaceId: WS_A_ID,
                createdAt: '2026-12-06T10:00:00Z',
                status: 'ACCEPTED',
                reasonCode: null,
                attemptCount: 1,
                nextAttemptAt: null,
                expiresAt: '2026-12-06T11:00:00Z',
                updatedAt: '2026-12-06T10:00:02Z',
                revision: 2,
                attempts: [
                  {
                    attemptNo: 1,
                    startedAt: '2026-12-06T10:00:01Z',
                    finishedAt: '2026-12-06T10:00:02Z',
                    httpStatus: 200,
                    errorCode: null,
                    latencyMs: 95,
                    resultKnown: true,
                  },
                ],
              },
            ],
            nextCursor: null,
          }),
        });
        return true;
      }
      if (path === '/api/v1/notifications' && method === 'GET') {
        notificationUrls.push(req.url());
        const cursor = parsedUrl.searchParams.get('cursor');
        await route.fulfill({
          status: 200,
          headers: AUTH_HEADERS,
          body: JSON.stringify(
            cursor === 'page-2'
              ? { items: [notifEvent], nextCursor: null }
              : { items: [notifPushTest()], nextCursor: 'page-2' },
          ),
        });
        return true;
      }
      if (path === `/api/v1/notifications/${NOTIF_PUSH_TEST_ID}` && method === 'GET') {
        await route.fulfill({ status: 200, headers: AUTH_HEADERS, body: JSON.stringify(notifPushTest()) });
        return true;
      }
      if (path === `/api/v1/notifications/${NOTIF_EVENT_ID}` && method === 'GET') {
        await route.fulfill({ status: 200, headers: AUTH_HEADERS, body: JSON.stringify(notifEvent) });
        return true;
      }
      if (path === `/api/v1/notifications/${FOREIGN_NOTIF_ID}` && method === 'GET') {
        await route.fulfill({
          status: 404,
          headers: AUTH_HEADERS,
          body: JSON.stringify({ error: { code: 'RESOURCE_NOT_FOUND', message: 'hidden', details: {}, correlationId: NOTIF_EVENT_ID } }),
        });
        return true;
      }
      if (path === `/api/v1/notifications/${NOTIF_PUSH_TEST_ID}/read` && method === 'POST') {
        pushTestReadAt = '2026-12-06T10:10:00Z';
        await route.fulfill({ status: 200, headers: AUTH_HEADERS, body: JSON.stringify(notifPushTest()) });
        return true;
      }
      if (path === '/api/v1/events' && method === 'GET') {
        const cursor = parsedUrl.searchParams.get('cursor');
        await route.fulfill({
          status: 200,
          headers: AUTH_HEADERS,
          body: JSON.stringify(
            cursor === 'ev-2'
              ? { items: [event2], nextCursor: null }
              : { items: [event1], nextCursor: 'ev-2' },
          ),
        });
        return true;
      }
      if (path === `/api/v1/events/${EVENT_ID_1}` && method === 'GET') {
        await route.fulfill({ status: 200, headers: AUTH_HEADERS, body: JSON.stringify(event1) });
        return true;
      }
      if (path === `/api/v1/events/${EVENT_ID_1}/ack` && method === 'POST') {
        await route.fulfill({ status: 404, body: '' });
        return true;
      }
      return false;
    },
  });

  await page.goto('/login');
  await page.locator('#email').fill('batch3@nexa.local');
  await page.locator('#password').fill('TestPassword123!');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();
  await page.getByRole('button', { name: 'Chọn workspace Workspace Alpha' }).click();

  page.on('console', (msg) => {
    if (msg.type() === 'error') {
      const text = msg.text();
      if (!/^Failed to load resource: the server responded with a status of (404|405)\b/.test(text)) {
        consoleErrors.push(text);
      }
    }
  });
  page.on('pageerror', (err) => consoleErrors.push(String(err)));

  const adminNav = page.getByRole('navigation', { name: 'Chức năng quản trị workspace' });

  // 1. 041: Cập nhật displayTimezone sang UTC -> kiểm tra tab Vận hành & Lịch sử (014-019) tự đồng bộ UTC.
  await adminNav.getByRole('button', { name: 'Hồ sơ & Audit (WB-12)' }).click();
  await page.getByLabel(/Múi giờ hiển thị IANA/).fill('UTC');
  await page.getByRole('button', { name: 'Lưu múi giờ' }).click();
  await expect(page.locator('.auth-session-summary')).toContainText('UTC');

  await adminNav.getByRole('button', { name: 'Vận hành & Lịch sử (014–019)' }).click();
  await expect(page.getByRole('heading', { name: 'Vận hành Thiết bị, Lịch sử & Điều khiển' })).toBeVisible();
  await expect(page.getByText('Múi giờ: UTC')).toBeVisible();

  // 2. 048: Mở WB-15 cập nhật preference & xem Push Delivery table + nút Xóa bộ lọc.
  await adminNav.getByRole('button', { name: 'Push & Chẩn đoán (WB-15)' }).click();
  await expect(page.getByText(DELIVERY_ID)).toBeVisible();
  await expect(page.getByRole('button', { name: 'Xóa bộ lọc' })).toBeVisible();
  await page.getByRole('checkbox').check();
  await page.getByRole('button', { name: /Lưu cài đặt push/ }).click();
  await expect(page.getByText(/Đang BẬT cho workspace này/)).toBeVisible();

  // 3. 047/038: Mở WB-11 -> phân trang cursor, Xem chi tiết GET /notifications/{id}, mở Event gốc GET /events/{id},
  //    kiểm tra 404 concealment, đánh dấu đã đọc tường minh và ACK unmounted -> BLOCKED_DEPENDENCY.
  await adminNav.getByRole('button', { name: 'Hộp thư & Sự kiện (WB-11)' }).click();
  await expect(page.getByText('Thông báo kiểm thử Push Android')).toBeVisible();
  await page.getByRole('button', { name: 'Tải thêm thông báo' }).click();
  await expect(page.getByText('Cảnh báo nhiệt độ vượt ngưỡng')).toBeVisible();

  await page.getByRole('button', { name: 'Xem chi tiết' }).first().click();
  await expect(page.getByRole('region', { name: 'Chi tiết thông báo (FEAT-TN-047)' })).toBeVisible();
  await expect(page.getByRole('region', { name: 'Chi tiết thông báo (FEAT-TN-047)' })).toContainText('ACCEPTED (1/4)');
  // Chưa tự ghi readAt khi chỉ mở xem chi tiết.
  await expect(page.getByRole('region', { name: 'Chi tiết thông báo (FEAT-TN-047)' })).toContainText('null (chưa đọc)');

  await page.getByRole('button', { name: 'Xem chi tiết' }).nth(1).click();
  await page.getByRole('button', { name: 'Xem Event gốc (GET /events/id)' }).click();
  await expect(page.getByRole('region', { name: 'Chi tiết thông báo (FEAT-TN-047)' })).toContainText('Event gốc:');
  await expect(page.getByRole('region', { name: 'Chi tiết thông báo (FEAT-TN-047)' })).toContainText('THRESHOLD_CROSSED');

  await page.getByLabel('UUID thông báo cần mở (FEAT-TN-047)').fill(FOREIGN_NOTIF_ID);
  await page.getByRole('button', { name: 'Mở thông báo theo UUID' }).click();
  await expect(page.getByText(/404: Thông báo không tồn tại/)).toBeVisible();

  // Mở lại thông báo PUSH_TEST và bấm Đánh dấu đã đọc từ chính thẻ chi tiết -> thẻ chi tiết cập nhật readAt và ẩn nút Đánh dấu đã đọc.
  await page.getByRole('button', { name: 'Xem chi tiết' }).first().click();
  const detailRegion = page.getByRole('region', { name: 'Chi tiết thông báo (FEAT-TN-047)' });
  await expect(detailRegion.getByRole('button', { name: 'Đánh dấu đã đọc' })).toBeVisible();
  await detailRegion.getByRole('button', { name: 'Đánh dấu đã đọc' }).click();
  await expect(page.getByText(/Đã cập nhật mốc readAt/)).toBeVisible();
  await expect(detailRegion).not.toContainText('null (chưa đọc)');
  await expect(detailRegion.getByRole('button', { name: 'Đánh dấu đã đọc' })).toHaveCount(0);

  await page.getByRole('button', { name: 'Tải thêm sự kiện' }).click();
  await expect(page.getByText('CRITICAL')).toBeVisible();

  await page.getByRole('button', { name: 'Xác nhận (ACK)' }).first().click();
  await expect(page.getByText(/BLOCKED_DEPENDENCY/).first()).toBeVisible();

  // Kiểm tra responsive trên viewport 320px không bị tràn ngang ở WB-11.
  await page.setViewportSize({ width: 320, height: 740 });
  const overflowPx = await page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
  expect(overflowPx).toBeLessThanOrEqual(1);

  expect(consoleErrors).toEqual([]);
});

test('041/047/048 extended parity: Dashboard select keeps Asia/Ho_Chi_Minh, WB-12 Audit clear filter, WB-15 frozen cursor filter, and 401 lock on mark-read', async ({ page }) => {
  const NOTIF_DEV_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa11';
  const DEVICE_ID = 'eeeeeeee-eeee-4eee-8eee-eeeeeeeeee11';
  const EVENT_ID = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb11';
  const TEMPLATE_VER_ID = 'ffffffff-ffff-4fff-8fff-ffffffffffff';
  const deliveryQueries = [];
  let invalidatedByServer = false;

  await installBatch3MockApi(page, {
    mountBatch3: true,
    onCustomRoute: async ({ route, path, method, req, invalidateSession }) => {
      const url = new URL(req.url());
      if (path === '/api/v1/dashboards' && method === 'GET') {
        await route.fulfill({ status: 200, headers: AUTH_HEADERS, body: JSON.stringify({ items: [], nextCursor: null }) });
        return true;
      }
      if (path === '/api/v1/rules' && method === 'GET') {
        await route.fulfill({ status: 200, headers: AUTH_HEADERS, body: JSON.stringify({ items: [], nextCursor: null }) });
        return true;
      }
      if (path === '/api/v1/push-deliveries' && method === 'GET') {
        const statusParam = url.searchParams.get('status') ?? '';
        const cursor = url.searchParams.get('cursor');
        deliveryQueries.push({ status: statusParam, cursor });
        await route.fulfill({
          status: 200,
          headers: AUTH_HEADERS,
          body: JSON.stringify(
            cursor === 'diag-p2'
              ? { items: [], nextCursor: null }
              : {
                items: [
                  {
                    deliveryId: 'cccccccc-cccc-4ccc-8ccc-ccccccccccc9',
                    workspaceId: WS_A_ID,
                    createdAt: '2026-12-06T10:00:00Z',
                    status: 'ACCEPTED',
                    reasonCode: null,
                    attemptCount: 1,
                    nextAttemptAt: null,
                    expiresAt: '2026-12-06T11:00:00Z',
                    updatedAt: '2026-12-06T10:00:02Z',
                    revision: 2,
                    attempts: [],
                  },
                ],
                nextCursor: 'diag-p2',
              },
          ),
        });
        return true;
      }
      if (path === '/api/v1/notifications' && method === 'GET') {
        await route.fulfill({
          status: 200,
          headers: AUTH_HEADERS,
          body: JSON.stringify({
            items: [
              {
                schemaVersion: 1,
                notificationId: NOTIF_DEV_ID,
                kind: 'EVENT',
                eventId: EVENT_ID,
                workspaceId: WS_A_ID,
                recipientId: USER_ID,
                text: 'Cảnh báo thiết bị đích',
                target: { type: 'DEVICE', id: DEVICE_ID },
                createdAt: '2026-12-06T09:50:00Z',
                readAt: null,
                revision: 1,
                updatedAt: '2026-12-06T09:50:00Z',
              },
            ],
            nextCursor: null,
          }),
        });
        return true;
      }
      if (path === `/api/v1/notifications/${NOTIF_DEV_ID}` && method === 'GET') {
        await route.fulfill({
          status: 200,
          headers: AUTH_HEADERS,
          body: JSON.stringify({
            schemaVersion: 1,
            notificationId: NOTIF_DEV_ID,
            kind: 'EVENT',
            eventId: EVENT_ID,
            workspaceId: WS_A_ID,
            recipientId: USER_ID,
            text: 'Cảnh báo thiết bị đích',
            target: { type: 'DEVICE', id: DEVICE_ID },
            createdAt: '2026-12-06T09:50:00Z',
            readAt: null,
            revision: 1,
            updatedAt: '2026-12-06T09:50:00Z',
          }),
        });
        return true;
      }
      if (path === `/api/v1/devices/${DEVICE_ID}` && method === 'GET') {
        await route.fulfill({
          status: 200,
          headers: AUTH_HEADERS,
          body: JSON.stringify({
            id: DEVICE_ID,
            workspaceId: WS_A_ID,
            ownerId: USER_ID,
            templateVersionId: TEMPLATE_VER_ID,
            serial: 'SN-TARGET-01',
            name: 'Cảm biến đích A1',
            model: 'NX-TH-1',
            room: null,
            tags: [],
            lifecycle: 'ACTIVE',
            connectivity: 'ONLINE',
            lastSeen: '2026-12-06T09:55:00Z',
            firmwareVersion: '1.0.0',
            firmwareDigest: null,
            hardwareRevision: null,
            credentialStatus: 'ACTIVE',
            maintenance: 'NONE',
            capabilities: [],
            revision: 1,
            createdAt: '2026-12-01T00:00:00Z',
            updatedAt: '2026-12-06T09:55:00Z',
            snapshotAt: '2026-12-06T09:55:00Z',
            templateSnapshot: {
              id: TEMPLATE_VER_ID,
              schemaVersion: 1,
              model: 'NX-TH-1',
              streams: [{ key: 'temp', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: '°C' }],
              commands: [],
            },
          }),
        });
        return true;
      }
      if (path === `/api/v1/notifications/${NOTIF_DEV_ID}/read` && method === 'POST') {
        invalidatedByServer = true;
        invalidateSession();
        await route.fulfill({
          status: 401,
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({
            error: {
              code: 'SESSION_REVOKED',
              message: 'Revoked',
              details: {},
              correlationId: '55555555-5555-4555-8555-555555555599',
            },
          }),
        });
        return true;
      }
      return false;
    },
  });

  await page.goto('/login');
  await page.locator('#email').fill('batch3@nexa.local');
  await page.locator('#password').fill('TestPassword123!');
  await page.getByRole('button', { name: 'Đăng nhập' }).click();
  await page.getByRole('button', { name: 'Chọn workspace Workspace Alpha' }).click();

  const adminNav = page.getByRole('navigation', { name: 'Chức năng quản trị workspace' });

  // Dashboard select phản ánh chính xác Asia/Ho_Chi_Minh từ /me thay vì rơi về option đầu tiên.
  await adminNav.getByRole('button', { name: 'Dashboards (WB-08)' }).click();
  await expect(page.getByLabel('Múi giờ')).toHaveValue('Asia/Ho_Chi_Minh');

  // WB-12 Audit có nút Xóa bộ lọc.
  await adminNav.getByRole('button', { name: 'Hồ sơ & Audit (WB-12)' }).click();
  await expect(page.getByRole('button', { name: 'Xóa bộ lọc' })).toBeVisible();

  // WB-15: đổi select status chưa bấm Áp dụng bộ lọc rồi bấm Tải thêm delivery -> vẫn gửi status rỗng đã đóng băng từ trang 1.
  await adminNav.getByRole('button', { name: 'Push & Chẩn đoán (WB-15)' }).click();
  await expect(page.getByRole('button', { name: 'Tải thêm delivery' })).toBeVisible();
  await page.getByLabel('Trạng thái (status)').selectOption('FAILED');
  await page.getByRole('button', { name: 'Tải thêm delivery' }).click();
  await expect.poll(() => deliveryQueries.find((q) => q.cursor === 'diag-p2')).toEqual({
    status: '',
    cursor: 'diag-p2',
  });

  // WB-11: target DEVICE mở chi tiết GET /devices/{id}, sau đó 401 ở POST /read khóa phiên ngay.
  await adminNav.getByRole('button', { name: 'Hộp thư & Sự kiện (WB-11)' }).click();
  await page.getByRole('button', { name: 'Xem chi tiết' }).first().click();
  await page.getByRole('button', { name: 'Xem thiết bị đích (GET /devices/id)' }).click();
  await expect(page.getByText('Cảm biến đích A1')).toBeVisible();

  await page.getByRole('button', { name: 'Đánh dấu đã đọc' }).first().click();
  await expect.poll(() => invalidatedByServer).toBe(true);
  await expect(page.getByRole('heading', { name: 'Xác nhận trạng thái phiên' })).toBeVisible();
});
