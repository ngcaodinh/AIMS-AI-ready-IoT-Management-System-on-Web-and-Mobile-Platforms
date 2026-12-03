import {
  assertAllowedKeys,
  countCodePoints,
  isContractUuid,
  isJsonRecord,
  isPositiveInt,
  isUtcTimestamp,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';

export type WorkspaceStatus = 'ACTIVE' | 'SUSPENDED' | 'ARCHIVED';
export type WorkspaceRole = 'ADMIN' | 'USER';
export type MembershipStatus = 'ACTIVE' | 'SUSPENDED' | 'REMOVED';

export interface CreateWorkspaceInput {
  name: string;
  description?: string | null;
  defaultTimezone: string;
}

export interface CreateWorkspaceRequestDto {
  name: string;
  description: string | null;
  defaultTimezone: string;
}

export interface WorkspaceDetailDto {
  id: string;
  name: string;
  description: string | null;
  defaultTimezone: string;
  status: WorkspaceStatus;
  revision: number;
  role: WorkspaceRole;
  creatorId: string;
  membershipStatus: MembershipStatus;
  authzVersion: number;
  membershipRevision: number;
  membershipAuthzVersion: number;
  createdAt: string;
  archivedAt: string | null;
}

export interface BlockedDependencyDescriptor {
  capability: 'PATCH_WORKSPACE';
  status: 'BLOCKED_DEPENDENCY';
  endpoint: string;
  dependencyRef: string;
  reason: string;
}

// Danh sách các năng lực 065 bị chặn phụ thuộc backend trên origin/dev; tuyệt đối không dùng mock fallback.
export const WORKSPACE_065_BLOCKED_CAPABILITIES: Record<
  'patch',
  BlockedDependencyDescriptor
> = {
  patch: {
    capability: 'PATCH_WORKSPACE',
    status: 'BLOCKED_DEPENDENCY',
    endpoint: 'PATCH /api/v1/workspaces/{id}',
    dependencyRef: 'Backend PATCH /workspaces/{id}',
    reason: 'API cập nhật cấu hình workspace (PATCH /api/v1/workspaces/{id}) chưa có trên origin/dev; không lưu giả lập.',
  },
};

// Biểu thức chính quy Idempotency-Key cho POST /api/v1/workspaces theo hợp đồng workspaces.v1.json (ASCII in được, dài 16-128).
export const WORKSPACE_IDEMPOTENCY_KEY_PATTERN = /^[!-~]{16,128}$/;

/**
 * Sinh Idempotency-Key duy nhất trong RAM cho một ý định tạo workspace mới theo đúng chuẩn ASCII in được 16–128 ký tự.
 * Output: chuỗi khóa mới hợp lệ cho header `Idempotency-Key`.
 */
export function generateWorkspaceIdempotencyKey(): string {
  return `wscrt-${crypto.randomUUID()}`;
}

// Hạn mức thiết kế số workspace tối đa do một account tạo theo WF-TN-065 (chỉ để hiển thị tham chiếu, server khóa dưới DB lock).
export const WORKSPACE_CREATOR_QUOTA_LIMIT = 5;

// Giới hạn độ dài Unicode code points của tên và mô tả workspace theo schema CreateWorkspaceRequest.
export const WORKSPACE_NAME_MAX_CODE_POINTS = 100;
export const WORKSPACE_DESCRIPTION_MAX_CODE_POINTS = 500;

// Danh sách múi giờ IANA phổ biến dùng gợi ý chọn nhanh trên giao diện (vẫn kiểm chứng qua tzdb trình duyệt).
export const COMMON_IANA_TIMEZONES: readonly string[] = [
  'Asia/Bangkok',
  'Asia/Ho_Chi_Minh',
  'UTC',
  'Asia/Singapore',
  'Asia/Tokyo',
  'Europe/London',
  'America/New_York',
];

const WORKSPACE_STATUSES = new Set<string>(['ACTIVE', 'SUSPENDED', 'ARCHIVED']);
const WORKSPACE_ROLES = new Set<string>(['ADMIN', 'USER']);
const MEMBERSHIP_STATUSES = new Set<string>(['ACTIVE', 'SUSPENDED', 'REMOVED']);

const WORKSPACE_DETAIL_KEYS = new Set<string>([
  'id',
  'name',
  'description',
  'defaultTimezone',
  'status',
  'revision',
  'role',
  'creatorId',
  'membershipStatus',
  'authzVersion',
  'membershipRevision',
  'membershipAuthzVersion',
  'createdAt',
  'archivedAt',
]);

// Chặn ký tự điều khiển C0/DEL trong tên workspace (cho phép ký tự Unicode in được sau NFC + trim).
const CONTROL_CHAR_PATTERN = /[\u0000-\u001F\u007F-\u009F]/;
// Mô tả plain text cho phép xuống dòng/tab nhưng chặn các ký tự điều khiển C0/DEL còn lại.
const DESCRIPTION_CONTROL_PATTERN = /[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F-\u009F]/;
// Hình dạng định danh IANA chuẩn dạng `Area/Location` (mỗi phân đoạn bắt đầu bằng chữ hoa để khớp `pg_timezone_names` phân biệt hoa/thường và loại offset như `+07:00`).
const IANA_REGION_ZONE_PATTERN = /^[A-Z][A-Za-z_+-]*(?:\/[A-Z][A-Za-z0-9_+-]*)+$/;
// Giới hạn độ dài định danh timezone khớp `WorkspaceDraft::new` phía backend.
const WORKSPACE_TIMEZONE_MAX_LENGTH = 100;

let cachedSupportedTimezones: ReadonlySet<string> | null = null;

/**
 * Lấy tập định danh múi giờ IANA chuẩn được runtime hỗ trợ (bổ sung tường minh `UTC` nếu ICU bỏ sót).
 * Output: tập chuỗi IANA canonical hoặc null nếu runtime không hỗ trợ `Intl.supportedValuesOf`.
 */
function getSupportedIanaTimezoneSet(): ReadonlySet<string> | null {
  if (cachedSupportedTimezones) return cachedSupportedTimezones;
  const intlWithSupported = Intl as typeof Intl & {
    supportedValuesOf?: (key: string) => string[];
  };
  if (typeof intlWithSupported.supportedValuesOf === 'function') {
    const zones = new Set<string>(intlWithSupported.supportedValuesOf('timeZone'));
    // Một số bản ICU chỉ liệt kê Etc/UTC thay cho UTC dù UTC là tên chuẩn được backend chấp nhận.
    zones.add('UTC');
    cachedSupportedTimezones = zones;
    return cachedSupportedTimezones;
  }
  return null;
}

/**
 * Chuẩn hóa tên workspace theo FEAT-TN-065 (Unicode NFC + trim) và kiểm tra 1–100 code points, không chứa ký tự điều khiển.
 * Input
 * Param: rawName — tên thô từ form nhập.
 * Output: tên đã chuẩn hóa hoặc null nếu rỗng, vượt 100 code points hoặc chứa ký tự điều khiển.
 */
export function normalizeWorkspaceName(rawName: string): string | null {
  if (typeof rawName !== 'string') return null;
  const normalized = rawName.normalize('NFC').trim();
  if (CONTROL_CHAR_PATTERN.test(normalized)) return null;
  const length = countCodePoints(normalized);
  if (length < 1 || length > WORKSPACE_NAME_MAX_CODE_POINTS) return null;
  return normalized;
}

/**
 * Chuẩn hóa mô tả workspace dạng plain text: omit/null/chuỗi rỗng thành `null`, tối đa 500 code points.
 * Input
 * Param: rawDescription — mô tả tùy chọn từ người dùng.
 * Output: object `{ ok: true, value }` hoặc `{ ok: false, code }` khi vượt giới hạn/ký tự cấm.
 */
export function normalizeWorkspaceDescription(
  rawDescription: string | null | undefined,
): { ok: true; value: string | null } | { ok: false; code: 'FORMAT' | 'LENGTH' } {
  if (rawDescription === undefined || rawDescription === null) {
    return { ok: true, value: null };
  }
  if (typeof rawDescription !== 'string') {
    return { ok: false, code: 'FORMAT' };
  }
  if (rawDescription.trim().length === 0) {
    return { ok: true, value: null };
  }
  const normalized = rawDescription.normalize('NFC');
  if (DESCRIPTION_CONTROL_PATTERN.test(normalized)) {
    return { ok: false, code: 'FORMAT' };
  }
  if (countCodePoints(normalized) > WORKSPACE_DESCRIPTION_MAX_CODE_POINTS) {
    return { ok: false, code: 'LENGTH' };
  }
  return { ok: true, value: normalized };
}

/**
 * Kiểm tra định danh múi giờ IANA nghiêm ngặt (không tự suy đoán từ giờ hệ điều hành/trình duyệt),
 * chấp nhận cả tên chuẩn trong `Intl.supportedValuesOf('timeZone')` lẫn link IANA hợp lệ như `Asia/Ho_Chi_Minh`
 * được `Intl.DateTimeFormat` phân giải về múi giờ IANA thực, đồng thời từ chối offset/viết thường/ký tự sai.
 * Input
 * Param: timeZone — chuỗi IANA người dùng chọn hoặc backend trả về.
 * Output: true khi chuỗi đúng hình dạng IANA phân biệt hoa/thường và được formatter/tzdb chấp nhận.
 */
export function isValidIanaTimezone(timeZone: string): boolean {
  if (
    typeof timeZone !== 'string'
    || timeZone.length === 0
    || timeZone.length > WORKSPACE_TIMEZONE_MAX_LENGTH
    || timeZone !== timeZone.trim()
  ) {
    return false;
  }
  if (CONTROL_CHAR_PATTERN.test(timeZone)) return false;
  if (timeZone !== 'UTC' && !IANA_REGION_ZONE_PATTERN.test(timeZone)) {
    return false;
  }

  const supported = getSupportedIanaTimezoneSet();
  if (supported?.has(timeZone)) {
    return true;
  }

  // Các tên link IANA (ví dụ Asia/Ho_Chi_Minh -> Asia/Saigon) vắng trong danh sách canonical của ICU
  // nhưng được Intl.DateTimeFormat thực tế phân giải về vùng IANA hợp lệ.
  try {
    const resolved = new Intl.DateTimeFormat('en-US', { timeZone }).resolvedOptions().timeZone;
    if (typeof resolved !== 'string' || resolved.length === 0) return false;
    return supported ? supported.has(resolved) : true;
  } catch {
    return false;
  }
}

/**
 * Dựng payload `CreateWorkspaceRequest` chuẩn G1 từ input người dùng; từ chối trường bị cấm nếu có.
 * Input
 * Param: input — dữ liệu form gồm `name`, `description` tùy chọn và `defaultTimezone`.
 * Output: DTO `CreateWorkspaceRequestDto` hợp lệ.
 * Errors: ném `WorkspaceApiError('VALIDATION_ERROR', 422, fieldErrors)` khi trường sai chuẩn.
 */
export function buildCreateWorkspacePayload(input: CreateWorkspaceInput): CreateWorkspaceRequestDto {
  const fieldErrors: Array<{ path: string; code: string }> = [];
  if (isJsonRecord(input)) {
    for (const forbidden of ['workspaceId', 'creatorId', 'role', 'status', 'revision', 'authzVersion']) {
      if (forbidden in input) {
        fieldErrors.push({ path: `/${forbidden}`, code: 'UNKNOWN_FIELD' });
      }
    }
  }

  const normalizedName = normalizeWorkspaceName(input.name);
  if (!normalizedName) {
    fieldErrors.push({
      path: '/name',
      code: input.name.trim().length === 0 ? 'REQUIRED' : 'LENGTH',
    });
  }

  const descResult = normalizeWorkspaceDescription(input.description);
  if (!descResult.ok) {
    fieldErrors.push({ path: '/description', code: descResult.code });
  }

  if (!isValidIanaTimezone(input.defaultTimezone)) {
    fieldErrors.push({
      path: '/defaultTimezone',
      code: input.defaultTimezone.trim().length === 0 ? 'REQUIRED' : 'FORMAT',
    });
  }

  if (fieldErrors.length > 0 || !normalizedName || !descResult.ok) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, fieldErrors);
  }

  return {
    name: normalizedName,
    description: descResult.value,
    defaultTimezone: input.defaultTimezone,
  };
}

