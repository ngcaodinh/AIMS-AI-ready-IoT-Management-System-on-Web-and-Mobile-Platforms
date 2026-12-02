import { expect, test } from '@playwright/test';
import {
  WORKSPACE_LAB_E2E_TIMEOUT_MS,
  createGenuineResponseGate,
  createLabFixtureState,
  createRuntimeObserver,
  extractWorkspaceIds,
  fillSecretSafely,
  startWorkspaceLabFixture,
  stopWorkspaceLabFixture,
  triggerPickerFocusResume,
} from './workspace_isolation_helpers.mjs';

/**
 * Đăng nhập trên `/login` bằng tài khoản fixture trong RAM và trả về UUID cặp workspace khi cần.
 * Input
 * Param: page — tab Chrome đang mở gốc ứng dụng Vite.
 * Param: email — địa chỉ synthetic do fixture owner cấp.
 * Param: password — mật khẩu synthetic giữ trong RAM, được điền qua `fillSecretSafely`.
 * Param: expectEmptyPicker — true khi tài khoản không có workspace (index 3); false cho tài khoản A/B (index 0).
 * Output: `{ workspaceAId, workspaceBId }` cho tài khoản có workspace, hoặc `null` khi picker rỗng.
 * Errors: thất bại assertion nếu status login/me/workspaces hoặc trạng thái picker không khớp.
 */
async function signInAndAwaitPicker(page, email, password, expectEmptyPicker = false) {
  const loginPromise = page.waitForResponse(
    /** Chỉ bắt response POST login của đúng lần đăng nhập hiện tại. */
    (response) => response.request().method() === 'POST'
      && new URL(response.url()).pathname === '/api/v1/auth/login',
  );
  const mePromise = page.waitForResponse(
    /** Chỉ bắt response GET /me xác nhận phiên ngay sau login (bỏ qua probe readiness không có header context). */
    (response) => response.request().method() === 'GET'
      && new URL(response.url()).pathname === '/api/v1/me'
      && Boolean(response.request().headers()['x-auth-context-id']),
  );
  const workspacesPromise = page.waitForResponse(
    /** Chỉ bắt response GET /workspaces nạp danh sách workspace thật từ PostgreSQL. */
    (response) => response.request().method() === 'GET'
      && new URL(response.url()).pathname === '/api/v1/workspaces',
  );

  await page.getByRole('textbox', { name: 'Email' }).fill(email);
  await fillSecretSafely(page.getByRole('textbox', { name: 'Mật khẩu' }), password);
  await page.getByRole('button', { name: 'Đăng nhập', exact: true }).click();

  const [loginResponse, meResponse, workspacesResponse] = await Promise.all([
    loginPromise,
    mePromise,
    workspacesPromise,
  ]);
  expect(loginResponse.status()).toBe(200);
  expect(meResponse.status()).toBe(200);
  expect(workspacesResponse.status()).toBe(200);

  await expect(page.locator('.auth-card[data-state="picker"]')).toBeVisible();
  await expect(page.getByRole('heading', { name: 'Chọn workspace', exact: true })).toBeVisible();

  if (expectEmptyPicker) {
    await expect(page.getByRole('heading', { name: 'Không có workspace khả dụng', exact: true })).toBeVisible();
    return null;
  }

  const workspacesBody = await workspacesResponse.json();
  return extractWorkspaceIds(workspacesBody);
}

/**
 * Thực hiện đăng xuất qua UI thật và xác minh API trả 204 rỗng cùng cookie phiên bị xóa sạch.
 * Input
 * Param: page — tab Chrome đang ở màn picker hoặc selected.
 * Errors: thất bại assertion nếu response không phải 204 rỗng hoặc form đăng nhập không hiển thị.
 */
async function signOutThroughUi(page) {
  const logoutResponsePromise = page.waitForResponse(
    /** Bắt đúng POST logout do nút Đăng xuất phát ra. */
    (response) => response.request().method() === 'POST'
      && new URL(response.url()).pathname === '/api/v1/auth/logout',
  );
  await page.getByRole('button', { name: 'Đăng xuất', exact: true }).click();
  const logoutResponse = await logoutResponsePromise;
  expect(logoutResponse.status()).toBe(204);
  expect((await logoutResponse.body()).byteLength).toBe(0);

  const remainingCookies = await page.context().cookies('http://localhost:5173/api/v1/me');
  expect(remainingCookies.some(
    /** Kiểm tra cookie phiên HttpOnly không còn trong jar sau 204 logout. */
    (cookie) => cookie.name === 'iot_session',
  )).toBe(false);
  await expect(page.getByRole('textbox', { name: 'Email' })).toBeVisible();
}

