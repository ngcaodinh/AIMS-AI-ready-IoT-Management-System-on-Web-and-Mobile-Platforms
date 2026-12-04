import {
  assertAllowedKeys,
  isContractUuid,
  isJsonRecord,
  isNonNegativeInt,
  isPositiveInt,
  isUtcTimestamp,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';

export type PushMinSeverity = 'INFO' | 'WARNING' | 'CRITICAL';

export type PushDeliveryStatus =
  | 'PENDING'
  | 'SENDING'
  | 'RETRY_WAIT'
  | 'ACCEPTED'
  | 'FAILED'
  | 'EXPIRED'
  | 'SUPPRESSED';

/** Tùy chọn nhận push theo từng `(workspaceId, userId)` (FEAT-TN-048). */
export interface WorkspacePushPreferenceDto {
  workspaceId: string;
  pushEnabled: boolean;
  minSeverity: PushMinSeverity;
  revision: number;
  effectiveAt: string | null;
}

/** Payload gửi lên `PATCH /api/v1/me/workspace-notification-preferences`. */
export interface PatchWorkspacePushPreferencePayload {
  pushEnabled?: boolean;
  minSeverity?: PushMinSeverity;
}

/** Chi tiết một lần gửi push đã redaction trong `GET /api/v1/push-deliveries`. */
export interface PushDeliveryAttemptDto {
  attemptNo: number;
  startedAt: string;
  finishedAt: string | null;
  httpStatus: number | null;
  errorCode: string | null;
  latencyMs: number | null;
  resultKnown: boolean;
}

/** Projection chẩn đoán PushDelivery đã redaction dành riêng cho Admin workspace (FEAT-TN-048 mục 8.5). */
export interface PushDeliveryDiagnosticDto {
  deliveryId: string;
  workspaceId: string;
  createdAt: string;
  status: PushDeliveryStatus;
  reasonCode: string | null;
  attemptCount: number;
  nextAttemptAt: string | null;
  expiresAt: string;
  updatedAt: string;
  revision: number;
  attempts: PushDeliveryAttemptDto[];
}

/** Trang kết quả keyset pagination cho `GET /api/v1/push-deliveries`. */
export interface PushDeliveriesPageDto {
  items: PushDeliveryDiagnosticDto[];
  nextCursor: string | null;
}

/** Bộ lọc truy vấn hợp lệ cho `GET /api/v1/push-deliveries`. */
export interface PushDeliveriesQueryFilters {
  status?: PushDeliveryStatus;
  from?: string;
  to?: string;
  cursor?: string;
  limit?: number;
}

/** Mô tả năng lực WB-15 bị chặn khi backend Batch 3 chưa triển khai endpoint. */
export interface BlockedPushCapability {
  capability: 'WORKSPACE_PUSH_PREFERENCE' | 'ADMIN_PUSH_DIAGNOSTICS';
  status: 'BLOCKED_DEPENDENCY';
  endpoint: string;
  dependencyRef: string;
  reason: string;
}

export const WB15_BLOCKED_CAPABILITIES: Record<'preference' | 'diagnostics', BlockedPushCapability> = {
  preference: {
    capability: 'WORKSPACE_PUSH_PREFERENCE',
    status: 'BLOCKED_DEPENDENCY',
    endpoint: 'GET/PATCH /api/v1/me/workspace-notification-preferences',
    dependencyRef: 'FEAT-TN-048 backend workspace push preference endpoint',
    reason: 'Backend chưa mở /api/v1/me/workspace-notification-preferences trên nhánh hiện tại; chưa thể đọc hoặc lưu tùy chọn push theo workspace (không suy hoặc lưu giả lập).',
  },
  diagnostics: {
    capability: 'ADMIN_PUSH_DIAGNOSTICS',
    status: 'BLOCKED_DEPENDENCY',
    endpoint: 'GET /api/v1/push-deliveries',
    dependencyRef: 'FEAT-TN-048/046 backend Admin push delivery diagnostic endpoint',
    reason: 'Backend chưa mở GET /api/v1/push-deliveries trên nhánh hiện tại; chưa thể tải metadata chẩn đoán push của workspace.',
  },
};

export const PUSH_SEVERITIES: readonly PushMinSeverity[] = ['INFO', 'WARNING', 'CRITICAL'];
export const PUSH_DELIVERY_STATUSES: readonly PushDeliveryStatus[] = [
  'PENDING',
  'SENDING',
  'RETRY_WAIT',
  'ACCEPTED',
  'FAILED',
  'EXPIRED',
  'SUPPRESSED',
];

export const PUSH_DIAGNOSTIC_DEFAULT_LIMIT = 20;
export const PUSH_DIAGNOSTIC_MAX_LIMIT = 100;
export const PUSH_DIAGNOSTIC_MAX_RANGE_MS = 30 * 24 * 60 * 60 * 1000;
export const PUSH_DIAGNOSTIC_MAX_ATTEMPTS = 4;

const PREFERENCE_KEYS = new Set<string>(['workspaceId', 'pushEnabled', 'minSeverity', 'revision', 'effectiveAt']);
const ALLOWED_PATCH_KEYS = new Set<string>(['pushEnabled', 'minSeverity']);
const DELIVERIES_PAGE_KEYS = new Set<string>(['items', 'nextCursor']);
const DELIVERY_KEYS = new Set<string>([
  'deliveryId',
  'workspaceId',
  'createdAt',
  'status',
  'reasonCode',
  'attemptCount',
  'nextAttemptAt',
  'expiresAt',
  'updatedAt',
  'revision',
  'attempts',
]);
const ATTEMPT_KEYS = new Set<string>([
  'attemptNo',
  'startedAt',
  'finishedAt',
  'httpStatus',
  'errorCode',
  'latencyMs',
  'resultKnown',
]);

// Bảng giải nghĩa bounded reasonCode sang nhãn tiếng Việt an toàn, không hiển thị raw provider text hoặc link lạ.
const SAFE_REASON_LABELS: Readonly<Record<string, string>> = {
  SUPPRESSED_PERMISSION: 'Bị chặn do thiếu quyền OS trên cài đặt Android hoặc membership không còn hiệu lực',
  SUPPRESSED_PREFERENCE: 'Bị chặn do cài đặt nhận push của workspace đang tắt hoặc dưới mức minSeverity',
  INSTALLATION_REBOUND: 'Cài đặt Android đã đổi tài khoản/phiên (bindingGeneration cũ)',
  SESSION_REVOKED: 'Phiên gắn với installation đã bị thu hồi hoặc đăng xuất',
  TOKEN_DISABLED: 'Token thiết bị đã bị vô hiệu hóa (ví dụ UNREGISTERED)',
  WORKSPACE_UNAVAILABLE: 'Workspace đang tạm ngưng hoặc lưu trữ',
  NOTIFICATION_UNAVAILABLE: 'Bản ghi thông báo nguồn không còn trong thời hạn lưu giữ',
  TOKEN_INVALID: 'Provider báo token không hợp lệ / đã hủy đăng ký',
  PAYLOAD_INVALID: 'Payload không hợp lệ theo chuẩn provider',
  PROVIDER_CONFIGURATION: 'Lỗi cấu hình dịch vụ FCM phía backend',
  ATTEMPTS_EXHAUSTED: 'Đã hết tối đa 4 lần thử gửi trong ngân sách',
  ATTEMPT_RESULT_UNKNOWN: 'Kết quả gửi chưa xác định sau gián đoạn trước khi lưu',
  RATE_LIMITED: 'Bị giới hạn tần suất (429)',
  PROVIDER_UNAVAILABLE: 'Dịch vụ FCM tạm gián đoạn (503)',
};

/**
 * Chuyển mã lý do/lỗi bounded từ server sang mô tả tiếng Việt an toàn (escape text, không render URL tự do).
 * Input
 * Param: code — mã reasonCode hoặc errorCode trong DTO đã redaction.
 * Output: mô tả an toàn cho người dùng Admin.
 */
export function formatSafeDiagnosticCode(code: string | null): string {
  if (!code) return '—';
  return SAFE_REASON_LABELS[code] ?? code;
}

/**
 * Xác thực payload cập nhật `PATCH /api/v1/me/workspace-notification-preferences` (FEAT-TN-048 mục 8.2).
 * Chỉ nhận `pushEnabled` (boolean) và/hoặc `minSeverity` (`INFO|WARNING|CRITICAL`); từ chối object rỗng,
 * giá trị null, severity `ERROR` cũ và các trường cấm (`userId`, `workspaceId`, `role`, `permissionStatus`).
 * Input
 * Param: input — dữ liệu form cần gửi lên server.
 * Output: `PatchWorkspacePushPreferencePayload` hợp lệ.
 * Errors: ném `WorkspaceApiError('VALIDATION_ERROR', 422, fieldErrors)` khi đầu vào sai chuẩn.
 */
export function buildPatchWorkspacePushPreferencePayload(input: unknown): PatchWorkspacePushPreferencePayload {
  if (!isJsonRecord(input)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '', code: 'TYPE' }]);
  }
  const keys = Object.keys(input);
  if (keys.length === 0) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '', code: 'REQUIRED' }]);
  }
  const fieldErrors: Array<{ path: string; code: string }> = [];
  for (const key of keys) {
    if (!ALLOWED_PATCH_KEYS.has(key)) {
      fieldErrors.push({ path: `/${key}`, code: 'UNKNOWN_FIELD' });
    }
  }
  if ('pushEnabled' in input && typeof input.pushEnabled !== 'boolean') {
    fieldErrors.push({ path: '/pushEnabled', code: 'TYPE' });
  }
  if ('minSeverity' in input) {
    if (typeof input.minSeverity !== 'string' || !PUSH_SEVERITIES.includes(input.minSeverity as PushMinSeverity)) {
      fieldErrors.push({ path: '/minSeverity', code: 'ENUM' });
    }
  }
  if (fieldErrors.length > 0) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, fieldErrors);
  }
  return {
    ...('pushEnabled' in input ? { pushEnabled: input.pushEnabled as boolean } : {}),
    ...('minSeverity' in input ? { minSeverity: input.minSeverity as PushMinSeverity } : {}),
  };
}

