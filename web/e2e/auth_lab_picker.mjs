import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const WEB_ORIGIN = 'http://localhost:5173';
const API_ORIGIN = 'http://127.0.0.1:3000';
const LOGIN_URL = `${WEB_ORIGIN}/login`;
// Giới hạn giao thức để frame stdin không thể tăng bộ nhớ helper hoặc thêm field tùy ý.
const MAX_FRAME_BYTES = 2048;
// Startup/cleanup có deadline riêng; picker state phải đạt trong giới hạn 10 giây đã duyệt.
const WEB_READY_TIMEOUT_MS = 20_000;
const FORM_ACTION_TIMEOUT_MS = 5_000;
const PICKER_TIMEOUT_MS = 10_000;
const WORKBENCH_TIMEOUT_MS = 90_000;
const WORKBENCH_ACTION_TIMEOUT_MS = 10_000;
const CLEANUP_TIMEOUT_MS = 10_000;
const TEMP_PROFILE_PREFIX = 'aims-auth-picker-';
const OWNER_MARKER = '.auth-lab-picker-owner';

/** Đọc đúng một frame stdin có kích thước giới hạn, không ghi nội dung credential ra output.
 * Input
 * Param: stream — stdin riêng của child do launcher sở hữu.
 * Output: Buffer của frame duy nhất trước EOF.
 * Errors: lỗi cố định nếu input vượt giới hạn hoặc pipe không thể đọc.
 */
async function readPickerFrame(stream) {
  const chunks = [];
  let totalBytes = 0;
  for await (const chunk of stream) {
    totalBytes += chunk.length;
    if (totalBytes > MAX_FRAME_BYTES) throw new Error('PICKER_PROTOCOL_INVALID');
    chunks.push(chunk);
  }
  return Buffer.concat(chunks, totalBytes);
}

/** Kiểm tra frame one-shot, runId, user index 0 và profile dưới temp root hiện hành.
 * Input
 * Param: rawFrame — frame byte nhận qua stdin, không có trong argv hoặc environment.
 * Param: tempRoot — root temp để khóa profile vào một thư mục con duy nhất của run.
 * Output: dữ liệu fixture chỉ dùng trong RAM sau khi schema allowlist hợp lệ.
 * Errors: lỗi cố định khi encoding, field, identity, password hoặc đường dẫn sai.
 */
export function parsePickerRequestFrame(rawFrame, tempDirectory = os.tmpdir()) {
  if (!Buffer.isBuffer(rawFrame) || rawFrame.length === 0 || rawFrame.length > MAX_FRAME_BYTES) {
    throw new Error('PICKER_PROTOCOL_INVALID');
  }
  let text;
  try {
    text = new TextDecoder('utf-8', { fatal: true }).decode(rawFrame);
  } catch {
    throw new Error('PICKER_PROTOCOL_INVALID');
  }
  if (!text.endsWith('\n') || text.slice(0, -1).includes('\n') || text.includes('\r')) {
    throw new Error('PICKER_PROTOCOL_INVALID');
  }
  let value;
  try {
    value = JSON.parse(text.slice(0, -1));
  } catch {
    throw new Error('PICKER_PROTOCOL_INVALID');
  }
  if (value === null || typeof value !== 'object' || Array.isArray(value)) {
    throw new Error('PICKER_PROTOCOL_INVALID');
  }
  const mode = value.mode === undefined ? 'picker' : value.mode;
  const pickerKeys = 'email,password,runDirectory,runId';
  const workbenchKeys = [
    'email', 'mode', 'ownerUserId', 'password', 'pollDeviceId', 'pollDeviceSerial',
    'pollOperationId', 'registrationSerial', 'runDirectory', 'runId', 'templateId',
    'templateVersionId', 'workspaceAId', 'workspaceBId',
  ].join(',');
  const actualKeys = Object.keys(value).sort().join(',');
  if ((mode === 'picker' && actualKeys !== pickerKeys)
      || (mode === 'workbench' && actualKeys !== workbenchKeys)
      || !['picker', 'workbench'].includes(mode)) {
    throw new Error('PICKER_PROTOCOL_INVALID');
  }
  if (typeof value.runId !== 'string'
      || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(value.runId)
      || value.email !== 'integrated-' + value.runId + '-0@example.invalid'
      || typeof value.password !== 'string'
      || !/^Aa1[0-9a-f]{32}$/.test(value.password)) {
    throw new Error('PICKER_PROTOCOL_INVALID');
  }
  const expectedDirectory = path.resolve(tempDirectory);
  if (typeof value.runDirectory !== 'string'
      || path.resolve(value.runDirectory) !== expectedDirectory) {
    throw new Error('PICKER_PROTOCOL_INVALID');
  }
  const fixture = {
    mode,
    runId: value.runId,
    email: value.email,
    password: value.password,
    runDirectory: expectedDirectory,
  };
  if (mode === 'workbench') {
    const uuidFields = [
      'workspaceAId', 'workspaceBId', 'templateId', 'templateVersionId',
      'pollDeviceId', 'pollOperationId', 'ownerUserId',
    ];
    if (uuidFields.some((field) => typeof value[field] !== 'string'
        || !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/.test(value[field]))
        || value.workspaceAId === value.workspaceBId) {
      throw new Error('PICKER_PROTOCOL_INVALID');
    }
    const runHex = value.runId.replaceAll('-', '');
    if (value.pollDeviceSerial !== 'INT0508-POLL-' + runHex.slice(0, 16)
        || value.registrationSerial !== 'INT0508-WB-' + runHex.slice(0, 16)) {
      throw new Error('PICKER_PROTOCOL_INVALID');
    }
    for (const field of [
      ...uuidFields, 'pollDeviceSerial', 'registrationSerial',
    ]) fixture[field] = value[field];
  }
  return fixture;
}


