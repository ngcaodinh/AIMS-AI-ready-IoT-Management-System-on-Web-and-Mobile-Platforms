import {
  assertAllowedKeys,
  isContractUuid,
  isJsonRecord,
  isNonNegativeInt,
  isPositiveInt,
  isUtcTimestamp,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import { isValidIanaTimezone } from '../workspace/workspaceContract.ts';
import { normalizeProfileTimezone } from './timezoneFormatter.ts';

/** DTO phản hồi khi cập nhật `PATCH /api/v1/me/preferences` (chỉ gồm projection preference toàn cục). */
export interface ProfilePreferencesDto {
  displayTimezone: string;
  preferencesRevision: number;
}

/** Payload gửi lên `PATCH /api/v1/me/preferences` theo hợp đồng v1 (chỉ cho phép `displayTimezone`). */
export interface PatchProfilePreferencesPayload {
  displayTimezone: string;
}

export type AuditActorType = 'USER' | 'API_KEY' | 'SYSTEM';
export type AuditPhase = 'MUTATION' | 'INTENT' | 'RESULT';
export type AuditResult = 'COMMITTED' | 'ADMITTED' | 'SUCCEEDED' | 'FAILED' | 'UNKNOWN' | 'DENIED';

/** Mục thay đổi trường đã redacted trong AuditLogDTO v1 (chỉ field path và giá trị metadata an toàn). */
export interface AuditChangeEntry {
  field: string;
  before?: string | number | boolean | null;
  after?: string | number | boolean | null;
}

/** Liên kết tài nguyên cùng workspace trong AuditLogDTO (link không phải quyền đọc tài nguyên đích). */
export interface AuditLinkEntry {
  resourceType: string;
  resourceId: string;
}

/** Bản ghi nhật ký kiểm toán đã redaction từ `GET /api/v1/audit-logs` (FEAT-TN-040). */
export interface AuditLogDto {
  schemaVersion: 1;
  id: string;
  workspaceId: string;
  actorType: AuditActorType;
  actorId: string | null;
  initiatedBy: string | null;
  ruleOwnerId: string | null;
  action: string;
  resourceType: string;
  resourceId: string;
  phase: AuditPhase;
  result: AuditResult;
  reasonCode: string | null;
  revisionBefore: number | null;
  revisionAfter: number | null;
  changes: AuditChangeEntry[];
  links: AuditLinkEntry[];
  occurredAt: string;
  createdAt: string;
  correlationId: string;
  entryPoint: string;
}

/** Trang kết quả keyset pagination cho `GET /api/v1/audit-logs`. */
export interface AuditLogsPageDto {
  items: AuditLogDto[];
  nextCursor: string | null;
  coverage?: string | null;
}

/** Bộ lọc truy vấn hợp lệ cho `GET /api/v1/audit-logs`. */
export interface AuditLogQueryFilters {
  from?: string;
  to?: string;
  actorId?: string;
  action?: string;
  resourceType?: string;
  resourceId?: string;
  correlationId?: string;
  cursor?: string;
  limit?: number;
}

/** Mô tả năng lực bị chặn do backend Batch 3/040 chưa gắn endpoint trên nhánh hiện tại. */
export interface BlockedPreferenceCapability {
  capability: 'PATCH_PROFILE_PREFERENCES' | 'LIST_AUDIT_LOGS';
  status: 'BLOCKED_DEPENDENCY';
  endpoint: string;
  dependencyRef: string;
  reason: string;
}

// Khai báo BLOCKED_DEPENDENCY trung thực cho các endpoint FEAT-TN-041/040 chưa có trên origin/dev; không dùng mock fallback.
export const WB12_BLOCKED_CAPABILITIES: Record<'patchPreferences' | 'auditLogs', BlockedPreferenceCapability> = {
  patchPreferences: {
    capability: 'PATCH_PROFILE_PREFERENCES',
    status: 'BLOCKED_DEPENDENCY',
    endpoint: 'PATCH /api/v1/me/preferences',
    dependencyRef: 'FEAT-TN-041 backend profile preferences endpoint',
    reason: 'Backend chưa mở PATCH /api/v1/me/preferences trên nhánh hiện tại; chưa thể lưu múi giờ mới lên máy chủ (vẫn đọc GET /me và xem trước nhãn cục bộ).',
  },
  auditLogs: {
    capability: 'LIST_AUDIT_LOGS',
    status: 'BLOCKED_DEPENDENCY',
    endpoint: 'GET /api/v1/audit-logs',
    dependencyRef: 'FEAT-TN-040 backend workspace audit log query endpoint',
    reason: 'Backend chưa mở GET /api/v1/audit-logs trên nhánh hiện tại; chưa thể tải nhật ký kiểm toán quản trị của workspace.',
  },
};

// Danh sách key cho phép ở phản hồi `PATCH /api/v1/me/preferences`.
const PROFILE_PREFERENCES_KEYS = new Set<string>(['displayTimezone', 'preferencesRevision']);
// Các trường cấm tuyệt đối trong body PATCH /me/preferences (thuộc 048 hoặc nhạy cảm về quyền).
const FORBIDDEN_PROFILE_FIELDS = new Set<string>(['pushEnabled', 'minSeverity', 'userId', 'workspaceId', 'role', 'id', 'email']);

const AUDIT_PAGE_KEYS = new Set<string>(['items', 'nextCursor']);
const AUDIT_LOG_KEYS = new Set<string>([
  'schemaVersion',
  'id',
  'workspaceId',
  'actorType',
  'actorId',
  'initiatedBy',
  'ruleOwnerId',
  'action',
  'resourceType',
  'resourceId',
  'phase',
  'result',
  'reasonCode',
  'revisionBefore',
  'revisionAfter',
  'changes',
  'links',
  'occurredAt',
  'createdAt',
  'correlationId',
  'entryPoint',
]);
const AUDIT_CHANGE_KEYS = new Set<string>(['field', 'before', 'after']);
const AUDIT_LINK_KEYS = new Set<string>(['resourceType', 'resourceId']);
const AUDIT_ACTOR_TYPES = new Set<string>(['USER', 'API_KEY', 'SYSTEM']);
const AUDIT_PHASES = new Set<string>(['MUTATION', 'INTENT', 'RESULT']);
const AUDIT_RESULTS = new Set<string>(['COMMITTED', 'ADMITTED', 'SUCCEEDED', 'FAILED', 'UNKNOWN', 'DENIED']);
// Danh sách trường bí mật tuyệt đối không được xuất hiện trong AuditLogDTO phía UI (phòng vệ sâu chống lộ bí mật).
const FORBIDDEN_SECRET_FIELDS = new Set<string>([
  'password',
  'passwordHash',
  'token',
  'tokenHash',
  'installationProof',
  'secret',
  'ciphertext',
  'mqttPassword',
  'wifiPassword',
  'pop',
  'privateKey',
  'cookie',
  'authorization',
]);

// Khoảng thời gian truy vấn tối đa (ms) cho `GET /api/v1/audit-logs`: 30 ngày theo FEAT-TN-040.
export const AUDIT_MAX_RANGE_MS = 30 * 24 * 60 * 60 * 1000;
// Số bản ghi mặc định và tối đa mỗi trang audit log.
export const AUDIT_DEFAULT_LIMIT = 20;
export const AUDIT_MAX_LIMIT = 100;

/**
 * Kiểm tra giá trị scalar an toàn cho `AuditChangeEntry.before/after` (không chấp nhận object/array lồng hoặc secret).
 * Input
 * Param: value — giá trị cần kiểm tra.
 * Output: true nếu là `undefined`, `null`, chuỗi, số hữu hạn hoặc boolean.
 */
function isSafeAuditScalar(value: unknown): value is string | number | boolean | null | undefined {
  if (value === undefined || value === null) return true;
  if (typeof value === 'boolean' || typeof value === 'string') return true;
  return typeof value === 'number' && Number.isFinite(value);
}

/**
 * Xác thực và chuẩn hóa payload gửi lên `PATCH /api/v1/me/preferences` theo FEAT-TN-041 mục 8.2–8.3.
 * Từ chối object rỗng, giá trị null/phi chuỗi, trường lạ (`pushEnabled`, `userId`, `workspaceId`, `role`) và múi giờ sai chuẩn IANA.
 * Input
 * Param: input — dữ liệu đầu vào từ form hoặc test.
 * Output: payload `PatchProfilePreferencesPayload` chỉ chứa `displayTimezone` canonical.
 * Errors: ném `WorkspaceApiError` 422 với mã `TIMEZONE_INVALID` hoặc `VALIDATION_ERROR`.
 */
export function buildPatchProfilePreferencesPayload(input: unknown): PatchProfilePreferencesPayload {
  if (!isJsonRecord(input)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '', code: 'TYPE' }]);
  }
  const keys = Object.keys(input);
  if (keys.length === 0) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '', code: 'REQUIRED' }]);
  }
  const fieldErrors: Array<{ path: string; code: string }> = [];
  for (const key of keys) {
    if (key !== 'displayTimezone') {
      fieldErrors.push({
        path: `/${key}`,
        code: FORBIDDEN_PROFILE_FIELDS.has(key) ? 'UNKNOWN_FIELD' : 'UNKNOWN_FIELD',
      });
    }
  }
  if (fieldErrors.length > 0) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, fieldErrors);
  }

  const rawZone = input.displayTimezone;
  if (typeof rawZone !== 'string') {
    throw new WorkspaceApiError('TIMEZONE_INVALID', 422, [{ path: '/displayTimezone', code: 'TYPE' }]);
  }
  if (rawZone.length === 0) {
    throw new WorkspaceApiError('TIMEZONE_INVALID', 422, [{ path: '/displayTimezone', code: 'REQUIRED' }]);
  }
  // Không trim để phát hiện khoảng trắng biên và từ chối theo đúng quy tắc case-sensitive IANA.
  const canonical = normalizeProfileTimezone(rawZone);
  if (!canonical || !isValidIanaTimezone(canonical)) {
    throw new WorkspaceApiError('TIMEZONE_INVALID', 422, [{ path: '/displayTimezone', code: 'FORMAT' }]);
  }
  return { displayTimezone: canonical };
}

