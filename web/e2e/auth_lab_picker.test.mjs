import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { test } from 'node:test';
import { randomUUID } from 'node:crypto';
import {
  isAllowedPickerUrl,
  parsePickerRequestFrame,
  runPickerSmoke,
  runWorkbenchSmoke,
} from './auth_lab_picker.mjs';

const TEST_PASSWORD = 'Aa1' + 'a'.repeat(32);

/** Tạo frame one-shot gắn với danh tính index 0 của run.
 * Input
 * Param: runId — UUID tổng hợp của test.
 * Param: runDirectory — thư mục temp do run sở hữu và được Node xem là os.tmpdir().
 * Param: overrides — field sai để kiểm tra parser từ chối input.
 * Output: một frame JSON UTF-8 duy nhất.
 */
function encodeFrame(runId, runDirectory, overrides = {}) {
  return Buffer.from(JSON.stringify({
    runId,
    email: 'integrated-' + runId + '-0@example.invalid',
    password: TEST_PASSWORD,
    runDirectory,
    ...overrides,
  }) + '\n', 'utf8');
}

/** Tạo frame Workbench giả với mọi reference thuộc cùng UUID run.
 * Input
 * Param: runId — UUID tổng hợp.
 * Param: runDirectory — thư mục do test sở hữu.
 * Param: overrides — field sai để kiểm tra strict parser.
 * Output: frame UTF-8 một dòng dùng trong RAM.
 */
function encodeWorkbenchFrame(runId, runDirectory, overrides = {}) {
  const runHex = runId.replaceAll('-', '');
  return Buffer.from(JSON.stringify({
    runId,
    email: 'integrated-' + runId + '-0@example.invalid',
    password: TEST_PASSWORD,
    runDirectory,
    mode: 'workbench',
    workspaceAId: '11111111-1111-4111-8111-111111111111',
    workspaceBId: '22222222-2222-4222-8222-222222222222',
    templateId: '33333333-3333-4333-8333-333333333333',
    templateVersionId: '44444444-4444-4444-8444-444444444444',
    pollDeviceId: '55555555-5555-4555-8555-555555555555',
    pollDeviceSerial: 'INT0508-POLL-' + runHex.slice(0, 16),
    pollOperationId: '66666666-6666-4666-8666-666666666666',
    ownerUserId: '77777777-7777-4777-8777-777777777777',
    registrationSerial: 'INT0508-WB-' + runHex.slice(0, 16),
    ...overrides,
  }) + '\n', 'utf8');
}

/** Tạo temp directory và marker giả, không khởi chạy browser.
 * Input
 * Param: runId — UUID namespace cho temp test.
 * Output: run directory chứa marker không có credential.
 */
async function createTestDirectory(runId) {
  const runDirectory = path.join(os.tmpdir(), 'aims-auth-picker-' + runId);
  await fs.mkdir(runDirectory);
  await fs.writeFile(path.join(runDirectory, '.auth-lab-picker-owner'), runId, { flag: 'wx' });
  return runDirectory;
}

/** Tạo response chỉ có metadata method, URL và status trong allowlist.
 * Input
 * Param: method — HTTP method tổng hợp.
 * Param: url — URL tổng hợp trong allowlist.
 * Param: status — status HTTP tổng hợp.
 * Output: object response tối thiểu cho listener.
 */
function fakeResponse(method, url, status) {
  return {
    /** Trả URL metadata đã được fixture cấp.
     * Output: URL tổng hợp của response.
     */
    url() { return url; },
    /** Trả request metadata tối thiểu cho response listener.
     * Output: request stub có method tổng hợp.
     */
    request() {
      return {
        /** Trả HTTP method tổng hợp.
         * Output: method do test cung cấp.
         */
        method() { return method; },
      };
    },
    /** Trả HTTP status tổng hợp của response.
     * Output: mã status do test cung cấp.
     */
    status() { return status; },
  };
}

/** Tạo request metadata giả không chứa body hoặc header.
 * Input
 * Param: method — HTTP method tổng hợp.
 * Param: url — URL loopback tổng hợp.
 * Output: request stub cho observer Playwright.
 */
function fakeRequest(method, url) {
  return {
    method() { return method; },
    url() { return url; },
  };
}

/** Tạo Vite và Playwright owner stubs, không bind port hoặc mở browser.
 * Input
 * Param: options — redirect và cleanup failure tổng hợp.
 * Output: dependencies và state assertion không chứa credential.
 */
