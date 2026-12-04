import type { SessionMetadata } from '../auth/api.ts';
import {
  isContractUuid,
  workspaceRequest,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import {
  buildDashboardCreatePayload,
  buildDashboardPatchPayload,
  parseDashboardDtoJsonText,
  parseDashboardListPageDto,
  type DashboardCreateInput,
  type DashboardDto,
  type DashboardListPageDto,
  type DashboardWidgetDto,
  type PinnedDeviceCapabilitySource,
} from './dashboardContract.ts';

export interface DashboardRequestContext {
  workspaceId: string;
  session: SessionMetadata;
}

/**
 * Liệt kê danh sách dashboard do người dùng hiện tại sở hữu trong workspace (`GET /api/v1/dashboards`).
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên hiện hành.
 * Param: options — phân trang `limit` (1–100) và `cursor` opaque, kèm `signal` hủy.
 * Output: `DashboardListPageDto` gồm `items` (không chứa widgets) và `nextCursor`.
 */
export async function listDashboardsApi(
  ctx: DashboardRequestContext,
  options: { limit?: number; cursor?: string | null; signal?: AbortSignal } = {},
): Promise<DashboardListPageDto> {
  const params = new URLSearchParams();
  if (options.limit !== undefined) {
    params.set('limit', String(options.limit));
  }
  if (options.cursor) {
    params.set('cursor', options.cursor);
  }
  const qs = params.toString();
  const { body } = await workspaceRequest(`/dashboards${qs ? `?${qs}` : ''}`, {
    method: 'GET',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    signal: options.signal,
  });
  return parseDashboardListPageDto(body);
}

/**
 * Đọc chi tiết đầy đủ `DashboardDTO` (`GET /api/v1/dashboards/{id}`) theo phạm vi owner + workspace.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên hiện hành.
 * Param: dashboardId — UUID dashboard cần đọc.
 * Param: signal — tín hiệu hủy khi chuyển workspace hoặc chọn dashboard khác.
 * Output: `DashboardDto` canonical cho cả Web và App.
 * Errors: 404 `DASHBOARD_NOT_FOUND`, `UnsupportedDashboardSchemaError` nếu schemaVersion > 1.
 */
export async function getDashboardApi(
  ctx: DashboardRequestContext,
  dashboardId: string,
  signal?: AbortSignal,
): Promise<DashboardDto> {
  if (!isContractUuid(dashboardId)) {
    throw new WorkspaceApiError('DASHBOARD_NOT_FOUND', 404);
  }
  const { body } = await workspaceRequest(`/dashboards/${encodeURIComponent(dashboardId)}`, {
    method: 'GET',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    parseResponseText: parseDashboardDtoJsonText,
    signal,
  });
  return body as DashboardDto;
}

/**
 * Tạo mới dashboard (`POST /api/v1/dashboards`); không tự động gửi lại POST nếu mất response 201
 * (người dùng đối chiếu qua `listDashboardsApi` + `getDashboardApi` theo đúng ID).
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên hiện hành.
 * Param: input — tên và danh sách widget (0–20).
 * Param: deviceSources — map capability để kiểm trước khi gửi.
 * Param: signal — tín hiệu hủy khi đổi ngữ cảnh.
 * Output: `DashboardDto` vừa lưu (revision 1).
 */
export async function createDashboardApi(
  ctx: DashboardRequestContext,
  input: Pick<DashboardCreateInput, 'name' | 'widgets'>,
  deviceSources?: ReadonlyMap<string, PinnedDeviceCapabilitySource>,
  signal?: AbortSignal,
): Promise<DashboardDto> {
  const payload = buildDashboardCreatePayload(input.name, input.widgets, deviceSources);
  const { body } = await workspaceRequest('/dashboards', {
    method: 'POST',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    body: payload,
    parseResponseText: parseDashboardDtoJsonText,
    signal,
  });
  return body as DashboardDto;
}

/**
 * Cập nhật dashboard theo CAS `If-Match` (`PATCH /api/v1/dashboards/{id}`).
 * Nếu kèm `widgets`, gửi toàn mảng thay thế để backend xác thực all-or-nothing.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên hiện hành.
 * Param: dashboardId — UUID dashboard cần sửa.
 * Param: ifMatchRevision — revision hiện hành của dashboard trên client.
 * Param: patch — tên mới và/hoặc danh sách widget mới.
 * Param: deviceSources — map capability để kiểm trước trên client.
 * Param: signal — tín hiệu hủy khi đổi workspace.
 * Output: `DashboardDto` với revision tăng đúng 1 và `updatedAt` mới.
 * Errors: 412 `VERSION_CONFLICT` (kèm `currentRevision`), 428 `PRECONDITION_REQUIRED`, 422 `WIDGET_INVALID`, 404.
 */
export async function patchDashboardApi(
  ctx: DashboardRequestContext,
  dashboardId: string,
  ifMatchRevision: number,
  patch: { name?: string; widgets?: readonly DashboardWidgetDto[] },
  deviceSources?: ReadonlyMap<string, PinnedDeviceCapabilitySource>,
  signal?: AbortSignal,
): Promise<DashboardDto> {
  if (!isContractUuid(dashboardId)) {
    throw new WorkspaceApiError('DASHBOARD_NOT_FOUND', 404);
  }
  const payload = buildDashboardPatchPayload(patch, deviceSources);
  const { body } = await workspaceRequest(`/dashboards/${encodeURIComponent(dashboardId)}`, {
    method: 'PATCH',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    ifMatchRevision,
    body: payload,
    parseResponseText: parseDashboardDtoJsonText,
    signal,
  });
  return body as DashboardDto;
}

/**
 * Xóa mềm dashboard (`DELETE /api/v1/dashboards/{id}`) với `If-Match` revision;
 * thành công trả `void` ở HTTP 204 mà không xóa command hoặc lịch sử thiết bị liên quan.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên hiện hành.
 * Param: dashboardId — UUID dashboard cần xóa.
 * Param: ifMatchRevision — revision hiện tại để chống xóa đè chỉnh sửa mới.
 * Param: signal — tín hiệu hủy khi đổi ngữ cảnh.
 * Errors: 412 `VERSION_CONFLICT`, 428 `PRECONDITION_REQUIRED`, 404 `DASHBOARD_NOT_FOUND`.
 */
export async function deleteDashboardApi(
  ctx: DashboardRequestContext,
  dashboardId: string,
  ifMatchRevision: number,
  signal?: AbortSignal,
): Promise<void> {
  if (!isContractUuid(dashboardId)) {
    throw new WorkspaceApiError('DASHBOARD_NOT_FOUND', 404);
  }
  await workspaceRequest(`/dashboards/${encodeURIComponent(dashboardId)}`, {
    method: 'DELETE',
    workspaceId: ctx.workspaceId,
    session: ctx.session,
    ifMatchRevision,
    signal,
  });
}