/**
 * Parse phản hồi `PreferenceDTO` của workspace từ GET hoặc PATCH; cho phép `revision = 0` với `effectiveAt = null`
 * đối với trạng thái mặc định khi chưa có bản ghi (`pushEnabled=false`, `minSeverity=INFO`).
 * Input
 * Param: raw — JSON response chưa tin cậy.
 * Param: expectedWorkspaceId — UUID workspace hiện hành để khóa rò rỉ chéo workspace A/B.
 * Output: `WorkspacePushPreferenceDto` hợp lệ.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai kiểu, chứa field lạ hoặc lệch `workspaceId`.
 */
export function parseWorkspacePushPreferenceDto(
  raw: unknown,
  expectedWorkspaceId: string,
): WorkspacePushPreferenceDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, PREFERENCE_KEYS);

  if (
    !isContractUuid(raw.workspaceId)
    || raw.workspaceId !== expectedWorkspaceId
    || typeof raw.pushEnabled !== 'boolean'
    || typeof raw.minSeverity !== 'string'
    || !PUSH_SEVERITIES.includes(raw.minSeverity as PushMinSeverity)
    || !isNonNegativeInt(raw.revision)
    || !(raw.effectiveAt === null || isUtcTimestamp(raw.effectiveAt))
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  // Khi missing row (revision=0) thì effectiveAt bắt buộc là null; khi revision>=1 cần mốc effectiveAt UTC hợp lệ.
  if (raw.revision === 0 && raw.effectiveAt !== null) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (raw.revision >= 1 && raw.effectiveAt === null) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  return {
    workspaceId: raw.workspaceId,
    pushEnabled: raw.pushEnabled,
    minSeverity: raw.minSeverity as PushMinSeverity,
    revision: raw.revision,
    effectiveAt: raw.effectiveAt,
  };
}