function createPickerDependencies(options = {}) {
  const state = {
    browserClosed: false,
    browserDisconnected: false,
    serverClosed: false,
    viteClosed: false,
    filled: 0,
    blockedExternal: false,
    pickerTimeout: 0,
    order: [],
    responseListener: null,
    requestListener: null,
  };
  let responseListener;
  let currentUrl = 'about:blank';
  const pickerNodes = [
    { role: 'heading', name: 'Ch\u1ecdn workspace' },
    { role: 'paragraph', name: 'Synthetic description: Ch\u1ecdn workspace to continue.' },
  ];
  const page = {
    /** Gắn listener giả cho event response.
     * Input
     * Param: event — tên event browser cần theo dõi.
     * Param: callback — listener response giả.
     */
    on(event, callback) {
      if (event === 'response') {
        responseListener = callback;
        state.responseListener = callback;
      }
    },
    /** Mô phỏng navigation và trả status tài liệu.
     * Input
     * Param: url — URL điều hướng do test yêu cầu.
     * Output: response tài liệu giả lập.
     */
    async goto(url) {
      currentUrl = options.redirectUrl || url;
      return {
        /** Trả status 200 cho tài liệu giả lập.
         * Output: mã status HTTP.
         */
        status() { return 200; },
      };
    },
    /** Trả URL hiện tại của trang giả.
     * Output: URL điều hướng gần nhất.
     */
    url() { return currentUrl; },
    /** Tạo locator giả cho selector của UI.
     * Input
     * Param: selector — selector UI mà helper truy vấn.
     * Output: locator stub có hành vi được giới hạn cho test picker.
     */
    locator(selector) {
      return {
        /** Xác nhận selector xuất hiện mà không chờ browser thật.
         * Input
         * Param: _settings — tùy chọn locator không dùng trong mock.
         */
        async waitFor() {},
        /** Ghi nhận một lần điền field mà không giữ lại giá trị.
         * Input
         * Param: _value — giá trị tổng hợp không được lưu trong state.
         */
        async fill(_value) { state.filled += 1; },
        /** Phát ba response metadata tổng hợp theo thứ tự login.
         * Side effects: gọi listener response đã đăng ký.
         */
        async click() {
          for (const response of [
            fakeResponse('POST', 'http://localhost:5173/api/v1/auth/login', 200),
            fakeResponse('GET', 'http://localhost:5173/api/v1/me', 200),
            fakeResponse('GET', 'http://localhost:5173/api/v1/workspaces', 200),
          ]) responseListener(response);
        },
        /** Mô phỏng khả năng hiển thị card picker.
         * Output: true chỉ với selector state picker.
         */
        async isVisible() { return selector.includes('data-state="picker"'); },
        /** Trả locator heading và ghi lại truy vấn chính xác của helper.
         * Input
         * Param: role — semantic role được yêu cầu.
         * Param: query — accessible name và tùy chọn so khớp.
         * Output: locator giả có phương thức kiểm tra hiển thị.
         */
        getByRole(role, query) {
          state.headingQuery = { role, ...query };
          /** Tìm đúng node giả theo role và accessible name.
           * Input
           * Param: node — node tổng hợp trong picker-shaped DOM.
           * Output: true nếu node khớp truy vấn helper.
           */
          const matchesHeading = (node) => node.role === role && (
            query.exact ? node.name === query.name : node.name.includes(query.name)
          );
          const match = pickerNodes.find(matchesHeading);
          return {
            /** Báo node heading hiển thị khi có match.
             * Output: trạng thái hiển thị giả lập.
             */
            async isVisible() { return Boolean(match); },
          };
        },
      };
    },
    /** Ghi nhận deadline chờ picker mà không chạy predicate trong DOM thật.
     * Input
     * Param: _predicate — predicate DOM do helper cung cấp.
     * Param: _argument — tham số predicate không dùng trong mock.
     * Param: settings — tùy chọn chờ cần assertion.
     */
    async waitForFunction(_predicate, _argument, settings) {
      state.pickerTimeout = settings.timeout;
    },
    /** Mô phỏng nhịp chờ ổn định picker mà không trì hoãn test.
     * Input
     * Param: _milliseconds — thời gian chờ giả lập.
     */
    async waitForTimeout() {},
  };
  const context = {
    /** Ghi nhận giới hạn timeout áp dụng cho locator.
     * Input
     * Param: timeoutMilliseconds — giới hạn do helper cấu hình.
     */
    setDefaultTimeout(timeoutMilliseconds) { state.timeoutMilliseconds = timeoutMilliseconds; },
    /** Gắn listener request giả mà không tạo socket hoặc phát request thật.
     * Input
     * Param: event — event metadata do helper đăng ký.
     * Param: callback — observer request tổng hợp.
     */
    on(event, callback) {
      if (event === 'request') state.requestListener = callback;
    },
    /** Gửi request giả qua route để xác nhận chặn external và cho phép localhost.
     * Input
     * Param: _pattern — pattern route tổng hợp.
     * Param: handler — callback route của helper.
     * Side effects: gọi handler với URL external và URL local tổng hợp.
     */
    async route(_pattern, handler) {
      await handler({
        /** Trả request external giả.
         * Output: request stub có URL ngoài allowlist.
         */
        request() {
          return {
            /** Trả URL external tổng hợp.
             * Output: URL ngoài allowlist.
             */
            url() { return 'https://fonts.example.invalid/font.css'; },
          };
        },
        /** Ghi nhận external request bị hủy.
         * Side effects: đặt cờ blockedExternal trong state test.
         */
        async abort() { state.blockedExternal = true; },
        /** Cho phép request external trong mock route.
         */
        async continue() {},
      });
      await handler({
        /** Trả request login local giả.
         * Output: request stub có URL login được allowlist.
         */
        request() {
          return {
            /** Trả URL login local tổng hợp.
             * Output: URL thuộc Vite origin cố định.
             */
            url() { return 'http://localhost:5173/login'; },
          };
        },
        /** Làm test thất bại nếu helper hủy request local.
         * Errors: Error nếu route không cho phép URL local.
         */
        async abort() { throw new Error('LOCAL_REQUEST_BLOCKED'); },
        /** Cho phép request local trong mock route.
         */
        async continue() {},
      });
    },
    /** Trả danh sách page giả thuộc context.
     * Output: mảng chỉ chứa page tổng hợp.
     */
    pages() { return [page]; },
    /** Trả page giả mới mà không khởi chạy browser.
     * Output: page tổng hợp dùng trong test.
     */
    async newPage() { return page; },
    /** Ghi nhận context đã được đóng.
     * Side effects: cập nhật thứ tự cleanup trong state test.
     */
    async close() {
      if (options.lateIssueRequestOnClose) {
        state.requestListener?.(fakeRequest(
          'POST', 'http://127.0.0.1:3000/api/v1/devices/synthetic/credentials',
        ));
        state.lateIssueRequestHadNoResponse = true;
      }
      state.browserClosed = true;
      state.order.push('context');
    },
  };
  const browserProcess = { pid: 43211, exitCode: null, signalCode: null };
  const browserServer = {
    /** Trả process browser tổng hợp do helper quản lý.
     * Output: process stub chứa PID và trạng thái thoát.
     */
    process() { return browserProcess; },
    /** Trả endpoint giả để nối Playwright client.
     * Output: websocket URL tổng hợp, không mở socket.
     */
    wsEndpoint() { return 'ws://127.0.0.1:0/private'; },
    /** Mô phỏng đóng browser server và ghi nhận trạng thái tiến trình.
     * Errors: Error tổng hợp nếu test yêu cầu close thất bại.
     * Side effects: cập nhật thứ tự cleanup và exitCode giả.
     */
    async close() {
      state.order.push('server');
      if (options.failBrowserClose) throw new Error('synthetic browser close failure');
      state.serverClosed = true;
      if (!options.unconfirmedBrowserExit) browserProcess.exitCode = 0;
    },
  };
  const browser = {
    /** Tạo context giả và ghi nhận tùy chọn không persistent.
     * Input
     * Param: contextOptions — cấu hình context do helper truyền.
     * Output: context stub thuộc browser.
     */
    async newContext(contextOptions) {
      state.contextOptions = contextOptions;
      return context;
    },
    /** Ngắt browser client giả lập.
     * Side effects: ghi nhận thứ tự cleanup của client.
     */
    async close() {
      state.browserDisconnected = true;
      state.order.push('browser');
    },
  };
  const viteServer = {
    httpServer: {
      /** Trả địa chỉ listener loopback tổng hợp.
       * Output: địa chỉ Vite do test cấu hình hoặc giá trị mặc định.
       */
      address() { return options.viteAddress || { address: '127.0.0.1', family: 'IPv4', port: 5173 }; },
    },
    /** Mô phỏng listen mà không bind port thật.
     */
    async listen() {},
    /** Đóng server giả và ghi nhận thứ tự cleanup.
     * Side effects: đánh dấu Vite đã đóng trong state test.
     */
    async close() {
      state.viteClosed = true;
      state.order.push('vite');
    },
  };
  return {
    state,
    /** Trả startup probe thành công mà không truy cập Vite thật.
     * Output: true để test tiếp tục sang browser stub.
     */
    waitForWeb: async function waitForWebStub() { return true; },
    /** Ghi nhận PID event do helper công bố.
     * Input
     * Param: pid — PID tổng hợp của browser stub.
     */
    emitBrowserStarted: async function emitBrowserStartedStub(pid) { state.browserPid = pid; },
    viteModule: {
      /** Ghi nhận tùy chọn Vite và xác nhận envDir rỗng.
       * Input
       * Param: settings — cấu hình Vite do helper truyền.
       * Output: server stub không bind port.
       */
      async createServer(settings) {
        state.viteOptions = settings;
        state.viteOptions.envDirEntries = await fs.readdir(settings.envDir);
        return viteServer;
      },
    },
    chromium: {
      /** Ghi nhận cấu hình launch mà không mở Chrome.
       * Input
       * Param: settings — tùy chọn browser, executable channel và môi trường.
       * Output: browser server stub.
       */
      async launchServer(settings) {
        state.launchOptions = settings;
        return browserServer;
      },
      /** Kết nối client giả tới endpoint của browser server stub.
       * Input
       * Param: endpoint — websocket URL tổng hợp.
       * Output: browser client stub.
       */
      async connect(endpoint) {
        state.connectedEndpoint = endpoint;
        return browser;
      },
    },
  };
}


