import { spawn } from 'node:child_process';
import { generateKeyPairSync } from 'node:crypto';
import { once } from 'node:events';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';
import { decryptBrowserFixture } from '../../ops/auth/browser_fixture_handoff.mjs';
import {
  createBrowserSecretCanaryState,
  disposeBrowserSecretCanary,
  finishBrowserSecretRegistration,
  observeBrowserSink,
  registerBrowserSecret,
} from './browser_secret_canary.mjs';

// Ngân sách active của fixture lab trùng với watchdog 20 phút của run_browser_e2e_lab.mjs.
export const WORKSPACE_LAB_ACTIVE_WINDOW_MS = 1_200_000;
// Ngân sách chờ receipt cleanup tối đa 18 phút 30 giây từ fixture owner.
export const WORKSPACE_LAB_CLEANUP_WINDOW_MS = 18 * 60_000 + 30_000;
// Grace chờ child thoát sau khi owner đã phát receipt cleanup thành công.
export const WORKSPACE_LAB_EXIT_GRACE_MS = 5_000;
// Tổng timeout cho mỗi ca Playwright bao gồm active window, cleanup và setup/teardown.
export const WORKSPACE_LAB_E2E_TIMEOUT_MS =
  WORKSPACE_LAB_ACTIVE_WINDOW_MS + WORKSPACE_LAB_CLEANUP_WINDOW_MS + WORKSPACE_LAB_EXIT_GRACE_MS + 30_000;

/**
 * Tạo trạng thái quản lý vòng đời cho một lượt fixture `run_browser_e2e_lab.mjs`.
 * Output: object lưu handle child, stream đọc frame, credential trong RAM và cờ trạng thái cleanup.
 */
export function createLabFixtureState() {
  return {
    child: undefined,
    output: undefined,
    credentials: undefined,
    ready: false,
    lastFrameKind: undefined,
    cleanupUnconfirmed: false,
  };
}

/**
 * Đọc một frame JSON giới hạn từ stdout của fixture owner mà không lộ ciphertext hoặc lỗi thô.
 * Input
 * Param: state — trạng thái child và readline đang sở hữu bởi ca kiểm thử.
 * Param: timeoutMilliseconds — thời hạn chờ tối đa cho frame tiếp theo.
 * Output: object frame đã kiểm tra trường `kind`.
 * Errors: ném mã lỗi cố định nếu owner thoát sớm, timeout hoặc gửi frame sai cấu trúc.
 * Side effects: tiêu thụ một dòng stdout và hủy timer chờ sau khi hoàn tất.
 */
export async function readLabFrameSafely(state, timeoutMilliseconds = WORKSPACE_LAB_ACTIVE_WINDOW_MS) {
  const controller = new AbortController();
  const timeout = setTimeout(
    /** Chốt thời hạn chờ frame để cleanup không treo vô hạn. */
    () => controller.abort(),
    timeoutMilliseconds,
  );
  try {
    const childExit = once(state.child, 'exit', { signal: controller.signal }).then(
      /** Chuyển sự kiện thoát sớm thành mã lỗi cố định không chứa stderr/exit thô. */
      () => { throw new Error('WORKSPACE_LAB_EXITED_EARLY'); },
    );
    const [line] = await Promise.race([
      once(state.output, 'line', { signal: controller.signal }),
      childExit,
    ]);
    const frame = JSON.parse(line);
    if (frame === null || typeof frame !== 'object' || typeof frame.kind !== 'string') {
      throw new Error('WORKSPACE_LAB_FRAME_INVALID');
    }
    state.lastFrameKind = frame.kind;
    return frame;
  } catch {
    if (state.child?.exitCode !== null && state.child?.exitCode !== undefined) {
      throw new Error(`WORKSPACE_LAB_CHILD_EXIT_${state.child.exitCode}`);
    }
    if (controller.signal.aborted) throw new Error('WORKSPACE_LAB_WAIT_TIMEOUT');
    throw new Error('WORKSPACE_LAB_PROTOCOL_FAILED');
  } finally {
    clearTimeout(timeout);
    controller.abort();
  }
}

