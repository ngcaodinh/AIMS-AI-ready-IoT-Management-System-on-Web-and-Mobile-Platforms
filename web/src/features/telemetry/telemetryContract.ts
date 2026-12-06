import {
  assertAllowedKeys,
  isContractUuid,
  isJsonRecord,
  isNonNegativeInt,
  isUtcTimestamp,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import type { DatastreamType } from '../templates/templateContract.ts';

export type TelemetryResolution = 'RAW' | 'MINUTE' | 'HOUR';
export type TelemetryAggregate = 'min' | 'max' | 'avg' | 'count';
export type TelemetryQuality = 'GOOD' | 'NULL' | 'SERVER_TIME';
export type TelemetryTimeBasis = 'DEVICE' | 'SERVER';
export type TelemetryScalarValue = number | boolean | string;

export interface UtcRangeDto {
  from: string;
  to: string;
}

export interface RawTelemetryPointDto {
  pointId: string;
  effectiveAt: string;
  observedAt: string | null;
  receivedAt: string;
  value: TelemetryScalarValue | null;
  quality: TelemetryQuality;
  timeBasis: TelemetryTimeBasis;
}

export interface QualityCountsDto {
  GOOD: number;
  NULL: number;
  SERVER_TIME: number;
}

export interface TelemetryBucketDto {
  bucketStart: string;
  bucketEnd: string;
  value: number | null;
  min: number | null;
  max: number | null;
  avg: number | null;
  count: number;
  nullCount: number;
  gap: boolean;
  qualityCounts: QualityCountsDto;
  partial: boolean;
}

export type TelemetryHistoryDto =
  | {
      deviceId: string;
      stream: string;
      unit: string | null;
      resolution: 'RAW';
      aggregate: null;
      requestedRange: UtcRangeDto;
      coverageRange: UtcRangeDto | null;
      retentionTruncated: boolean;
      snapshotAt: string;
      totalItems: number;
      items: RawTelemetryPointDto[];
      nextCursor: string | null;
    }
  | {
      deviceId: string;
      stream: string;
      unit: string | null;
      resolution: 'MINUTE' | 'HOUR';
      aggregate: TelemetryAggregate;
      requestedRange: UtcRangeDto;
      coverageRange: UtcRangeDto | null;
      retentionTruncated: boolean;
      snapshotAt: string;
      totalItems: number;
      items: TelemetryBucketDto[];
      nextCursor: string | null;
    };

export interface TelemetryHistoryQueryInput {
  from: string;
  to: string;
  stream: string;
  resolution?: TelemetryResolution;
  aggregate?: TelemetryAggregate;
  cursor?: string;
  limit?: number;
}

export interface TelemetryExportQueryInput {
  from: string;
  to: string;
  streams: string[];
  resolution?: TelemetryResolution;
  aggregate?: TelemetryAggregate;
}

export interface CsvCoverageHeadersDto {
  requestedRangeRaw: string;
  coverageRangeRaw: string;
  requestedRange: UtcRangeDto;
  coverageRange: UtcRangeDto | null;
  retentionTruncated: boolean;
  rowCount: number;
}

// Giới hạn số điểm tối đa của một series biểu đồ theo FEAT-TN-014 §8.3.
export const MAX_TELEMETRY_SERIES_POINTS = 1000;
// Giới hạn số dòng dữ liệu tối đa cho một lần xuất CSV theo FEAT-TN-015 §8.3.
export const MAX_CSV_EXPORT_ROWS = 10_000;
// Cửa sổ lưu trữ lịch sử raw tối đa 7 ngày (ms) theo chính sách retention của BA.
export const MAX_TELEMETRY_RANGE_MS = 7 * 24 * 60 * 60 * 1000;
// Giới hạn tối đa số stream cho phép trong một lần xuất CSV.
export const MAX_EXPORT_STREAMS = 64;

const STRICT_UTC_Z_PATTERN = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?Z$/;
const CANONICAL_ROW_COUNT_PATTERN = /^(?:0|[1-9][0-9]{0,3}|10000)$/;
const SAFE_CSV_FILENAME_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\.csv$/;

const RESOLUTIONS = new Set<string>(['RAW', 'MINUTE', 'HOUR']);
const AGGREGATES = new Set<string>(['min', 'max', 'avg', 'count']);

const HISTORY_KEYS = new Set<string>([
  'deviceId', 'stream', 'unit', 'resolution', 'aggregate', 'requestedRange',
  'coverageRange', 'retentionTruncated', 'snapshotAt', 'totalItems', 'items', 'nextCursor',
]);
const RANGE_KEYS = new Set<string>(['from', 'to']);
const RAW_POINT_KEYS = new Set<string>([
  'pointId', 'effectiveAt', 'observedAt', 'receivedAt', 'value', 'quality', 'timeBasis',
]);
const BUCKET_KEYS = new Set<string>([
  'bucketStart', 'bucketEnd', 'value', 'min', 'max', 'avg',
  'count', 'nullCount', 'gap', 'qualityCounts', 'partial',
]);
const QUALITY_COUNT_KEYS = new Set<string>(['GOOD', 'NULL', 'SERVER_TIME']);

/**
 * Kiểm tra số JSON hữu hạn (loại bỏ NaN/Infinity).
 * Input
 * Param: value — giá trị cần kiểm tra kiểu số hữu hạn.
 * Output: true khi là `number` hữu hạn.
 */
function isFiniteNumber(value: unknown): value is number {
  return typeof value === 'number' && Number.isFinite(value);
}

/**
 * Kiểm tra chuỗi timestamp UTC đúng dạng RFC3339-Z nghiêm ngặt không chứa khoảng trắng hay offset khác UTC.
 * Input
 * Param: value — chuỗi thời gian cần xác thực.
 * Output: true khi hợp lệ theo `$defs/UtcTimestamp`.
 */
function isStrictUtcZ(value: unknown): value is string {
  return typeof value === 'string' && STRICT_UTC_Z_PATTERN.test(value) && isUtcTimestamp(value);
}

/**
 * Parse một khoảng thời gian nửa mở `[from, to)` UTC từ response JSON của API telemetry.
 * Input
 * Param: raw — object `{ from, to }` chưa tin cậy.
 * Output: `UtcRangeDto` đã xác thực `from < to`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu trường, thừa trường hoặc `from >= to`.
 */
function parseUtcRange(raw: unknown): UtcRangeDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, RANGE_KEYS);
  if (!isStrictUtcZ(raw.from) || !isStrictUtcZ(raw.to)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (Date.parse(raw.from) >= Date.parse(raw.to)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return { from: raw.from, to: raw.to };
}

/**
 * Parse một điểm dữ liệu thô (`RawPoint`) theo đúng nhánh `GOOD`/`SERVER_TIME`/`NULL` của `telemetry.v1.json`.
 * Bảo toàn nguyên vẹn số `0`, giá trị `null`, `observedAt` nullable và nguồn thời gian `DEVICE`/`SERVER`.
 * Input
 * Param: raw — phần tử JSON trong `items` ở độ phân giải `RAW`.
 * Output: `RawTelemetryPointDto` hợp lệ.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu vi phạm ràng buộc giữa `quality`, `timeBasis` và `value`.
 */
export function parseRawPoint(raw: unknown): RawTelemetryPointDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, RAW_POINT_KEYS);
  if (
    !isContractUuid(raw.pointId)
    || !isStrictUtcZ(raw.effectiveAt)
    || !(raw.observedAt === null || isStrictUtcZ(raw.observedAt))
    || !isStrictUtcZ(raw.receivedAt)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  if (raw.quality === 'NULL') {
    if (raw.value !== null || (raw.timeBasis !== 'DEVICE' && raw.timeBasis !== 'SERVER')) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    return {
      pointId: raw.pointId,
      effectiveAt: raw.effectiveAt,
      observedAt: raw.observedAt,
      receivedAt: raw.receivedAt,
      value: null,
      quality: 'NULL',
      timeBasis: raw.timeBasis,
    };
  }

  const validScalar = isFiniteNumber(raw.value) || typeof raw.value === 'boolean' || typeof raw.value === 'string';
  if (!validScalar) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  if (raw.quality === 'GOOD' && raw.timeBasis === 'DEVICE') {
    return {
      pointId: raw.pointId,
      effectiveAt: raw.effectiveAt,
      observedAt: raw.observedAt,
      receivedAt: raw.receivedAt,
      value: raw.value as TelemetryScalarValue,
      quality: 'GOOD',
      timeBasis: 'DEVICE',
    };
  }

  if (raw.quality === 'SERVER_TIME' && raw.timeBasis === 'SERVER') {
    return {
      pointId: raw.pointId,
      effectiveAt: raw.effectiveAt,
      observedAt: raw.observedAt,
      receivedAt: raw.receivedAt,
      value: raw.value as TelemetryScalarValue,
      quality: 'SERVER_TIME',
      timeBasis: 'SERVER',
    };
  }

  throw new WorkspaceApiError('PROTOCOL_ERROR');
}