/**
 * Parse phản hồi 200 từ `PATCH /api/v1/me/preferences` theo schema đóng, bảo đảm revision nguyên dương >= 1.
 * Input
 * Param: raw — JSON response chưa tin cậy từ API.
 * Output: `ProfilePreferencesDto` hợp lệ.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai cấu trúc hoặc chứa trường lạ.
 */
export function parseProfilePreferencesDto(raw: unknown): ProfilePreferencesDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, PROFILE_PREFERENCES_KEYS);
  if (
    typeof raw.displayTimezone !== 'string'
    || raw.displayTimezone.trim().length === 0
    || !isPositiveInt(raw.preferencesRevision)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    displayTimezone: raw.displayTimezone,
    preferencesRevision: raw.preferencesRevision,
  };
}

/**
 * Kiểm tra điều kiện hợp lệ của bộ lọc truy vấn `GET /api/v1/audit-logs` trước khi phát request.
 * Input
 * Param: filters — các tham số lọc thời gian, actor, action, tài nguyên và giới hạn trang.
 * Output: không trả giá trị nếu hợp lệ.
 * Errors: ném `WorkspaceApiError` 422 (`QUERY_TOO_LARGE` hoặc `VALIDATION_ERROR`) khi khoảng thời gian/UUID/limit sai chuẩn.
 */