/** Tạo page state machine giả cho matrix Workbench, không nạp module hay mở listener thật.
 * Input
 * Param: fixture — UUID và serial tổng hợp dùng trong assertion nội bộ.
 * Output: dependency browser giả cùng state không chứa password.
 */
function createWorkbenchDependencies(fixture, options = {}) {
  const base = createPickerDependencies(options);
  const state = base.state;
  const values = new Map();
  state.workspaceRole = 'PICKER';
  state.activeTab = 'summary';
  state.templateView = 'list';
  state.versionSelected = false;
  state.pollVisible = false;
  state.lookupSelected = false;
  state.setupControlChecks = [];
  const seedName = 'INT-0508 Published G1 Fixture';
  const draftTemplateId = '88888888-8888-4888-8888-888888888888';

  /** Phát status API tổng hợp qua đúng listener mà helper đã gắn.
   * Input
   * Param: method — method allowlist.
   * Param: path — path/query loopback tổng hợp.
   * Param: status — HTTP status tổng hợp.
   */
  function emit(method, path, status) {
    const url = 'http://localhost:5173/api/v1' + path;
    state.requestListener?.(fakeRequest(method, url));
    state.responseListener?.(fakeResponse(method, url, status));
  }

  /** Tạo locator giả có hành vi cố định theo selector, không truy cập DOM/browser.
   * Input
   * Param: selector — selector thật mà helper dùng.
   * Param: context — role, parent, index và filter text tổng hợp.
   * Output: locator fake cho các phép đọc/click/form của matrix.
   */
  function makeLocator(selector, context = {}) {
    return {
      locator(childSelector) {
        return makeLocator(childSelector, {
          ...context,
          parent: selector,
          rowIndex: selector === '.auth-workspaces > li' ? context.rowIndex : context.rowIndex,
        });
      },
      filter(filterOptions = {}) {
        return makeLocator(selector, {
          ...context,
          filterText: filterOptions.hasText,
        });
      },
      nth(index) {
        return makeLocator(selector, { ...context, rowIndex: index });
      },
      getByRole(role, query = {}) {
        return makeLocator('role:' + role, { ...context, role, query });
      },
      async waitFor() {},
      async count() {
        if (selector === '.auth-workspaces > li') return 2;
        if (context.parent === '.auth-workspaces > li'
            && selector.startsWith('button[aria-label^="Chọn workspace')) return 1;
        if (selector === '.tpl-list-item') return 1;
        if (selector === '#dev-field-version option' || selector.startsWith('#dev-field-version option[')) return 1;
        if (selector === '#dev-field-owner option' || selector.startsWith('#dev-field-owner option[')) return 1;
        if (context.parent === 'section[aria-labelledby="dev-usb-heading"]'
            && selector === '[data-secret], input[type="password"], textarea') return 0;
        if (selector.includes('button') && context.filterText?.includes('Nhận gói credential')) return 0;
        if (selector === '.auth-workbench-stage, .tpl-workbench, .dev-workbench') {
          return state.workspaceRole === 'USER' ? 0 : 1;
        }
        if (selector.startsWith('role:button')
            && ['Templates (WB-03)', 'Thiết bị & USB (WB-04)'].includes(context.query?.name)) {
          return state.workspaceRole === 'ADMIN' ? 1 : 0;
        }
        return 1;
      },
      async textContent() {
        if (selector === 'p' && context.parent === '.auth-workspaces > li') {
          return context.rowIndex === 0 ? 'Quản trị viên' : 'Thành viên';
        }
        if (selector === '.auth-access-status') {
          return state.workspaceRole === 'ADMIN'
            ? 'Đã xác minh quyền quản trị viên của bạn.'
            : 'Đã xác minh quyền thành viên của bạn.';
        }
        if (selector === '.tpl-list-item') {
          return context.filterText?.includes(seedName)
            ? `${seedName} PUBLISHED ${fixture.templateVersionId}`
            : `${context.filterText || 'INT-0508 Workbench'} DRAFT`;
        }
        if (selector === '.tpl-version-detail') {
          return `Phiên bản UUID pin ${fixture.templateVersionId} fan (BOOLEAN · STATE/READ_WRITE) · default=true`;
        }
        if (selector === 'section[aria-labelledby="dev-status-heading"]') {
          return state.lookupSelected
            ? `Serial: ${fixture.pollDeviceSerial} Lifecycle: REGISTERED Connectivity: UNKNOWN Credential: PROVISIONING`
            : `Serial: ${fixture.registrationSerial} Lifecycle: REGISTERED Connectivity: UNKNOWN Credential: PROVISIONING Pinned: ${fixture.templateVersionId} Owner: ${fixture.ownerUserId}`;
        }
        if (selector === 'section[aria-labelledby="dev-usb-heading"]') {
          return state.pollVisible
            ? `Kind: CREDENTIAL Operation ID: ${fixture.pollOperationId} Operation: PENDING DeliveryMode: USB_ONE_TIME Delivery: PENDING`
            : '';
        }
        if (selector === '.auth-card[data-state="picker"] h1') return 'Chọn workspace';
        if (selector === '.dev-badge') return context.filterText || 'Operation: PENDING';
        return '';
      },
      async inputValue() {
        if (selector === '#dev-field-model') return values.get(selector) || 'G1_TEST_MODEL';
        return values.get(selector) || '';
      },
      async fill(value) { values.set(selector, value); state.filled += 1; },
      async selectOption(value) {
        values.set(selector, value);
        if (selector === '#dev-field-version') values.set('#dev-field-model', 'G1_TEST_MODEL');
        if (selector === '#tpl-version-select') {
          state.versionSelected = true;
          emit('GET', `/templates/${fixture.templateId}/versions/${fixture.templateVersionId}`, 200);
        }
        return value;
      },
      async isVisible() {
        if (selector === '.auth-card[data-state="picker"]') return state.workspaceRole === 'PICKER';
        if (selector === '.auth-workbench-stage') return state.workspaceRole === 'ADMIN' && state.activeTab !== 'summary';
        if (selector === '.tpl-workbench') return state.activeTab === 'templates';
        if (selector === '.dev-workbench') return state.activeTab === 'devices';
        if (selector === '.tpl-version-detail') return state.versionSelected;
        if (selector === '.dev-badge') return state.pollVisible;
        if (selector.startsWith('role:navigation')) return state.workspaceRole === 'ADMIN';
        if (selector.startsWith('role:button')
            && ['Templates (WB-03)', 'Thiết bị & USB (WB-04)'].includes(context.query?.name)) {
          return state.workspaceRole === 'ADMIN';
        }
        if (selector === 'role:button' && context.query?.name?.includes('FEAT-TN-008')) {
          const visible = state.workspaceRole === 'ADMIN' && state.activeTab === 'devices';
          state.setupControlChecks.push({ kind: 'usb', exact: context.query.exact, visible });
          return visible;
        }
        if (selector === 'role:button' && context.query?.name?.includes('FEAT-TN-049')) {
          const visible = state.workspaceRole === 'ADMIN' && state.activeTab === 'devices';
          state.setupControlChecks.push({ kind: 'qr', exact: context.query.exact, visible });
          return visible;
        }
        if (selector.startsWith('role:heading') && context.query?.name === 'Chọn workspace') return true;
        return true;
      },
      async isDisabled() { return context.query?.name === 'Cấp credential USB (Chưa khả dụng)'; },
      async click() {
        const name = context.query?.name;
        if (selector === 'button[aria-label^="Chọn workspace "]') {
          state.workspaceRole = context.rowIndex === 0 ? 'ADMIN' : 'USER';
          if (state.workspaceRole === 'ADMIN') {
            emit('GET', '/templates?limit=1', 200);
            emit('GET', '/devices?serial=runtime-availability-probe', 200);
          }
          return;
        }
        if (selector === '.auth-login-submit' || name === 'Đăng nhập') {
          emit('POST', '/auth/login', 200);
          emit('GET', '/me', 200);
          emit('GET', '/workspaces', 200);
          state.workspaceRole = 'PICKER';
        } else if (name === 'Templates (WB-03)') {
          state.activeTab = 'templates';
          state.templateView = 'list';
        } else if (name === 'Thiết bị & USB (WB-04)') {
          state.activeTab = 'devices';
        } else if (name === 'Tạo template') {
          state.templateView = 'editor';
        } else if (name === 'Tạo bản nháp') {
          emit('POST', '/templates', 201);
          state.templateView = 'saved';
        } else if (name === 'Quay lại danh sách') {
          state.templateView = 'list';
        } else if (name === 'Xem & Công bố / Tạo draft') {
          emit('GET', `/templates/${fixture.templateId}`, 200);
          emit('GET', `/templates/${fixture.templateId}/versions`, 200);
          state.templateView = 'seed-editor';
        } else if (name === 'Đăng ký thiết bị') {
          emit('POST', '/devices', 201);
        } else if (name === 'Tra cứu theo serial') {
          state.lookupSelected = true;
        } else if (name === 'Thăm dò metadata operation') {
          emit('GET', `/provisioning-operations/${fixture.pollOperationId}`, 200);
          state.pollVisible = true;
        } else if (name === 'Chuyển workspace') {
          state.workspaceRole = 'PICKER';
          state.activeTab = 'summary';
        } else if (selector === 'button' && context.filterText) {
          if (context.filterText.includes(seedName)) {
            emit('GET', `/templates/${fixture.templateId}`, 200);
            emit('GET', `/templates/${fixture.templateId}/versions`, 200);
            state.templateView = 'seed-editor';
          } else {
            emit('GET', `/templates/${draftTemplateId}`, 200);
            state.templateView = 'draft-editor';
          }
        }
      },
    };
  }

  /** Trang giả chạy qua state machine cục bộ mà không gọi browser thật.
   * Output: object page subset được helper dùng.
   */
  const page = {
    on(event, callback) {
      if (event === 'response') state.responseListener = callback;
    },
    async goto(url) {
      state.currentUrl = url;
      return { status() { return 200; } };
    },
    url() { return state.currentUrl || 'http://localhost:5173/login'; },
    locator(selector) { return makeLocator(selector); },
    getByRole(role, query) { return makeLocator('role:' + role, { role, query }); },
    async waitForFunction(_predicate, _argument, settings) { state.pickerTimeout = settings.timeout; },
    async waitForTimeout() {},
  };

  const originalConnect = base.chromium.connect;
  base.chromium = {
    ...base.chromium,
    async connect(endpoint) {
      const browser = await originalConnect(endpoint);
      const originalNewContext = browser.newContext;
      browser.newContext = async (options) => {
        const context = await originalNewContext(options);
        context.pages = () => [page];
        context.newPage = async () => page;
        return context;
      };
      return browser;
    },
  };
  return base;
}