/**
 * Khởi chạy fixture API + PostgreSQL thật qua `ops/auth/run_browser_e2e_lab.mjs` và giữ credential trong RAM.
 * Input
 * Param: state — đối tượng lưu handle và credential của lượt chạy hiện tại.
 * Errors: ném mã lỗi cố định nếu cleanup trước chưa xác nhận, owner không READY hoặc ciphertext hỏng.
 * Side effects: sinh cặp khóa RSA tạm, spawn child launcher và giữ synthetic credential tới cleanup.
 */
export async function startWorkspaceLabFixture(state) {
  if (state.cleanupUnconfirmed) throw new Error('WORKSPACE_LAB_CLEANUP_UNCONFIRMED');
  state.lastFrameKind = undefined;
  const keyPair = generateKeyPairSync('rsa', { modulusLength: 2048 });
  const publicKey = keyPair.publicKey.export({ format: 'der', type: 'spki' }).toString('base64');
  const labPath = fileURLToPath(new URL('../../ops/auth/run_browser_e2e_lab.mjs', import.meta.url));
  const projectRoot = fileURLToPath(new URL('../../', import.meta.url));
  state.child = spawn(process.execPath, [labPath, publicKey], {
    cwd: projectRoot,
    windowsHide: true,
    shell: false,
    stdio: ['pipe', 'pipe', 'ignore'],
  });
  state.output = createInterface({ input: state.child.stdout });
  const ready = await readLabFrameSafely(state);
  if (ready.kind !== 'BROWSER_LAB_READY' || typeof ready.ciphertext !== 'string') {
    throw new Error('WORKSPACE_LAB_READY_INVALID');
  }
  state.credentials = decryptBrowserFixture(ready.ciphertext, keyPair.privateKey);
  state.ready = true;
  ready.ciphertext = '';
}

/**
 * Đợi terminal event của child owner trong grace hữu hạn sau khi đã nhận receipt cleanup.
 * Input
 * Param: child — tiến trình wrapper `run_browser_e2e_lab.mjs` do spec sở hữu.
 * Param: timeoutMilliseconds — thời gian tối đa đợi child thoát sau receipt.
 * Output: true nếu child đã có exitCode/signalCode; ngược lại false.
 */
async function waitForChildExit(child, timeoutMilliseconds) {
  if (child.exitCode !== null || child.signalCode !== null) return true;
  const controller = new AbortController();
  const timeout = setTimeout(
    /** Hủy chờ exit khi quá grace để caller quyết định dừng wrapper sau receipt. */
    () => controller.abort(),
    timeoutMilliseconds,
  );
  try {
    await once(child, 'exit', { signal: controller.signal });
    return true;
  } catch {
    return child.exitCode !== null || child.signalCode !== null;
  } finally {
    clearTimeout(timeout);
    controller.abort();
  }
}

/**
 * Giải phóng stdio handles của child sau khi cleanup không được xác nhận hoặc đã xử lý lỗi.
 * Input
 * Param: child — wrapper process thuộc test hiện tại.
 * Side effects: đóng stdin/stdout reader và unref handle để Playwright không treo vô hạn.
 */
function releaseChildHandles(child) {
  child.once('error', /** Nuốt late error sau khi nhả handle để không rò chi tiết process. */ () => {});
  try { child.stdin?.destroy(); } catch { /* Giữ nguyên trạng thái cleanupUnconfirmed phía caller. */ }
  try { child.stdout?.destroy(); } catch { /* Ngắt reader để owner vẫn tự kết thúc cleanup. */ }
  try { child.unref(); } catch { /* Không để lỗi unref che nguyên nhân lỗi cleanup. */ }
}

/**
 * Gửi `STOP` cho fixture owner, chờ receipt `BROWSER_LAB_OWNED_CLEANUP_PASS` và xóa credential khỏi RAM.
 * Input
 * Param: state — trạng thái fixture của ca kiểm thử hiện tại.
 * Errors: ném mã lỗi cố định nếu owner thoát sớm trước cleanup hoặc thiếu receipt xác nhận.
 * Side effects: dừng backend/DB fixture, xóa credential khỏi bộ nhớ và đóng stream sở hữu.
 */