/**
 * Kiểm tra bộ lọc truy vấn `GET /api/v1/push-deliveries` theo FEAT-TN-048 mục 8.5.
 * Từ chối `SUPPRESSED_PERMISSION` làm filter `status`, yêu cầu `from < to` trong tối đa 30 ngày và limit 1–100.
 * Input
 * Param: filters — bộ lọc status, khoảng thời gian UTC, cursor và limit.
 * Errors: ném `WorkspaceApiError` 422 khi bộ lọc không hợp lệ.
 */
export function validatePushDeliveriesQueryFilters(filters: PushDeliveriesQueryFilters): void {
  if (filters.status !== undefined && !PUSH_DELIVERY_STATUSES.includes(filters.status)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/status', code: 'ENUM' }]);
  }
  if (filters.from !== undefined && !isUtcTimestamp(filters.from)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/from', code: 'FORMAT' }]);
  }
  if (filters.to !== undefined && !isUtcTimestamp(filters.to)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/to', code: 'FORMAT' }]);
  }
  if (filters.from && filters.to) {
    const fromMs = Date.parse(filters.from);
    const toMs = Date.parse(filters.to);
    if (fromMs >= toMs || toMs - fromMs > PUSH_DIAGNOSTIC_MAX_RANGE_MS) {
      throw new WorkspaceApiError('QUERY_TOO_LARGE', 422, [{ path: '/from', code: 'FORMAT' }]);
    }
  }
  if (filters.limit !== undefined) {
    if (!Number.isInteger(filters.limit) || filters.limit < 1 || filters.limit > PUSH_DIAGNOSTIC_MAX_LIMIT) {
      throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/limit', code: 'FORMAT' }]);
    }
  }
}

/**
 * Parse một bản ghi attempt đã redaction (tối đa 4 attempt) trong projection chẩn đoán Admin.
 * Input
 * Param: raw — object JSON của một phần tử trong `attempts`.
 * Output: `PushDeliveryAttemptDto` hợp lệ.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu chứa trường nhạy cảm (token/raw error) hoặc sai schema.
 */