/**
 * Parse phản hồi `WorkspaceDetail` từ `GET /api/v1/workspaces/{id}` (hoặc 201 `POST /workspaces`),
 * tách bạch `authzVersion` (thuộc Workspace) và `membershipAuthzVersion` (thuộc Membership) theo CT-WSCRT-001.
 * Input
 * Param: raw — JSON response chưa tin cậy từ API.
 * Output: `WorkspaceDetailDto` đã xác thực schema đóng và các mốc version dương.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu trường, sai kiểu hoặc chứa key lạ.
 */
export function parseWorkspaceDetailDto(raw: unknown): WorkspaceDetailDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, WORKSPACE_DETAIL_KEYS);

  if (
    !isContractUuid(raw.id)
    || typeof raw.name !== 'string'
    || countCodePoints(raw.name) < 1
    || countCodePoints(raw.name) > WORKSPACE_NAME_MAX_CODE_POINTS
    || !(raw.description === null || (typeof raw.description === 'string'
      && countCodePoints(raw.description) <= WORKSPACE_DESCRIPTION_MAX_CODE_POINTS))
    || typeof raw.defaultTimezone !== 'string'
    || !isValidIanaTimezone(raw.defaultTimezone)
    || typeof raw.status !== 'string'
    || !WORKSPACE_STATUSES.has(raw.status)
    || !isPositiveInt(raw.revision)
    || typeof raw.role !== 'string'
    || !WORKSPACE_ROLES.has(raw.role)
    || !isContractUuid(raw.creatorId)
    || typeof raw.membershipStatus !== 'string'
    || !MEMBERSHIP_STATUSES.has(raw.membershipStatus)
    || !isPositiveInt(raw.authzVersion)
    || !isPositiveInt(raw.membershipRevision)
    || !isPositiveInt(raw.membershipAuthzVersion)
    || !isUtcTimestamp(raw.createdAt)
    || !(raw.archivedAt === null || isUtcTimestamp(raw.archivedAt))
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  return {
    id: raw.id,
    name: raw.name,
    description: raw.description,
    defaultTimezone: raw.defaultTimezone,
    status: raw.status as WorkspaceStatus,
    revision: raw.revision,
    role: raw.role as WorkspaceRole,
    creatorId: raw.creatorId,
    membershipStatus: raw.membershipStatus as MembershipStatus,
    authzVersion: raw.authzVersion,
    membershipRevision: raw.membershipRevision,
    membershipAuthzVersion: raw.membershipAuthzVersion,
    createdAt: raw.createdAt,
    archivedAt: raw.archivedAt,
  };
}

/**
 * Rút gọn UUID workspace thành 8 ký tự hex đầu để phân biệt hai workspace trùng tên trên giao diện;
 * mọi request API vẫn phải truyền đầy đủ UUID 36 ký tự.
 * Input
 * Param: workspaceId — UUID đầy đủ của workspace.
 * Output: mã ngắn 8 ký tự in thường để hiển thị phụ cạnh tên workspace.
 */
export function formatWorkspaceShortId(workspaceId: string): string {
  return workspaceId.slice(0, 8).toLowerCase();
}