export async function stopWorkspaceLabFixture(state) {
  const child = state.child;
  if (!child) return;
  if (child.exitCode !== null || child.signalCode !== null) {
    const exitedAfterReady = state.ready;
    const lastFrameKind = ['BROWSER_LAB_READY', 'BROWSER_LAB_FAILED', 'BROWSER_LAB_UNAVAILABLE']
      .includes(state.lastFrameKind) ? state.lastFrameKind : 'NO_FRAME';
    const childExitCode = child.exitCode ?? 'SIGNALLED';
    state.output?.close();
    if (state.credentials) state.credentials.password = '';
    state.credentials = undefined;
    state.child = undefined;
    state.output = undefined;
    state.ready = false;
    state.cleanupUnconfirmed = true;
    throw new Error(
      exitedAfterReady
        ? `WORKSPACE_LAB_EXITED_BEFORE_CLEANUP_${childExitCode}_${lastFrameKind}`
        : `WORKSPACE_LAB_CLEANUP_UNCONFIRMED_${childExitCode}_${lastFrameKind}`,
    );
  }

  let cleanupConfirmed = false;
  let ownerExitConfirmed = false;
  let failureCode;
  try {
    child.stdin.end('STOP\n');
    const cleanupDeadline = Date.now() + WORKSPACE_LAB_CLEANUP_WINDOW_MS;
    let unavailableSeen = false;
    while (!cleanupConfirmed) {
      const remainingMilliseconds = cleanupDeadline - Date.now();
      if (remainingMilliseconds <= 0) throw new Error('WORKSPACE_LAB_CLEANUP_UNCONFIRMED');
      const frame = await readLabFrameSafely(state, remainingMilliseconds);
      if (frame.kind === 'BROWSER_LAB_OWNED_CLEANUP_PASS') {
        cleanupConfirmed = true;
      } else if (frame.kind === 'BROWSER_LAB_UNAVAILABLE' && !unavailableSeen) {
        unavailableSeen = true;
      } else {
        throw new Error('WORKSPACE_LAB_CLEANUP_FRAME_UNEXPECTED');
      }
    }
    ownerExitConfirmed = await waitForChildExit(child, WORKSPACE_LAB_EXIT_GRACE_MS);
    if (!ownerExitConfirmed) {
      try { child.kill(); } catch { /* Lỗi thoát vẫn được báo bên dưới. */ }
      releaseChildHandles(child);
      throw new Error('WORKSPACE_LAB_OWNER_EXIT_UNCONFIRMED');
    }
    if (child.signalCode !== null || child.exitCode !== 0) {
      throw new Error('WORKSPACE_LAB_OWNER_EXIT_FAILED');
    }
  } catch (error) {
    if (error instanceof Error && ['WORKSPACE_LAB_OWNER_EXIT_UNCONFIRMED', 'WORKSPACE_LAB_OWNER_EXIT_FAILED'].includes(error.message)) {
      failureCode = error.message;
    } else {
      cleanupConfirmed = false;
      failureCode = 'WORKSPACE_LAB_CLEANUP_UNCONFIRMED';
    }
  } finally {
    if (!cleanupConfirmed) {
      state.cleanupUnconfirmed = true;
      releaseChildHandles(child);
    }
    state.output?.close();
    if (state.credentials) state.credentials.password = '';
    state.credentials = undefined;
    state.child = undefined;
    state.output = undefined;
    state.ready = false;
  }
  if (failureCode) throw new Error(failureCode);
  if (!cleanupConfirmed) throw new Error('WORKSPACE_LAB_CLEANUP_UNCONFIRMED');
  if (!ownerExitConfirmed) throw new Error('WORKSPACE_LAB_OWNER_EXIT_UNCONFIRMED');
}

/**
 * Điền giá trị bí mật vào input Playwright mà không làm lộ giá trị trong call log nếu thao tác lỗi.
 * Input
 * Param: locator — input Playwright cần nhập liệu.
 * Param: secretValue — mật khẩu synthetic chỉ tồn tại trong RAM.
 * Errors: ném mã cố định `AUTH_CREDENTIAL_INPUT_FAILED` khi fill thất bại.
 */