/** Chỉ cho phép trang Vite và API loopback đã được phê duyệt.
 * Input
 * Param: rawUrl — URL của một request trong context browser.
 * Output: true nếu URL thuộc origin và đường dẫn local được allowlist.
 */
export function isAllowedPickerUrl(rawUrl) {
  try {
    const url = new URL(rawUrl);
    if (url.protocol !== 'http:' || url.username || url.password) return false;
    if (url.origin === WEB_ORIGIN) return true;
    return url.origin === API_ORIGIN && url.pathname.startsWith('/api/v1/');
  } catch {
    return false;
  }
}

/** Xác nhận run directory và owner marker không phải symlink của invocation hiện tại.
 * Input
 * Param: runDirectory — thư mục temp riêng mà Node và Playwright sử dụng.
 * Param: runId — UUID phải khớp owner marker do launcher tạo trước khi spawn helper.
 * Errors: lỗi cố định nếu thư mục hoặc marker không thuộc run hiện tại.
 */
async function verifyPickerRunDirectory(runDirectory, runId) {
  try {
    const directory = await fs.lstat(runDirectory);
    if (!directory.isDirectory() || directory.isSymbolicLink()) {
      throw new Error('PICKER_RUN_DIRECTORY_INVALID');
    }
    const markerPath = path.join(runDirectory, OWNER_MARKER);
    const markerInfo = await fs.lstat(markerPath);
    if (!markerInfo.isFile() || markerInfo.isSymbolicLink()) {
      throw new Error('PICKER_RUN_DIRECTORY_INVALID');
    }
    const marker = await fs.readFile(markerPath, 'utf8');
    if (marker !== runId) throw new Error('PICKER_RUN_DIRECTORY_INVALID');
  } catch {
    throw new Error('PICKER_RUN_DIRECTORY_INVALID');
  }
}


/** Chờ thao tác cleanup trong thời hạn giới hạn để các owner khác vẫn được đóng.
 * Input
 * Param: closeOperation — thao tác đóng resource do invocation sở hữu.
 * Param: timeoutMilliseconds — thời gian tối đa chờ thao tác.
 * Errors: lỗi cố định nếu thao tác không hoàn tất trước deadline.
 */
async function closeWithDeadline(closeOperation, timeoutMilliseconds = CLEANUP_TIMEOUT_MS) {
  let timer;
  try {
    await Promise.race([
      closeOperation(),
      new Promise(
        /** Deadline ngăn cleanup browser treo làm chậm phần thu hồi backend và DB.
         * Input
         * Param: reject — callback Promise nhận lỗi fixed khi cleanup quá hạn.
         */
        (_, reject) => {
          timer = setTimeout(
            /** Chuyển bước cleanup quá deadline thành lỗi để finally thử resource kế tiếp.
             * Side effects: resolve Promise race bằng fixed cleanup failure.
             */
            () => reject(new Error('PICKER_CLEANUP_TIMEOUT')),
            timeoutMilliseconds,
          );
        },
      ),
    ]);
  } finally {
    clearTimeout(timer);
  }
}

/** Chờ đúng trang login từ Vite owned, không theo redirect và không đọc body.
 * Input
 * Param: fetchPage — fetch loopback được tiêm trong test hoặc dùng mặc định.
 * Param: timeoutMilliseconds — giới hạn startup của Vite.
 * Output: true khi listener trả HTTP 200 tại URL cố định.
 * Errors: false khi server không sẵn sàng trước deadline.
 * Side effects: GET /login chỉ tới localhost:5173, body bị đóng ngay.
 */
export async function waitForPickerWeb(fetchPage = fetch, timeoutMilliseconds = WEB_READY_TIMEOUT_MS) {
  const deadline = performance.now() + timeoutMilliseconds;
  while (performance.now() < deadline) {
    const controller = new AbortController();
    const timer = setTimeout(
      /** Mỗi probe có deadline nhỏ để một listener treo không chặn phần owner cleanup.
       * Side effects: hủy đúng request GET /login đang chờ.
       */
      () => controller.abort(),
      1_000,
    );
    try {
      const response = await fetchPage(LOGIN_URL, {
        signal: controller.signal,
        redirect: 'manual',
      });
      const ready = response.status === 200 && response.url === LOGIN_URL;
      await response.body?.cancel();
      if (ready) return true;
    } catch {
      // Chỉ lần probe loopback thất bại; deadline tổng thể vẫn giới hạn startup.
    } finally {
      clearTimeout(timer);
    }
    await new Promise(
      /** Nhịp chờ ngắn để startup không polling bận CPU.
       * Input
       * Param: resolve — callback kết thúc một nhịp chờ polling.
       */
      (resolve) => setTimeout(resolve, 200),
    );
  }
  return false;
}

/** Chỉ nhận URL màn login cố định trước khi UI được phép điền credential synthetic.
 * Input
 * Param: currentUrl — URL hiện tại do Playwright trả về.
 * Errors: lỗi cố định nếu Vite redirect sang route hoặc origin khác.
 */
function assertPickerLoginUrl(currentUrl) {
  if (currentUrl !== LOGIN_URL) throw new Error('PICKER_LOGIN_ORIGIN_INVALID');
}

/** Đợi DOM picker hiển thị và xác nhận ba response status allowlist sau thao tác login.
 * Input
 * Param: page — tab duy nhất trên origin localhost đã kiểm tra trước khi fill.
 * Param: statuses — chỉ status của POST login, GET me và GET workspaces.
 * Param: startedAt — mốc monotonic lúc gửi login để giới hạn thời gian picker.
 * Output: outcome cùng status/timing tối thiểu, không đọc email hoặc body DOM.
 * Errors: lỗi cố định nếu picker, URL hoặc response chưa đạt trong 10 giây.
 */