export function validateAuditLogQueryFilters(filters: AuditLogQueryFilters): void {
  if (filters.from !== undefined && !isUtcTimestamp(filters.from)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/from', code: 'FORMAT' }]);
  }
  if (filters.to !== undefined && !isUtcTimestamp(filters.to)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/to', code: 'FORMAT' }]);
  }
  if (filters.from && filters.to) {
    const fromMs = Date.parse(filters.from);
    const toMs = Date.parse(filters.to);
    if (fromMs >= toMs || toMs - fromMs > AUDIT_MAX_RANGE_MS) {
      throw new WorkspaceApiError('QUERY_TOO_LARGE', 422, [{ path: '/from', code: 'FORMAT' }]);
    }
  }
  for (const [key, value] of [
    ['actorId', filters.actorId],
    ['resourceId', filters.resourceId],
  ] as const) {
    if (value !== undefined && value !== '' && !isContractUuid(value)) {
      throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: `/${key}`, code: 'FORMAT' }]);
    }
  }
  // Giữ đồng bộ ràng buộc allowlist ASCII [A-Za-z0-9_.-] (1–96 ký tự) với backend audit_logs.
  for (const [key, value] of [
    ['action', filters.action],
    ['resourceType', filters.resourceType],
  ] as const) {
    if (value !== undefined && value !== '') {
      if (value.length > 96 || !/^[A-Za-z0-9_.-]{1,96}$/.test(value)) {
        throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: `/${key}`, code: 'FORMAT' }]);
      }
    }
  }
  if (filters.correlationId !== undefined && filters.correlationId !== '' && !isContractUuid(filters.correlationId)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/correlationId', code: 'FORMAT' }]);
  }
  if (filters.limit !== undefined) {
    if (!Number.isInteger(filters.limit) || filters.limit < 1 || filters.limit > AUDIT_MAX_LIMIT) {
      throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/limit', code: 'FORMAT' }]);
    }
  }
}