export async function fillSecretSafely(locator, secretValue) {
  try {
    await locator.fill(secretValue);
  } catch {
    throw new Error('AUTH_CREDENTIAL_INPUT_FAILED');
  }
}

/**
 * Trích xuất UUID hai workspace chuẩn A (ADMIN) và B (USER) từ JSON thật của `GET /api/v1/workspaces`.
 * Input
 * Param: payload — JSON body thật nhận từ endpoint `/api/v1/workspaces`.
 * Output: cặp `{ workspaceAId, workspaceBId }` đã xác thực cấu trúc UUID và role.
 * Errors: ném mã cố định nếu danh sách không chứa đúng workspace A (ADMIN) và B (USER).
 */
export function extractWorkspaceIds(payload) {
  if (payload === null || typeof payload !== 'object' || !Array.isArray(payload.items)) {
    throw new Error('WORKSPACE_LIST_PAYLOAD_INVALID');
  }
  const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
  const workspaceA = payload.items.find(
    /** Tìm workspace A giữ quyền ADMIN của tài khoản fixture index 0. */
    (item) => item && item.name === 'Phòng vận hành A' && item.role === 'ADMIN' && uuidPattern.test(String(item.id)),
  );
  const workspaceB = payload.items.find(
    /** Tìm workspace B giữ quyền USER của tài khoản fixture index 0. */
    (item) => item && item.name === 'Nhà kính B' && item.role === 'USER' && uuidPattern.test(String(item.id)),
  );
  if (!workspaceA || !workspaceB || workspaceA.id === workspaceB.id) {
    throw new Error('WORKSPACE_FIXTURE_PAIR_MISSING');
  }
  return { workspaceAId: workspaceA.id, workspaceBId: workspaceB.id };
}

/**
 * Tạo chốt giữ đúng một response thật từ backend (`route.fetch()`) mà không thay đổi status, header hay body,
 * đồng thời đối soát receipt trên trình duyệt của chính request bị giữ và che mọi lỗi transport thô.
 * Input
 * Param: timeoutMilliseconds — thời gian tối đa giữ chốt tránh treo route handler nếu test thất bại sớm.
 * Param: receiptTimeoutMilliseconds — thời gian tối đa đợi trình duyệt hoàn tất nhận response sau khi mở chốt.
 * Output: bộ điều khiển gồm `observeBrowserReceipt(page)`, `handleRoute(route)`, `waitFetched()`, `releaseAndAwaitReceipt()`, `release()` và `dispose()`.
 */