/**
 * Parse một bucket tổng hợp (`Bucket`) của `MINUTE`/`HOUR` theo `telemetry.v1.json`.
 * Giữ nguyên phân biệt giữa `gap: true` (`count + nullCount === 0`) và bucket chỉ có điểm null (`gap: false, nullCount > 0`).
 * Input
 * Param: raw — phần tử JSON trong `items` của độ phân giải tổng hợp.
 * Output: `TelemetryBucketDto` hợp lệ.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai kiểu, âm count hoặc thừa field.
 */
function parseTelemetryBucket(raw: unknown): TelemetryBucketDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, BUCKET_KEYS);
  if (
    !isStrictUtcZ(raw.bucketStart)
    || !isStrictUtcZ(raw.bucketEnd)
    || Date.parse(raw.bucketStart) >= Date.parse(raw.bucketEnd)
    || !(raw.value === null || isFiniteNumber(raw.value))
    || !(raw.min === null || isFiniteNumber(raw.min))
    || !(raw.max === null || isFiniteNumber(raw.max))
    || !(raw.avg === null || isFiniteNumber(raw.avg))
    || !isNonNegativeInt(raw.count)
    || !isNonNegativeInt(raw.nullCount)
    || typeof raw.gap !== 'boolean'
    || !isJsonRecord(raw.qualityCounts)
    || typeof raw.partial !== 'boolean'
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  assertAllowedKeys(raw.qualityCounts, QUALITY_COUNT_KEYS);
  if (
    !isNonNegativeInt(raw.qualityCounts.GOOD)
    || !isNonNegativeInt(raw.qualityCounts.NULL)
    || !isNonNegativeInt(raw.qualityCounts.SERVER_TIME)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  // Bảo vệ bất biến bucket rỗng: `gap === true` chỉ xảy ra khi cả count và nullCount đều bằng 0.
  if (raw.gap && (raw.count !== 0 || raw.nullCount !== 0)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  return {
    bucketStart: raw.bucketStart,
    bucketEnd: raw.bucketEnd,
    value: raw.value,
    min: raw.min,
    max: raw.max,
    avg: raw.avg,
    count: raw.count,
    nullCount: raw.nullCount,
    gap: raw.gap,
    qualityCounts: {
      GOOD: raw.qualityCounts.GOOD,
      NULL: raw.qualityCounts.NULL,
      SERVER_TIME: raw.qualityCounts.SERVER_TIME,
    },
    partial: raw.partial,
  };
}

/**
 * Giải mã và xác thực toàn bộ phản hồi `TelemetryHistory` từ `GET /api/v1/devices/{id}/telemetry`.
 * Input
 * Param: raw — đối tượng JSON từ backend.
 * Output: `TelemetryHistoryDto` tách nhánh `RAW` và `MINUTE`/`HOUR`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai schema, `RAW` có aggregate, hoặc vượt cap 1000/100.
 */
export function parseTelemetryHistoryDto(raw: unknown): TelemetryHistoryDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, HISTORY_KEYS);
  if (
    !isContractUuid(raw.deviceId)
    || typeof raw.stream !== 'string' || raw.stream.length < 1
    || !(raw.unit === null || typeof raw.unit === 'string')
    || typeof raw.resolution !== 'string' || !RESOLUTIONS.has(raw.resolution)
    || typeof raw.retentionTruncated !== 'boolean'
    || !isStrictUtcZ(raw.snapshotAt)
    || !isNonNegativeInt(raw.totalItems) || raw.totalItems > MAX_TELEMETRY_SERIES_POINTS
    || !Array.isArray(raw.items) || raw.items.length > 100
    || !(raw.nextCursor === null || (typeof raw.nextCursor === 'string' && raw.nextCursor.length >= 1))
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  const requestedRange = parseUtcRange(raw.requestedRange);
  const coverageRange = raw.coverageRange === null ? null : parseUtcRange(raw.coverageRange);

  if (raw.resolution === 'RAW') {
    if (raw.aggregate !== null) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    return {
      deviceId: raw.deviceId,
      stream: raw.stream,
      unit: raw.unit,
      resolution: 'RAW',
      aggregate: null,
      requestedRange,
      coverageRange,
      retentionTruncated: raw.retentionTruncated,
      snapshotAt: raw.snapshotAt,
      totalItems: raw.totalItems,
      items: raw.items.map(parseRawPoint),
      nextCursor: raw.nextCursor,
    };
  }

  if (typeof raw.aggregate !== 'string' || !AGGREGATES.has(raw.aggregate)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  return {
    deviceId: raw.deviceId,
    stream: raw.stream,
    unit: raw.unit,
    resolution: raw.resolution as 'MINUTE' | 'HOUR',
    aggregate: raw.aggregate as TelemetryAggregate,
    requestedRange,
    coverageRange,
    retentionTruncated: raw.retentionTruncated,
    snapshotAt: raw.snapshotAt,
    totalItems: raw.totalItems,
    items: raw.items.map(parseTelemetryBucket),
    nextCursor: raw.nextCursor,
  };
}

/**
 * Parse chuỗi JSON thô của `TelemetryHistory` (từ `workspaceRequest` `parseResponseText`).
 * Input
 * Param: rawText — chuỗi JSON UTF-8 nhận từ HTTP response.
 * Output: `TelemetryHistoryDto` đã xác thực.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu JSON hỏng hoặc sai hợp đồng.
 */
export function parseTelemetryHistoryJsonText(rawText: string): TelemetryHistoryDto {
  let parsed: unknown;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return parseTelemetryHistoryDto(parsed);
}

/**
 * Kiểm tra xem kiểu stream đã pin có hỗ trợ phép tổng hợp số (`min`/`max`/`avg`/`count`) hay không.
 * Input
 * Param: streamType — kiểu dữ liệu từ `templateSnapshot.streams`.
 * Output: true chỉ khi `streamType === 'NUMBER'`.
 */
export function supportsNumericAggregate(streamType: DatastreamType): boolean {
  return streamType === 'NUMBER';
}

/**
 * Xác thực đầu vào truy vấn lịch sử `HistoryQuery` và tạo query string chuẩn URLSearchParams.
 * Chặn `from >= to`, khoảng > 7 ngày, `RAW` kèm `aggregate` hoặc `limit` ngoài 1..100 trước khi gọi mạng.
 * Input
 * Param: input — tham số bộ lọc lịch sử do người dùng chọn.
 * Param: streamType — kiểu dữ liệu của stream (tùy chọn, dùng để chặn sớm aggregate cho BOOLEAN/STRING/ENUM).
 * Output: chuỗi query (không gồm dấu `?`).
 * Errors: ném `WorkspaceApiError('VALIDATION_ERROR' | 'AGGREGATE_UNSUPPORTED' | 'QUERY_TOO_LARGE', 422)` kèm fieldErrors.
 */
export function buildTelemetryHistoryQueryString(
  input: TelemetryHistoryQueryInput,
  streamType?: DatastreamType,
): string {
  if (!isStrictUtcZ(input.from)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/from', code: 'FORMAT' }]);
  }
  if (!isStrictUtcZ(input.to)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/to', code: 'FORMAT' }]);
  }
  const fromMs = Date.parse(input.from);
  const toMs = Date.parse(input.to);
  if (fromMs >= toMs) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/to', code: 'RANGE' }]);
  }
  if (toMs - fromMs > MAX_TELEMETRY_RANGE_MS) {
    throw new WorkspaceApiError('QUERY_TOO_LARGE', 422, [{ path: '/to', code: 'RANGE_LIMIT' }]);
  }
  if (typeof input.stream !== 'string' || input.stream.length < 1 || input.stream.includes(',')) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/stream', code: 'FORMAT' }]);
  }

  const resolution = input.resolution ?? 'RAW';
  if (!RESOLUTIONS.has(resolution)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/resolution', code: 'ENUM' }]);
  }
  if (resolution === 'RAW' && input.aggregate !== undefined) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/aggregate', code: 'FORBIDDEN' }]);
  }
  if (input.aggregate !== undefined && !AGGREGATES.has(input.aggregate)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/aggregate', code: 'ENUM' }]);
  }
  if (resolution !== 'RAW' && streamType !== undefined && !supportsNumericAggregate(streamType)) {
    throw new WorkspaceApiError('AGGREGATE_UNSUPPORTED', 422, [{ path: '/aggregate', code: 'AGGREGATE_UNSUPPORTED' }]);
  }
  if (input.limit !== undefined && (!Number.isSafeInteger(input.limit) || input.limit < 1 || input.limit > 100)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/limit', code: 'RANGE' }]);
  }

  const params = new URLSearchParams();
  params.set('from', input.from);
  params.set('to', input.to);
  params.set('stream', input.stream);
  if (input.resolution !== undefined) {
    params.set('resolution', input.resolution);
  }
  if (input.aggregate !== undefined) {
    params.set('aggregate', input.aggregate);
  }
  if (input.cursor !== undefined && input.cursor.length > 0) {
    params.set('cursor', input.cursor);
  }
  if (input.limit !== undefined) {
    params.set('limit', String(input.limit));
  }
  return params.toString();
}

