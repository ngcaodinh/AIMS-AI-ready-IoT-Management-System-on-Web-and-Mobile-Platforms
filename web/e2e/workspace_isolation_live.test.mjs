import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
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
      /** Xác minh lỗi ném ra mang đúng mã cố định và không chứa mật khẩu synthetic. */
      (error) => error instanceof Error
        && error.message === 'AUTH_CREDENTIAL_INPUT_FAILED'
        && !error.message.includes(syntheticPassword),
    );
  },
);

test(
  'createGenuineResponseGate binds delivery to the exact request and browser receipt',
  /** Kiểm tra chốt giữ đúng request đầu, cho lượt sau đi thẳng và chỉ hoàn tất khi browser phát receipt tương ứng. */
  async () => {
    const pageEmitter = new EventEmitter();
    const gate = createGenuineResponseGate(5_000, 2_000);
    const detach = gate.observeBrowserReceipt(pageEmitter);
    const firstRequest = { id: 'req-a1' };
    const unrelatedRequest = { id: 'req-a2' };
    const genuineResponse = {
      /** Trả mã HTTP thật từ backend để kiểm tra helper giữ nguyên giá trị này. */
      status: () => 200,
    };
    const fulfilled = [];
    let continued = 0;

    const firstRoutePromise = gate.handleRoute({
      /** Trả tham chiếu Request đầu tiên để gắn chặt với receipt trình duyệt. */
      request: () => firstRequest,
      /** Giả lập route.fetch() trả response thật từ server. */
      async fetch() { return genuineResponse; },
      /** Ghi nhận response nguyên bản được trả về trình duyệt sau khi mở chốt. */
      async fulfill(options) {
        fulfilled.push(options.response);
        // Phát response + requestfinished gắn với đúng firstRequest như Chrome thật.
        pageEmitter.emit('response', {
          /** Trỏ về đúng firstRequest để xác minh tương quan receipt. */
          request: () => firstRequest,
          /** Giữ nguyên HTTP status 200 của response thật. */
          status: () => 200,
        });
        pageEmitter.emit('requestfinished', firstRequest);
      },
      /** Không được gọi cho lượt đầu vì lượt đầu dùng fetch + fulfill. */
      async continue() { throw new Error('FIRST_ROUTE_MUST_FETCH'); },
    });

    assert.equal(await gate.waitFetched(), 200);
    assert.equal(gate.getInterceptedRequest(), firstRequest);
    assert.equal(gate.hasBrowserReceipt(), false);
    assert.equal(gate.isFulfilled(), false);
    assert.equal(fulfilled.length, 0);

    // Event của request khác không được kích hoạt receipt của firstRequest.
    pageEmitter.emit('response', {
      /** Giả lập response của request thứ hai đến trước. */
      request: () => unrelatedRequest,
      /** Trả status 200 cho request thứ hai. */
      status: () => 200,
    });
    pageEmitter.emit('requestfinished', unrelatedRequest);
    assert.equal(gate.hasBrowserReceipt(), false);

    await gate.handleRoute({
      /** Lượt thứ hai phải đi thẳng tới backend mà không bị giữ lại. */
      async continue() { continued += 1; },
    });
    assert.equal(continued, 1);
    assert.equal(gate.getMatchedCount(), 2);

    const receipt = await gate.releaseAndAwaitReceipt();
    await firstRoutePromise;
    assert.equal(receipt.status, 200);
    assert.equal(gate.isFulfilled(), true);
    assert.equal(gate.hasBrowserReceipt(), true);
    assert.deepEqual(fulfilled, [genuineResponse]);
    detach();
    gate.dispose();
  },
);