export function createGenuineResponseGate(timeoutMilliseconds = 14_000, receiptTimeoutMilliseconds = 10_000) {
  let matchedCount = 0;
  let firstRequest = null;
  let fetched = false;
  let released = false;
  let autoReleased = false;
  let disposedBeforeRelease = false;
  let fulfilled = false;
  let fetchedStatus = null;
  let receiptObserverAttached = false;
  let browserResponseStatus = null;
  let browserResponseReceivedAt = null;
  let browserReceipt = null;
  let detachBrowserListeners = null;

  let resolveFetched;
  let rejectFetched;
  const fetchedPromise = new Promise(
    /** Lưu resolver/rejector để caller biết chính xác khi response thật từ server đã sẵn sàng. */
    (resolve, reject) => {
      resolveFetched = resolve;
      rejectFetched = reject;
    },
  );
  // Gắn handler rỗng để tránh UnhandledPromiseRejection nếu test thoát ở `finally` trước khi await `waitFetched()`.
  fetchedPromise.catch(/** Giữ an toàn tiến trình Node khi caller dừng trước bước chờ fetch. */ () => {});

  let resolveRelease;
  const releasePromise = new Promise(
    /** Lưu resolver mở cổng trả nguyên vẹn response thật về trình duyệt. */
    (resolve) => {
      resolveRelease = resolve;
    },
  );

  let resolveFulfill;
  let rejectFulfill;
  const fulfillPromise = new Promise(
    /** Lưu resolver/rejector xác nhận `route.fulfill()` thật sự hoàn tất mà không bị watchdog nhả sớm. */
    (resolve, reject) => {
      resolveFulfill = resolve;
      rejectFulfill = reject;
    },
  );
  // Gắn handler rỗng để tránh UnhandledPromiseRejection nếu caller thoát trước khi await fulfill.
  fulfillPromise.catch(/** Giữ an toàn tiến trình Node khi caller dừng trước bước fulfill. */ () => {});

  let resolveReceipt;
  let rejectReceipt;
  const receiptPromise = new Promise(
    /** Lưu resolver/rejector gắn với `response` + `requestfinished` của đúng `firstRequest` trong Chrome. */
    (resolve, reject) => {
      resolveReceipt = resolve;
      rejectReceipt = reject;
    },
  );
  // Gắn handler rỗng để tránh UnhandledPromiseRejection nếu teardown xảy ra trước khi chờ receipt.
  receiptPromise.catch(/** Giữ an toàn tiến trình Node khi teardown hủy receipt đang chờ. */ () => {});

  const timer = setTimeout(
    /** Nhả chốt khi quá deadline để cleanup browser không bị kẹt, nhưng đánh dấu `autoReleased` để test không thể PASS giả. */
    () => {
      if (!released) {
        autoReleased = true;
        released = true;
      }
      if (!fetched) rejectFetched(new Error('GENUINE_GATE_FETCH_TIMEOUT'));
      rejectFulfill(new Error('GENUINE_GATE_WATCHDOG_RELEASED'));
      resolveRelease();
    },
    timeoutMilliseconds,
  );

  /**
   * Gắn listener `response`, `requestfinished` và `requestfailed` trên Page để đối soát receipt đúng `firstRequest`.
   * Input
   * Param: page — tab Chrome chạy kịch bản; cho phép mock EventEmitter trong unit test.
   * Output: hàm gỡ listener để dọn sạch tài nguyên.
   * Errors: ném mã cố định nếu gọi gắn observer quá một lần.
   */
  function observeBrowserReceipt(page) {
    if (receiptObserverAttached) {
      throw new Error('GENUINE_GATE_RECEIPT_OBSERVER_ALREADY_ATTACHED');
    }
    receiptObserverAttached = true;

    /**
     * Ghi nhận thời điểm và HTTP status khi trình duyệt bắt đầu nhận response của chính request bị giữ.
     * Input
     * Param: response — đối tượng Response của Playwright gắn liền với request gốc.
     */
    function onResponse(response) {
      if (firstRequest !== null && response.request() === firstRequest) {
        browserResponseStatus = response.status();
        browserResponseReceivedAt = performance.now();
      }
    }

    /**
     * Hoàn tất lời hứa receipt chỉ khi chính `firstRequest` kết thúc tải trên trình duyệt.
     * Input
     * Param: request — đối tượng Request vừa hoàn tất trong Chrome.
     */
    function onRequestFinished(request) {
      if (firstRequest !== null && request === firstRequest) {
        const finishedAt = performance.now();
        browserReceipt = {
          status: browserResponseStatus,
          receivedAt: browserResponseReceivedAt ?? finishedAt,
          finishedAt,
        };
        resolveReceipt(browserReceipt);
      }
    }

    /**
     * Từ chối receipt bằng mã cố định nếu request bị hủy hoặc lỗi vận chuyển trên trình duyệt.
     * Input
     * Param: request — đối tượng Request gặp lỗi trên Chrome.
     */
    function onRequestFailed(request) {
      if (firstRequest !== null && request === firstRequest) {
        rejectReceipt(new Error('GENUINE_GATE_BROWSER_REQUEST_FAILED'));
      }
    }

    page.on('response', onResponse);
    page.on('requestfinished', onRequestFinished);
    page.on('requestfailed', onRequestFailed);

    /** Gỡ ba listener của chốt khỏi tab Chrome khi kết thúc test. */
    function detach() {
      page.off('response', onResponse);
      page.off('requestfinished', onRequestFinished);
      page.off('requestfailed', onRequestFailed);
      detachBrowserListeners = null;
    }

    detachBrowserListeners = detach;
    return detach;
  }

  /**
   * Chuyển tiếp request thật lên backend, giữ nguyên response thật và chỉ nhả về browser khi được mở chốt tường minh.
   * Input
   * Param: route — đối tượng Route của Playwright đang khớp đúng URL cần trì hoãn.
   * Side effects: gửi request thật qua `route.fetch()`, ẩn mọi lỗi thô và gọi `route.fulfill({ response })` nguyên bản.
   */
  async function handleRoute(route) {
    matchedCount += 1;
    if (matchedCount > 1) {
      await route.continue();
      return;
    }
    firstRequest = typeof route.request === 'function' ? route.request() : null;

    let genuineResponse;
    try {
      genuineResponse = await route.fetch();
    } catch {
      // Tuyệt đối không chuyển tiếp Error thô từ `route.fetch()` vì có thể chứa cookie/header trong call log.
      const fetchError = new Error('GENUINE_GATE_FETCH_FAILED');
      if (!fetched) rejectFetched(fetchError);
      rejectFulfill(fetchError);
      try {
        await route.abort();
      } catch {
        // Bỏ qua nếu page/context đã đóng trong quá trình teardown.
      }
      return;
    }

    fetchedStatus = genuineResponse.status();
    fetched = true;
    resolveFetched(fetchedStatus);
    await releasePromise;

    if (autoReleased) {
      rejectFulfill(new Error('GENUINE_GATE_WATCHDOG_RELEASED'));
      try {
        await route.abort();
      } catch {
        // Bỏ qua nếu page/context đã đóng sau timeout watchdog.
      }
      return;
    }
    if (disposedBeforeRelease) {
      rejectFulfill(new Error('GENUINE_GATE_DISPOSED'));
      try {
        await route.abort();
      } catch {
        // Bỏ qua nếu page/context đã đóng khi cleanup.
      }
      return;
    }

    try {
      await route.fulfill({ response: genuineResponse });
      fulfilled = true;
      resolveFulfill(fetchedStatus);
    } catch {
      // Che nguyên nhân thô của `route.fulfill()` bằng mã cố định để không rò metadata request/response.
      rejectFulfill(new Error('GENUINE_GATE_FULFILL_FAILED'));
      try {
        await route.abort();
      } catch {
        // Bỏ qua nếu page/context đã đóng sau lỗi fulfill.
      }
    }
  }

  /**
   * Đợi response thật từ server về tới chốt trước khi bước test tiếp theo thực hiện chuyển đổi.
   * Output: HTTP status thật của response đang được giữ.
   */
  async function waitFetched() {
    return fetchedPromise;
  }

  /**
   * Mở chốt tường minh để trả đúng response thật (không chỉnh sửa) về trình duyệt.
   * Side effects: đánh dấu đã nhả và hủy timer watchdog nếu chưa kích hoạt tự động.
   */
  function release() {
    if (released) return;
    released = true;
    clearTimeout(timer);
    resolveRelease();
  }

  /**
   * Mở chốt tường minh và đợi cả `route.fulfill()` lẫn receipt trình duyệt (`response` + `requestfinished`) của `firstRequest`.
   * Output: `{ status, receivedAt, finishedAt }` từ sự kiện trình duyệt thật.
   * Errors: ném mã cố định khi watchdog đã nhả, chưa gắn receipt observer, fulfill lỗi hoặc thiếu receipt.
   */
  async function releaseAndAwaitReceipt() {
    if (autoReleased) {
      throw new Error('GENUINE_GATE_WATCHDOG_RELEASED');
    }
    if (!fetched) {
      throw new Error('GENUINE_GATE_NOT_FETCHED');
    }
    if (!receiptObserverAttached) {
      throw new Error('GENUINE_GATE_RECEIPT_OBSERVER_MISSING');
    }
    release();
    await fulfillPromise;

    let receiptTimer;
    try {
      const receipt = await Promise.race([
        receiptPromise,
        new Promise(
          /** Chốt thời hạn đợi trình duyệt nhận đủ response của request đã fulfill. */
          (_, reject) => {
            receiptTimer = setTimeout(
              /** Báo lỗi cố định nếu trình duyệt không phát receipt trong ngân sách cho phép. */
              () => reject(new Error('GENUINE_GATE_RECEIPT_TIMEOUT')),
              receiptTimeoutMilliseconds,
            );
          },
        ),
      ]);
      if (receipt.status !== fetchedStatus) {
        throw new Error('GENUINE_GATE_RECEIPT_STATUS_MISMATCH');
      }
      return receipt;
    } finally {
      clearTimeout(receiptTimer);
    }
  }

  /**
   * Dọn dẹp chốt và gỡ listener trình duyệt trong khối `finally` để không treo route hoặc giữ timer sống.
   * Side effects: hủy timer, gỡ listener và kết thúc mọi lời hứa còn treo nếu chốt chưa nhả.
   */
  function dispose() {
    clearTimeout(timer);
    detachBrowserListeners?.();
    if (!released) {
      disposedBeforeRelease = true;
      released = true;
      resolveRelease();
      const disposedError = new Error('GENUINE_GATE_DISPOSED');
      if (!fetched) rejectFetched(disposedError);
      rejectFulfill(disposedError);
      rejectReceipt(disposedError);
    }
  }

  return {
    observeBrowserReceipt,
    handleRoute,
    waitFetched,
    release,
    releaseAndAwaitReceipt,
    dispose,
    /**
     * Trả số lần route khớp để xác nhận chỉ giữ đúng một request mục tiêu.
     * Output: số nguyên không âm đếm số request đi qua chốt.
     */
    getMatchedCount() { return matchedCount; },
    /**
     * Trả đối tượng Request đầu tiên đã bị chốt giữ để đối soát tương quan trên trình duyệt.
     * Output: Request Playwright đầu tiên hoặc null nếu chưa khớp.
     */
    getInterceptedRequest() { return firstRequest; },
    /**
     * Trả HTTP status thật đã thu từ server (hoặc null nếu chưa fetch xong).
     * Output: mã HTTP status thật hoặc null.
     */
    getFetchedStatus() { return fetchedStatus; },
    /**
     * Cho biết chốt đã bị watchdog tự động nhả trước khi test gọi `release()` hay chưa.
     * Output: true nếu watchdog đã tự nhả.
     */
    wasAutoReleased() { return autoReleased; },
    /**
     * Cho biết `route.fulfill()` của request giữ lại đã hoàn tất thành công hay chưa.
     * Output: true nếu đã fulfill thành công.
     */
    isFulfilled() { return fulfilled; },
    /**
     * Cho biết trình duyệt đã ghi nhận đủ `response` và `requestfinished` cho `firstRequest` hay chưa.
     * Output: true nếu receipt trình duyệt đã hoàn tất.
     */
    hasBrowserReceipt() { return browserReceipt !== null; },
  };
}