async function verifyPickerOutcome(page, statuses, startedAt) {
  const remainingMilliseconds = Math.floor(
    PICKER_TIMEOUT_MS - (performance.now() - startedAt),
  );
  if (remainingMilliseconds <= 0) throw new Error('PICKER_TIMEOUT');
  await page.waitForFunction(
    /** Chỉ trả boolean và so khớp heading chính xác thay vì substring mô tả.
     * Output: true khi heading picker chính xác đang hiển thị.
     */
    () => {
      const card = document.querySelector('.auth-card[data-state="picker"]');
      const heading = card?.querySelector('h1');
      return Boolean(card && card.getClientRects().length
        && heading?.textContent?.trim() === 'Ch\u1ecdn workspace');
    },
    null,
    { timeout: remainingMilliseconds },
  );
  const pickerMs = Math.round(performance.now() - startedAt);
  if (pickerMs > PICKER_TIMEOUT_MS) throw new Error('PICKER_TIMEOUT');
  assertPickerLoginUrl(page.url());
  const card = page.locator('.auth-card[data-state="picker"]');
  const title = card.getByRole('heading', {
    name: 'Ch\u1ecdn workspace',
    exact: true,
  });
  if (!await card.isVisible() || !await title.isVisible()) {
    throw new Error('PICKER_STATE_NOT_VISIBLE');
  }
  // Giữ state thêm một nhịp để phát hiện recovery sau khi request workspace hoàn tất.
  await page.waitForTimeout(250);
  assertPickerLoginUrl(page.url());
  if (!await card.isVisible() || !await title.isVisible()
      || statuses.loginStatus !== 200 || statuses.meStatus !== 200
      || statuses.workspacesStatus !== 200) {
    throw new Error('PICKER_STATE_NOT_STABLE');
  }
  return {
    outcome: 'PICKER_READY',
    loginStatus: statuses.loginStatus,
    meStatus: statuses.meStatus,
    workspacesStatus: statuses.workspacesStatus,
    pickerMs,
  };
}


/** Tạo kết quả Workbench chỉ gồm status và boolean đã được allowlist ở runner.
 * Output: object rỗng trạng thái cho từng giai đoạn, không chứa fixture identity.
 */
function createWorkbenchStages() {
  return {
    templateProbeStatus: null,
    deviceProbeStatus: null,
    templatesTabVisible: false,
    devicesTabVisible: false,
    draftPostStatus: null,
    draftReadbackStatus: null,
    typedDefaultMatch: false,
    versionHistoryStatus: null,
    versionDetailStatus: null,
    snapshotIntegrityVerified: false,
    publishedPinVisible: false,
    activeOwnerLoaded: false,
    pinnedVersionLoaded: false,
    nextSetupControlsVisible: false,
    registrationStatus: null,
    registrationPinMatches: false,
    registrationOwnerMatches: false,
    registrationStatesMatch: false,
    pollStatus: null,
    pollPending: false,
    pollSecretFieldsAbsent: false,
    issueDisabled: false,
    claimUnavailable: false,
    issueCallCount: 0,
    claimCallCount: 0,
    switchedToUser: false,
    userTabsAbsent: false,
    workspaceDataAbsent: false,
  };
}


/** Chọn một workspace theo role hiển thị mà không đọc hoặc ghi lại tên/tài khoản.
 * Input
 * Param: page — tab Playwright duy nhất của run.
 * Param: roleText — nhãn role được phép của membership fixture.
 * Errors: lỗi cố định nếu không có đúng một workspace phù hợp.
 */
async function chooseWorkspaceByRole(page, roleText) {
  const rows = page.locator('.auth-workspaces > li');
  const rowCount = await rows.count();
  let match = null;
  for (let index = 0; index < rowCount; index += 1) {
    const row = rows.nth(index);
    const role = (await row.locator('p').textContent())?.trim();
    if (role === roleText) {
      if (match) throw new Error('WORKBENCH_WORKSPACE_ROLE_AMBIGUOUS');
      match = row;
    }
  }
  if (!match) throw new Error('WORKBENCH_WORKSPACE_ROLE_MISSING');
  const button = match.locator('button[aria-label^="Chọn workspace "]');
  if (await button.count() !== 1) throw new Error('WORKBENCH_WORKSPACE_BUTTON_INVALID');
  await button.click();
  const accessStatus = page.locator('.auth-access-status');
  await accessStatus.waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });
  const text = await accessStatus.textContent();
  const expectedRole = roleText === 'Quản trị viên' ? 'quản trị viên' : 'thành viên';
  if (!text?.includes(expectedRole)) throw new Error('WORKBENCH_WORKSPACE_ROLE_MISMATCH');
}


/** Chờ status do response listener đã lọc ghi nhận, không lưu response body/header.
 * Input
 * Param: page — tab duy nhất dùng nhịp chờ có giới hạn.
 * Param: stages — status allowlist của flow.
 * Param: field — trường status cần kiểm tra.
 * Param: expected — HTTP status mong đợi.
 * Errors: lỗi cố định nếu status không đến hoặc không khớp trước deadline.
 */
async function requireWorkbenchStatus(page, stages, field, expected) {
  const deadline = performance.now() + WORKBENCH_ACTION_TIMEOUT_MS;
  while (stages[field] === null && performance.now() < deadline) {
    await page.waitForTimeout(25);
  }
  if (stages[field] !== expected) throw new Error('WORKBENCH_HTTP_STAGE_FAILED');
}