test('accepts only one run-bound fixture frame', /** Kiểm tra frame gắn danh tính synthetic, UUID và temp directory. */ () => {
  const runId = '12345678-1234-1234-1234-1234567890ab';
  const runDirectory = path.join(os.tmpdir(), 'aims-auth-picker-' + runId);
  const parsed = parsePickerRequestFrame(encodeFrame(runId, runDirectory), runDirectory);
  assert.equal(parsed.runId, runId);
  assert.equal(parsed.email, 'integrated-' + runId + '-0@example.invalid');
  assert.equal(parsed.runDirectory, path.resolve(runDirectory));
});

test('accepts strict workbench references and rejects secrets or foreign serials', /** Kiểm tra frame Workbench run-bound và không có field bí mật. */ () => {
  const runId = randomUUID();
  const runDirectory = path.join(os.tmpdir(), 'aims-auth-picker-' + runId);
  const parsed = parsePickerRequestFrame(
    encodeWorkbenchFrame(runId, runDirectory),
    runDirectory,
  );
  assert.equal(parsed.mode, 'workbench');
  assert.equal(parsed.registrationSerial, 'INT0508-WB-' + runId.replaceAll('-', '').slice(0, 16));
  assert.equal(parsed.pollDeviceSerial, 'INT0508-POLL-' + runId.replaceAll('-', '').slice(0, 16));
  assert.throws(
    /** Từ chối serial đăng ký không gắn với UUID của run. */
    () => parsePickerRequestFrame(
      encodeWorkbenchFrame(runId, runDirectory, { registrationSerial: 'FOREIGN-SERIAL' }),
      runDirectory,
    ),
    /PICKER_PROTOCOL_INVALID/,
  );
  assert.throws(
    /** Từ chối token, cookie và mọi field ngoài schema frame cố định. */
    () => parsePickerRequestFrame(
      encodeWorkbenchFrame(runId, runDirectory, { cookie: 'synthetic-secret' }),
      runDirectory,
    ),
    /PICKER_PROTOCOL_INVALID/,
  );
});