test(
  'createGenuineResponseGate masks route.fetch and route.fulfill errors without leaking cookie or headers',
  /** Đảm bảo lỗi transport từ route.fetch() hoặc route.fulfill() bị thay bằng mã cố định, không có cause hay cookie sentinel. */
  async () => {
    const cookieSentinel = 'iot_session=synthetic-cookie-secret-999';
    const csrfSentinel = 'x-csrf-token=synthetic-csrf-secret-888';

    const fetchFailGate = createGenuineResponseGate(5_000, 1_000);
    let abortedOnFetchError = false;
    await fetchFailGate.handleRoute({
      /** Trả Request giả lập cho ca lỗi route.fetch(). */
      request: () => ({ id: 'req-fetch-fail' }),
      /** Mô phỏng lỗi Playwright có đính kèm header Cookie/CSRF trong call log. */
      async fetch() {
        throw new Error(`apiRequestContext.fetch: failed with ${cookieSentinel} ${csrfSentinel}`);
      },
      /** Ghi nhận route.abort() được gọi khi fetch thất bại. */
      async abort() { abortedOnFetchError = true; },
    });

    await assert.rejects(
      /** Đợi `waitFetched()` từ chối và kiểm tra không rò error gốc/cause/header. */
      () => fetchFailGate.waitFetched(),
      /** Xác minh mã lỗi cố định và không chứa sentinel cookie/CSRF hay cause gốc. */
      (error) => error instanceof Error
        && error.message === 'GENUINE_GATE_FETCH_FAILED'
        && error.cause === undefined
        && !error.message.includes(cookieSentinel)
        && !error.message.includes(csrfSentinel),
    );
    assert.equal(abortedOnFetchError, true);
    fetchFailGate.dispose();

    const pageEmitter = new EventEmitter();
    const fulfillFailGate = createGenuineResponseGate(5_000, 1_000);
    fulfillFailGate.observeBrowserReceipt(pageEmitter);
    const fulfillRoutePromise = fulfillFailGate.handleRoute({
      /** Trả Request giả lập cho ca lỗi route.fulfill(). */
      request: () => ({ id: 'req-fulfill-fail' }),
      /** Giả lập response 200 thật từ server trước khi lỗi fulfill. */
      async fetch() { return { /** Trả status 200 giả lập. */ status: () => 200 }; },
      /** Mô phỏng lỗi fulfill chứa sentinel nhạy cảm để kiểm tra che lỗi. */
      async fulfill() {
        throw new Error(`route.fulfill failed: ${cookieSentinel}`);
      },
      /** Ghi nhận abort sạch sau lỗi fulfill. */
      async abort() {},
    });

    assert.equal(await fulfillFailGate.waitFetched(), 200);
    await assert.rejects(
      /** Mở chốt và khẳng định test thất bại bằng mã cố định `GENUINE_GATE_FULFILL_FAILED`. */
      () => fulfillFailGate.releaseAndAwaitReceipt(),
      /** Kiểm tra lỗi không có cause và không chứa chuỗi cookie sentinel. */
      (error) => error instanceof Error
        && error.message === 'GENUINE_GATE_FULFILL_FAILED'
        && error.cause === undefined
        && !error.message.includes(cookieSentinel),
    );
    await fulfillRoutePromise;
    fulfillFailGate.dispose();
  },
);

test(
  'createGenuineResponseGate fails closed on watchdog auto-release and missing browser receipt',
  /** Đảm bảo chốt không cho PASS giả nếu watchdog tự nhả trước hoặc Chrome không phát receipt cho firstRequest. */
  async () => {
    const watchdogEmitter = new EventEmitter();
    const watchdogGate = createGenuineResponseGate(20, 500);
    watchdogGate.observeBrowserReceipt(watchdogEmitter);
    const watchdogRoute = watchdogGate.handleRoute({
      /** Trả Request giả lập cho ca timeout watchdog. */
      request: () => ({ id: 'req-watchdog' }),
      /** Giả lập response 200 thật từ backend. */
      async fetch() { return { /** Trả status 200 giả lập. */ status: () => 200 }; },
      /** Không được gọi fulfill khi watchdog đã tự nhả. */
      async fulfill() { throw new Error('WATCHDOG_MUST_NOT_FULFILL'); },
      /** Cho phép abort sau khi watchdog đánh dấu autoReleased. */
      async abort() {},
    });

    assert.equal(await watchdogGate.waitFetched(), 200);
    await new Promise(
      /** Chờ vượt quá 20ms watchdog để xác nhận auto-release bị từ chối tường minh. */
      (resolve) => setTimeout(resolve, 45),
    );
    assert.equal(watchdogGate.wasAutoReleased(), true);
    await assert.rejects(
      /** Gọi `releaseAndAwaitReceipt()` sau watchdog phải ném lỗi cố định. */
      () => watchdogGate.releaseAndAwaitReceipt(),
      /** Xác minh lỗi watchdog cố định ngăn pass giả. */
      (error) => error instanceof Error && error.message === 'GENUINE_GATE_WATCHDOG_RELEASED',
    );
    await watchdogRoute;
    watchdogGate.dispose();

    const missingReceiptEmitter = new EventEmitter();
    const missingReceiptGate = createGenuineResponseGate(5_000, 40);
    missingReceiptGate.observeBrowserReceipt(missingReceiptEmitter);
    const missingReceiptRoute = missingReceiptGate.handleRoute({
      /** Trả Request giả lập cho ca thiếu receipt trình duyệt. */
      request: () => ({ id: 'req-missing-receipt' }),
      /** Giả lập response 200 thật từ backend. */
      async fetch() { return { /** Trả status 200 giả lập. */ status: () => 200 }; },
      /** Fulfill thành công nhưng cố ý không phát event response/requestfinished trên trang. */
      async fulfill() {},
    });

    assert.equal(await missingReceiptGate.waitFetched(), 200);
    await assert.rejects(
      /** Thiếu receipt của firstRequest phải thất bại bằng `GENUINE_GATE_RECEIPT_TIMEOUT`. */
      () => missingReceiptGate.releaseAndAwaitReceipt(),
      /** Xác minh mã lỗi thiếu receipt cố định. */
      (error) => error instanceof Error && error.message === 'GENUINE_GATE_RECEIPT_TIMEOUT',
    );
    await missingReceiptRoute;
    missingReceiptGate.dispose();
  },
);