/** Chạy happy-path Workbench qua các control thật với fixture run-bound và không gọi route giả.
 * Input
 * Param: page — tab localhost duy nhất đã xác nhận picker.
 * Param: fixture — UUID và serial synthetic được cấp trong private stdin frame.
 * Param: stages — object allowlist để ghi status và boolean, không giữ body/identity.
 * Param: observations — metadata response tối thiểu do listener thu thập trong RAM.
 * Output: thời lượng và stage thất bại tùy chọn, không chứa dữ liệu fixture.
 */
async function runWorkbenchFlow(page, fixture, stages, observations) {
  const startedAt = performance.now();
  let failedStage = 'WORKSPACE_A';
  try {
    assertPickerLoginUrl(page.url());
    await chooseWorkspaceByRole(page, 'Quản trị viên');

    failedStage = 'RUNTIME_PROBES';
    const navigation = page.getByRole('navigation', {
      name: 'Chức năng quản trị workspace',
    });
    const templatesTab = navigation.getByRole('button', {
      name: 'Templates (WB-03)', exact: true,
    });
    const devicesTab = navigation.getByRole('button', {
      name: 'Thiết bị & USB (WB-04)', exact: true,
    });
    await templatesTab.waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });
    await devicesTab.waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });
    stages.templatesTabVisible = await templatesTab.isVisible();
    stages.devicesTabVisible = await devicesTab.isVisible();
    await requireWorkbenchStatus(page, stages, 'templateProbeStatus', 200);
    await requireWorkbenchStatus(page, stages, 'deviceProbeStatus', 200);

    failedStage = 'TEMPLATES_TAB';
    await templatesTab.click();
    await page.locator('.tpl-workbench').waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });

    failedStage = 'DRAFT_CREATE';
    const draftName = `INT-0508 Workbench ${fixture.runId.slice(0, 8)}`;
    await page.getByRole('button', { name: 'Tạo template', exact: true }).click();
    await page.locator('#tpl-field-name').fill(draftName);
    await page.locator('#tpl-field-model').fill('G1_TEST_MODEL');
    await page.locator('#tpl-streams-add').click();
    await page.locator('#tpl-stream-0-key').fill('smoke_flag');
    await page.locator('#tpl-stream-0-type').selectOption('BOOLEAN');
    await page.locator('#tpl-stream-0-channelKind').selectOption('TELEMETRY');
    await page.locator('#tpl-stream-0-direction').selectOption('READ');
    await page.locator('#tpl-stream-0-default').fill('true');
    await page.getByRole('button', { name: 'Tạo bản nháp', exact: true }).click();
    await requireWorkbenchStatus(page, stages, 'draftPostStatus', 201);
    await page.getByRole('button', { name: 'Lưu cập nhật nháp', exact: true })
      .waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });

    failedStage = 'DRAFT_READBACK';
    await page.getByRole('button', { name: 'Quay lại danh sách', exact: true }).click();
    const draftRow = page.locator('.tpl-list-item').filter({ hasText: draftName });
    await draftRow.waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });
    if (await draftRow.count() !== 1) throw new Error('WORKBENCH_DRAFT_ROW_INVALID');
    await draftRow.locator('button').click();
    await page.locator('#tpl-field-name').waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });
    await requireWorkbenchStatus(page, stages, 'draftReadbackStatus', 200);
    stages.typedDefaultMatch = (await page.locator('#tpl-field-name').inputValue()) === draftName
      && (await page.locator('#tpl-field-model').inputValue()) === 'G1_TEST_MODEL'
      && (await page.locator('#tpl-stream-0-key').inputValue()) === 'smoke_flag'
      && (await page.locator('#tpl-stream-0-type').inputValue()) === 'BOOLEAN'
      && (await page.locator('#tpl-stream-0-channelKind').inputValue()) === 'TELEMETRY'
      && (await page.locator('#tpl-stream-0-direction').inputValue()) === 'READ'
      && (await page.locator('#tpl-stream-0-default').inputValue()) === 'true';
    if (!stages.typedDefaultMatch) throw new Error('WORKBENCH_DRAFT_READBACK_MISMATCH');

    failedStage = 'VERSION_HISTORY';
    await page.getByRole('button', { name: 'Quay lại danh sách', exact: true }).click();
    const publishedRow = page.locator('.tpl-list-item').filter({
      hasText: 'INT-0508 Published G1 Fixture',
    });
    await publishedRow.waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });
    if (await publishedRow.count() !== 1) throw new Error('WORKBENCH_PUBLISHED_ROW_INVALID');
    stages.publishedPinVisible = (await publishedRow.textContent())?.includes(fixture.templateVersionId) === true;
    await publishedRow.getByRole('button', {
      name: 'Xem & Công bố / Tạo draft', exact: true,
    }).click();
    await page.locator('#tpl-version-select').waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });
    await requireWorkbenchStatus(page, stages, 'versionHistoryStatus', 200);
    if (!stages.publishedPinVisible) throw new Error('WORKBENCH_PUBLISHED_PIN_MISSING');

    failedStage = 'VERSION_DETAIL';
    await page.locator('#tpl-version-select').selectOption(fixture.templateVersionId);
    await page.locator('.tpl-version-detail').waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });
    await requireWorkbenchStatus(page, stages, 'versionDetailStatus', 200);
    const detailText = await page.locator('.tpl-version-detail').textContent();
    stages.snapshotIntegrityVerified = detailText?.includes(fixture.templateVersionId) === true
      && /fan\s*\(BOOLEAN\s*·\s*STATE\/READ_WRITE\)\s*·\s*default=true/.test(detailText || '');
    if (!stages.snapshotIntegrityVerified) throw new Error('WORKBENCH_SNAPSHOT_INTEGRITY_FAILED');

    failedStage = 'DEVICE_TAB';
    await devicesTab.click();
    await page.locator('.dev-workbench').waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });

    failedStage = 'DEVICE_DEPENDENCIES';
    const versionOption = page.locator(
      `#dev-field-version option[value="${fixture.templateVersionId}"]`,
    );
    const ownerOption = page.locator(
      `#dev-field-owner option[value="${fixture.ownerUserId}"]`,
    );
    await versionOption.waitFor({ state: 'attached', timeout: WORKBENCH_ACTION_TIMEOUT_MS });
    await ownerOption.waitFor({ state: 'attached', timeout: WORKBENCH_ACTION_TIMEOUT_MS });
    stages.pinnedVersionLoaded = await versionOption.count() === 1;
    stages.activeOwnerLoaded = await ownerOption.count() === 1;
    if (!stages.pinnedVersionLoaded || !stages.activeOwnerLoaded) {
      throw new Error('WORKBENCH_DEVICE_DEPENDENCY_MISSING');
    }

    failedStage = 'DEVICE_REGISTER';
    await page.locator('#dev-field-serial').fill(fixture.registrationSerial);
    await page.locator('#dev-field-name').fill('INT-0508 Workbench device');
    await page.locator('#dev-field-version').selectOption(fixture.templateVersionId);
    await page.locator('#dev-field-owner').selectOption(fixture.ownerUserId);
    await page.getByRole('button', { name: 'Đăng ký thiết bị', exact: true }).click();
    await requireWorkbenchStatus(page, stages, 'registrationStatus', 201);

    failedStage = 'DEVICE_STATES';
    const registeredCard = page.locator('section[aria-labelledby="dev-status-heading"]');
    await registeredCard.waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });
    const registeredText = await registeredCard.textContent();
    stages.registrationPinMatches = registeredText?.includes(fixture.templateVersionId) === true;
    stages.registrationOwnerMatches = registeredText?.includes(fixture.ownerUserId) === true;
    const registrationSerialMatches = registeredText?.includes(fixture.registrationSerial) === true;
    stages.registrationStatesMatch = registeredText?.includes('Lifecycle: REGISTERED') === true
      && registeredText.includes('Connectivity: UNKNOWN')
      && registeredText.includes('Credential: PROVISIONING');
    if (!registrationSerialMatches || !stages.registrationPinMatches || !stages.registrationOwnerMatches
        || !stages.registrationStatesMatch) {
      throw new Error('WORKBENCH_DEVICE_STATE_MISMATCH');
    }
    const usbSetupControl = page.getByRole('button', {
      name: 'Nạp qua Web USB (FEAT-TN-008)', exact: true,
    });
    const qrSetupControl = page.getByRole('button', {
      name: 'Onboarding QR / BLE (Android FEAT-TN-049–052)', exact: true,
    });
    stages.nextSetupControlsVisible = await usbSetupControl.isVisible()
      && await qrSetupControl.isVisible();
    if (!stages.nextSetupControlsVisible) throw new Error('WORKBENCH_NEXT_SETUP_CONTROL_MISSING');

    failedStage = 'POLL_METADATA';
    await page.locator('#dev-lookup-serial').fill(fixture.pollDeviceSerial);
    await page.getByRole('button', { name: 'Tra cứu theo serial', exact: true }).click();
    await page.locator('section[aria-labelledby="dev-status-heading"]')
      .filter({ hasText: fixture.pollDeviceSerial })
      .waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });
    const issueButton = page.getByRole('button', {
      name: 'Cấp credential USB (Chưa khả dụng)', exact: true,
    });
    stages.issueDisabled = await issueButton.isDisabled();
    await page.locator('#dev-poll-op-id').fill(fixture.pollOperationId);
    await page.getByRole('button', {
      name: 'Thăm dò metadata operation', exact: true,
    }).click();
    await requireWorkbenchStatus(page, stages, 'pollStatus', 200);
    const operationStatus = page.locator('.dev-badge').filter({ hasText: 'Operation: PENDING' });
    await operationStatus.waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });
    const pollPanel = page.locator('section[aria-labelledby="dev-usb-heading"]');
    const pollText = await pollPanel.textContent();
    stages.pollPending = pollText?.includes(fixture.pollOperationId) === true
      && pollText.includes('Kind: CREDENTIAL')
      && pollText.includes('Operation: PENDING')
      && pollText.includes('DeliveryMode: USB_ONE_TIME')
      && pollText.includes('Delivery: PENDING');
    stages.pollSecretFieldsAbsent = await pollPanel.locator(
      '[data-secret], input[type="password"], textarea',
    ).count() === 0 && !(pollText || '').includes(fixture.password);
    const claimButton = page.getByRole('button').filter({
      hasText: 'Nhận gói credential một lần / Claim',
    });
    const claimCount = await claimButton.count();
    const claimUnavailable = claimCount === 0 || (claimCount === 1 && await claimButton.isDisabled());
    stages.claimUnavailable = claimUnavailable;
    if (!stages.issueDisabled || !stages.claimUnavailable || !stages.pollPending
        || !stages.pollSecretFieldsAbsent) {
      throw new Error('WORKBENCH_POLL_METADATA_INVALID');
    }

    failedStage = 'WORKSPACE_B_USER';
    await page.getByRole('button', { name: 'Chuyển workspace', exact: true }).click();
    await page.locator('.auth-card[data-state="picker"] h1')
      .waitFor({ state: 'visible', timeout: WORKBENCH_ACTION_TIMEOUT_MS });
    assertPickerLoginUrl(page.url());
    await chooseWorkspaceByRole(page, 'Thành viên');
    stages.switchedToUser = true;

    failedStage = 'WORKSPACE_B_SCOPE';
    const templatesButtonCount = await page.getByRole('button', {
      name: 'Templates (WB-03)', exact: true,
    }).count();
    const devicesButtonCount = await page.getByRole('button', {
      name: 'Thiết bị & USB (WB-04)', exact: true,
    }).count();
    stages.userTabsAbsent = templatesButtonCount === 0 && devicesButtonCount === 0;
    stages.workspaceDataAbsent = await page.locator('.auth-workbench-stage, .tpl-workbench, .dev-workbench').count() === 0;
    if (!stages.userTabsAbsent || !stages.workspaceDataAbsent) {
      throw new Error('WORKBENCH_USER_SCOPE_LEAK');
    }

    return {
      failedStage: null,
      workbenchMs: Math.round(performance.now() - startedAt),
    };
  } catch {
    return {
      failedStage,
      workbenchMs: Math.round(performance.now() - startedAt),
    };
  }
}