test('rejects overlong, extra-field, wrong-identity and wrong-directory frames', /** Kiểm tra giao thức chặt và quyền sở hữu run. */ () => {
  const runId = '12345678-1234-1234-1234-1234567890ab';
  const runDirectory = path.join(os.tmpdir(), 'aims-auth-picker-' + runId);
  assert.throws(
    /** Từ chối frame vượt giới hạn byte trước khi phân tích JSON.
     */
    () => parsePickerRequestFrame(Buffer.alloc(2049, 65), runDirectory),
    /PICKER_PROTOCOL_INVALID/,
  );
  assert.throws(
    /** Từ chối field bổ sung ngoài schema allowlist.
     */
    () => parsePickerRequestFrame(encodeFrame(runId, runDirectory, { extra: 'unapproved' }), runDirectory),
    /PICKER_PROTOCOL_INVALID/,
  );
  assert.throws(
    /** Từ chối email không gắn với fixture index 0.
     */
    () => parsePickerRequestFrame(encodeFrame(runId, runDirectory, { email: 'other@example.invalid' }), runDirectory),
    /PICKER_PROTOCOL_INVALID/,
  );
  assert.throws(
    /** Từ chối đường dẫn run directory không được launcher cấp.
     */
    () => parsePickerRequestFrame(encodeFrame(runId, path.join(os.tmpdir(), 'foreign')), runDirectory),
    /PICKER_PROTOCOL_INVALID/,
  );
});

