import type { SessionMetadata } from '../auth/api.ts';
import { isContractUuid, workspaceRequest, WorkspaceApiError } from '../workspace/workspaceApi.ts';
import { listTemplatesApi, listTemplateVersionsApi } from '../templates/templateApi.ts';
import {
  parseDeviceRecoveryPageJsonText,
  parseDeviceRegisteredJsonText,
  type TemplateVersionDto,
} from '../templates/templateContract.ts';
import {
  buildDeviceCreatePayload,
  buildDeviceLifecycleReasonPayload,
  parseActiveMembersPageDto,
  parseClaimCredentialResponse,
  parseCreateCredentialResponse,
  parseDeviceDetailJsonText,
  parseDeviceDto,
  parseDeviceLifecycleOperationResponse,
  parseDevicePresenceSnapshotJsonText,
  parseDeviceRecoveryPageDto,
  parseDeviceRegisteredDto,
  parseProvisioningPollResponse,
  validateCanonicalSerial,
  type ClaimCredentialResponse,
  type ClockBearingDevicePresenceSnapshotDto,
  type CreateCredentialResponse,
  type DeviceCreateInput,
  type DeviceDetailDto,
  type DeviceDto,
  type DeviceLifecycleOperationDto,
  type DevicePresenceSnapshotDto,
  type DeviceRecoveryPageDto,
  type DeviceRegisteredDto,
  type ProvisioningPollResponse,
  type WorkspaceActiveMemberDto,
} from './deviceContract.ts';

export interface LiveDeviceContext {
  workspaceId: string;
  session: SessionMetadata;
}

// Giới hạn số trang tối đa khi tự động thu thập danh sách phân trang bằng keyset cursor để tránh vòng lặp vô hạn.
const MAX_REGISTRATION_PAGES = 100;

/**
 * Tải toàn bộ danh sách phiên bản template đã công bố (`PUBLISHED`) trong workspace hiện tại
 * qua tất cả các trang cursor của template và version để form đăng ký thiết bị D4 không bỏ sót bản ở trang sau.
 * Input
 * Param: ctx — ngữ cảnh workspace và metadata phiên.
 * Param: signal — tín hiệu hủy khi người dùng đổi workspace.
 * Output: danh sách `TemplateVersionDto` đã công bố kèm tên template cha trên mọi trang.
 */
export async function listPublishedVersionsForRegistrationApi(
  ctx: LiveDeviceContext,
  signal?: AbortSignal,
): Promise<TemplateVersionDto[]> {
  const seenTemplateIds = new Set<string>();
  const templatesWithVersions: string[] = [];
  const seenTemplateCursors = new Set<string>();
  let templateCursor: string | null = null;

  for (let pageIndex = 0; pageIndex < MAX_REGISTRATION_PAGES; pageIndex += 1) {
    const templatesPage = await listTemplatesApi(ctx, {
      limit: 100,
      cursor: templateCursor,
      signal,
    });
    for (const tpl of templatesPage.items) {
      // Loại bỏ root ARCHIVED (provider từ chối pin mới), nhưng giữ cả PUBLISHED lẫn DRAFT từng công bố version lịch sử.
      const isEligibleRoot = tpl.status === 'PUBLISHED' || tpl.status === 'DRAFT';
      if (isEligibleRoot && tpl.latestPublishedVersionId !== null && !seenTemplateIds.has(tpl.id)) {
        seenTemplateIds.add(tpl.id);
        templatesWithVersions.push(tpl.id);
      }
    }
    if (!templatesPage.nextCursor || seenTemplateCursors.has(templatesPage.nextCursor)) {
      break;
    }
    seenTemplateCursors.add(templatesPage.nextCursor);
    templateCursor = templatesPage.nextCursor;
  }

  const versionLists = await Promise.all(
    templatesWithVersions.map(
      /** Tải qua tất cả trang cursor các phiên bản đã công bố của từng template family. */
      async (templateId): Promise<TemplateVersionDto[]> => {
        const items: TemplateVersionDto[] = [];
        const seenVersionCursors = new Set<string>();
        let versionCursor: string | null = null;

        for (let pageIndex = 0; pageIndex < MAX_REGISTRATION_PAGES; pageIndex += 1) {
          const page = await listTemplateVersionsApi(ctx, templateId, {
            limit: 100,
            cursor: versionCursor,
            signal,
          });
          items.push(...page.items);
          if (!page.nextCursor || seenVersionCursors.has(page.nextCursor)) {
            break;
          }
          seenVersionCursors.add(page.nextCursor);
          versionCursor = page.nextCursor;
        }
        return items;
      },
    ),
  );

  const seenVersionIds = new Set<string>();
  const collected: TemplateVersionDto[] = [];
  for (const list of versionLists) {
    for (const version of list) {
      if (!seenVersionIds.has(version.id)) {
        seenVersionIds.add(version.id);
        collected.push(version);
      }
    }
  }
  return collected;
}

