import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  createGenuineResponseGate,
  extractWorkspaceIds,
  fillSecretSafely,
} from './workspace_isolation_helpers.mjs';

test(
  'extractWorkspaceIds resolves ADMIN A and USER B UUIDs and rejects incomplete lists',
  /** Xác minh helper chỉ chấp nhận đúng cặp workspace A (ADMIN) và B (USER) có UUID hợp lệ. */
  () => {
    const validPayload = {
      items: [
        { id: '11111111-1111-4111-8111-111111111111', name: 'Phòng vận hành A', role: 'ADMIN' },
        { id: '22222222-2222-4222-8222-222222222222', name: 'Nhà kính B', role: 'USER' },
      ],
    };
    assert.deepEqual(extractWorkspaceIds(validPayload), {
      workspaceAId: '11111111-1111-4111-8111-111111111111',
      workspaceBId: '22222222-2222-4222-8222-222222222222',
    });

    assert.throws(
      /** Từ chối danh sách thiếu workspace B hoặc sai role. */
      () => extractWorkspaceIds({
        items: [{ id: '11111111-1111-4111-8111-111111111111', name: 'Phòng vận hành A', role: 'USER' }],
      }),
      /WORKSPACE_FIXTURE_PAIR_MISSING/,
    );
  },
);

test(
  'fillSecretSafely masks secret values when locator.fill fails',
  /** Đảm bảo lỗi điền mật khẩu không đưa giá trị secret synthetic ra call log của runner. */
  async () => {
    const syntheticPassword = 'Aa1syntheticsecretvalue0123456789abcd';
    const failingLocator = {
      /** Giả lập lỗi Playwright có đính kèm chuỗi đầu vào để kiểm tra cơ chế che dữ liệu. */
      async fill(value) {
        throw new Error(`locator.fill("${value}") failed`);
      },
    };
    await assert.rejects(
      /** Gọi helper trên locator lỗi và khẳng định mã lỗi cố định không chứa mật khẩu. */
      () => fillSecretSafely(failingLocator, syntheticPassword),
      (error) => error instanceof Error
        && error.message === 'AUTH_CREDENTIAL_INPUT_FAILED'
        && !error.message.includes(syntheticPassword),
    );
  },
);

test(
  'createGenuineResponseGate withholds only the first matching response without modifying it',
  /** Kiểm tra chốt response chỉ giữ lượt đầu qua route.fetch() và cho các lượt kế tiếp đi thẳng. */
  async () => {
    const gate = createGenuineResponseGate(5_000);
    const genuineResponse = {
      /** Trả mã HTTP thật từ backend để kiểm tra helper giữ nguyên giá trị này. */
      status: () => 200,
    };
    const fulfilled = [];
    let continued = 0;

    const firstRoutePromise = gate.handleRoute({
      /** Giả lập route.fetch() trả response thật từ server. */
      async fetch() { return genuineResponse; },
      /** Ghi nhận response nguyên bản được trả về trình duyệt sau khi mở chốt. */
      async fulfill(options) { fulfilled.push(options.response); },
      /** Không được gọi cho lượt đầu vì lượt đầu dùng fetch + fulfill. */
      async continue() { throw new Error('FIRST_ROUTE_MUST_FETCH'); },
    });

    assert.equal(await gate.waitFetched(), 200);
    assert.equal(fulfilled.length, 0);

    await gate.handleRoute({
      /** Lượt thứ hai phải đi thẳng tới backend mà không bị giữ lại. */
      async continue() { continued += 1; },
    });
    assert.equal(continued, 1);
    assert.equal(gate.getMatchedCount(), 2);

    gate.release();
    await firstRoutePromise;
    assert.deepEqual(fulfilled, [genuineResponse]);
    gate.dispose();
  },
);