/** Chạy một mode picker hoặc Workbench cô lập và xác nhận process browser thuộc run đã dừng.
 * Input
 * Param: fixture — schema frame, danh tính và thư mục run đã xác minh.
 * Param: dependencies — stub Vite/Playwright cho unit test; mặc định dùng package có sẵn.
 * Output: kết quả cố định theo mode, status/timing allowlist, PID browser và trạng thái cleanup.
 * Side effects: mở Vite loopback, một context không lưu profile và chặn origin ngoài allowlist.
 */
async function runAuthLabSmoke(fixture, dependencies = {}) {
  const isWorkbench = fixture.mode === 'workbench';
  let viteServer;
  let browserServer;
  let browser;
  let context;
  let browserProcess;
  let browserPid = null;
  let browserLaunchAttempted = false;
  let outcome = isWorkbench ? 'WORKBENCH_FAILED' : 'PICKER_FAILED';
  let cleanupPassed = true;
  let pickerMs = null;
  let workbenchMs = isWorkbench ? 0 : null;
  let failedStage = isWorkbench ? 'AUTH_PICKER' : null;
  const workbenchStages = createWorkbenchStages();
  const observations = { issueCallCount: 0, claimCallCount: 0 };
  const statuses = { loginStatus: null, meStatus: null, workspacesStatus: null };
  try {
    await verifyPickerRunDirectory(fixture.runDirectory, fixture.runId);
    const viteEnvDirectory = path.join(fixture.runDirectory, '.vite-env');
    await fs.mkdir(viteEnvDirectory);
    const vite = dependencies.viteModule || await import('vite');
    const chromium = dependencies.chromium || (await import('@playwright/test')).chromium;
    // Cache và envDir nằm trong temp riêng; runner loader tránh config tạm và dotenv ngoài checkout.
    // Tham khảo: https://v7.vite.dev/config/ và https://vite.dev/config/shared-options#envdir
    viteServer = await vite.createServer({
      configFile: path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'vite.config.ts'),
      configLoader: 'runner',
      mode: 'development',
      envDir: viteEnvDirectory,
      cacheDir: path.join(fixture.runDirectory, '.vite-cache'),
      logLevel: 'silent',
      server: { host: 'localhost', port: 5173, strictPort: true },
    });
    await viteServer.listen();
    const address = viteServer.httpServer?.address();
    if (!address || typeof address === 'string' || address.port !== 5173
        || !['127.0.0.1', '::1'].includes(address.address)) {
      throw new Error('PICKER_VITE_OWNERSHIP_INVALID');
    }
    const waitForWeb = dependencies.waitForWeb || waitForPickerWeb;
    if (!await waitForWeb(dependencies.fetchPage)) throw new Error('PICKER_VITE_NOT_READY');

    browserLaunchAttempted = true;
    const browserEnvironment = {
      SystemRoot: 'C:\\Windows',
      TEMP: fixture.runDirectory,
      TMP: fixture.runDirectory,
      NODE_ENV: 'development',
      HOMEDRIVE: 'C:',
    };
    // HOMEDRIVE cho phép Playwright tìm Chrome machine-wide trong Program Files.
    browserServer = await chromium.launchServer({
      channel: 'chrome',
      headless: false,
      timeout: 20_000,
      host: '127.0.0.1',
      port: 0,
      env: browserEnvironment,
    });
    browserProcess = browserServer.process();
    browserPid = browserProcess?.pid ?? null;
    if (!Number.isSafeInteger(browserPid) || browserPid <= 0) {
      throw new Error('PICKER_BROWSER_PID_UNAVAILABLE');
    }
    const emitStarted = dependencies.emitBrowserStarted || (
      /** Gửi event PID cho launcher trước khi điều khiển browser.
       * Input
       * Param: pid — PID process browser do helper sở hữu.
       * Output: Promise hoàn tất sau khi event được ghi.
       */
      (pid) => new Promise(
      /** Tạo Promise để chờ ghi event PID mà không đưa dữ liệu khác vào stdout.
       * Input
       * Param: resolve — callback xác nhận event đã được ghi.
       * Param: reject — callback nhận lỗi ghi event.
       */
      (resolve, reject) => {
        process.stdout.write(JSON.stringify({ event: 'BROWSER_STARTED', browserPid: pid }) + '\n',
          /** Chuyển lỗi ghi stdout thành kết quả Promise để nhánh cleanup chạy tiếp.
           * Input
           * Param: error — lỗi ghi event nếu có.
           */
          (error) => error ? reject(error) : resolve());
      },
      )
    );
    await emitStarted(browserPid);
    browser = await chromium.connect(browserServer.wsEndpoint());
    context = await browser.newContext({
      acceptDownloads: false,
      serviceWorkers: 'block',
      viewport: { width: 1280, height: 900 },
    });
    context.setDefaultTimeout(isWorkbench ? WORKBENCH_ACTION_TIMEOUT_MS : FORM_ACTION_TIMEOUT_MS);
    // Route mọi request của context; chặn service worker để request của trang vẫn qua allowlist.
    // Tham khảo: https://playwright.dev/docs/api/class-browsercontext#browser-context-route
    /** Chặn origin ngoài trước khi tải app, không yêu cầu chính sách egress riêng của OS.
     * Input
     * Param: route — Playwright route chứa URL request của tab duy nhất.
     * Side effects: tiếp tục request local trong allowlist hoặc hủy request ngoài scope.
     */
    async function guardRoute(route) {
      if (isAllowedPickerUrl(route.request().url())) await route.continue();
      else await route.abort('blockedbyclient');
    }
    await context.route('**/*', guardRoute);
    const pages = context.pages();
    for (const extraPage of pages.slice(1)) {
      /** Đóng tab phụ để pilot chỉ điều khiển một tab.
       * Input
       * Param: extraPage — page thừa từ browser context do runner sở hữu.
       */
      await extraPage.close();
    }
    const page = pages[0] || await context.newPage();
    let captureLoginFlow = false;
    let captureWorkbenchFlow = false;
    /** Chỉ giữ status route allowlist; không đọc header, cookie, body hoặc ghi query ra output.
     * Input
     * Param: response — response event từ tab do helper sở hữu.
     */
    function captureResponse(response) {
      try {
        const url = new URL(response.url());
        if (url.origin !== WEB_ORIGIN || url.hash) return;
        const method = response.request().method();
        const status = response.status();
        if (captureLoginFlow) {
          if (method === 'POST' && url.pathname === '/api/v1/auth/login') {
            statuses.loginStatus = status;
          } else if (method === 'GET' && url.pathname === '/api/v1/me') {
            statuses.meStatus = status;
          } else if (method === 'GET' && url.pathname === '/api/v1/workspaces') {
            statuses.workspacesStatus = status;
          }
        }
        if (captureWorkbenchFlow && url.pathname.startsWith('/api/v1/')) {
          const pathName = url.pathname;
          if (method === 'GET' && pathName === '/api/v1/templates'
              && url.searchParams.size === 1 && url.searchParams.get('limit') === '1'
              && workbenchStages.templateProbeStatus === null) {
            workbenchStages.templateProbeStatus = status;
          } else if (method === 'GET' && pathName === '/api/v1/devices'
              && url.searchParams.size === 1
              && url.searchParams.get('serial') === 'runtime-availability-probe'
              && workbenchStages.deviceProbeStatus === null) {
            workbenchStages.deviceProbeStatus = status;
          } else if (method === 'POST' && pathName === '/api/v1/templates'
              && workbenchStages.draftPostStatus === null) {
            workbenchStages.draftPostStatus = status;
          } else if (method === 'GET'
              && pathName === `/api/v1/templates/${fixture.templateId}/versions`
              && workbenchStages.versionHistoryStatus === null) {
            workbenchStages.versionHistoryStatus = status;
          } else if (method === 'GET'
              && pathName === `/api/v1/templates/${fixture.templateId}/versions/${fixture.templateVersionId}`
              && workbenchStages.versionDetailStatus === null) {
            workbenchStages.versionDetailStatus = status;
          } else if (method === 'GET'
              && /^\/api\/v1\/templates\/[0-9a-f-]{36}$/.test(pathName)
              && workbenchStages.draftPostStatus !== null
              && workbenchStages.draftReadbackStatus === null) {
            workbenchStages.draftReadbackStatus = status;
          } else if (method === 'POST' && pathName === '/api/v1/devices'
              && workbenchStages.registrationStatus === null) {
            workbenchStages.registrationStatus = status;
          } else if (method === 'GET'
              && pathName === `/api/v1/provisioning-operations/${fixture.pollOperationId}`
              && workbenchStages.pollStatus === null) {
            workbenchStages.pollStatus = status;
          }
        }
      } catch {
        // Lỗi metadata không được lộ URL hoặc ngăn owner cleanup.
      }
    }
    /** Đếm request POST issue/claim bằng metadata method và path, không chờ response.
     * Input
     * Param: request — request event từ browser context; không đọc body hoặc header.
     * Side effects: tăng hai bộ đếm fixed cho các endpoint mutation đã biết.
     */
    function captureRequest(request) {
      if (!isWorkbench) return;
      try {
        const url = new URL(request.url());
        if (!isAllowedPickerUrl(url.href) || !url.pathname.startsWith('/api/v1/')) return;
        if (request.method() !== 'POST') return;
        if (/^\/api\/v1\/devices\/[^/]+\/credentials$/.test(url.pathname)) {
          observations.issueCallCount += 1;
        } else if (/^\/api\/v1\/provisioning-operations\/[^/]+\/claim-credential$/.test(url.pathname)) {
          observations.claimCallCount += 1;
        }
      } catch {
        // Metadata không hợp lệ bị bỏ qua; không đọc hoặc phát lại request.
      }
    }
    page.on('response', captureResponse);
    context.on('request', captureRequest);
    const documentResponse = await page.goto(LOGIN_URL, {
      waitUntil: 'domcontentloaded',
      timeout: PICKER_TIMEOUT_MS,
    });
    if (documentResponse?.status() !== 200) throw new Error('PICKER_LOGIN_DOCUMENT_FAILED');
    assertPickerLoginUrl(page.url());
    await page.locator('#email').waitFor({ state: 'visible', timeout: PICKER_TIMEOUT_MS });
    assertPickerLoginUrl(page.url());
    await page.locator('#email').fill(fixture.email);
    await page.locator('#password').fill(fixture.password);
    const startedAt = performance.now();
    captureLoginFlow = true;
    await page.locator('.auth-login-submit').click();
    const verified = await verifyPickerOutcome(page, statuses, startedAt);
    pickerMs = verified.pickerMs;
    captureLoginFlow = false;
    if (isWorkbench) {
      captureWorkbenchFlow = true;
      const workbench = await runWorkbenchFlow(page, fixture, workbenchStages, observations);
      workbenchMs = workbench.workbenchMs;
      failedStage = workbench.failedStage;
      outcome = failedStage === null ? 'WORKBENCH_READY' : 'WORKBENCH_FAILED';
    } else {
      outcome = verified.outcome;
    }
  } catch {
    outcome = isWorkbench ? 'WORKBENCH_FAILED' : 'PICKER_FAILED';
    if (isWorkbench && failedStage === null) failedStage = 'AUTH_PICKER';
  } finally {
    if (context) {
      try {
        await closeWithDeadline(
          /** Đóng context do helper tạo và sở hữu.
           */
          () => context.close(),
        );
      } catch {
        cleanupPassed = false;
      }
    }
    if (browser) {
      try {
        await closeWithDeadline(
          /** Đóng client Playwright trước browser server.
           */
          () => browser.close(),
        );
      } catch {
        cleanupPassed = false;
      }
    }
    if (browserServer) {
      try {
        browserProcess = browserServer.process();
      } catch {
        cleanupPassed = false;
      }
      try {
        await closeWithDeadline(
          /** Dừng browser server thuộc run và chờ thao tác đóng có deadline.
           */
          () => browserServer.close(),
        );
      } catch {
        cleanupPassed = false;
      }
      const browserExitConfirmed = browserProcess && (
        Number.isInteger(browserProcess.exitCode) || typeof browserProcess.signalCode === 'string'
      );
      if (!browserExitConfirmed) {
        cleanupPassed = false;
      }
    } else if (browserLaunchAttempted) {
      cleanupPassed = false;
    }
    if (viteServer) {
      try {
        await closeWithDeadline(
          /** Đóng Vite do helper khởi tạo sau khi browser kết thúc.
           */
          () => viteServer.close(),
        );
      } catch {
        cleanupPassed = false;
      }
    }
  }
  if (isWorkbench) {
    workbenchStages.issueCallCount = observations.issueCallCount;
    workbenchStages.claimCallCount = observations.claimCallCount;
    if (outcome === 'WORKBENCH_READY'
        && (observations.issueCallCount !== 0 || observations.claimCallCount !== 0)) {
      outcome = 'WORKBENCH_FAILED';
      failedStage = 'ISSUE_CLAIM_ATTEMPT';
    }
  }
  if (!cleanupPassed) {
    outcome = isWorkbench ? 'WORKBENCH_CLEANUP_UNVERIFIED' : 'PICKER_CLEANUP_UNVERIFIED';
  }
  const result = {
    event: 'RESULT',
    outcome,
    loginStatus: statuses.loginStatus,
    meStatus: statuses.meStatus,
    workspacesStatus: statuses.workspacesStatus,
    pickerMs,
    browserPid,
    cleanup: cleanupPassed ? 'VERIFIED' : 'UNCERTAIN',
  };
  if (isWorkbench) {
    result.mode = 'workbench';
    result.workbenchMs = workbenchMs;
    result.stages = workbenchStages;
    result.failedStage = outcome === 'WORKBENCH_READY' ? null : failedStage;
  }
  return result;
}