/**
 * Tải toàn bộ danh sách thành viên `ACTIVE` qua mọi trang cursor trong workspace hiện hành
 * (`GET /api/v1/workspaces/{id}/members?status=ACTIVE`) phục vụ chọn `ownerId` khi đăng ký thiết bị.
 * Input
 * Param: ctx — ngữ cảnh workspace và metadata phiên.
 * Param: signal — tín hiệu hủy khi đổi ngữ cảnh.
 * Output: mảng `WorkspaceActiveMemberDto` có trạng thái `ACTIVE` trên mọi trang.
 */
export async function listActiveOwnersForRegistrationApi(
  ctx: LiveDeviceContext,
  signal?: AbortSignal,
): Promise<WorkspaceActiveMemberDto[]> {
  const members: WorkspaceActiveMemberDto[] = [];
  const seenOwnerIds = new Set<string>();
  const seenCursors = new Set<string>();
  let cursor: string | null = null;

  for (let pageIndex = 0; pageIndex < MAX_REGISTRATION_PAGES; pageIndex += 1) {
    const query = cursor
      ? `status=ACTIVE&limit=100&cursor=${encodeURIComponent(cursor)}`
      : 'status=ACTIVE&limit=100';
    const { body } = await workspaceRequest(
      `/workspaces/${encodeURIComponent(ctx.workspaceId)}/members?${query}`,
      {
        method: 'GET',
        workspaceId: ctx.workspaceId,
        session: ctx.session,
        signal,
      },
    );
    const page = parseActiveMembersPageDto(body);
    for (const member of page.items) {
      if (!seenOwnerIds.has(member.userId)) {
        seenOwnerIds.add(member.userId);
        members.push(member);
      }
    }
    if (!page.nextCursor || seenCursors.has(page.nextCursor)) {
      break;
    }
    seenCursors.add(page.nextCursor);
    cursor = page.nextCursor;
  }

  return members;
}

/**
 * Đăng ký thiết bị mới và pin chính xác `templateVersionId` UUID (`POST /api/v1/devices`).
 * Input
 * Param: ctx — ngữ cảnh workspace và metadata phiên.
 * Param: input — dữ liệu `serial`, `name`, `model`, `templateVersionId`, `ownerId`.
 * Param: signal — tín hiệu hủy khi đổi workspace.
 * Output: `DeviceRegisteredDto` ở trạng thái `REGISTERED`, `UNKNOWN`, `PROVISIONING` kèm `nextStep`.
 * Errors: `409 DEVICE_EXISTS`, `422 OWNER_INVALID/TEMPLATE_NOT_PUBLISHED/MODEL_MISMATCH/VALIDATION_ERROR`, `404`, `503`.
 */
export async function registerDeviceApi(
  ctx: LiveDeviceContext,
  input: DeviceCreateInput,
  signal?: AbortSignal,
): Promise<DeviceRegisteredDto> {
  const payload = buildDeviceCreatePayload(input);
  const { body } = await workspaceRequest('/devices', {
    method: 'POST',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    body: payload,
    // Đọc từ JSON text thô để giữ nguyên độ chính xác số của `capabilities[*].safeValue` trong receipt.
    parseResponseText: parseDeviceRegisteredJsonText,
    signal,
  });
  return parseDeviceRegisteredDto(body);
}

/**
 * Tra cứu thiết bị theo exact canonical `serial` (`GET /api/v1/devices?serial=...`) trong workspace hiện tại
 * để đối soát khi mất phản hồi 201 (WEB-DEVICE-004).
 * Input
 * Param: ctx — ngữ cảnh workspace và metadata phiên.
 * Param: serial — chuỗi serial nguyên trạng (case-sensitive, không trim).
 * Param: signal — tín hiệu hủy khi đổi workspace.
 * Output: `DeviceRecoveryPageDto` chứa tối đa 1 thiết bị khớp hoặc rỗng nếu chưa tồn tại trong workspace.
 */