test('uses exact heading and isolated Vite/browser resources', /** Kiểm tra heading chính xác và tài nguyên Vite/browser cô lập. */ async () => {
  assert.equal(isAllowedPickerUrl('http://localhost:5173/login'), true);
  assert.equal(isAllowedPickerUrl('http://127.0.0.1:3000/api/v1/me'), true);
  assert.equal(isAllowedPickerUrl('https://fonts.googleapis.com/css'), false);
  assert.equal(isAllowedPickerUrl('http://localhost:5174/login'), false);
  const runId = randomUUID();
  const runDirectory = await createTestDirectory(runId);
  try {
    const dependencies = createPickerDependencies();
    const result = await runPickerSmoke({
      runId,
      email: 'integrated-' + runId + '-0@example.invalid',
      password: TEST_PASSWORD,
      runDirectory,
    }, dependencies);
    assert.equal(result.outcome, 'PICKER_READY');
    assert.equal(result.cleanup, 'VERIFIED');
    assert.equal(result.browserPid, 43211);
    assert.equal(result.loginStatus, 200);
    assert.equal(result.meStatus, 200);
    assert.equal(result.workspacesStatus, 200);
    assert.equal(dependencies.state.headingQuery.role, 'heading');
    assert.equal(dependencies.state.headingQuery.name, 'Ch\u1ecdn workspace');
    assert.equal(dependencies.state.headingQuery.exact, true);
    assert.ok(dependencies.state.pickerTimeout > 0 && dependencies.state.pickerTimeout <= 10_000);
    assert.equal(dependencies.state.viteOptions.configLoader, 'runner');
    assert.equal(dependencies.state.viteOptions.envDir, path.join(runDirectory, '.vite-env'));
    assert.deepEqual(dependencies.state.viteOptions.envDirEntries, []);
    assert.equal(dependencies.state.viteOptions.cacheDir, path.join(runDirectory, '.vite-cache'));
    assert.equal(dependencies.state.launchOptions.channel, 'chrome');
    assert.deepEqual(dependencies.state.launchOptions.env, {
      SystemRoot: 'C:\\Windows',
      TEMP: runDirectory,
      TMP: runDirectory,
      NODE_ENV: 'development',
      HOMEDRIVE: 'C:',
    });
    assert.equal(dependencies.state.contextOptions.acceptDownloads, false);
    assert.equal(dependencies.state.contextOptions.serviceWorkers, 'block');
    assert.equal(Object.hasOwn(dependencies.state.contextOptions, 'userDataDir'), false);
    assert.equal(dependencies.state.filled, 2);
    assert.equal(dependencies.state.blockedExternal, true);
    assert.equal(dependencies.state.browserClosed, true);
    assert.equal(dependencies.state.browserDisconnected, true);
    assert.equal(dependencies.state.serverClosed, true);
    assert.equal(dependencies.state.viteClosed, true);
    assert.deepEqual(dependencies.state.order, ['context', 'browser', 'server', 'vite']);
  } finally {
    await fs.rm(runDirectory, { recursive: true, force: true });
  }
});