function parsePushDeliveryAttemptDto(raw: unknown): PushDeliveryAttemptDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, ATTEMPT_KEYS);

  if (
    !isPositiveInt(raw.attemptNo)
    || raw.attemptNo > PUSH_DIAGNOSTIC_MAX_ATTEMPTS
    || !isUtcTimestamp(raw.startedAt)
    || !(raw.finishedAt === undefined || raw.finishedAt === null || isUtcTimestamp(raw.finishedAt))
    || !(raw.httpStatus === undefined || raw.httpStatus === null || (typeof raw.httpStatus === 'number' && Number.isInteger(raw.httpStatus) && raw.httpStatus >= 100 && raw.httpStatus <= 599))
    || !(raw.errorCode === undefined || raw.errorCode === null || (typeof raw.errorCode === 'string' && /^[A-Z0-9_.:-]+$/i.test(raw.errorCode)))
    || !(raw.latencyMs === undefined || raw.latencyMs === null || isNonNegativeInt(raw.latencyMs))
    || typeof raw.resultKnown !== 'boolean'
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  return {
    attemptNo: raw.attemptNo,
    startedAt: raw.startedAt,
    finishedAt: raw.finishedAt ?? null,
    httpStatus: raw.httpStatus ?? null,
    errorCode: raw.errorCode ?? null,
    latencyMs: raw.latencyMs ?? null,
    resultKnown: raw.resultKnown,
  };
}

/**
 * Parse một item `PushDelivery` trong `GET /api/v1/push-deliveries` theo allowlist nghiêm ngặt,
 * loại bỏ hoàn toàn token, hash, proof, recipientId, email, text inbox, providerMessageId và raw error body.
 * Input
 * Param: raw — JSON item chưa tin cậy từ API.
 * Param: expectedWorkspaceId — UUID workspace đang chọn để khóa phạm vi dữ liệu.
 * Output: `PushDeliveryDiagnosticDto` hợp lệ.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai cấu trúc, vượt 4 attempt, lệch workspace hoặc lộ trường cấm.
 */
export function parsePushDeliveryDiagnosticDto(
  raw: unknown,
  expectedWorkspaceId: string,
): PushDeliveryDiagnosticDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, DELIVERY_KEYS);

  if (
    !isContractUuid(raw.deliveryId)
    || !isContractUuid(raw.workspaceId)
    || raw.workspaceId !== expectedWorkspaceId
    || !isUtcTimestamp(raw.createdAt)
    || typeof raw.status !== 'string'
    || !PUSH_DELIVERY_STATUSES.includes(raw.status as PushDeliveryStatus)
    || !(raw.reasonCode === undefined || raw.reasonCode === null || typeof raw.reasonCode === 'string')
    || !isNonNegativeInt(raw.attemptCount)
    || raw.attemptCount > PUSH_DIAGNOSTIC_MAX_ATTEMPTS
    || !(raw.nextAttemptAt === undefined || raw.nextAttemptAt === null || isUtcTimestamp(raw.nextAttemptAt))
    || !isUtcTimestamp(raw.expiresAt)
    || !isUtcTimestamp(raw.updatedAt)
    || !isPositiveInt(raw.revision)
    || !Array.isArray(raw.attempts)
    || raw.attempts.length > PUSH_DIAGNOSTIC_MAX_ATTEMPTS
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  return {
    deliveryId: raw.deliveryId,
    workspaceId: raw.workspaceId,
    createdAt: raw.createdAt,
    status: raw.status as PushDeliveryStatus,
    reasonCode: raw.reasonCode ?? null,
    attemptCount: raw.attemptCount,
    nextAttemptAt: raw.nextAttemptAt ?? null,
    expiresAt: raw.expiresAt,
    updatedAt: raw.updatedAt,
    revision: raw.revision,
    attempts: raw.attempts.map(parsePushDeliveryAttemptDto),
  };
}

/**
 * Parse trang danh sách `GET /api/v1/push-deliveries` cho Admin workspace.
 * Input
 * Param: raw — JSON response chưa tin cậy.
 * Param: expectedWorkspaceId — UUID workspace hiện hành.
 * Output: `PushDeliveriesPageDto` đã xác thực schema đóng và redaction.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai schema hoặc có bản ghi khác workspace.
 */
export function parsePushDeliveriesPageDto(
  raw: unknown,
  expectedWorkspaceId: string,
): PushDeliveriesPageDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, DELIVERIES_PAGE_KEYS);
  if (!Array.isArray(raw.items) || !(raw.nextCursor === null || typeof raw.nextCursor === 'string')) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    items: raw.items.map(
      /** Xác thực allowlist redaction và workspaceId trên từng item chẩn đoán. */
      (item) => parsePushDeliveryDiagnosticDto(item, expectedWorkspaceId),
    ),
    nextCursor: raw.nextCursor,
  };
}
