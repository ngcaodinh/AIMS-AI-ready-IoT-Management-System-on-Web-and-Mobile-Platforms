import type { SessionMetadata } from '../auth/api.ts';
import {
  isContractUuid,
  workspaceRequest,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import {
  buildRuleCreatePayload,
  buildRuleDryRunPayload,
  buildRulePatchPayload,
  parseRuleDraftDto,
  parseRuleDraftJsonText,
  parseRuleDryRunResult,
  parseRulePageDto,
  parseRuleRunNowResponse,
  parseRuleSummaryDto,
  type PinnedRuleDeviceSource,
  type RuleDraftContentDto,
  type RuleDraftDto,
  type RuleDryRunRequestInput,
  type RuleDryRunResultDto,
  type RulePageDto,
  type RuleRunNowResponseDto,
  type RuleSummaryDto,
} from './ruleContract.ts';

export interface RuleRequestContext {
  workspaceId: string;
  session: SessionMetadata;
}

/**
 * Liệt kê danh sách Rule thuộc quyền sở hữu của người dùng hiện tại trong workspace (`GET /api/v1/rules`).
 * Chỉ trả metadata tóm tắt (`RuleSummaryDto`), không chứa trigger/conditions/actions riêng tư.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên trong RAM.
 * Param: options — tham số phân trang `limit` (1–100), `cursor` opaque và `signal` hủy.
 * Output: `RulePageDto` gồm `items` và `nextCursor`.
 * Errors: 400 `CURSOR_INVALID`, 401/403/409, 503.
 */
export async function listRulesApi(
  ctx: RuleRequestContext,
  options: { limit?: number; cursor?: string | null; signal?: AbortSignal } = {},
): Promise<RulePageDto> {
  const params = new URLSearchParams();
  if (options.limit !== undefined) {
    params.set('limit', String(options.limit));
  }
  if (options.cursor) {
    params.set('cursor', options.cursor);
  }
  const qs = params.toString();
  const { body } = await workspaceRequest(`/rules${qs ? `?${qs}` : ''}`, {
    method: 'GET',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    signal: options.signal,
  });
  return parseRulePageDto(body);
}

/**
 * Đọc bản nháp Rule đầy đủ (`GET /api/v1/rules/{id}/draft`) theo quyền owner + workspace hiện hành.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên trong RAM.
 * Param: ruleId — UUID rule cần đọc.
 * Param: signal — tín hiệu hủy khi đổi workspace hoặc chọn rule khác.
 * Output: `RuleDraftDto` phẳng kèm `revision`, `draftRevision`, `publishedVersionId`, `activeVersionId`, `nextRunAt`.
 * Errors: 404 `RULE_NOT_FOUND`, `UnsupportedRuleSchemaError` khi `schemaVersion !== 1`.
 */
export async function getRuleDraftApi(
  ctx: RuleRequestContext,
  ruleId: string,
  signal?: AbortSignal,
): Promise<RuleDraftDto> {
  if (!isContractUuid(ruleId)) {
    throw new WorkspaceApiError('RULE_NOT_FOUND', 404);
  }
  const { body } = await workspaceRequest(`/rules/${encodeURIComponent(ruleId)}/draft`, {
    method: 'GET',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    parseResponseText: parseRuleDraftJsonText,
    signal,
  });
  return body as RuleDraftDto;
}

/**
 * Tạo mới Rule ở trạng thái `DRAFT` (`POST /api/v1/rules`); tuyệt đối không tự gửi lại POST khi mất phản hồi 201
 * (người dùng đối soát lại qua `listRulesApi`).
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên trong RAM.
 * Param: draft — nội dung `RuleDraftContentDto` schemaVersion 1.
 * Param: deviceSources — map thiết bị đã nạp để kiểm binding trước khi gửi.
 * Param: signal — tín hiệu hủy khi rời ngữ cảnh.
 * Output: `RuleDraftDto` với `status: 'DRAFT'`, `revision: 1`, `draftRevision: 1`.
 * Errors: 422 `RULE_LIMIT_EXCEEDED`/`ACTION_INVALID`/`RULE_BINDING_INVALID`/`VALIDATION_ERROR`, 503 `AUDIT_UNAVAILABLE`.
 */
export async function createRuleDraftApi(
  ctx: RuleRequestContext,
  draft: RuleDraftContentDto,
  deviceSources?: ReadonlyMap<string, PinnedRuleDeviceSource>,
  signal?: AbortSignal,
): Promise<RuleDraftDto> {
  const payload = buildRuleCreatePayload(draft, deviceSources);
  const { body } = await workspaceRequest('/rules', {
    method: 'POST',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    body: payload,
    parseResponseText: parseRuleDraftJsonText,
    signal,
  });
  return parseRuleDraftDto(body);
}

/**
 * Cập nhật bản nháp Rule qua `PATCH /api/v1/rules/{id}/draft` kèm header `If-Match` aggregate revision bắt buộc;
 * giữ nguyên `status`, `publishedVersionId`, `activeVersionId` và `nextRunAt` trên server.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên trong RAM.
 * Param: ruleId — UUID rule cần cập nhật.
 * Param: expectedAggregateRevision — giá trị `revision` aggregate hiện tại dùng cho `If-Match: "<N>"`.
 * Param: base — bản gốc dùng tính các top-level field thay đổi.
 * Param: working — bản nháp người dùng muốn lưu.
 * Param: deviceSources — map thiết bị đã nạp.
 * Param: options — cấu hình `allowNoOp` (mặc định `true`) và `signal`.
 * Output: `RuleDraftDto` mới với `revision` và `draftRevision` tăng thêm 1.
 * Errors: 428 `PRECONDITION_REQUIRED`, 412 `VERSION_CONFLICT` (kèm `currentRevision`), 409 `RULE_STATE_CONFLICT`/`REVISION_LIMIT_REACHED`, 422, 404, 503.
 */
export async function patchRuleDraftApi(
  ctx: RuleRequestContext,
  ruleId: string,
  expectedAggregateRevision: number,
  base: RuleDraftContentDto,
  working: RuleDraftContentDto,
  deviceSources?: ReadonlyMap<string, PinnedRuleDeviceSource>,
  options: { allowNoOp?: boolean; signal?: AbortSignal } = {},
): Promise<RuleDraftDto> {
  if (!isContractUuid(ruleId)) {
    throw new WorkspaceApiError('RULE_NOT_FOUND', 404);
  }
  const payload = buildRulePatchPayload(base, working, deviceSources, options.allowNoOp ?? true);
  const { body } = await workspaceRequest(`/rules/${encodeURIComponent(ruleId)}/draft`, {
    method: 'PATCH',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    ifMatchRevision: expectedAggregateRevision,
    body: payload,
    parseResponseText: parseRuleDraftJsonText,
    signal: options.signal,
  });
  return parseRuleDraftDto(body);
}

/**
 * Chuẩn hóa lỗi route chưa được backend mount (Axum trả 404/405 thân rỗng -> `PROTOCOL_ERROR`) thành `ENDPOINT_NOT_READY`,
 * đồng thời giữ nguyên 404 nghiệp vụ như `RULE_NOT_FOUND`.
 * Input
 * Param: error — ngoại lệ thu được từ `workspaceRequest`.
 * Output: ném lại lỗi đã phân loại.
 */
function rethrowRuleRouteError(error: unknown): never {
  if (
    error instanceof WorkspaceApiError
    && (error.status === 405 || (error.status === 404 && error.code === 'PROTOCOL_ERROR'))
  ) {
    throw new WorkspaceApiError('ENDPOINT_NOT_READY', error.status, [], error.correlationId);
  }
  throw error;
}

/**
 * Thăm dò không gây mutation xem endpoint `POST /api/v1/rules/{id}/publish` (hoặc sub-route khác) có được mount hay không.
 * Axum chỉ mount POST trả `405 Method Not Allowed` với header `Allow: POST` cho lời gọi `GET`.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên trong RAM.
 * Param: ruleId — UUID rule hợp lệ.
 * Param: subPath — đường dẫn con dưới `/rules/{id}` (ví dụ `'publish'` hoặc `'dry-run'`).
 * Param: signal — tín hiệu hủy khi đổi rule/workspace.
 * Output: true khi server trả 405 có `Allow` chứa `POST`; ngược lại false (chưa mount hoặc lỗi tạm thời).
 */
export async function probeRuleMutationCapabilityApi(
  ctx: RuleRequestContext,
  ruleId: string,
  subPath: 'publish' | 'enable' | 'disable' | 'archive' | 'run' | 'dry-run',
  signal?: AbortSignal,
): Promise<boolean> {
  if (!isContractUuid(ctx.workspaceId) || !isContractUuid(ctx.session.contextId) || !ctx.session.csrfToken || !isContractUuid(ruleId)) {
    return false;
  }
  try {
    const response = await fetch(`/api/v1/rules/${encodeURIComponent(ruleId)}/${subPath}`, {
      method: 'GET',
      headers: {
        'X-Workspace-Id': ctx.workspaceId,
        'X-Auth-Context-Id': ctx.session.contextId,
      },
      credentials: 'include',
      cache: 'no-store',
      signal,
    });
    if (response.status === 401 || response.status === 409) {
      let code = response.status === 401 ? 'SESSION_EXPIRED' : 'AUTH_CONTEXT_MISMATCH';
      try {
        const parsed = (await response.json()) as { error?: { code?: string }; code?: string };
        code = parsed?.error?.code ?? parsed?.code ?? code;
      } catch {
        // Giữ mã lỗi auth mặc định nếu phản hồi không phải JSON.
      }
      throw new WorkspaceApiError(code, response.status);
    }
    if (response.status === 405) {
      return response.headers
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

/**
 * Phát hành (publish) bản nháp đã lưu thành một `RuleVersion` bất biến qua `POST /api/v1/rules/{id}/publish`
 * kèm header `If-Match` aggregate revision và `{ activate }`.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên trong RAM.
 * Param: ruleId — UUID rule cần publish.
 * Param: expectedAggregateRevision — revision aggregate hiện tại cho header `If-Match`.
 * Param: activate — `false` (chỉ tạo version bất biến) hoặc `true` (chuyển sang version mới đang chạy nếu runtime mở).
 * Param: signal — tín hiệu hủy.
 * Output: `RuleSummaryDto` mới (có `publishedVersionId`, `status`, `revision`).
 * Errors: `428`, `412 VERSION_CONFLICT`, `409 RULE_STATE_CONFLICT`, `422 RULE_BINDING_INVALID`, `503` hoặc `ENDPOINT_NOT_READY`.
 */
export async function publishRuleApi(
  ctx: RuleRequestContext,
  ruleId: string,
  expectedAggregateRevision: number,
  activate: boolean,
  signal?: AbortSignal,
): Promise<RuleSummaryDto> {
  if (!isContractUuid(ruleId)) {
    throw new WorkspaceApiError('RULE_NOT_FOUND', 404);
  }
  try {
    const { body } = await workspaceRequest(`/rules/${encodeURIComponent(ruleId)}/publish`, {
      method: 'POST',
      workspaceId: ctx.workspaceId,
      session: ctx.session,
      ifMatchRevision: expectedAggregateRevision,
      body: { activate },
      signal,
    });
    return parseRuleSummaryDto(body);
  } catch (error) {
    rethrowRuleRouteError(error);
  }
}

/**
 * Chuyển trạng thái vòng đời Rule (`enable`, `disable`, `archive`) kèm `If-Match` aggregate revision (`FEAT-TN-030`).
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên trong RAM.
 * Param: ruleId — UUID rule cần chuyển trạng thái.
 * Param: action — `'enable'`, `'disable'` hoặc `'archive'`.
 * Param: expectedAggregateRevision — revision aggregate cho `If-Match`.
 * Param: signal — tín hiệu hủy.
 * Output: `RuleSummaryDto` mới sau chuyển trạng thái.
 */
export async function transitionRuleLifecycleApi(
  ctx: RuleRequestContext,
  ruleId: string,
  action: 'enable' | 'disable' | 'archive',
  expectedAggregateRevision: number,
  signal?: AbortSignal,
): Promise<RuleSummaryDto> {
  if (!isContractUuid(ruleId)) {
    throw new WorkspaceApiError('RULE_NOT_FOUND', 404);
  }
  try {
    const { body } = await workspaceRequest(`/rules/${encodeURIComponent(ruleId)}/${action}`, {
      method: 'POST',
      workspaceId: ctx.workspaceId,
      session: ctx.session,
      ifMatchRevision: expectedAggregateRevision,
      body: {},
      signal,
    });
    return parseRuleSummaryDto(body);
  } catch (error) {
    rethrowRuleRouteError(error);
  }
}

/**
 * Kích hoạt chạy ngay có chủ đích (`POST /api/v1/rules/{id}/run`) với `Idempotency-Key` bền vững theo ý định người dùng.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên trong RAM.
 * Param: ruleId — UUID rule đang `ENABLED`.
 * Param: idempotencyKey — khóa ASCII 16–128 ký tự (giữ nguyên khi retry thủ công sau mất phản hồi).
 * Param: versionId — UUID `activeVersionId` đang hiển thị để khóa ý định.
 * Param: signal — tín hiệu hủy.
 * Output: `RuleRunNowResponseDto` (`ADMITTED` hoặc `SKIPPED`).
 */
export async function runRuleNowApi(
  ctx: RuleRequestContext,
  ruleId: string,
  idempotencyKey: string,
  versionId?: string,
  signal?: AbortSignal,
): Promise<RuleRunNowResponseDto> {
  if (!isContractUuid(ruleId)) {
    throw new WorkspaceApiError('RULE_NOT_FOUND', 404);
  }
  const bodyPayload = versionId !== undefined ? { versionId } : {};
  try {
    const { body } = await workspaceRequest(`/rules/${encodeURIComponent(ruleId)}/run`, {
      method: 'POST',
      workspaceId: ctx.workspaceId,
      session: ctx.session,
      idempotencyKey,
      body: bodyPayload,
      signal,
    });
    return parseRuleRunNowResponse(body);
  } catch (error) {
    rethrowRuleRouteError(error);
  }
}

/**
 * Gửi kịch bản mô phỏng không tác dụng phụ (`POST /api/v1/rules/{id}/dry-run`) theo hợp đồng ứng viên v1 (`FEAT-TN-029`).
 * Gắn `If-Match` khi mô phỏng `draft` và không gửi `If-Match` khi mô phỏng `versionId` đã publish.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên trong RAM.
 * Param: ruleId — UUID rule cần chạy thử.
 * Param: request — cặp `draft`/`versionId` và `liveSnapshot`/`samples`.
 * Param: options — `ifMatchRevision` (bắt buộc khi `draft`), `deviceSources` và `signal`.
 * Output: `RuleDryRunResultDto` mang `simulation: true`.
 */
export async function dryRunRuleApi(
  ctx: RuleRequestContext,
  ruleId: string,
  request: RuleDryRunRequestInput,
  options: {
    ifMatchRevision?: number;
    deviceSources?: ReadonlyMap<string, PinnedRuleDeviceSource>;
    signal?: AbortSignal;
  } = {},
): Promise<RuleDryRunResultDto> {
  if (!isContractUuid(ruleId)) {
    throw new WorkspaceApiError('RULE_NOT_FOUND', 404);
  }
  const payload = buildRuleDryRunPayload(request, options.deviceSources);
  try {
    const { body } = await workspaceRequest(`/rules/${encodeURIComponent(ruleId)}/dry-run`, {
      method: 'POST',
      workspaceId: ctx.workspaceId,
      session: ctx.session,
      ...('draft' in request && options.ifMatchRevision !== undefined
        ? { ifMatchRevision: options.ifMatchRevision }
        : {}),
      body: payload,
      signal: options.signal,
    });
    return parseRuleDryRunResult(body, ctx.workspaceId);
  } catch (error) {
    rethrowRuleRouteError(error);
  }
}