test('runs the positive Workbench matrix through owned fake browser resources', /** Chạy matrix qua page/Vite/Chrome stub và kiểm tra output đã lọc. */ async () => {
  const runId = randomUUID();
  const runDirectory = await createTestDirectory(runId);
  try {
    const fixture = parsePickerRequestFrame(
      encodeWorkbenchFrame(runId, runDirectory),
      runDirectory,
    );
    const dependencies = createWorkbenchDependencies(fixture);
    const result = await runWorkbenchSmoke(fixture, dependencies);
    assert.equal(result.outcome, 'WORKBENCH_READY');
    assert.equal(result.cleanup, 'VERIFIED');
    assert.equal(result.loginStatus, 200);
    assert.equal(result.meStatus, 200);
    assert.equal(result.workspacesStatus, 200);
    assert.ok(result.workbenchMs >= 0);
    assert.equal(result.failedStage, null);
    assert.deepEqual(result.stages, {
      templateProbeStatus: 200,
      deviceProbeStatus: 200,
      templatesTabVisible: true,
      devicesTabVisible: true,
      draftPostStatus: 201,
      draftReadbackStatus: 200,
      typedDefaultMatch: true,
      versionHistoryStatus: 200,
      versionDetailStatus: 200,
      snapshotIntegrityVerified: true,
      publishedPinVisible: true,
      activeOwnerLoaded: true,
      pinnedVersionLoaded: true,
      registrationStatus: 201,
      registrationPinMatches: true,
      registrationOwnerMatches: true,
      registrationStatesMatch: true,
      pollStatus: 200,
      pollPending: true,
      pollSecretFieldsAbsent: true,
      issueDisabled: true,
      claimUnavailable: true,
      issueCallCount: 0,
      claimCallCount: 0,
      nextSetupControlsVisible: true,
      switchedToUser: true,
      userTabsAbsent: true,
      workspaceDataAbsent: true,
    });
    assert.equal(dependencies.state.workspaceRole, 'USER');
    assert.deepEqual(dependencies.state.setupControlChecks, [
      { kind: 'usb', exact: true, visible: true },
      { kind: 'qr', exact: true, visible: true },
    ]);
    assert.equal(dependencies.state.browserClosed, true);
    assert.equal(dependencies.state.browserDisconnected, true);
    assert.equal(dependencies.state.serverClosed, true);
    assert.equal(dependencies.state.viteClosed, true);
    assert.equal(dependencies.state.viteOptions.configLoader, 'runner');
    assert.equal(dependencies.state.viteOptions.envDir, path.join(runDirectory, '.vite-env'));
    assert.deepEqual(dependencies.state.viteOptions.envDirEntries, []);
    assert.equal(dependencies.state.viteOptions.cacheDir, path.join(runDirectory, '.vite-cache'));
    assert.deepEqual(dependencies.state.order, ['context', 'browser', 'server', 'vite']);
    assert.equal(Object.hasOwn(result, 'templateVersionId'), false);
    assert.equal(JSON.stringify(result).includes(TEST_PASSWORD), false);
    assert.equal(JSON.stringify(result).includes(fixture.templateVersionId), false);
  } finally {
    await fs.rm(runDirectory, { recursive: true, force: true });
  }
});

