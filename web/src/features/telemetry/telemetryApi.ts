import type { SessionMetadata } from '../auth/api.ts';
import type { DatastreamType } from '../templates/templateContract.ts';
import {
  isContractUuid,
  parseErrorEnvelope,
  workspaceRequest,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import {
  buildTelemetryExportQueryString,
  buildTelemetryHistoryQueryString,
  extractSafeCsvFilename,
  MAX_TELEMETRY_SERIES_POINTS,
  parseCsvCoverageHeaders,
  parseTelemetryHistoryJsonText,
  type CsvCoverageHeadersDto,
  type TelemetryExportQueryInput,
  type TelemetryHistoryDto,
  type TelemetryHistoryQueryInput,
} from './telemetryContract.ts';

export interface TelemetryRequestContext {
  workspaceId: string;
  session: SessionMetadata;
}

export interface TelemetryCsvDownloadResult {
  blob: Blob;
  filename: string;
  headers: CsvCoverageHeadersDto;
  byteLength: number;
}

// Thời gian chờ tối đa (ms) cho tải file CSV đồng bộ tối đa 10.000 dòng trước khi hủy socket phía client.
const CSV_EXPORT_TIMEOUT_MS = 30_000;
// Giới hạn số trang tối đa khi tải toàn bộ một series 1000 điểm với page size 100.
const MAX_HISTORY_PAGES = 20;

/**
 * Đọc một trang lịch sử telemetry theo phạm vi workspace (`GET /api/v1/devices/{id}/telemetry`).
 * Input
 * Param: ctx — ngữ cảnh workspace và metadata phiên hiện hành.
 * Param: deviceId — UUID thiết bị cần truy vấn.
 * Param: query — khoảng UTC, stream, resolution, aggregate, cursor và limit.
 * Param: signal — tín hiệu hủy khi đổi workspace hoặc đổi bộ lọc.
 * Param: streamType — kiểu stream để kiểm sớm phép tổng hợp hợp lệ.
 * Output: `TelemetryHistoryDto` đã xác thực schema 0.1.2.
 * Errors: ném `WorkspaceApiError` cho 400 `CURSOR_INVALID`, 422 `QUERY_TOO_LARGE`/`AGGREGATE_UNSUPPORTED`, 404 hoặc lỗi auth/mạng.
 */
export async function getTelemetryHistoryApi(
  ctx: TelemetryRequestContext,
  deviceId: string,
  query: TelemetryHistoryQueryInput,
  signal?: AbortSignal,
  streamType?: DatastreamType,
): Promise<TelemetryHistoryDto> {
  if (!isContractUuid(deviceId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }
  const queryString = buildTelemetryHistoryQueryString(query, streamType);
  const { body } = await workspaceRequest(
    `/devices/${encodeURIComponent(deviceId)}/telemetry?${queryString}`,
    {
      method: 'GET',
      workspaceId: ctx.workspaceId,
      session: ctx.session,
      parseResponseText: parseTelemetryHistoryJsonText,
      signal,
    },
  );
  return body as TelemetryHistoryDto;
}

/**
 * Tải tuần tự các trang của cùng một snapshot truy vấn lịch sử telemetry cho tới hết `nextCursor`
 * mà không tái sử dụng cursor qua bộ lọc hoặc workspace khác.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên hiện hành.
 * Param: deviceId — UUID thiết bị cần đọc series.
 * Param: query — tham số gốc (bỏ qua `cursor` vì hàm tự phân trang từ đầu).
 * Param: signal — tín hiệu hủy khi chuyển workspace/thiết bị hoặc đổi bộ lọc.
 * Param: streamType — kiểu stream đã pin để kiểm tra aggregate hợp lệ.
 * Output: danh sách trang cùng bản gộp `items` tuần tự không mất/trùng điểm.
 * Errors: ném `WorkspaceApiError` ngay khi một trang bị `CURSOR_INVALID`, mất quyền hoặc lỗi mạng (không trả series dở dang như hoàn chỉnh).
 */
export async function fetchAllTelemetrySeriesApi(
  ctx: TelemetryRequestContext,
  deviceId: string,
  query: Omit<TelemetryHistoryQueryInput, 'cursor'>,
  signal?: AbortSignal,
  streamType?: DatastreamType,
): Promise<TelemetryHistoryDto> {
  const limit = query.limit ?? 100;
  const firstPage = await getTelemetryHistoryApi(
    ctx,
    deviceId,
    { ...query, limit },
    signal,
    streamType,
  );
  if (!firstPage.nextCursor) {
    return firstPage;
  }

  const seenCursors = new Set<string>([firstPage.nextCursor]);
  let cursor: string | null = firstPage.nextCursor;

  if (firstPage.resolution === 'RAW') {
    const items = [...firstPage.items];
    for (let pageIndex = 1; pageIndex < MAX_HISTORY_PAGES && cursor; pageIndex += 1) {
      const nextPage = await getTelemetryHistoryApi(
        ctx,
        deviceId,
        { ...query, limit, cursor },
        signal,
        streamType,
      );
      if (nextPage.resolution !== 'RAW') {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      items.push(...nextPage.items);
      if (items.length > MAX_TELEMETRY_SERIES_POINTS) {
        throw new WorkspaceApiError('QUERY_TOO_LARGE', 422);
      }
      if (!nextPage.nextCursor) {
        cursor = null;
        break;
      }
      if (seenCursors.has(nextPage.nextCursor)) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      seenCursors.add(nextPage.nextCursor);
      cursor = nextPage.nextCursor;
    }
    if (cursor !== null) {
      throw new WorkspaceApiError('QUERY_TOO_LARGE', 422);
    }
    return { ...firstPage, items, nextCursor: null };
  }

  const items = [...firstPage.items];
  for (let pageIndex = 1; pageIndex < MAX_HISTORY_PAGES && cursor; pageIndex += 1) {
    const nextPage = await getTelemetryHistoryApi(
      ctx,
      deviceId,
      { ...query, limit, cursor },
      signal,
      streamType,
    );
    if (nextPage.resolution === 'RAW') {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    items.push(...nextPage.items);
    if (items.length > MAX_TELEMETRY_SERIES_POINTS) {
      throw new WorkspaceApiError('QUERY_TOO_LARGE', 422);
    }
    if (!nextPage.nextCursor) {
      cursor = null;
      break;
    }
    if (seenCursors.has(nextPage.nextCursor)) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    seenCursors.add(nextPage.nextCursor);
    cursor = nextPage.nextCursor;
  }
  if (cursor !== null) {
    throw new WorkspaceApiError('QUERY_TOO_LARGE', 422);
  }
  return { ...firstPage, items, nextCursor: null };
}

/**
 * Tải tệp CSV telemetry có kiểm tra quyền, metadata coverage/retention và độ toàn vẹn byte nhận được
 * (`GET /api/v1/devices/{id}/telemetry/export`). Không công bố hoàn tất khi stream bị ngắt giữa chừng.
 * Input
 * Param: ctx — ngữ cảnh workspace và phiên hiện hành.
 * Param: deviceId — UUID thiết bị cần xuất dữ liệu.
 * Param: query — khoảng UTC, danh sách stream (1–64 key), resolution và aggregate.
 * Param: streamTypesByKey — map kiểu stream đã pin của thiết bị.
 * Param: signal — tín hiệu hủy khi đổi workspace hoặc người dùng hủy tải.
 * Output: `TelemetryCsvDownloadResult` chứa Blob UTF-8, filename an toàn và metadata header CSV.
 * Errors: ném `WorkspaceApiError` cho 422 `QUERY_TOO_LARGE`, 403 `SCOPE_REQUIRED`, 404, `NETWORK_ERROR` hoặc `PROTOCOL_ERROR`.
 */
export async function exportTelemetryCsvApi(
  ctx: TelemetryRequestContext,
  deviceId: string,
  query: TelemetryExportQueryInput,
  streamTypesByKey?: ReadonlyMap<string, DatastreamType>,
  signal?: AbortSignal,
): Promise<TelemetryCsvDownloadResult> {
  if (!isContractUuid(ctx.workspaceId) || !isContractUuid(ctx.session.contextId) || !ctx.session.csrfToken) {
    throw new WorkspaceApiError('AUTH_CONTEXT_MISMATCH', 409);
  }
  if (!isContractUuid(deviceId)) {
    throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  }

  const queryString = buildTelemetryExportQueryString(query, streamTypesByKey);
  const controller = new AbortController();
  const timeoutId = window.setTimeout(
    /** Hủy chờ export quá lâu để không treo giao diện tải tệp. */
    () => controller.abort(),
    CSV_EXPORT_TIMEOUT_MS,
  );
  /** Chuyển tiếp tín hiệu hủy khi người dùng chuyển workspace hoặc hủy thao tác. */
  function forwardAbort(): void {
    controller.abort();
  }
  if (signal) {
    if (signal.aborted) {
      window.clearTimeout(timeoutId);
      throw new DOMException('Yêu cầu xuất CSV đã bị hủy do đổi ngữ cảnh.', 'AbortError');
    }
    signal.addEventListener('abort', forwardAbort, { once: true });
  }

  try {
    const response = await fetch(
      `/api/v1/devices/${encodeURIComponent(deviceId)}/telemetry/export?${queryString}`,
      {
        method: 'GET',
        headers: {
          'X-Workspace-Id': ctx.workspaceId,
          'X-Auth-Context-Id': ctx.session.contextId,
        },
        credentials: 'include',
        cache: 'no-store',
        signal: controller.signal,
      },
    );

    if (!response.ok) {
      let errorBody: unknown;
      try {
        errorBody = await response.json();
      } catch {
        if (response.status >= 500) {
          throw new WorkspaceApiError('SERVICE_UNAVAILABLE', response.status);
        }
        throw new WorkspaceApiError('PROTOCOL_ERROR', response.status);
      }
      throw parseErrorEnvelope(response.status, errorBody);
    }

    const contentType = response.headers.get('Content-Type')?.split(';', 1)[0].trim().toLowerCase();
    if (contentType !== 'text/csv') {
      throw new WorkspaceApiError('PROTOCOL_ERROR', response.status);
    }

    const coverageHeaders = parseCsvCoverageHeaders(response.headers);
    const filename = extractSafeCsvFilename(response.headers.get('Content-Disposition'), deviceId);
    const expectedLengthRaw = response.headers.get('Content-Length');
    const expectedLength = expectedLengthRaw !== null && /^\d+$/.test(expectedLengthRaw.trim())
      ? Number.parseInt(expectedLengthRaw.trim(), 10)
      : null;

    let buffer: ArrayBuffer;
    try {
      buffer = await response.arrayBuffer();
    } catch (readError) {
      if (signal?.aborted) {
        if (readError instanceof DOMException && readError.name === 'AbortError') {
          throw readError;
        }
        throw new DOMException('Yêu cầu xuất CSV đã bị hủy.', 'AbortError');
      }
      throw new WorkspaceApiError('NETWORK_ERROR', 0);
    }

    // Nếu server công bố Content-Length nhưng byte nhận thực tế thiếu/dư, coi là tải không toàn vẹn.
    if (expectedLength !== null && buffer.byteLength !== expectedLength) {
      throw new WorkspaceApiError('NETWORK_ERROR', 0);
    }

    return {
      blob: new Blob([buffer], { type: 'text/csv; charset=utf-8' }),
      filename,
      headers: coverageHeaders,
      byteLength: buffer.byteLength,
    };
  } catch (error) {
    if (error instanceof DOMException && error.name === 'AbortError') {
      if (signal?.aborted) throw error;
      throw new WorkspaceApiError('NETWORK_ERROR', 0);
    }
    if (error instanceof WorkspaceApiError) throw error;
    throw new WorkspaceApiError('NETWORK_ERROR', 0);
  } finally {
    window.clearTimeout(timeoutId);
    signal?.removeEventListener('abort', forwardAbort);
  }
}

/**
 * Kích hoạt trình duyệt tải xuống Blob CSV đã nhận đủ byte và giải phóng ngay `objectURL` sau khi mở hộp thoại lưu.
 * Input
 * Param: result — dữ liệu Blob và tên tệp an toàn từ `exportTelemetryCsvApi`.
 * Side effects: tạo thẻ `<a>` tạm thời, gọi `click()` rồi thu hồi `URL.createObjectURL`.
 */
export function triggerBrowserCsvDownload(result: TelemetryCsvDownloadResult): void {
  const objectUrl = URL.createObjectURL(result.blob);
  const link = document.createElement('a');
  link.href = objectUrl;
  link.download = result.filename;
  link.rel = 'noopener';
  link.style.display = 'none';
  document.body.appendChild(link);
  try {
    link.click();
  } finally {
    document.body.removeChild(link);
    window.setTimeout(
      /** Thu hồi objectURL sau khi trình duyệt đã bắt đầu luồng tải tệp từ Blob trong RAM. */
      () => URL.revokeObjectURL(objectUrl),
      1000,
    );
  }
}