export async function recoverDeviceBySerialApi(
  ctx: LiveDeviceContext,
  serial: string,
  signal?: AbortSignal,
): Promise<DeviceRecoveryPageDto> {
  if (!validateCanonicalSerial(serial)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/serial', code: 'FORMAT' }]);
  }
  const { body } = await workspaceRequest(`/devices?serial=${encodeURIComponent(serial)}`, {
    method: 'GET',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    // Đọc từ JSON text thô để giữ nguyên độ chính xác số của `items[*].capabilities[*].safeValue`.
    parseResponseText: parseDeviceRecoveryPageJsonText,
    signal,
  });
  return parseDeviceRecoveryPageDto(body);
}

/**
 * Đọc chi tiết thiết bị và immutable `templateSnapshot` đã pin (`GET /api/v1/devices/{id}`) theo phạm vi workspace/owner.
 * Input
 * Param: ctx — ngữ cảnh workspace và metadata phiên hiện hành.
 * Param: deviceId — UUID thiết bị cần xem.
 * Param: signal — tín hiệu hủy khi đổi workspace hoặc đóng màn hình.
 * Output: `DeviceDetailDto` gồm trường cơ sở, `templateSnapshot` và `snapshotAt`.
 */
export async function getDeviceDetailApi(
  ctx: LiveDeviceContext,
  deviceId: string,
  signal?: AbortSignal,
): Promise<DeviceDetailDto> {
  if (!isContractUuid(deviceId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const { body } = await workspaceRequest(`/devices/${encodeURIComponent(deviceId)}`, {
    method: 'GET',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    parseResponseText: parseDeviceDetailJsonText,
    signal,
  });
  return body as DeviceDetailDto;
}

/**
 * Đọc snapshot trạng thái presence có thẩm quyền (`GET /api/v1/devices/{id}/presence`)
 * để lấy `clockStatus` (nếu backend hỗ trợ v2 draft) và cập nhật `presenceVersion`.
 * Input
 * Param: ctx — ngữ cảnh workspace và metadata phiên hiện hành.
 * Param: deviceId — UUID thiết bị cần lấy snapshot presence.
 * Param: signal — tín hiệu hủy khi đổi workspace hoặc thiết bị.
 * Output: `DevicePresenceSnapshotDto` hoặc `ClockBearingDevicePresenceSnapshotDto`.
 */
export async function getDevicePresenceSnapshotApi(
  ctx: LiveDeviceContext,
  deviceId: string,
  signal?: AbortSignal,
): Promise<DevicePresenceSnapshotDto | ClockBearingDevicePresenceSnapshotDto> {
  if (!isContractUuid(deviceId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const { body } = await workspaceRequest(`/devices/${encodeURIComponent(deviceId)}/presence`, {
    method: 'GET',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    parseResponseText: parseDevicePresenceSnapshotJsonText,
    signal,
  });
  return body as DevicePresenceSnapshotDto | ClockBearingDevicePresenceSnapshotDto;
}

/**
 * Yêu cầu cấp credential USB cho thiết bị (`POST /api/v1/devices/{id}/credentials`);
 * gửi body rỗng hoàn toàn kèm `Idempotency-Key` bắt buộc.
 * Input
 * Param: ctx — ngữ cảnh workspace và metadata phiên.
 * Param: deviceId — UUID thiết bị cần cấp credential.
 * Param: idempotencyKey — khóa 16–128 ký tự ASCII in được.
 * Param: signal — tín hiệu hủy khi đổi workspace.
 * Output: `CreateCredentialResponse` (201 bundle một lần, 202 pending, hoặc 200 status replay).
 */
export async function issueDeviceCredentialApi(
  ctx: LiveDeviceContext,
  deviceId: string,
  idempotencyKey: string,
  signal?: AbortSignal,
): Promise<CreateCredentialResponse> {
  if (!isContractUuid(deviceId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const { status, body } = await workspaceRequest(`/devices/${encodeURIComponent(deviceId)}/credentials`, {
    method: 'POST',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    idempotencyKey,
    signal,
  });
  return parseCreateCredentialResponse(status, body);
}

/**
 * Thăm dò trạng thái operation (`GET /api/v1/provisioning-operations/{id}`) theo discriminator `kind` tường minh.
 * Chỉ trả metadata; từ chối mọi secret nếu server/proxy trả sai.
 * Input
 * Param: ctx — ngữ cảnh workspace và metadata phiên.
 * Param: operationId — UUID operation cần kiểm tra.
 * Param: signal — tín hiệu hủy khi đổi workspace hoặc dừng polling.
 * Output: `ProvisioningPollResponse` chỉ chứa metadata an toàn.
 */
export async function pollProvisioningOperationApi(
  ctx: LiveDeviceContext,
  operationId: string,
  signal?: AbortSignal,
): Promise<ProvisioningPollResponse> {
  if (!isContractUuid(operationId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const { body } = await workspaceRequest(`/provisioning-operations/${encodeURIComponent(operationId)}`, {
    method: 'GET',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    signal,
  });
  return parseProvisioningPollResponse(body);
}

/**
 * Tiêu thụ credential USB một lần từ escrow (`POST /api/v1/provisioning-operations/{id}/claim-credential`);
 * gửi body rỗng kèm `Idempotency-Key` mới cho intent claim.
 * Input
 * Param: ctx — ngữ cảnh workspace và metadata phiên.
 * Param: operationId — UUID operation đang READY + AVAILABLE.
 * Param: idempotencyKey — khóa 16–128 ký tự ASCII in được.
 * Param: signal — tín hiệu hủy khi đổi workspace.
 * Output: `ClaimCredentialResponse` (200 `BUNDLE` một lần hoặc `STATUS` khi replay).
 * Errors: `409 CREDENTIAL_NOT_READY / CREDENTIAL_ALREADY_CLAIMED`, `410 CREDENTIAL_ESCROW_EXPIRED`, `404`.
 */
export async function claimUsbCredentialApi(
  ctx: LiveDeviceContext,
  operationId: string,
  idempotencyKey: string,
  signal?: AbortSignal,
): Promise<ClaimCredentialResponse> {
  if (!isContractUuid(operationId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const { body } = await workspaceRequest(
    `/provisioning-operations/${encodeURIComponent(operationId)}/claim-credential`,
    {
      method: 'POST',
      workspaceId: ctx.workspaceId,
      session: ctx.session,
      idempotencyKey,
      signal,
    },
  );
  return parseClaimCredentialResponse(body);
}

/**
 * Chuyển lỗi 404/405 khi route vòng đời 039 chưa gắn trên backend thành `ENDPOINT_NOT_READY`, giữ nguyên 404 resource.
 * Input
 * Param: error — ngoại lệ từ `workspaceRequest`.
 * Output: ném lại lỗi đã phân loại.
 */
function rethrowLifecycleRouteError(error: unknown): never {
  if (
    error instanceof WorkspaceApiError
    && (error.status === 405 || (error.status === 404 && error.code === 'PROTOCOL_ERROR'))
  ) {
    throw new WorkspaceApiError('ENDPOINT_NOT_READY', error.status, [], error.correlationId);
  }
  throw error;
}

/**
 * Thăm dò không gây mutation xem các endpoint vòng đời thiết bị FEAT-TN-039 (`/suspend`, `/resume`, `/archive`)
 * đã mở trên backend hay đang bị đóng cổng (405 Allow: POST = sẵn sàng; 404/200 HTML = chưa gắn).
 * Input
 * Param: ctx — ngữ cảnh workspace và metadata phiên.
 * Param: deviceId — UUID thiết bị cần kiểm tra affordance.
 * Param: signal — tín hiệu hủy.
 * Output: bản đồ capability cho từng hành động vòng đời 039.
 */
export async function probeDeviceLifecycleCapabilitiesApi(
  ctx: LiveDeviceContext,
  deviceId: string,
  signal?: AbortSignal,
): Promise<{ suspend: boolean; resume: boolean; archive: boolean }> {
  const closed = { suspend: false, resume: false, archive: false };
  if (!isContractUuid(ctx.workspaceId) || !isContractUuid(ctx.session.contextId) || !isContractUuid(deviceId)) {
    return closed;
  }
  /** Thăm dò từng sub-route vòng đời bằng GET để nhận dạng chính xác 405 Allow: POST. */
  async function checkAction(action: 'suspend' | 'resume' | 'archive'): Promise<boolean> {
    try {
      const res = await fetch(`/api/v1/devices/${encodeURIComponent(deviceId)}/${action}`, {
        method: 'GET',
        headers: {
          'X-Workspace-Id': ctx.workspaceId,
          'X-Auth-Context-Id': ctx.session.contextId,
        },
        credentials: 'include',
        cache: 'no-store',
        signal,
      });
      if (res.status === 401 || res.status === 409) {
        let code = res.status === 401 ? 'SESSION_EXPIRED' : 'AUTH_CONTEXT_MISMATCH';
        try {
          const parsed = (await res.json()) as { error?: { code?: string }; code?: string };
          code = parsed?.error?.code ?? parsed?.code ?? code;
        } catch {
          // Giữ mã lỗi auth mặc định nếu phản hồi không phải JSON.
        }
        throw new WorkspaceApiError(code, res.status);
      }
      if (res.status === 405) {
        return res.headers
          .get('Allow')
          ?.split(',')
          .some((method) => method.trim().toUpperCase() === 'POST') ?? false;
      }
      return false;
    } catch (error) {
      if (error instanceof WorkspaceApiError) {
        throw error;
      }
      return false;
    }
  }
  const [suspend, resume, archive] = await Promise.all([
    checkAction('suspend'),
    checkAction('resume'),
    checkAction('archive'),
  ]);
  return { suspend, resume, archive };
}

/**
 * Tạm ngừng thiết bị ở tầng ứng dụng và phát ý định thu hồi credential xuống broker (`POST /api/v1/devices/{id}/suspend`).
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên Admin.
 * Param: deviceId — UUID thiết bị cần tạm ngừng.
 * Param: ifMatchRevision — aggregate revision hiện tại dùng cho `If-Match`.
 * Param: reason — lý do tạm ngừng (1–500 ký tự).
 * Param: signal — tín hiệu hủy.
 * Output: `DeviceLifecycleOperationDto` với trạng thái `brokerStatus` tách biệt.
 */
export async function suspendDeviceApi(
  ctx: LiveDeviceContext,
  deviceId: string,
  ifMatchRevision: number,
  reason: string,
  signal?: AbortSignal,
): Promise<DeviceLifecycleOperationDto> {
  if (!isContractUuid(deviceId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const payload = buildDeviceLifecycleReasonPayload(reason);
  try {
    const { body } = await workspaceRequest(`/devices/${encodeURIComponent(deviceId)}/suspend`, {
      method: 'POST',
      workspaceId: ctx.workspaceId,
      session: ctx.session,
      ifMatchRevision,
      body: payload,
      signal,
    });
    return parseDeviceLifecycleOperationResponse(body);
  } catch (error) {
    rethrowLifecycleRouteError(error);
  }
}

/**
 * Khởi tạo tiến trình khôi phục thiết bị đã `SUSPENDED` và `REVOKED` (`POST /api/v1/devices/{id}/resume`).
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên Admin.
 * Param: deviceId — UUID thiết bị đang `SUSPENDED`.
 * Param: ifMatchRevision — revision hiện tại cho `If-Match`.
 * Param: reason — lý do khôi phục (1–500 ký tự).
 * Param: signal — tín hiệu hủy.
 * Output: `DeviceLifecycleOperationDto` cha cho luồng cấp credential C2 mới.
 */
export async function resumeDeviceApi(
  ctx: LiveDeviceContext,
  deviceId: string,
  ifMatchRevision: number,
  reason: string,
  signal?: AbortSignal,
): Promise<DeviceLifecycleOperationDto> {
  if (!isContractUuid(deviceId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const payload = buildDeviceLifecycleReasonPayload(reason);
  try {
    const { body } = await workspaceRequest(`/devices/${encodeURIComponent(deviceId)}/resume`, {
      method: 'POST',
      workspaceId: ctx.workspaceId,
      session: ctx.session,
      ifMatchRevision,
      body: payload,
      signal,
    });
    return parseDeviceLifecycleOperationResponse(body);
  } catch (error) {
    rethrowLifecycleRouteError(error);
  }
}

/**
 * Lưu trữ mềm thiết bị (`POST /api/v1/devices/{id}/archive`) sau khi đã thu hồi broker và không còn lệnh/OTA đang treo.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên Admin.
 * Param: deviceId — UUID thiết bị ở trạng thái `REGISTERED` hoặc `SUSPENDED`.
 * Param: ifMatchRevision — revision hiện tại cho `If-Match`.
 * Param: reason — lý do lưu trữ (1–500 ký tự).
 * Param: signal — tín hiệu hủy.
 * Output: `DeviceDto` đã chuyển `ARCHIVED`, giữ nguyên lịch sử telemetry/audit.
 */
export async function archiveDeviceApi(
  ctx: LiveDeviceContext,
  deviceId: string,
  ifMatchRevision: number,
  reason: string,
  signal?: AbortSignal,
): Promise<DeviceDto> {
  if (!isContractUuid(deviceId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const payload = buildDeviceLifecycleReasonPayload(reason);
  try {
    const { body } = await workspaceRequest(`/devices/${encodeURIComponent(deviceId)}/archive`, {
      method: 'POST',
      workspaceId: ctx.workspaceId,
      session: ctx.session,
      ifMatchRevision,
      body: payload,
      signal,
    });
    return parseDeviceDto(body);
  } catch (error) {
    rethrowLifecycleRouteError(error);
  }
}