/**
 * Gắn bộ quan sát lỗi console/page và canary chống rò rỉ bí mật cho các page trong phiên test.
 * Output: các hàm đăng ký canary, gắn observer lên page mới, kiểm tra sạch và dọn tài nguyên.
 */
export function createRuntimeObserver() {
  const canaryState = createBrowserSecretCanaryState();
  const consoleErrors = [];
  const pageErrors = [];

  /**
   * Gắn listener `console` và `pageerror` lên một Playwright Page để bắt lỗi runtime và rò rỉ secret.
   * Input
   * Param: page — tab Chrome đang chạy giao diện Web thật.
   * Side effects: tích lũy lỗi runtime dạng enum/tối thiểu và quét text qua canary RAM.
   */
  function attachPage(page) {
    page.on('console',
      /** Quét log trình duyệt qua canary trước khi chốt trạng thái rò rỉ và ghi nhận console.error. */
      (message) => {
        const text = message.text();
        observeBrowserSink(canaryState, text);
        if (message.type() === 'error') {
          consoleErrors.push(text);
        }
      },
    );
    page.on('pageerror',
      /** Bắt lỗi JS chưa xử lý trên trang và kiểm tra không chứa canary bí mật. */
      (error) => {
        const text = error instanceof Error ? error.message : String(error);
        observeBrowserSink(canaryState, text);
        pageErrors.push(text);
      },
    );
  }

  /**
   * Đăng ký chuỗi nhạy cảm tổng hợp vào canary RAM để phát hiện rò rỉ trên console/pageerror.
   * Input
   * Param: value — mật khẩu, cookie hoặc CSRF token tổng hợp trong RAM.
   */
  function trackSecret(value) {
    if (typeof value === 'string' && value.length > 0) {
      registerBrowserSecret(canaryState, value);
    }
  }

  /**
   * Hoàn tất quét canary và trả bản tóm tắt không chứa dữ liệu nhạy cảm.
   * Output: `{ leaked, overflowed, invalidInput, consoleErrorCount, pageErrorCount }`.
   */
  function verifyClean() {
    const canaryResult = finishBrowserSecretRegistration(canaryState);
    return {
      ...canaryResult,
      consoleErrorCount: consoleErrors.length,
      pageErrorCount: pageErrors.length,
    };
  }

  /**
   * Giải phóng toàn bộ canary trong RAM ở `finally`.
   * Side effects: xóa set canary và buffer tạm.
   */
  function dispose() {
    disposeBrowserSecretCanary(canaryState);
  }

  return { attachPage, trackSecret, verifyClean, dispose };
}