/**
 * Parse một bản ghi `AuditLogDTO` và áp dụng kiểm soát redaction phòng vệ sâu để bảo đảm không lộ secret/private text.
 * Input
 * Param: raw — đối tượng JSON chưa tin cậy trong mảng `items` của `GET /api/v1/audit-logs`.
 * Param: expectedWorkspaceId — UUID workspace đang chọn để khóa phạm vi dữ liệu hiển thị.
 * Output: `AuditLogDto` hợp lệ.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai schema, lệch workspace hoặc chứa trường nhạy cảm.
 */
export function parseAuditLogDto(raw: unknown, expectedWorkspaceId: string): AuditLogDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, AUDIT_LOG_KEYS);

  if (
    raw.schemaVersion !== 1
    || !isContractUuid(raw.id)
    || !isContractUuid(raw.workspaceId)
    || raw.workspaceId !== expectedWorkspaceId
    || typeof raw.actorType !== 'string'
    || !AUDIT_ACTOR_TYPES.has(raw.actorType)
    || !(raw.actorId === undefined || raw.actorId === null || isContractUuid(raw.actorId))
    || !(raw.initiatedBy === undefined || raw.initiatedBy === null || isContractUuid(raw.initiatedBy))
    || !(raw.ruleOwnerId === undefined || raw.ruleOwnerId === null || isContractUuid(raw.ruleOwnerId))
    || typeof raw.action !== 'string'
    || raw.action.length === 0
    || typeof raw.resourceType !== 'string'
    || raw.resourceType.length === 0
    || !isContractUuid(raw.resourceId)
    || typeof raw.phase !== 'string'
    || !AUDIT_PHASES.has(raw.phase)
    || typeof raw.result !== 'string'
    || !AUDIT_RESULTS.has(raw.result)
    || !(raw.reasonCode === undefined || raw.reasonCode === null || typeof raw.reasonCode === 'string')
    || !(raw.revisionBefore === undefined || raw.revisionBefore === null || isNonNegativeInt(raw.revisionBefore))
    || !(raw.revisionAfter === undefined || raw.revisionAfter === null || isNonNegativeInt(raw.revisionAfter))
    || !Array.isArray(raw.changes)
    || !Array.isArray(raw.links)
    || !isUtcTimestamp(raw.occurredAt)
    || !isUtcTimestamp(raw.createdAt)
    || typeof raw.correlationId !== 'string'
    || raw.correlationId.length === 0
    || typeof raw.entryPoint !== 'string'
    || raw.entryPoint.length === 0
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  const changes: AuditChangeEntry[] = raw.changes.map((entry) => {
    if (!isJsonRecord(entry)) throw new WorkspaceApiError('PROTOCOL_ERROR');
    assertAllowedKeys(entry, AUDIT_CHANGE_KEYS);
    if (
      typeof entry.field !== 'string'
      || entry.field.length === 0
      || FORBIDDEN_SECRET_FIELDS.has(entry.field)
      || !isSafeAuditScalar(entry.before)
      || !isSafeAuditScalar(entry.after)
    ) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    return {
      field: entry.field,
      ...(entry.before !== undefined ? { before: entry.before } : {}),
      ...(entry.after !== undefined ? { after: entry.after } : {}),
    };
  });

  const links: AuditLinkEntry[] = raw.links.map((link) => {
    if (!isJsonRecord(link)) throw new WorkspaceApiError('PROTOCOL_ERROR');
    assertAllowedKeys(link, AUDIT_LINK_KEYS);
    if (typeof link.resourceType !== 'string' || link.resourceType.length === 0 || !isContractUuid(link.resourceId)) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    return { resourceType: link.resourceType, resourceId: link.resourceId };
  });

  return {
    schemaVersion: 1,
    id: raw.id,
    workspaceId: raw.workspaceId,
    actorType: raw.actorType as AuditActorType,
    actorId: raw.actorId ?? null,
    initiatedBy: raw.initiatedBy ?? null,
    ruleOwnerId: raw.ruleOwnerId ?? null,
    action: raw.action,
    resourceType: raw.resourceType,
    resourceId: raw.resourceId,
    phase: raw.phase as AuditPhase,
    result: raw.result as AuditResult,
    reasonCode: raw.reasonCode ?? null,
    revisionBefore: raw.revisionBefore ?? null,
    revisionAfter: raw.revisionAfter ?? null,
    changes,
    links,
    occurredAt: raw.occurredAt,
    createdAt: raw.createdAt,
    correlationId: raw.correlationId,
    entryPoint: raw.entryPoint,
  };
}