/** Duy trì API test cũ cho chế độ picker không thay đổi.
 * Input
 * Param: fixture — frame picker synthetic.
 * Param: dependencies — dependency giả chỉ dùng trong test.
 * Output: kết quả picker theo schema cũ.
 */
export async function runPickerSmoke(fixture, dependencies = {}) {
  return runAuthLabSmoke({ ...fixture, mode: 'picker' }, dependencies);
}


/** Chạy chế độ Workbench độc quyền bằng cùng owner, Vite, browser và cleanup.
 * Input
 * Param: fixture — frame Workbench gắn run và UUID synthetic.
 * Param: dependencies — dependency giả chỉ dùng trong test.
 * Output: stage boolean/status allowlist không có identity hoặc payload.
 */
export async function runWorkbenchSmoke(fixture, dependencies = {}) {
  return runAuthLabSmoke({ ...fixture, mode: 'workbench' }, dependencies);
}


/** Đọc frame riêng và chỉ in enum, status cùng timing trong allowlist.
 * Side effects: không ghi exception thô hoặc credential ra stdout.
 */
async function main() {
  let result = {
    event: 'RESULT',
    outcome: 'PICKER_FAILED',
    loginStatus: null,
    meStatus: null,
    workspacesStatus: null,
    pickerMs: null,
    browserPid: null,
    cleanup: 'VERIFIED',
  };
  try {
    const frame = parsePickerRequestFrame(await readPickerFrame(process.stdin));
    result = frame.mode === 'workbench'
      ? await runWorkbenchSmoke(frame)
      : await runPickerSmoke(frame);
  } catch {
    result.outcome = 'PICKER_FAILED';
  }
  process.stdout.write(JSON.stringify(result) + '\n');
  if (!['PICKER_READY', 'WORKBENCH_READY'].includes(result.outcome)
      || result.cleanup !== 'VERIFIED') {
    process.exitCode = 1;
  }
}


if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  await main();
}