/**
 * Kích hoạt trình xử lý `focus` của `AuthPage.tsx` trên cùng tab và đợi picker khôi phục từ `/me` + `/workspaces`.
 * Input
 * Param: page — tab chính đang bị kẹt spinner vì request cũ đang chờ.
 * Param: context — BrowserContext sở hữu tab để thử blur/focus tab thật trước khi phát focus event dự phòng.
 * Side effects: mở/đóng tab phụ để chuyển focus OS nếu hỗ trợ, sau đó đợi `GET /me` + `GET /workspaces` 200 và picker hiển thị.
 */
export async function triggerPickerFocusResume(page, context) {
  const mePromise = page.waitForResponse(
    /** Bắt `GET /api/v1/me` của lượt restore sau invalidation focus. */
    (response) => response.request().method() === 'GET'
      && new URL(response.url()).pathname === '/api/v1/me',
  );
  const workspacesPromise = page.waitForResponse(
    /** Bắt `GET /api/v1/workspaces` của lượt restore sau invalidation focus. */
    (response) => response.request().method() === 'GET'
      && new URL(response.url()).pathname === '/api/v1/workspaces',
  );

  // Thử chuyển focus giữa hai tab thật trong cùng BrowserContext trước (hành vi giống người dùng chuyển tab).
  const helperPage = await context.newPage();
  try {
    await helperPage.bringToFront();
    await page.bringToFront();
  } finally {
    await helperPage.close();
  }

  // Trong Chrome headless, bringToFront đôi khi không phát sự kiện window focus; kiểm tra nhanh rồi phát fallback cùng cửa sổ nếu cần.
  const restoreTriggered = await Promise.race([
    mePromise.then(/** Xác nhận restore đã phát request thật qua focus/visibility. */ () => true),
    page.waitForTimeout(400).then(/** Hết 400ms chưa thấy GET /me nghĩa là headless chưa phát focus OS. */ () => false),
  ]);
  if (!restoreTriggered) {
    await page.evaluate(
      /** Phát đúng sự kiện `focus` trên window để chạy `handleResume` có sẵn của `AuthPage.tsx`, không gọi hàm nội bộ. */
      () => { window.dispatchEvent(new Event('focus')); },
    );
  }

  const [meResponse, workspacesResponse] = await Promise.all([mePromise, workspacesPromise]);
  if (meResponse.status() !== 200 || workspacesResponse.status() !== 200) {
    throw new Error('FOCUS_RESUME_RESTORE_FAILED');
  }
  await page.locator('.auth-card[data-state="picker"]').waitFor({ state: 'visible', timeout: 10_000 });
}