/**
 * Kiểm tra cuối ca: không có pageerror, không rò secret vào console và không có console.error bất thường.
 * Input
 * Param: observer — bộ quan sát canary và lỗi runtime của ca test.
 */
function assertRuntimeClean(observer) {
  const summary = observer.verifyClean();
  expect(summary.leaked).toBe(false);
  expect(summary.overflowed).toBe(false);
  expect(summary.invalidInput).toBe(false);
  expect(summary.pageErrorCount).toBe(0);
}

/**
 * Thu hồi route, tab phụ và phiên CDP an toàn trong khối `finally` mà không che lỗi chính của test.
 * Input
 * Param: page — tab Chrome chính của kịch bản.
 * Param: cdpSession — phiên CDP đã mở (nếu có) để gỡ rule mạng.
 * Param: secondTab — tab Chrome thứ hai trong kịch bản liên tab (nếu có).
 * Side effects: gỡ toàn bộ route handler, xóa rule CDP, tách CDP session và đóng tab phụ.
 */
async function cleanupBrowserResources(page, cdpSession, secondTab) {
  try {
    await page.unrouteAll({ behavior: 'ignoreErrors' });
  } catch {
    // Page có thể đã đóng nếu lỗi phát sinh trong quá trình teardown Playwright.
  }
  if (secondTab) {
    try {
      await secondTab.close();
    } catch {
      // Bỏ qua nếu tab phụ đã được đóng trước đó.
    }
  }
  if (cdpSession) {
    try {
      await cdpSession.send('Network.emulateNetworkConditionsByRule', {
        offline: false,
        matchedNetworkConditions: [],
      });
    } catch {
      // Bỏ qua nếu target CDP đã đóng cùng browser.
    }
    try {
      await cdpSession.detach();
    } catch {
      // Bỏ qua nếu CDP session đã tự ngắt trước khi detach.
    }
  }
}