/**
 * Parse một trang danh sách từ `GET /api/v1/audit-logs`.
 * Input
 * Param: raw — JSON response chưa tin cậy.
 * Param: expectedWorkspaceId — UUID workspace hiện hành.
 * Param: coverageHeader — giá trị header `X-Audit-Coverage` (nếu máy chủ gửi kèm).
 * Output: `AuditLogsPageDto` chứa danh sách bản ghi đã xác thực, `nextCursor` và thông tin coverage nếu có.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai schema hoặc có phần tử ngoại phạm vi.
 */
export function parseAuditLogsPageDto(
  raw: unknown,
  expectedWorkspaceId: string,
  coverageHeader?: string | null,
): AuditLogsPageDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, AUDIT_PAGE_KEYS);
  if (!Array.isArray(raw.items) || !(raw.nextCursor === null || typeof raw.nextCursor === 'string')) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const normalizedCoverage = typeof coverageHeader === 'string' && coverageHeader.trim().length > 0
    ? coverageHeader.trim()
    : null;
  return {
    items: raw.items.map(
      /** Xác thực từng row audit thuộc đúng workspace hiện tại và không chứa trường bí mật. */
      (item) => parseAuditLogDto(item, expectedWorkspaceId),
    ),
    nextCursor: raw.nextCursor,
    ...(normalizedCoverage !== null ? { coverage: normalizedCoverage } : {}),
  };
}