test('fails a late issue request observed without response during context shutdown', /** Request muộn qua origin API thứ hai vẫn bị đếm tới cleanup. */ async () => {
  const runId = randomUUID();
  const runDirectory = await createTestDirectory(runId);
  try {
    const fixture = parsePickerRequestFrame(
      encodeWorkbenchFrame(runId, runDirectory),
      runDirectory,
    );
    const dependencies = createWorkbenchDependencies(fixture, { lateIssueRequestOnClose: true });
    const result = await runWorkbenchSmoke(fixture, dependencies);
    assert.equal(dependencies.state.lateIssueRequestHadNoResponse, true);
    assert.equal(result.cleanup, 'VERIFIED');
    assert.equal(result.outcome, 'WORKBENCH_FAILED');
    assert.equal(result.failedStage, 'ISSUE_CLAIM_ATTEMPT');
    assert.equal(result.stages.switchedToUser, true);
    assert.equal(result.stages.issueCallCount, 1);
    assert.equal(result.stages.claimCallCount, 0);
  } finally {
    await fs.rm(runDirectory, { recursive: true, force: true });
  }
});

test('rejects a foreign redirect before typing and closes owned resources', /** Không điền credential nếu kiểm tra origin thất bại. */ async () => {
  const runId = randomUUID();
  const runDirectory = await createTestDirectory(runId);
  try {
    const dependencies = createPickerDependencies({ redirectUrl: 'https://foreign.example.invalid/login' });
    const result = await runPickerSmoke({
      runId,
      email: 'integrated-' + runId + '-0@example.invalid',
      password: TEST_PASSWORD,
      runDirectory,
    }, dependencies);
    assert.equal(result.outcome, 'PICKER_FAILED');
    assert.equal(result.cleanup, 'VERIFIED');
    assert.equal(dependencies.state.filled, 0);
    assert.equal(dependencies.state.serverClosed, true);
    assert.equal(dependencies.state.viteClosed, true);
  } finally {
    await fs.rm(runDirectory, { recursive: true, force: true });
  }
});

test('rejects a non-loopback Vite listener before launching Chrome', /** Listener Vite phải bind loopback trước khi khởi chạy Chrome. */ async () => {
  const runId = randomUUID();
  const runDirectory = await createTestDirectory(runId);
  try {
    const dependencies = createPickerDependencies({
      viteAddress: { address: '0.0.0.0', family: 'IPv4', port: 5173 },
    });
    const result = await runPickerSmoke({
      runId,
      email: 'integrated-' + runId + '-0@example.invalid',
      password: TEST_PASSWORD,
      runDirectory,
    }, dependencies);
    assert.equal(result.outcome, 'PICKER_FAILED');
    assert.equal(result.cleanup, 'VERIFIED');
    assert.equal(dependencies.state.launchOptions, undefined);
    assert.equal(dependencies.state.filled, 0);
    assert.equal(dependencies.state.viteClosed, true);
  } finally {
    await fs.rm(runDirectory, { recursive: true, force: true });
  }
});

test('keeps cleanup uncertain if browser exit status is missing', /** Yêu cầu xác nhận trạng thái thoát của browser. */ async () => {
  const runId = randomUUID();
  const runDirectory = await createTestDirectory(runId);
  try {
    const dependencies = createPickerDependencies({ unconfirmedBrowserExit: true });
    const result = await runPickerSmoke({
      runId,
      email: 'integrated-' + runId + '-0@example.invalid',
      password: TEST_PASSWORD,
      runDirectory,
    }, dependencies);
    assert.equal(result.outcome, 'PICKER_CLEANUP_UNVERIFIED');
    assert.equal(result.cleanup, 'UNCERTAIN');
    assert.equal(result.browserPid, 43211);
    assert.equal(dependencies.state.viteClosed, true);
  } finally {
    await fs.rm(runDirectory, { recursive: true, force: true });
  }
});
test('reports browser cleanup uncertainty and retains owned PID', /** Giữ cleanup ở trạng thái chưa xác minh nếu đóng browser thất bại. */ async () => {
  const runId = randomUUID();
  const runDirectory = await createTestDirectory(runId);
  try {
    const dependencies = createPickerDependencies({ failBrowserClose: true });
    const result = await runPickerSmoke({
      runId,
      email: 'integrated-' + runId + '-0@example.invalid',
      password: TEST_PASSWORD,
      runDirectory,
    }, dependencies);
    assert.equal(result.outcome, 'PICKER_CLEANUP_UNVERIFIED');
    assert.equal(result.cleanup, 'UNCERTAIN');
    assert.equal(result.browserPid, 43211);
    assert.equal(dependencies.state.viteClosed, true);
  } finally {
    await fs.rm(runDirectory, { recursive: true, force: true });
  }
});