test(
  'active workspace picker discards delayed real A response across A->B->A switches',
  /**
   * Chứng minh với API + PostgreSQL + Chrome thật rằng response A đầu đến trễ trong chuỗi A→B→A
   * (cả bằng CDP per-URL latency trước A2 lẫn bằng genuine response bị giữ qua A2) đều bị contextGeneration loại bỏ.
   * Input
   * Param: page — tab Chrome Playwright chính của ca kiểm thử.
   * Param: context — BrowserContext dùng để mở CDP session và kích hoạt tab focus resume.
   * Side effects: khởi chạy `run_browser_e2e_lab.mjs` và dọn sạch fixture/role trong `finally`.
   */
  async ({ page, context }) => {
    test.setTimeout(WORKSPACE_LAB_E2E_TIMEOUT_MS);
    const labState = createLabFixtureState();
    const observer = createRuntimeObserver();
    let cdpSession;
    let responseGate;

    try {
      await startWorkspaceLabFixture(labState);
      observer.attachPage(page);
      observer.trackSecret(labState.credentials.password);

      await page.goto('/login');
      const { workspaceAId, workspaceBId } = await signInAndAwaitPicker(
        page,
        labState.credentials.emails[0],
        labState.credentials.password,
      );

      // Chặng 1 (CDP Network.emulateNetworkConditionsByRule): trì hoãn request thật tới A (7000ms < 15000ms timeout).
      cdpSession = await context.newCDPSession(page);
      await cdpSession.send('Network.enable');
      await cdpSession.send('Network.emulateNetworkConditionsByRule', {
        offline: false,
        matchedNetworkConditions: [
          {
            urlPattern: `http://localhost:5173/api/v1/workspaces/${workspaceAId}`,
            latency: 7_000,
            downloadThroughput: -1,
            uploadThroughput: -1,
          },
        ],
      });

      const workspaceAUrl = `/api/v1/workspaces/${workspaceAId}`;
      const workspaceBUrl = `/api/v1/workspaces/${workspaceBId}`;
      let a1Settled = false;
      const a1ResponsePromise = page.waitForResponse(
        /** Chờ response thật đầu tiên của workspace A (sẽ trễ ~7 giây). */
        (response) => response.request().method() === 'GET'
          && new URL(response.url()).pathname === workspaceAUrl,
      ).then(
        /** Đánh dấu thời điểm response A1 thật sự quay về trình duyệt. */
        (response) => {
          a1Settled = true;
          return response;
        },
      );

      await page.getByRole('button', { name: 'Chọn workspace Phòng vận hành A', exact: true }).click();
      await page.waitForTimeout(200);
      expect(a1Settled).toBe(false);
      await expect(page.locator('.auth-card[data-state="selected"]')).toHaveCount(0);

      // Focus resume gọi coordinator.invalidate() + coordinator.restore(), tăng generation và khôi phục picker.
      await triggerPickerFocusResume(page, context);

      // Chọn B và xác nhận B (USER) hiển thị đầy đủ trong khi A1 vẫn đang chờ.
      const bResponsePromise = page.waitForResponse(
        /** Bắt response thật của workspace B để đối soát thứ tự trước khi A1 về. */
        (response) => response.request().method() === 'GET'
          && new URL(response.url()).pathname === workspaceBUrl,
      );
      await page.getByRole('button', { name: 'Chọn workspace Nhà kính B', exact: true }).click();
      const bResponse = await bResponsePromise;
      expect(bResponse.status()).toBe(200);
      await expect(page.locator('.auth-card[data-state="selected"]')).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Nhà kính B', exact: true })).toBeVisible();
      await expect(page.getByRole('status').filter({ hasText: 'Đã xác minh quyền thành viên của bạn.' })).toBeVisible();
      await expect(page.locator('.auth-card')).not.toContainText('Phòng vận hành A');
      await expect(page.getByRole('button', { name: 'Templates (WB-03)', exact: true })).toHaveCount(0);
      expect(a1Settled).toBe(false);

      // Quay lại picker rồi chờ khoảng cách >= 1.5s trước khi chọn A2 để tách hẳn cửa sổ quan sát giữa A1 và A2.
      await page.getByRole('button', { name: 'Chuyển workspace', exact: true }).click();
      await expect(page.locator('.auth-card[data-state="picker"]')).toBeVisible();
      await page.waitForTimeout(1_500);

      const a2ResponsePromise = page.waitForResponse(
        /** Bắt response thật của lượt chọn A2 sau khi A1 đã về (trễ hơn A1 >= 1.5s dưới cùng rule CDP). */
        (response) => response.request().method() === 'GET'
          && new URL(response.url()).pathname === workspaceAUrl
          && a1Settled,
      );
      await page.getByRole('button', { name: 'Chọn workspace Phòng vận hành A', exact: true }).click();

      // Khi A1 thật sự trả HTTP 200 trong lúc A2 đang chờ, UI tuyệt đối không được mở sớm từ A1.
      const a1Response = await a1ResponsePromise;
      expect(a1Response.status()).toBe(200);
      await page.waitForTimeout(150);
      await expect(page.locator('.auth-card[data-state="selected"]')).toHaveCount(0);
      await expect(page.locator('.auth-card[data-state="picker"]')).toBeVisible();
      await expect(page.locator('.auth-progress')).toContainText('Đang xử lý');

      // Chỉ khi A2 thật sự trả HTTP 200 thì Phòng vận hành A (ADMIN) mới được phép render.
      const a2Response = await a2ResponsePromise;
      expect(a2Response.status()).toBe(200);
      await expect(page.locator('.auth-card[data-state="selected"]')).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Phòng vận hành A', exact: true })).toBeVisible();
      await expect(page.getByRole('status').filter({ hasText: 'Đã xác minh quyền quản trị viên của bạn.' })).toBeVisible();
      await expect(page.locator('.auth-notice.auth-error')).toHaveCount(0);

      // Xóa rule CDP trước khi sang chặng 2.
      await cdpSession.send('Network.emulateNetworkConditionsByRule', {
        offline: false,
        matchedNetworkConditions: [],
      });

      // Chặng 2: giữ nguyên một response HTTP 200 thật của A1 qua route.fetch() và chỉ nhả SAU KHI A2 đã hoàn tất.
      await page.getByRole('button', { name: 'Chuyển workspace', exact: true }).click();
      await expect(page.locator('.auth-card[data-state="picker"]')).toBeVisible();

      responseGate = createGenuineResponseGate();
      await page.route(`**/api/v1/workspaces/${workspaceAId}`, responseGate.handleRoute);

      await page.getByRole('button', { name: 'Chọn workspace Phòng vận hành A', exact: true }).click();
      expect(await responseGate.waitFetched()).toBe(200);

      await triggerPickerFocusResume(page, context);
      await page.getByRole('button', { name: 'Chọn workspace Nhà kính B', exact: true }).click();
      await expect(page.getByRole('heading', { name: 'Nhà kính B', exact: true })).toBeVisible();

      await page.getByRole('button', { name: 'Chuyển workspace', exact: true }).click();
      await expect(page.locator('.auth-card[data-state="picker"]')).toBeVisible();
      await page.getByRole('button', { name: 'Chọn workspace Phòng vận hành A', exact: true }).click();
      await expect(page.getByRole('heading', { name: 'Phòng vận hành A', exact: true })).toBeVisible();
      await expect(page.getByRole('status').filter({ hasText: 'Đã xác minh quyền quản trị viên của bạn.' })).toBeVisible();

      // Nhả response HTTP 200 thật cũ của A1 sau khi A2 đã xong; UI phải giữ nguyên A2 không đổi/không lỗi.
      responseGate.release();
      await page.waitForTimeout(300);
      await expect(page.locator('.auth-card[data-state="selected"]')).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Phòng vận hành A', exact: true })).toBeVisible();
      await expect(page.locator('.auth-notice.auth-error')).toHaveCount(0);
      expect(responseGate.getMatchedCount()).toBe(2);

      assertRuntimeClean(observer);
    } finally {
      responseGate?.dispose();
      await cleanupBrowserResources(page, cdpSession, undefined);
      observer.dispose();
      await stopWorkspaceLabFixture(labState);
    }
  },
);