/**
 * Xác thực tham số xuất CSV (`ExportQuery`) theo `telemetry.v1.json` (1–64 stream keys, không nhận cursor).
 * Input
 * Param: input — cấu hình khoảng thời gian, danh sách stream và resolution/aggregate.
 * Param: streamTypesByKey — map kiểu stream đã pin để chặn tổng hợp trên stream không phải NUMBER.
 * Output: chuỗi query cho `GET /api/v1/devices/{id}/telemetry/export`.
 * Errors: ném `WorkspaceApiError(422)` khi stream rỗng, trùng, >64 hoặc vi phạm aggregate.
 */
export function buildTelemetryExportQueryString(
  input: TelemetryExportQueryInput,
  streamTypesByKey?: ReadonlyMap<string, DatastreamType>,
): string {
  if (!isStrictUtcZ(input.from)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/from', code: 'FORMAT' }]);
  }
  if (!isStrictUtcZ(input.to)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/to', code: 'FORMAT' }]);
  }
  const fromMs = Date.parse(input.from);
  const toMs = Date.parse(input.to);
  if (fromMs >= toMs) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/to', code: 'RANGE' }]);
  }
  if (toMs - fromMs > MAX_TELEMETRY_RANGE_MS) {
    throw new WorkspaceApiError('QUERY_TOO_LARGE', 422, [{ path: '/to', code: 'RANGE_LIMIT' }]);
  }

  if (!Array.isArray(input.streams) || input.streams.length < 1 || input.streams.length > MAX_EXPORT_STREAMS) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/stream', code: 'LENGTH' }]);
  }
  if ('cursor' in (input as unknown as Record<string, unknown>) && (input as unknown as Record<string, unknown>).cursor !== undefined) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/cursor', code: 'FORBIDDEN' }]);
  }
  const seen = new Set<string>();
  for (const key of input.streams) {
    if (typeof key !== 'string' || key.length < 1 || key.includes(',') || seen.has(key)) {
      throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/stream', code: 'FORMAT' }]);
    }
    seen.add(key);
  }

  const resolution = input.resolution ?? 'RAW';
  if (!RESOLUTIONS.has(resolution)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/resolution', code: 'ENUM' }]);
  }
  if (resolution === 'RAW' && input.aggregate !== undefined) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/aggregate', code: 'FORBIDDEN' }]);
  }
  if (input.aggregate !== undefined && !AGGREGATES.has(input.aggregate)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/aggregate', code: 'ENUM' }]);
  }
  if (resolution !== 'RAW' && streamTypesByKey) {
    for (const key of input.streams) {
      const kind = streamTypesByKey.get(key);
      if (kind !== undefined && !supportsNumericAggregate(kind)) {
        throw new WorkspaceApiError('AGGREGATE_UNSUPPORTED', 422, [{ path: '/aggregate', code: 'AGGREGATE_UNSUPPORTED' }]);
      }
    }
  }

  const params = new URLSearchParams();
  params.set('from', input.from);
  params.set('to', input.to);
  params.set('stream', input.streams.join(','));
  if (input.resolution !== undefined) {
    params.set('resolution', input.resolution);
  }
  if (input.aggregate !== undefined) {
    params.set('aggregate', input.aggregate);
  }
  return params.toString();
}

