import type { SessionMetadata } from '../auth/api.ts';
import {
  isContractUuid,
  workspaceRequest,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import {
  buildRuleCreatePayload,
  buildRulePatchPayload,
  parseRuleDraftDto,
  parseRuleDraftJsonText,
  parseRulePageDto,
  type PinnedRuleDeviceSource,
  type RuleDraftContentDto,
  type RuleDraftDto,
  type RulePageDto,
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
