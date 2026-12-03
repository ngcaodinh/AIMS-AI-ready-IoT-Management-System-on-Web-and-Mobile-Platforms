import { readFileSync } from 'node:fs';
import { expect, test } from '@playwright/test';

const CONTEXT_ID = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const INTENT_ID = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
const FIXTURES = JSON.parse(readFileSync(
  new URL('../../contracts/fixtures/auth/workspace-scenarios.json', import.meta.url), 'utf8',
));
const CREATED_WORKSPACE = FIXTURES.scenarios.find(
  /** Lấy DTO tạo thật từ bộ fixture dùng chung để kiểm tra bước đối soát sau POST. */
  ({ id }) => id === 'CT-WORKSPACE-CREATE-SUCCESS',
).response.body;

for (const restorePicker of [false, true]) {
  test(`065 keeps create intent when ${restorePicker ? 'picker restores' : 'form hides'} in flight`,
    /** Điều khiển lần POST đầu bị gián đoạn để kiểm thử trạng thái nút và replay trong cùng phiên. */
    async ({ page }) => {
      await page.addInitScript(
        /** Khởi động bằng marker accepted tổng hợp để API mock đối soát đúng phiên. */
        ({ intentId, contextId }) => {
          localStorage.setItem('nexa-auth-intent', JSON.stringify({ intentId, contextId, phase: 'accepted' }));
        },
        { intentId: INTENT_ID, contextId: CONTEXT_ID },
      );

      const writes = [];
      const firstWrite = Promise.withResolvers();
      let workspaceName;
      await page.route('**/api/v1/**',
        /** Giữ lần tạo đầu ở in-flight và phát lại cùng receipt nếu client dùng đúng ý định. */
        async (route) => {
          const request = route.request();
          const path = new URL(request.url()).pathname;
          if (path === '/api/v1/me') {
            await route.fulfill({
              headers: { 'X-Auth-Context-Id': CONTEXT_ID, 'X-CSRF-Token': 'synthetic-csrf' },
              json: {
                id: CREATED_WORKSPACE.creatorId, email: 'creator@example.test', mustChangePassword: false,
                displayTimezone: 'UTC', preferencesRevision: 1,
              },
            });
            return;
          }
          if (path === '/api/v1/workspaces' && request.method() === 'POST') {
            const body = request.postData();
            writes.push({ key: request.headers()['idempotency-key'], body });
            workspaceName = JSON.parse(body).name;
            if (writes.length === 1) {
              firstWrite.resolve(route);
              return;
            }
            await route.fulfill({ status: 201, json: { ...CREATED_WORKSPACE, name: workspaceName } });
            return;
          }
          if (path === '/api/v1/workspaces') {
            await route.fulfill({ json: { items: [], nextCursor: null } });
            return;
          }
          if (path === `/api/v1/workspaces/${CREATED_WORKSPACE.id}`) {
            await route.fulfill({ json: { ...CREATED_WORKSPACE, name: workspaceName } });
            return;
          }
          await route.fulfill({ status: 404, json: { error: { code: 'RESOURCE_NOT_FOUND' } } });
        },
      );

      await page.goto('/login');
      const open = page.getByRole('button', { name: 'Tạo workspace', exact: true });
      await open.click();
      const panel = page.getByRole('region', { name: 'Tạo workspace mới' });
      const name = panel.getByRole('textbox', { name: /Tên workspace/ });
      const submit = panel.getByRole('button', { name: 'Tạo workspace', exact: true });

      // Gõ thêm ký tự để kiểm tra trực tiếp giới hạn của input, kể cả khi fill có thể bỏ qua giới hạn gõ.
      const astral = '😀'.repeat(61);
      await name.fill('😀'.repeat(60));
      await name.press('End');
      await page.keyboard.insertText('😀');
      await expect(name).toHaveValue(astral);
      const maximum = '😀'.repeat(100);
      await page.keyboard.insertText('😀'.repeat(39));
      await expect(name).toHaveValue(maximum);
      await submit.click();
      const interrupted = await firstWrite.promise;

      if (restorePicker) {
        await page.getByRole('button', { name: 'Tải lại danh sách' }).click();
        await expect(panel).toHaveCount(0);
        await open.click();
        await expect(submit).toBeEnabled();
        // Trình duyệt tự hủy fetch khi mất picker, giải phóng route đang giữ trước khi retry.
        await interrupted.abort();
      } else {
        await page.getByRole('button', { name: 'Ẩn biểu mẫu tạo workspace' }).click();
        await expect(panel).toHaveCount(0);
        await open.click();
        await expect(panel.getByRole('button', { name: 'Đang tạo workspace…' })).toBeDisabled();
        await interrupted.abort('connectionreset');
        await expect(panel.getByRole('alert')).toContainText('NETWORK_ERROR');
      }

      await expect(name).toHaveValue(maximum);
      await submit.click();
      await expect(page.getByText('Workspace hiện tại', { exact: true })).toBeVisible();
      expect(writes).toHaveLength(2);
      expect(writes[0].key).toMatch(/^[\x21-\x7e]{16,128}$/);
      expect(writes[1]).toEqual(writes[0]);
      expect(JSON.parse(writes[1].body).name).toBe(maximum);
    },
  );
}