/**
 * Parse cặp `fromZ/toZ` dùng cho header `X-Export-Requested-Range` và `X-Export-Coverage-Range`.
 * Input
 * Param: raw — chuỗi `fromZ/toZ` không khoảng trắng.
 * Output: `UtcRangeDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai định dạng hoặc `from >= to`.
 */
function parseSlashUtcRange(raw: string): UtcRangeDto {
  const parts = raw.split('/');
  if (parts.length !== 2 || !isStrictUtcZ(parts[0]) || !isStrictUtcZ(parts[1])) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (Date.parse(parts[0]) >= Date.parse(parts[1])) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return { from: parts[0], to: parts[1] };
}

/**
 * Parse và xác thực bộ header metadata bắt buộc của phản hồi xuất CSV 200 theo `CsvCoverageHeaders` (`0.1.2`).
 * Từ chối giá trị `none` ở `X-Export-Requested-Range`, số dòng có leading zero (`000`), hoặc boolean viết hoa (`False`).
 * Input
 * Param: headers — đối tượng `Headers` (hoặc hàm tra cứu không phân biệt hoa thường) từ HTTP 200.
 * Output: `CsvCoverageHeadersDto` đã chuẩn hóa.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu hoặc sai định dạng bất kỳ header nào.
 */
export function parseCsvCoverageHeaders(
  headers: Pick<Headers, 'get'>,
): CsvCoverageHeadersDto {
  const requestedRaw = headers.get('X-Export-Requested-Range');
  const coverageRaw = headers.get('X-Export-Coverage-Range');
  const truncatedRaw = headers.get('X-Export-Retention-Truncated');
  const rowCountRaw = headers.get('X-Export-Row-Count');

  if (!requestedRaw || !coverageRaw || !truncatedRaw || !rowCountRaw) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (truncatedRaw !== 'true' && truncatedRaw !== 'false') {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (!CANONICAL_ROW_COUNT_PATTERN.test(rowCountRaw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  const requestedRange = parseSlashUtcRange(requestedRaw);
  const coverageRange = coverageRaw === 'none' ? null : parseSlashUtcRange(coverageRaw);

  return {
    requestedRangeRaw: requestedRaw,
    coverageRangeRaw: coverageRaw,
    requestedRange,
    coverageRange,
    retentionTruncated: truncatedRaw === 'true',
    rowCount: Number.parseInt(rowCountRaw, 10),
  };
}

/**
 * Trích xuất tên tệp CSV an toàn từ `Content-Disposition` do server sinh;
 * chặn path traversal (`/` / `\`), control chars hoặc HTML/script trong metadata thiết bị.
 * Input
 * Param: contentDisposition — giá trị header `Content-Disposition` hoặc null.
 * Param: deviceId — UUID thiết bị làm tên dự phòng an toàn khi header thiếu filename.
 * Output: tên tệp ASCII an toàn kết thúc bằng `.csv`.
 */
export function extractSafeCsvFilename(contentDisposition: string | null, deviceId: string): string {
  if (contentDisposition) {
    const match = /filename="?([^";\r\n]+)"?/i.exec(contentDisposition);
    if (match) {
      const candidate = match[1].trim();
      if (SAFE_CSV_FILENAME_PATTERN.test(candidate) && !candidate.includes('..')) {
        return candidate;
      }
    }
  }
  return `telemetry-${deviceId}.csv`;
}

/**
 * Tính khoảng thời gian `[from, to)` UTC chuẩn cho các preset 1h / 24h / 7 ngày.
 * Input
 * Param: preset — khung thời gian chọn nhanh trên UI (`1h`, `24h`, `7d`).
 * Param: nowMs — mốc UTC epoch mili giây (mặc định `Date.now()`, cho phép truyền cố định trong test).
 * Output: `UtcRangeDto` chuẩn UTC RFC3339-Z.
 */
export function computePresetUtcRange(preset: '1h' | '24h' | '7d', nowMs = Date.now()): UtcRangeDto {
  const durationMs = preset === '1h'
    ? 60 * 60 * 1000
    : preset === '24h'
      ? 24 * 60 * 60 * 1000
      : 7 * 24 * 60 * 60 * 1000;
  const to = new Date(nowMs).toISOString();
  const from = new Date(nowMs - durationMs).toISOString();
  return { from, to };
}

/**
 * Định dạng mốc UTC sang nhãn hiển thị theo múi giờ người dùng chọn mà không làm thay đổi chuỗi UTC gốc.
 * Input
 * Param: utcIso — timestamp UTC gốc từ API.
 * Param: timeZone — định danh múi giờ IANA (ví dụ `'UTC'`, `'Asia/Bangkok'`, `'America/New_York'`).
 * Output: chuỗi ngày giờ dễ đọc kèm hậu tố múi giờ; quay về `utcIso` nếu múi giờ không hợp lệ.
 */
export function formatUtcTimestampInTimezone(utcIso: string, timeZone: string): string {
  const timestamp = Date.parse(utcIso);
  if (!Number.isFinite(timestamp)) {
    return utcIso;
  }
  const canonicalZone =
    timeZone === 'Asia/Saigon'
      ? 'Asia/Ho_Chi_Minh'
      : timeZone === 'Etc/UTC' || timeZone === 'Etc/GMT'
        ? 'UTC'
        : timeZone;
  try {
    const formatter = new Intl.DateTimeFormat('en-GB', {
      timeZone: canonicalZone,
      year: 'numeric',
      month: '2-digit',
      day: '2-digit',
      hour: '2-digit',
      minute: '2-digit',
      second: '2-digit',
      hour12: false,
    });
    return `${formatter.format(new Date(timestamp))} (${canonicalZone})`;
  } catch {
    return utcIso;
  }
}

/**
 * Xác định đơn vị hiển thị của series lịch sử theo quy tắc 014/015 (`count` dùng literal `'count'`,
 * null khi stream không khai báo đơn vị).
 * Input
 * Param: unit — trường `unit` trả về từ `TelemetryHistoryDto` hoặc từ pinned stream.
 * Param: aggregate — phép tổng hợp đang xem (hoặc `null` ở `RAW`).
 * Output: chuỗi đơn vị hiển thị hoặc `null`.
 */
export function resolveSeriesDisplayUnit(
  unit: string | null,
  aggregate: TelemetryAggregate | null,
): string | null {
  if (aggregate === 'count') {
    return 'count';
  }
  return unit;
}