test(
  'logout and re-login block stale workspace A renders across delayed responses and tabs',
  /**
   * Chứng minh với API + PostgreSQL + Chrome thật rằng sau khi đăng xuất và đăng nhập tài khoản khác:
   * (1) response HTTP 200 thật cũ từ phiên trước không render workspace A vào phiên mới,
   * (2) request cũ bị trễ dẫn đến 401/404 từ server không làm văng phiên mới, và
   * (3) đăng xuất + đăng nhập ở tab thứ hai lập tức khóa tab thứ nhất khỏi workspace A cũ.
   * Input
   * Param: page — tab Chrome chính.
   * Param: context — BrowserContext dùng để giữ cookie jar chung cho kiểm thử liên tab và CDP.
   * Side effects: khởi chạy `run_browser_e2e_lab.mjs` và dọn sạch fixture/role trong `finally`.
   */
  async ({ page, context }) => {
    test.setTimeout(WORKSPACE_LAB_E2E_TIMEOUT_MS);
    const labState = createLabFixtureState();
    const observer = createRuntimeObserver();
    let cdpSession;
    let responseGate;
    let secondTab;

    try {
      await startWorkspaceLabFixture(labState);
      observer.attachPage(page);
      observer.trackSecret(labState.credentials.password);

      const adminEmail = labState.credentials.emails[0];
      const emptyEmail = labState.credentials.emails[3];
      const password = labState.credentials.password;

      await page.goto('/login');
      const { workspaceAId } = await signInAndAwaitPicker(page, adminEmail, password);

      // Phần 1: Giữ response HTTP 200 thật của Workspace A từ phiên 1, đăng xuất, đăng nhập tài khoản không workspace, rồi nhả 200 cũ.
      responseGate = createGenuineResponseGate();
      await page.route(`**/api/v1/workspaces/${workspaceAId}`, responseGate.handleRoute);
      await page.getByRole('button', { name: 'Chọn workspace Phòng vận hành A', exact: true }).click();
      expect(await responseGate.waitFetched()).toBe(200);

      await triggerPickerFocusResume(page, context);
      await signOutThroughUi(page);

      await signInAndAwaitPicker(page, emptyEmail, password, true);
      responseGate.release();
      await page.waitForTimeout(300);

      await expect(page.locator('.auth-card[data-state="picker"]')).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Không có workspace khả dụng', exact: true })).toBeVisible();
      await expect(page.locator('.auth-description')).toContainText(emptyEmail);
      await expect(page.locator('.auth-card')).not.toContainText('Phòng vận hành A');
      await expect(page.locator('.auth-card')).not.toContainText(adminEmail);
      await expect(page.locator('.auth-notice.auth-error')).toHaveCount(0);

      await page.unroute(`**/api/v1/workspaces/${workspaceAId}`);
      responseGate.dispose();
      responseGate = undefined;

      // Phần 2: Request thật bị trễ bằng CDP qua lúc logout/re-login (trả 200 nếu gửi trước logout hoặc 401/404 nếu gửi sau) không được render A hay đá phiên mới.
      await signOutThroughUi(page);
      await signInAndAwaitPicker(page, adminEmail, password);

      cdpSession = await context.newCDPSession(page);
      await cdpSession.send('Network.enable');
      await cdpSession.send('Network.emulateNetworkConditionsByRule', {
        offline: false,
        matchedNetworkConditions: [
          {
            urlPattern: `http://localhost:5173/api/v1/workspaces/${workspaceAId}`,
            latency: 6_500,
            downloadThroughput: -1,
            uploadThroughput: -1,
          },
        ],
      });

      const delayedStaleResponsePromise = page.waitForResponse(
        /** Chờ response thật (200 nếu server xử lý trước logout, hoặc 401/404 nếu sau logout) của request phiên cũ. */
        (response) => response.request().method() === 'GET'
          && new URL(response.url()).pathname === `/api/v1/workspaces/${workspaceAId}`,
      );
      await page.getByRole('button', { name: 'Chọn workspace Phòng vận hành A', exact: true }).click();
      await page.waitForTimeout(200);
      await triggerPickerFocusResume(page, context);
      await signOutThroughUi(page);
      await signInAndAwaitPicker(page, emptyEmail, password, true);

      const delayedStaleResponse = await delayedStaleResponsePromise;
      expect([200, 401, 404]).toContain(delayedStaleResponse.status());
      await page.waitForTimeout(300);

      await expect(page.locator('.auth-card[data-state="picker"]')).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Không có workspace khả dụng', exact: true })).toBeVisible();
      await expect(page.locator('.auth-description')).toContainText(emptyEmail);
      await expect(page.locator('.auth-notice.auth-error')).toHaveCount(0);

      await cdpSession.send('Network.emulateNetworkConditionsByRule', {
        offline: false,
        matchedNetworkConditions: [],
      });

      // Phần 3: Kiểm thử liên tab — Tab 1 đang mở Workspace A, Tab 2 đăng xuất rồi đăng nhập tài khoản khác.
      await signOutThroughUi(page);
      await signInAndAwaitPicker(page, adminEmail, password);
      await page.getByRole('button', { name: 'Chọn workspace Phòng vận hành A', exact: true }).click();
      await expect(page.locator('.auth-card[data-state="selected"]')).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Phòng vận hành A', exact: true })).toBeVisible();

      secondTab = await context.newPage();
      observer.attachPage(secondTab);
      await secondTab.goto('/login');
      await expect(secondTab.locator('.auth-card[data-state="picker"]')).toBeVisible();

      await signOutThroughUi(secondTab);

      // Storage event phải khóa ngay Tab 1 về màn recovery và xóa sạch dữ liệu Workspace A khỏi DOM.
      await expect(page.locator('.auth-card[data-state="recovery"]')).toBeVisible();
      await expect(page.locator('.auth-card')).not.toContainText('Phòng vận hành A');
      await expect(page.locator('.auth-card')).not.toContainText(adminEmail);

      await signInAndAwaitPicker(secondTab, emptyEmail, password, true);
      await page.reload();
      await expect(page.locator('.auth-card[data-state="picker"]')).toBeVisible();
      await expect(page.getByRole('heading', { name: 'Không có workspace khả dụng', exact: true })).toBeVisible();
      await expect(page.locator('.auth-description')).toContainText(emptyEmail);
      await expect(page.locator('.auth-card')).not.toContainText('Phòng vận hành A');

      assertRuntimeClean(observer);
    } finally {
      responseGate?.dispose();
      await cleanupBrowserResources(page, cdpSession, secondTab);
      observer.dispose();
      await stopWorkspaceLabFixture(labState);
    }
  },
);
