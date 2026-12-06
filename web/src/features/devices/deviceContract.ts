import {
  assertAllowedKeys,
  countCodePoints,
  isContractUuid,
  isJsonRecord,
  isNonNegativeInt,
  isPositiveInt,
  isUtcTimestamp,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import {
  parseStreamOutput,
  parseTemplateCommand,
  type StreamOutputDto,
  type TemplateCommandDto,
} from '../templates/templateContract.ts';

export type DeviceLifecycle = 'REGISTERED' | 'ACTIVE' | 'SUSPENDED' | 'ARCHIVED';
export type DeviceConnectivity = 'UNKNOWN' | 'ONLINE' | 'OFFLINE';
export type CredentialStatus = 'PROVISIONING' | 'ACTIVE' | 'REVOCATION_PENDING' | 'REVOKED';
export type DeviceMaintenance = 'NONE' | 'OTA';
export type SetupMethod = 'USB' | 'QR_BLE';

export type CredentialDeliveryMode = 'USB_ONE_TIME' | 'ENROLLMENT_BLE';
export type CredentialOpStatus = 'PENDING' | 'READY' | 'FAILED';
export type CredentialDeliveryStatus = 'PENDING' | 'AVAILABLE' | 'CLAIMED' | 'EXPIRED' | 'UNAVAILABLE';

export interface DeviceCreateInput {
  serial: string;
  name: string;
  model: string;
  templateVersionId: string;
  ownerId: string;
}

export interface DeviceDto {
  id: string;
  workspaceId: string;
  ownerId: string;
  templateVersionId: string;
  serial: string;
  name: string;
  model: string;
  room: string | null;
  tags: string[];
  lifecycle: DeviceLifecycle;
  connectivity: DeviceConnectivity;
  lastSeen: string | null;
  firmwareVersion: string | null;
  firmwareDigest: string | null;
  hardwareRevision: string | null;
  credentialStatus: CredentialStatus;
  maintenance: DeviceMaintenance;
  capabilities: TemplateCommandDto[];
  revision: number;
  createdAt: string;
  updatedAt: string;
}

export interface DeviceRegisteredDto extends DeviceDto {
  lifecycle: 'REGISTERED';
  connectivity: 'UNKNOWN';
  credentialStatus: 'PROVISIONING';
  maintenance: 'NONE';
  room: null;
  tags: [];
  lastSeen: null;
  firmwareVersion: null;
  firmwareDigest: null;
  hardwareRevision: null;
  revision: 1;
  nextStep: {
    type: 'SELECT_SETUP_METHOD';
    methods: ['USB', 'QR_BLE'];
  };
}

export interface DeviceRecoveryPageDto {
  items: DeviceDto[];
  nextCursor: null;
}

export interface PinnedTemplateSnapshotDto {
  id: string;
  schemaVersion: 1;
  model: string;
  streams: StreamOutputDto[];
  commands: TemplateCommandDto[];
}

export interface DeviceDetailDto extends DeviceDto {
  templateSnapshot: PinnedTemplateSnapshotDto;
  snapshotAt: string;
}

export interface WorkspaceActiveMemberDto {
  workspaceId: string;
  userId: string;
  email: string;
  alias: string | null;
  role: 'ADMIN' | 'USER';
  status: 'ACTIVE';
}

export interface CredentialOperationDto {
  kind: 'CREDENTIAL';
  operationId: string;
  deviceId: string;
  deliveryMode: CredentialDeliveryMode;
  status: CredentialOpStatus;
  deliveryStatus: CredentialDeliveryStatus;
  secretAvailable: boolean;
  escrowExpiresAt: string | null;
  claimedAt: string | null;
  errorCode: string | null;
  retryCount: number;
}

export interface DeviceLifecycleOperationDto {
  kind: 'DEVICE_LIFECYCLE';
  operationId: string;
  deviceId: string;
  type: 'SUSPEND' | 'RESUME';
  status: 'PENDING' | 'SUCCEEDED' | 'FAILED' | 'CANCELLED';
  lifecycle: DeviceLifecycle;
  connectivity: DeviceConnectivity;
  credentialStatus: CredentialStatus;
  brokerStatus: 'PENDING' | 'CONFIRMED' | 'FAILED' | 'NOT_REQUIRED';
  revision: number;
  createdAt?: string;
  deadline?: string | null;
  errorCode?: string | null;
  credentialOperationId?: string | null;
}

export interface EnrollmentCleanupOperationDto {
  kind: 'ENROLLMENT_CLEANUP';
  id: string;
  enrollmentId: string;
  state: 'PENDING' | 'SUCCEEDED' | 'FAILED';
  reason: string;
  applicationBlocked: boolean;
  escrowPurged: boolean;
  brokerRevocation: 'NOT_REQUIRED' | 'PENDING' | 'CONFIRMED';
  boardCleanup: 'UNKNOWN' | 'CONFIRMED';
  attempts: number;
  nextAttemptAt: string | null;
  lastError: string | null;
}

export type ProvisioningOperationDto =
  | CredentialOperationDto
  | DeviceLifecycleOperationDto
  | EnrollmentCleanupOperationDto;

export interface CredentialBundleDto {
  deviceId: string;
  credentialId: string;
  brokerHost: string;
  brokerPort: number;
  clientId: string;
  username: string;
  password: string;
  templateVersion: string;
  expiresAt: string;
}

export type CreateCredentialResponse =
  | { kind: 'BUNDLE'; operation: CredentialOperationDto; credential: CredentialBundleDto }
  | { kind: 'PENDING'; operation: CredentialOperationDto }
  | { kind: 'STATUS'; operation: ProvisioningOperationDto };

export type ProvisioningPollResponse = {
  kind: 'STATUS';
  operation: ProvisioningOperationDto;
};

export type ClaimCredentialResponse =
  | { kind: 'BUNDLE'; operation: CredentialOperationDto; credential: CredentialBundleDto }
  | { kind: 'STATUS'; operation: ProvisioningOperationDto };

const CANONICAL_SERIAL_PATTERN = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$/;
const UPPER_CODE_PATTERN = /^[A-Z][A-Z0-9_]*$/;

const DEVICE_LIFECYCLES = new Set<string>(['REGISTERED', 'ACTIVE', 'SUSPENDED', 'ARCHIVED']);
const DEVICE_CONNECTIVITIES = new Set<string>(['UNKNOWN', 'ONLINE', 'OFFLINE']);
const CREDENTIAL_STATUSES = new Set<string>(['PROVISIONING', 'ACTIVE', 'REVOCATION_PENDING', 'REVOKED']);
const DEVICE_MAINTENANCES = new Set<string>(['NONE', 'OTA']);

const DEVICE_KEYS = new Set<string>([
  'id', 'workspaceId', 'ownerId', 'templateVersionId', 'serial', 'name', 'model',
  'room', 'tags', 'lifecycle', 'connectivity', 'lastSeen', 'firmwareVersion',
  'firmwareDigest', 'hardwareRevision', 'credentialStatus', 'maintenance',
  'capabilities', 'revision', 'createdAt', 'updatedAt',
]);
const DEVICE_DETAIL_KEYS = new Set<string>([
  ...DEVICE_KEYS,
  'templateSnapshot',
  'snapshotAt',
]);
const PINNED_SNAPSHOT_KEYS = new Set<string>(['id', 'schemaVersion', 'model', 'streams', 'commands']);

/**
 * Parse phản hồi chi tiết thiết bị (`GET /api/v1/devices/{id}`) theo `device-detail.v1.json`.
 * Khẳng định `templateSnapshot.id === device.templateVersionId` và giữ nguyên snapshot immutable đã pin.
 * Input
 * Param: raw — đối tượng JSON `DeviceDetailDTO` từ API chi tiết thiết bị.
 * Output: `DeviceDetailDto` gồm trường cơ sở của thiết bị, `templateSnapshot` và `snapshotAt`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu trường, lạ key hoặc lệch `templateVersionId`.
 */
export function parseDeviceDetailDto(raw: unknown): DeviceDetailDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const base = parseBaseDevice(raw, DEVICE_DETAIL_KEYS);
  if (!isUtcTimestamp(raw.snapshotAt) || !isJsonRecord(raw.templateSnapshot)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const snap = raw.templateSnapshot;
  assertAllowedKeys(snap, PINNED_SNAPSHOT_KEYS);
  if (
    !isContractUuid(snap.id)
    || snap.id !== base.templateVersionId
    || snap.schemaVersion !== 1
    || typeof snap.model !== 'string' || countCodePoints(snap.model) < 1 || countCodePoints(snap.model) > 64
    || !Array.isArray(snap.streams) || snap.streams.length < 1 || snap.streams.length > 64
    || !Array.isArray(snap.commands) || snap.commands.length > 64
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    ...base,
    templateSnapshot: {
      id: snap.id,
      schemaVersion: 1,
      model: snap.model,
      streams: snap.streams.map(parseStreamOutput),
      commands: snap.commands.map(parseTemplateCommand),
    },
    snapshotAt: raw.snapshotAt,
  };
}

/**
 * Giải mã chuỗi JSON thô của `DeviceDetailDTO`.
 * Input
 * Param: rawText — chuỗi JSON UTF-8 nhận từ `GET /api/v1/devices/{id}`.
 * Output: `DeviceDetailDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu JSON lỗi hoặc sai hợp đồng.
 */
export function parseDeviceDetailJsonText(rawText: string): DeviceDetailDto {
  let parsed: unknown;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return parseDeviceDetailDto(parsed);
}
const DEVICE_REGISTERED_KEYS = new Set<string>([...DEVICE_KEYS, 'nextStep']);
const NEXT_STEP_KEYS = new Set<string>(['type', 'methods']);
const DEVICE_RECOVERY_PAGE_KEYS = new Set<string>(['items', 'nextCursor']);

const CREDENTIAL_OP_KEYS = new Set<string>([
  'kind', 'operationId', 'deviceId', 'deliveryMode', 'status', 'deliveryStatus',
  'secretAvailable', 'escrowExpiresAt', 'claimedAt', 'errorCode', 'retryCount',
]);
const LIFECYCLE_OP_KEYS = new Set<string>([
  'kind', 'operationId', 'deviceId', 'type', 'status', 'lifecycle', 'connectivity',
  'credentialStatus', 'brokerStatus', 'revision', 'createdAt', 'deadline', 'errorCode', 'credentialOperationId',
]);
const CLEANUP_OP_KEYS = new Set<string>([
  'kind', 'id', 'enrollmentId', 'state', 'reason', 'applicationBlocked', 'escrowPurged',
  'brokerRevocation', 'boardCleanup', 'attempts', 'nextAttemptAt', 'lastError',
]);
const CREDENTIAL_BUNDLE_KEYS = new Set<string>([
  'deviceId', 'credentialId', 'brokerHost', 'brokerPort', 'clientId',
  'username', 'password', 'templateVersion', 'expiresAt',
]);
const POLL_WRAPPER_KEYS = new Set<string>(['kind', 'operation']);
const BUNDLE_WRAPPER_KEYS = new Set<string>(['kind', 'operation', 'credential']);

/**
 * Kiểm tra serial theo đúng định dạng ASCII case-sensitive của OQ-DEVICE-001; không tự trim hoặc đổi hoa thường.
 * Input
 * Param: serial — chuỗi serial nguyên trạng từ người dùng hoặc URL query.
 * Output: true khi hợp lệ; false nếu có khoảng trắng, Unicode hoặc vượt 64 ký tự.
 */
export function validateCanonicalSerial(serial: string): boolean {
  return CANONICAL_SERIAL_PATTERN.test(serial);
}

/**
 * Chuẩn hóa tên thiết bị bằng NFC + trim và kiểm tra giới hạn 1–100 code points.
 * Input
 * Param: rawName — chuỗi tên thiết bị từ biểu mẫu.
 * Output: tên đã chuẩn hóa hoặc null nếu rỗng / vượt 100 code points.
 */
export function normalizeDeviceName(rawName: string): string | null {
  const normalized = rawName.normalize('NFC').trim();
  const len = countCodePoints(normalized);
  if (len < 1 || len > 100) return null;
  return normalized;
}

/**
 * Tạo payload `DeviceCreate` chuẩn G1; từ chối thiếu UUID pin, serial sai mẫu hoặc chứa trường cấm.
 * Input
 * Param: input — dữ liệu đăng ký thiết bị từ form D4.
 * Output: `DeviceCreateInput` sạch không chứa `workspaceId` hoặc metadata runtime giả.
 * Errors: ném `WorkspaceApiError(422)` kèm JSON Pointer fieldErrors khi không hợp lệ.
 */
export function buildDeviceCreatePayload(input: DeviceCreateInput): DeviceCreateInput {
  if (!validateCanonicalSerial(input.serial)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/serial', code: 'FORMAT' }]);
  }
  const normalizedName = normalizeDeviceName(input.name);
  if (!normalizedName) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/name', code: 'LENGTH' }]);
  }
  const trimmedModel = input.model.trim();
  if (countCodePoints(trimmedModel) < 1 || countCodePoints(trimmedModel) > 64) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/model', code: 'LENGTH' }]);
  }
  if (!isContractUuid(input.templateVersionId)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/templateVersionId', code: 'FORMAT' }]);
  }
  if (!isContractUuid(input.ownerId)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/ownerId', code: 'FORMAT' }]);
  }
  return {
    serial: input.serial,
    name: normalizedName,
    model: trimmedModel,
    templateVersionId: input.templateVersionId,
    ownerId: input.ownerId,
  };
}

/**
 * Parse các trường chung của `Device` từ response server; từ chối `lastSeenAt` và trường lạ.
 * Input
 * Param: raw — object JSON thiết bị.
 * Param: allowedKeys — danh sách key cho phép (`DEVICE_KEYS` hoặc `DEVICE_REGISTERED_KEYS`).
 * Output: `DeviceDto` đã xác thực pin `templateVersionId` UUID và mọi enum.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai schema hoặc chứa trường secret.
 */
function parseBaseDevice(raw: unknown, allowedKeys: ReadonlySet<string>): DeviceDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, allowedKeys);
  if (
    !isContractUuid(raw.id)
    || !isContractUuid(raw.workspaceId)
    || !isContractUuid(raw.ownerId)
    || !isContractUuid(raw.templateVersionId)
    || typeof raw.serial !== 'string' || !validateCanonicalSerial(raw.serial)
    || typeof raw.name !== 'string' || countCodePoints(raw.name) < 1 || countCodePoints(raw.name) > 100
    || typeof raw.model !== 'string' || countCodePoints(raw.model) < 1 || countCodePoints(raw.model) > 64
    || !(raw.room === null || typeof raw.room === 'string')
    || !Array.isArray(raw.tags) || !raw.tags.every((t) => typeof t === 'string')
    || typeof raw.lifecycle !== 'string' || !DEVICE_LIFECYCLES.has(raw.lifecycle)
    || typeof raw.connectivity !== 'string' || !DEVICE_CONNECTIVITIES.has(raw.connectivity)
    || !(raw.lastSeen === null || isUtcTimestamp(raw.lastSeen))
    || !(raw.firmwareVersion === null || typeof raw.firmwareVersion === 'string')
    || !(raw.firmwareDigest === null || typeof raw.firmwareDigest === 'string')
    || !(raw.hardwareRevision === null || typeof raw.hardwareRevision === 'string')
    || typeof raw.credentialStatus !== 'string' || !CREDENTIAL_STATUSES.has(raw.credentialStatus)
    || typeof raw.maintenance !== 'string' || !DEVICE_MAINTENANCES.has(raw.maintenance)
    || !Array.isArray(raw.capabilities)
    || !isPositiveInt(raw.revision)
    || !isUtcTimestamp(raw.createdAt)
    || !isUtcTimestamp(raw.updatedAt)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  return {
    id: raw.id,
    workspaceId: raw.workspaceId,
    ownerId: raw.ownerId,
    templateVersionId: raw.templateVersionId,
    serial: raw.serial,
    name: raw.name,
    model: raw.model,
    room: raw.room,
    tags: [...raw.tags],
    lifecycle: raw.lifecycle as DeviceLifecycle,
    connectivity: raw.connectivity as DeviceConnectivity,
    lastSeen: raw.lastSeen,
    firmwareVersion: raw.firmwareVersion,
    firmwareDigest: raw.firmwareDigest,
    hardwareRevision: raw.hardwareRevision,
    credentialStatus: raw.credentialStatus as CredentialStatus,
    maintenance: raw.maintenance as DeviceMaintenance,
    capabilities: raw.capabilities.map(parseTemplateCommand),
    revision: raw.revision,
    createdAt: raw.createdAt,
    updatedAt: raw.updatedAt,
  };
}

/**
 * Parse `Device` chuẩn từ response recovery hoặc chi tiết.
 * Input
 * Param: raw — đối tượng thiết bị JSON chưa tin cậy.
 * Output: `DeviceDto` đã xác thực nghiêm ngặt.
 */
export function parseDeviceDto(raw: unknown): DeviceDto {
  return parseBaseDevice(raw, DEVICE_KEYS);
}

/**
 * Parse response 201 `DeviceRegistered` từ `POST /api/v1/devices`.
 * Khẳng định thiết bị mới tạo phải ở trạng thái `REGISTERED`, `UNKNOWN`, `PROVISIONING` và chưa có telemetry/secret.
 * Input
 * Param: raw — body JSON phản hồi 201.
 * Output: `DeviceRegisteredDto` kèm `nextStep: SELECT_SETUP_METHOD`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu `nextStep` hoặc báo trạng thái sai.
 */
export function parseDeviceRegisteredDto(raw: unknown): DeviceRegisteredDto {
  const base = parseBaseDevice(raw, DEVICE_REGISTERED_KEYS);
  if (!isJsonRecord(raw)) throw new WorkspaceApiError('PROTOCOL_ERROR');
  if (
    base.room !== null
    || base.tags.length !== 0
    || base.lifecycle !== 'REGISTERED'
    || base.connectivity !== 'UNKNOWN'
    || base.lastSeen !== null
    || base.firmwareVersion !== null
    || base.firmwareDigest !== null
    || base.hardwareRevision !== null
    || base.credentialStatus !== 'PROVISIONING'
    || base.maintenance !== 'NONE'
    || base.revision !== 1
    || !isJsonRecord(raw.nextStep)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw.nextStep, NEXT_STEP_KEYS);
  const methods = raw.nextStep.methods;
  if (
    raw.nextStep.type !== 'SELECT_SETUP_METHOD'
    || !Array.isArray(methods)
    || methods.length !== 2
    || methods[0] !== 'USB'
    || methods[1] !== 'QR_BLE'
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    ...base,
    room: null,
    tags: [],
    lifecycle: 'REGISTERED',
    connectivity: 'UNKNOWN',
    lastSeen: null,
    firmwareVersion: null,
    firmwareDigest: null,
    hardwareRevision: null,
    credentialStatus: 'PROVISIONING',
    maintenance: 'NONE',
    revision: 1,
    nextStep: {
      type: 'SELECT_SETUP_METHOD',
      methods: ['USB', 'QR_BLE'],
    },
  };
}

/**
 * Parse phản hồi tra cứu `GET /api/v1/devices?serial=...` (tối đa 1 bản ghi trong workspace, `nextCursor: null`).
 * Input
 * Param: raw — payload JSON từ API recovery.
 * Output: `DeviceRecoveryPageDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu vượt 1 item hoặc sai cấu trúc.
 */
export function parseDeviceRecoveryPageDto(raw: unknown): DeviceRecoveryPageDto {
  if (!isJsonRecord(raw)) throw new WorkspaceApiError('PROTOCOL_ERROR');
  assertAllowedKeys(raw, DEVICE_RECOVERY_PAGE_KEYS);
  if (!Array.isArray(raw.items) || raw.items.length > 1 || raw.nextCursor !== null) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    items: raw.items.map(parseDeviceDto),
    nextCursor: null,
  };
}

/**
 * Đối chiếu thiết bị tìm được qua `GET /devices?serial=` với ý định đăng ký vừa gửi (WEB-DEVICE-004).
 * Input
 * Param: intent — cấu hình đã gửi ở POST tạo thiết bị trước khi mất phản hồi.
 * Param: found — bản ghi thiết bị đang tồn tại trong workspace hiện hành.
 * Output: `'MATCHES_INTENT'` nếu khớp `ownerId`, `model` và `templateVersionId`; ngược lại `'CONFLICTS_WITH_INTENT'`.
 */
export function assessSerialRecoveryOutcome(
  intent: Pick<DeviceCreateInput, 'ownerId' | 'model' | 'templateVersionId'>,
  found: Pick<DeviceDto, 'ownerId' | 'model' | 'templateVersionId'>,
): 'MATCHES_INTENT' | 'CONFLICTS_WITH_INTENT' {
  if (
    found.ownerId === intent.ownerId
    && found.model === intent.model
    && found.templateVersionId === intent.templateVersionId
  ) {
    return 'MATCHES_INTENT';
  }
  return 'CONFLICTS_WITH_INTENT';
}

/**
 * Parse danh sách thành viên ACTIVE từ `GET /api/v1/workspaces/{id}/members?status=ACTIVE` để chọn `ownerId`.
 * Input
 * Param: raw — payload JSON phản hồi từ endpoint membership hiện có.
 * Output: danh sách thành viên ACTIVE cùng `nextCursor`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai kiểu dữ liệu.
 */
export function parseActiveMembersPageDto(raw: unknown): {
  items: WorkspaceActiveMemberDto[];
  nextCursor: string | null;
} {
  if (!isJsonRecord(raw) || !Array.isArray(raw.items)
    || !(raw.nextCursor === null || typeof raw.nextCursor === 'string')) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const items: WorkspaceActiveMemberDto[] = [];
  for (const row of raw.items) {
    if (
      !isJsonRecord(row)
      || !isContractUuid(row.workspaceId)
      || !isContractUuid(row.userId)
      || typeof row.email !== 'string'
      || !(row.alias === null || typeof row.alias === 'string')
      || (row.role !== 'ADMIN' && row.role !== 'USER')
      || row.status !== 'ACTIVE'
    ) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    items.push({
      workspaceId: row.workspaceId,
      userId: row.userId,
      email: row.email,
      alias: row.alias,
      role: row.role,
      status: 'ACTIVE',
    });
  }
  return { items, nextCursor: raw.nextCursor };
}

/**
 * Tạo `Idempotency-Key` ngẫu nhiên 36 ký tự ASCII in được cho mỗi lần chủ động cấp/claim credential.
 * Output: chuỗi UUID ASCII hợp lệ trong biên 16–128 ký tự.
 */
export function generateIdempotencyKey(): string {
  return crypto.randomUUID();
}

/**
 * Parse `CredentialOperation` (kind `CREDENTIAL`) theo schema G1; không bao giờ chứa secret.
 * Input
 * Param: raw — object operation từ JSON response.
 * Output: `CredentialOperationDto` đã xác thực tách biệt `status` và `deliveryStatus`.
 */
function parseCredentialOperation(raw: Record<string, unknown>): CredentialOperationDto {
  assertAllowedKeys(raw, CREDENTIAL_OP_KEYS);
  if (
    raw.kind !== 'CREDENTIAL'
    || !isContractUuid(raw.operationId)
    || !isContractUuid(raw.deviceId)
    || (raw.deliveryMode !== 'USB_ONE_TIME' && raw.deliveryMode !== 'ENROLLMENT_BLE')
    || (raw.status !== 'PENDING' && raw.status !== 'READY' && raw.status !== 'FAILED')
    || (raw.deliveryStatus !== 'PENDING' && raw.deliveryStatus !== 'AVAILABLE'
      && raw.deliveryStatus !== 'CLAIMED' && raw.deliveryStatus !== 'EXPIRED'
      && raw.deliveryStatus !== 'UNAVAILABLE')
    || typeof raw.secretAvailable !== 'boolean'
    || !(raw.escrowExpiresAt === null || isUtcTimestamp(raw.escrowExpiresAt))
    || !(raw.claimedAt === null || isUtcTimestamp(raw.claimedAt))
    || !(raw.errorCode === null || (typeof raw.errorCode === 'string' && UPPER_CODE_PATTERN.test(raw.errorCode)))
    || !isNonNegativeInt(raw.retryCount)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    kind: 'CREDENTIAL',
    operationId: raw.operationId,
    deviceId: raw.deviceId,
    deliveryMode: raw.deliveryMode,
    status: raw.status,
    deliveryStatus: raw.deliveryStatus,
    secretAvailable: raw.secretAvailable,
    escrowExpiresAt: raw.escrowExpiresAt,
    claimedAt: raw.claimedAt,
    errorCode: raw.errorCode,
    retryCount: raw.retryCount,
  };
}

/**
 * Parse biến thể `DEVICE_LIFECYCLE` trong phản hồi poll operation (FEAT-TN-039) theo discriminator tường minh.
 * Input
 * Param: raw — object operation có `kind: 'DEVICE_LIFECYCLE'`.
 * Output: `DeviceLifecycleOperationDto` chỉ đọc metadata.
 */
function parseDeviceLifecycleOperation(raw: Record<string, unknown>): DeviceLifecycleOperationDto {
  assertAllowedKeys(raw, LIFECYCLE_OP_KEYS);
  if (
    raw.kind !== 'DEVICE_LIFECYCLE'
    || !isContractUuid(raw.operationId)
    || !isContractUuid(raw.deviceId)
    || (raw.type !== 'SUSPEND' && raw.type !== 'RESUME')
    || (raw.status !== 'PENDING' && raw.status !== 'SUCCEEDED' && raw.status !== 'FAILED' && raw.status !== 'CANCELLED')
    || typeof raw.lifecycle !== 'string' || !DEVICE_LIFECYCLES.has(raw.lifecycle)
    || typeof raw.connectivity !== 'string' || !DEVICE_CONNECTIVITIES.has(raw.connectivity)
    || typeof raw.credentialStatus !== 'string' || !CREDENTIAL_STATUSES.has(raw.credentialStatus)
    || (raw.brokerStatus !== 'PENDING' && raw.brokerStatus !== 'CONFIRMED'
      && raw.brokerStatus !== 'FAILED' && raw.brokerStatus !== 'NOT_REQUIRED')
    || !isPositiveInt(raw.revision)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (raw.createdAt !== undefined && !isUtcTimestamp(raw.createdAt)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (raw.deadline !== undefined && raw.deadline !== null && !isUtcTimestamp(raw.deadline)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (raw.errorCode !== undefined && raw.errorCode !== null
    && (typeof raw.errorCode !== 'string' || !UPPER_CODE_PATTERN.test(raw.errorCode))) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (raw.credentialOperationId !== undefined && raw.credentialOperationId !== null
    && !isContractUuid(raw.credentialOperationId)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    kind: 'DEVICE_LIFECYCLE',
    operationId: raw.operationId,
    deviceId: raw.deviceId,
    type: raw.type,
    status: raw.status,
    lifecycle: raw.lifecycle as DeviceLifecycle,
    connectivity: raw.connectivity as DeviceConnectivity,
    credentialStatus: raw.credentialStatus as CredentialStatus,
    brokerStatus: raw.brokerStatus,
    revision: raw.revision,
    createdAt: raw.createdAt as string | undefined,
    deadline: raw.deadline as string | null | undefined,
    errorCode: raw.errorCode as string | null | undefined,
    credentialOperationId: raw.credentialOperationId as string | null | undefined,
  };
}

/**
 * Parse biến thể `ENROLLMENT_CLEANUP` trong phản hồi poll operation (FEAT-TN-052) theo discriminator tường minh.
 * Input
 * Param: raw — object operation có `kind: 'ENROLLMENT_CLEANUP'`.
 * Output: `EnrollmentCleanupOperationDto` chỉ đọc metadata.
 */
function parseEnrollmentCleanupOperation(raw: Record<string, unknown>): EnrollmentCleanupOperationDto {
  assertAllowedKeys(raw, CLEANUP_OP_KEYS);
  if (
    raw.kind !== 'ENROLLMENT_CLEANUP'
    || !isContractUuid(raw.id)
    || !isContractUuid(raw.enrollmentId)
    || (raw.state !== 'PENDING' && raw.state !== 'SUCCEEDED' && raw.state !== 'FAILED')
    || typeof raw.reason !== 'string' || !UPPER_CODE_PATTERN.test(raw.reason)
    || typeof raw.applicationBlocked !== 'boolean'
    || typeof raw.escrowPurged !== 'boolean'
    || (raw.brokerRevocation !== 'NOT_REQUIRED' && raw.brokerRevocation !== 'PENDING' && raw.brokerRevocation !== 'CONFIRMED')
    || (raw.boardCleanup !== 'UNKNOWN' && raw.boardCleanup !== 'CONFIRMED')
    || !isNonNegativeInt(raw.attempts)
    || !(raw.nextAttemptAt === null || isUtcTimestamp(raw.nextAttemptAt))
    || !(raw.lastError === null || (typeof raw.lastError === 'string' && UPPER_CODE_PATTERN.test(raw.lastError)))
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    kind: 'ENROLLMENT_CLEANUP',
    id: raw.id,
    enrollmentId: raw.enrollmentId,
    state: raw.state,
    reason: raw.reason,
    applicationBlocked: raw.applicationBlocked,
    escrowPurged: raw.escrowPurged,
    brokerRevocation: raw.brokerRevocation,
    boardCleanup: raw.boardCleanup,
    attempts: raw.attempts,
    nextAttemptAt: raw.nextAttemptAt,
    lastError: raw.lastError,
  };
}

/**
 * Điều phối parse `ProvisioningOperation` bắt buộc theo discriminator `kind` tường minh;
 * thất bại đóng (fail closed) với mọi `kind` lạ hoặc thiếu.
 * Input
 * Param: raw — object operation chưa tin cậy.
 * Output: một trong ba union variant đã kiểm tra.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu `kind` không hợp lệ hoặc chứa field secret lạ.
 */
export function parseProvisioningOperation(raw: unknown): ProvisioningOperationDto {
  if (!isJsonRecord(raw) || typeof raw.kind !== 'string') {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  switch (raw.kind) {
    case 'CREDENTIAL':
      return parseCredentialOperation(raw);
    case 'DEVICE_LIFECYCLE':
      return parseDeviceLifecycleOperation(raw);
    case 'ENROLLMENT_CLEANUP':
      return parseEnrollmentCleanupOperation(raw);
    default:
      // Fail closed đối với mọi discriminator lạ như FUTURE_OPERATION.
      throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
}

/**
 * Parse gói bí mật cấp một lần (`CredentialBundle`) trả về duy nhất ở 201 hoặc 200 claim.
 * Input
 * Param: raw — đối tượng credential bundle từ API.
 * Output: `CredentialBundleDto` với `templateVersion` là UUID pin chính xác.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu field, port sai hoặc `templateVersion` không phải UUID.
 */
export function parseCredentialBundle(raw: unknown): CredentialBundleDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, CREDENTIAL_BUNDLE_KEYS);
  if (
    !isContractUuid(raw.deviceId)
    || !isContractUuid(raw.credentialId)
    || typeof raw.brokerHost !== 'string' || raw.brokerHost.length < 1
    || typeof raw.brokerPort !== 'number' || !Number.isSafeInteger(raw.brokerPort)
    || raw.brokerPort < 1 || raw.brokerPort > 65535
    // Giữ `clientId` như định danh opaque (ví dụ alias 22 ký tự CSPRNG) và giữ `username` đọc được cả UUID lẫn legacy metadata theo mục C.
    || typeof raw.clientId !== 'string' || raw.clientId.length < 1
    || typeof raw.username !== 'string' || raw.username.length < 1
    || typeof raw.password !== 'string' || raw.password.length < 1
    || !isContractUuid(raw.templateVersion)
    || !isUtcTimestamp(raw.expiresAt)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    deviceId: raw.deviceId,
    credentialId: raw.credentialId,
    brokerHost: raw.brokerHost,
    brokerPort: raw.brokerPort,
    clientId: raw.clientId,
    username: raw.username,
    password: raw.password,
    templateVersion: raw.templateVersion,
    expiresAt: raw.expiresAt,
  };
}

/**
 * Parse phản hồi `GET /api/v1/provisioning-operations/{id}`; từ chối mọi bundle/secret hoặc discriminator lạ.
 * Input
 * Param: raw — body JSON phản hồi từ endpoint poll.
 * Output: `{ kind: 'STATUS', operation }` chỉ chứa metadata.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu `kind !== 'STATUS'`, có `credential` hoặc secret lồng bên trong.
 */
export function parseProvisioningPollResponse(raw: unknown): ProvisioningPollResponse {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, POLL_WRAPPER_KEYS);
  if (raw.kind !== 'STATUS') {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    kind: 'STATUS',
    operation: parseProvisioningOperation(raw.operation),
  };
}

/**
 * Parse phản hồi của `POST /api/v1/devices/{id}/credentials` theo đúng HTTP status (201 bundle, 202 pending, 200 status replay).
 * Input
 * Param: status — HTTP status code thực tế từ server.
 * Param: raw — JSON body đã parse.
 * Output: `CreateCredentialResponse` phân biệt rạch ròi bundle một lần và metadata replay.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu status và `kind` không khớp hợp đồng.
 */
export function parseCreateCredentialResponse(status: number, raw: unknown): CreateCredentialResponse {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (status === 201) {
    assertAllowedKeys(raw, BUNDLE_WRAPPER_KEYS);
    if (raw.kind !== 'BUNDLE') throw new WorkspaceApiError('PROTOCOL_ERROR');
    const op = parseProvisioningOperation(raw.operation);
    if (op.kind !== 'CREDENTIAL') throw new WorkspaceApiError('PROTOCOL_ERROR');
    return {
      kind: 'BUNDLE',
      operation: op,
      credential: parseCredentialBundle(raw.credential),
    };
  }
  if (status === 202) {
    assertAllowedKeys(raw, POLL_WRAPPER_KEYS);
    if (raw.kind !== 'PENDING') throw new WorkspaceApiError('PROTOCOL_ERROR');
    const op = parseProvisioningOperation(raw.operation);
    if (op.kind !== 'CREDENTIAL') throw new WorkspaceApiError('PROTOCOL_ERROR');
    return { kind: 'PENDING', operation: op };
  }
  if (status === 200) {
    return parseProvisioningPollResponse(raw);
  }
  throw new WorkspaceApiError('PROTOCOL_ERROR');
}

/**
 * Parse phản hồi 200 của `POST /api/v1/provisioning-operations/{id}/claim-credential`.
 * Hỗ trợ `kind: 'BUNDLE'` (nhận một lần) và `kind: 'STATUS'` (replay chỉ metadata).
 * Input
 * Param: raw — body JSON phản hồi 200 từ endpoint claim.
 * Output: `ClaimCredentialResponse`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu `kind` lạ hoặc thiếu field.
 */
export function parseClaimCredentialResponse(raw: unknown): ClaimCredentialResponse {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (raw.kind === 'BUNDLE') {
    assertAllowedKeys(raw, BUNDLE_WRAPPER_KEYS);
    const op = parseProvisioningOperation(raw.operation);
    if (op.kind !== 'CREDENTIAL') throw new WorkspaceApiError('PROTOCOL_ERROR');
    return {
      kind: 'BUNDLE',
      operation: op,
      credential: parseCredentialBundle(raw.credential),
    };
  }
  if (raw.kind === 'STATUS') {
    return parseProvisioningPollResponse(raw);
  }
  throw new WorkspaceApiError('PROTOCOL_ERROR');
}

/**
 * Kiểm tra điều kiện cho phép nút Claim USB hiển thị/kích hoạt trên giao diện Web (CRED-4).
 * Chỉ mở khi `kind === 'CREDENTIAL'`, `deliveryMode === 'USB_ONE_TIME'`, `status === 'READY'`,
 * `deliveryStatus === 'AVAILABLE'` và `secretAvailable === true`.
 * Input
 * Param: op — thông tin operation vừa nhận từ API poll hoặc create.
 * Output: true khi hợp lệ để Admin khởi tạo claim USB một lần.
 */
export function canClaimUsbCredential(op: ProvisioningOperationDto | null): boolean {
  if (!op || op.kind !== 'CREDENTIAL') return false;
  return (
    op.deliveryMode === 'USB_ONE_TIME'
    && op.status === 'READY'
    && op.deliveryStatus === 'AVAILABLE'
    && op.secretAvailable === true
  );
}

export type PresenceTargetConnectivity = 'ONLINE' | 'OFFLINE';
export type PresenceTransitionReason = 'NORMAL' | 'OTA_MAINTENANCE';

export interface WsDevicePresenceChangedData {
  transitionId: string;
  from: DeviceConnectivity;
  to: PresenceTargetConnectivity;
  reason: PresenceTransitionReason;
  lastSeen: string;
  maintenanceJobId: string | null;
}

export interface WsDevicePresenceChangedEvent {
  eventId: string;
  type: 'device.presence.changed';
  workspaceId: string;
  resourceId: string;
  revision: number;
  occurredAt: string;
  data: WsDevicePresenceChangedData;
}

export interface DevicePresenceSnapshotDto {
  workspaceId: string;
  deviceId: string;
  lifecycle: DeviceLifecycle;
  connectivity: DeviceConnectivity;
  lastSeen: string | null;
  presenceVersion: number;
  snapshotTime: string;
}

export interface ClockBearingDevicePresenceSnapshotDto extends DevicePresenceSnapshotDto {
  // Trạng thái đồng hồ thiết bị là metadata opaque nullable từ snapshot có thẩm quyền; null nghĩa là UNKNOWN.
  clockStatus: string | null;
}

export interface DevicePresenceContextKey {
  authGeneration: number;
  workspaceId: string;
  deviceId: string;
}

export interface DevicePresenceSnapshotFetchContext extends DevicePresenceContextKey {
  recoveryGeneration?: number;
}

export interface DevicePresenceClientState {
  contextKey: DevicePresenceContextKey;
  wsReady: boolean;
  recoveryGeneration: number;
  lifecycle: DeviceLifecycle | null;
  connectivity: DeviceConnectivity;
  lastSeen: string | null;
  appliedVersion: number | null;
  highestObservedRevision: number | null;
  snapshotTime: string | null;
  snapshotReceivedMonotonicMs: number | null;
  hasClockProjection: boolean;
  clockStatus: string | null;
  clockSnapshotInvalidated: boolean;
  seenEventIds: readonly string[];
  requiresSnapshotRefetch: boolean;
  lastTransitionReason: PresenceTransitionReason | null;
  lastMaintenanceJobId: string | null;
}

export type PresenceWsFrameOutcome =
  | 'TRANSITION_APPLIED'
  | 'DUPLICATE_EVENT_ID_DROPPED'
  | 'STALE_REVISION_DROPPED'
  | 'GAP_DETECTED_REFETCH_SNAPSHOT'
  | 'INCONSISTENT_PRIOR_STATE_REFETCH_SNAPSHOT'
  | 'UNSAFE_REVISION_REFETCH_SNAPSHOT'
  | 'SNAPSHOT_REFETCH_PENDING_DROPPED'
  | 'TRANSPORT_NOT_READY_DROPPED'
  | 'STALE_CONTEXT_REJECTED'
  | 'FOREIGN_SCOPE_REJECTED'
  | 'INVALID_FRAME_REJECTED';

export interface PresenceWsFrameDecision {
  outcome: PresenceWsFrameOutcome;
  shouldRefetchSnapshot: boolean;
  state: DevicePresenceClientState;
}

export type PresenceSnapshotOutcome =
  | 'SNAPSHOT_APPLIED'
  | 'STALE_CONTEXT_FETCH_IGNORED'
  | 'FOREIGN_SNAPSHOT_REJECTED'
  | 'STALE_SNAPSHOT_IGNORED';

export interface PresenceSnapshotDecision {
  outcome: PresenceSnapshotOutcome;
  state: DevicePresenceClientState;
}

// Khóa ngày giờ UTC RFC3339 kết thúc đúng bằng `Z` với tối đa 9 chữ số phần thập phân theo `device-presence-event.v1.json`.
const STRICT_UTC_TIMESTAMP_PATTERN = /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,9})?Z$/;
// Token số nguyên dương và số nguyên không âm chuẩn RFC 8259 để phát hiện version/revision vượt safe integer trước khi JSON.parse làm tròn.
const POSITIVE_INT_TOKEN_PATTERN = /^[1-9][0-9]*$/;
const NON_NEGATIVE_INT_TOKEN_PATTERN = /^(?:0|[1-9][0-9]*)$/;
const RFC8259_PRESENCE_NUMBER_PATTERN = /-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/y;
// Giới hạn độ sâu lồng JSON và cửa sổ dedupe `eventId` trên client để tránh tiêu thụ bộ nhớ không giới hạn.
const MAX_PRESENCE_JSON_DEPTH = 16;
const MAX_SEEN_PRESENCE_EVENT_IDS = 64;
const MAX_SAFE_INTEGER_BIGINT = 9007199254740991n;

const PRESENCE_TRANSITION_REASONS = new Set<string>(['NORMAL', 'OTA_MAINTENANCE']);
const WS_PRESENCE_FRAME_KEYS = new Set<string>([
  'eventId', 'type', 'workspaceId', 'resourceId', 'revision', 'occurredAt', 'data',
]);
const WS_PRESENCE_DATA_KEYS = new Set<string>([
  'transitionId', 'from', 'to', 'reason', 'lastSeen', 'maintenanceJobId',
]);
const PRESENCE_SNAPSHOT_V1_KEYS = new Set<string>([
  'workspaceId', 'deviceId', 'lifecycle', 'connectivity', 'lastSeen', 'presenceVersion', 'snapshotTime',
]);
const PRESENCE_SNAPSHOT_V2_KEYS = new Set<string>([
  'workspaceId', 'deviceId', 'lifecycle', 'connectivity', 'lastSeen', 'presenceVersion', 'snapshotTime', 'clockStatus',
]);

/** Đánh dấu token số của `revision` hoặc `presenceVersion` không phải số nguyên dương an toàn trên wire. */
class UnsafeNumericRevisionToken {
  /** Lưu token thô để phân biệt lỗi unsafe numeric revision với lỗi cấu trúc khác khi cần refetch snapshot. */
  constructor(public readonly rawToken: string) {}
}

/**
 * Kiểm tra chuỗi timestamp UTC đúng định dạng RFC3339 kết thúc bằng `Z`, không lọt ký tự xuống dòng hoặc offset khác UTC.
 * Input
 * Param: value — giá trị JSON cần kiểm định dạng mốc thời gian.
 * Output: true khi chuỗi khớp mẫu UTC nghiêm ngặt và `Date.parse` cho kết quả hữu hạn.
 */
function isStrictUtcTimestamp(value: unknown): value is string {
  return typeof value === 'string'
    && STRICT_UTC_TIMESTAMP_PATTERN.test(value)
    && Number.isFinite(Date.parse(value));
}

/**
 * Chuẩn hóa chuỗi UTC RFC3339 đã hợp lệ về đúng 9 chữ số phần thập phân (nanosecond) để so sánh chính xác hơn `Date.parse`.
 * Input
 * Param: timestamp — chuỗi thời gian đã đạt `isStrictUtcTimestamp`.
 * Output: chuỗi cố định độ dài theo mẫu `YYYY-MM-DDTHH:MM:SS.nnnnnnnnnZ`.
 */
function normalizeStrictUtcTimestamp(timestamp: string): string {
  const dotIndex = timestamp.indexOf('.');
  if (dotIndex === -1) {
    return `${timestamp.slice(0, -1)}.000000000Z`;
  }
  const prefix = timestamp.slice(0, dotIndex);
  const fraction = timestamp.slice(dotIndex + 1, -1).padEnd(9, '0');
  return `${prefix}.${fraction}Z`;
}

/**
 * So sánh thứ tự thời gian giữa hai mốc UTC RFC3339 đã hợp lệ tới độ phân giải nanosecond.
 * Input
 * Param: left — mốc thời gian cần kiểm tra.
 * Param: right — mốc thời gian tham chiếu đã lưu.
 * Output: `-1` nếu `left < right`, `1` nếu `left > right`, `0` nếu bằng nhau.
 */
function compareStrictUtcTimestamps(left: string, right: string): number {
  const normalizedLeft = normalizeStrictUtcTimestamp(left);
  const normalizedRight = normalizeStrictUtcTimestamp(right);
  if (normalizedLeft < normalizedRight) return -1;
  if (normalizedLeft > normalizedRight) return 1;
  return 0;
}

/**
 * Giữ lại giá trị revision hợp lệ cao nhất từng quan sát trong cùng ngữ cảnh thiết bị.
 * Input
 * Param: current — revision cao nhất hiện có (hoặc `null` khi chưa có).
 * Param: revision — revision dương vừa nhận từ frame hoặc snapshot hợp lệ.
 * Output: giá trị lớn hơn giữa `current` và `revision`.
 */
function maxObservedRevision(current: number | null, revision: number): number {
  return current === null ? revision : Math.max(current, revision);
}

/**
 * Xác định payload snapshot trên wire thuộc biến thể v2 mang `clockStatus` theo `DevicePresenceSnapshotV2Draft`.
 * Input
 * Param: record — object JSON đã kiểm kiểu record.
 * Output: `true` khi object khai báo trường `clockStatus` làm discriminator trên wire.
 */
function isClockBearingSnapshotRecord(record: Record<string, unknown>): boolean {
  return Object.prototype.hasOwnProperty.call(record, 'clockStatus');
}

/**
 * Kiểm tra bộ ba khóa ngữ cảnh client `(authGeneration, workspaceId, deviceId)` hợp lệ.
 * Input
 * Param: ctx — khóa ngữ cảnh phiên, workspace và thiết bị của trạng thái presence client.
 * Errors: ném `WorkspaceApiError('VALIDATION_ERROR')` nếu `authGeneration` âm/không an toàn hoặc UUID sai mẫu.
 */
function assertValidPresenceContextKey(ctx: DevicePresenceContextKey): void {
  if (!isNonNegativeInt(ctx.authGeneration) || !isContractUuid(ctx.workspaceId) || !isContractUuid(ctx.deviceId)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422);
  }
}

/**
 * Tạo khóa chuỗi duy nhất theo `(authGeneration, workspaceId, deviceId)` để cô lập state client giữa phiên, workspace và thiết bị.
 * Input
 * Param: ctx — bộ định danh thế hệ xác thực, workspace và thiết bị hiện hành.
 * Output: khóa chuỗi chuẩn hóa dùng làm key lưu trữ state phía client.
 * Errors: ném `WorkspaceApiError('VALIDATION_ERROR')` nếu thiếu UUID hoặc `authGeneration` không hợp lệ.
 */
export function buildDevicePresenceStateKey(ctx: DevicePresenceContextKey): string {
  assertValidPresenceContextKey(ctx);
  return `${ctx.authGeneration}:${ctx.workspaceId}:${ctx.deviceId}`;
}

/**
 * Giải mã chuỗi JSON thô cho frame hoặc snapshot presence với kiểm tra key trùng và số nguyên an toàn cho `revision`/`presenceVersion`.
 * Input
 * Param: rawText — chuỗi JSON UTF-8 thô trước khi `JSON.parse` làm tròn số lớn.
 * Output: cây dữ liệu JSON (trong đó `revision`/`presenceVersion` vượt miền safe integer được giữ bằng `UnsafeNumericRevisionToken`).
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu cú pháp JSON lỗi, trùng khóa hoặc lồng quá sâu.
 */
function parsePresenceJsonText(rawText: string): unknown {
  let pos = 0;
  const len = rawText.length;

  /** Bỏ qua khoảng trắng hợp lệ theo RFC 8259. */
  function skipWs(): void {
    while (pos < len) {
      const ch = rawText.charCodeAt(pos);
      if (ch === 0x20 || ch === 0x09 || ch === 0x0a || ch === 0x0d) {
        pos += 1;
      } else {
        break;
      }
    }
  }

  /** Đọc và giải mã chuỗi JSON tại vị trí con trỏ hiện tại. */
  function readString(): string {
    const start = pos;
    pos += 1;
    while (pos < len) {
      const ch = rawText.charCodeAt(pos);
      if (ch === 0x22) {
        pos += 1;
        try {
          return JSON.parse(rawText.slice(start, pos)) as string;
        } catch {
          throw new WorkspaceApiError('PROTOCOL_ERROR');
        }
      }
      if (ch === 0x5c) {
        pos += 2;
        continue;
      }
      if (ch < 0x20) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      pos += 1;
    }
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  /** Đọc token số RFC 8259 và giữ `UnsafeNumericRevisionToken` nếu slot `revision`/`presenceVersion` không đạt chuẩn an toàn. */
  function readNumber(versionKind: 'none' | 'pos' | 'nonneg'): number | UnsafeNumericRevisionToken {
    RFC8259_PRESENCE_NUMBER_PATTERN.lastIndex = pos;
    const match = RFC8259_PRESENCE_NUMBER_PATTERN.exec(rawText);
    if (!match) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    const token = match[0];
    const nextPos = pos + token.length;
    if (nextPos < len) {
      const nextCh = rawText.charCodeAt(nextPos);
      if (
        (nextCh >= 0x30 && nextCh <= 0x39)
        || (nextCh >= 0x41 && nextCh <= 0x5a)
        || (nextCh >= 0x61 && nextCh <= 0x7a)
        || nextCh === 0x2e
        || nextCh === 0x5f
      ) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
    }
    pos = nextPos;
    if (versionKind !== 'none') {
      const pattern = versionKind === 'nonneg' ? NON_NEGATIVE_INT_TOKEN_PATTERN : POSITIVE_INT_TOKEN_PATTERN;
      // Kiểm tra token gốc trước khi chuyển thành `Number` để chặn `9007199254740993` bị float64 làm tròn thành số chẵn.
      if (!pattern.test(token) || BigInt(token) > MAX_SAFE_INTEGER_BIGINT) {
        return new UnsafeNumericRevisionToken(token);
      }
      return Number(token);
    }
    return Number(token);
  }

  /** Giải mã đệ quy giá trị JSON có giới hạn độ sâu và từ chối khóa trùng. */
  function parseValue(depth: number, keyName: string): unknown {
    if (depth > MAX_PRESENCE_JSON_DEPTH) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    skipWs();
    if (pos >= len) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    const ch = rawText.charCodeAt(pos);
    if (ch === 0x22) {
      return readString();
    }
    if (ch === 0x7b) {
      pos += 1;
      skipWs();
      const obj: Record<string, unknown> = {};
      if (pos < len && rawText.charCodeAt(pos) === 0x7d) {
        pos += 1;
        return obj;
      }
      while (pos < len) {
        skipWs();
        if (pos >= len || rawText.charCodeAt(pos) !== 0x22) {
          throw new WorkspaceApiError('PROTOCOL_ERROR');
        }
        const propKey = readString();
        if (Object.prototype.hasOwnProperty.call(obj, propKey)) {
          throw new WorkspaceApiError('PROTOCOL_ERROR');
        }
        skipWs();
        if (pos >= len || rawText.charCodeAt(pos) !== 0x3a) {
          throw new WorkspaceApiError('PROTOCOL_ERROR');
        }
        pos += 1;
        const val = parseValue(depth + 1, propKey);
        Object.defineProperty(obj, propKey, {
          value: val,
          enumerable: true,
          writable: true,
          configurable: true,
        });
        skipWs();
        if (pos < len && rawText.charCodeAt(pos) === 0x2c) {
          pos += 1;
          continue;
        }
        if (pos < len && rawText.charCodeAt(pos) === 0x7d) {
          pos += 1;
          return obj;
        }
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    if (ch === 0x5b) {
      pos += 1;
      skipWs();
      const arr: unknown[] = [];
      if (pos < len && rawText.charCodeAt(pos) === 0x5d) {
        pos += 1;
        return arr;
      }
      while (pos < len) {
        arr.push(parseValue(depth + 1, ''));
        skipWs();
        if (pos < len && rawText.charCodeAt(pos) === 0x2c) {
          pos += 1;
          continue;
        }
        if (pos < len && rawText.charCodeAt(pos) === 0x5d) {
          pos += 1;
          return arr;
        }
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    if (ch === 0x74 && rawText.startsWith('true', pos)) {
      pos += 4;
      return true;
    }
    if (ch === 0x66 && rawText.startsWith('false', pos)) {
      pos += 5;
      return false;
    }
    if (ch === 0x6e && rawText.startsWith('null', pos)) {
      pos += 4;
      return null;
    }
    if (ch === 0x2d || (ch >= 0x30 && ch <= 0x39)) {
      const versionKind =
        depth === 1 && keyName === 'revision'
          ? 'pos'
          : depth === 1 && keyName === 'presenceVersion'
            ? 'nonneg'
            : 'none';
      return readNumber(versionKind);
    }
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  const root = parseValue(0, '');
  skipWs();
  if (pos !== len) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return root;
}

/**
 * Xác thực phần envelope và transition `data` của frame WS v1 `device.presence.changed` trước khi kiểm tra `revision`;
 * dùng chung cho parser chuẩn và bước gate unsafe revision để frame thiếu/sai cấu trúc không tự kích hoạt recovery.
 * Input
 * Param: raw — đối tượng JSON frame WS chưa tin cậy.
 * Output: khung envelope và `data` đã chuẩn hóa (chưa gồm `revision`).
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu envelope hoặc `data` vi phạm hợp đồng v1.
 */
function parseDevicePresenceChangedEnvelopeAndData(raw: unknown): Omit<WsDevicePresenceChangedEvent, 'revision'> {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, WS_PRESENCE_FRAME_KEYS);
  if (
    !isContractUuid(raw.eventId)
    || raw.type !== 'device.presence.changed'
    || !isContractUuid(raw.workspaceId)
    || !isContractUuid(raw.resourceId)
    || !isStrictUtcTimestamp(raw.occurredAt)
    || !isJsonRecord(raw.data)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw.data, WS_PRESENCE_DATA_KEYS);
  const { transitionId, from, to, reason, lastSeen, maintenanceJobId } = raw.data;
  if (
    !isContractUuid(transitionId)
    || typeof from !== 'string' || !DEVICE_CONNECTIVITIES.has(from)
    || (to !== 'ONLINE' && to !== 'OFFLINE')
    || typeof reason !== 'string' || !PRESENCE_TRANSITION_REASONS.has(reason)
    || !isStrictUtcTimestamp(lastSeen)
    || !(maintenanceJobId === null || isContractUuid(maintenanceJobId))
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  // Chỉ cho phép `ONLINE -> OFFLINE` hoặc `(UNKNOWN | OFFLINE) -> ONLINE`, chặn mọi noop transition.
  const isValidTransition =
    (from === 'ONLINE' && to === 'OFFLINE')
    || ((from === 'UNKNOWN' || from === 'OFFLINE') && to === 'ONLINE');
  if (!isValidTransition) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    eventId: raw.eventId,
    type: 'device.presence.changed',
    workspaceId: raw.workspaceId,
    resourceId: raw.resourceId,
    occurredAt: raw.occurredAt,
    data: {
      transitionId,
      from: from as DeviceConnectivity,
      to,
      reason: reason as PresenceTransitionReason,
      lastSeen,
      maintenanceJobId,
    },
  };
}

/**
 * Parse frame WS v1 `device.presence.changed` nghiêm ngặt theo `device-presence-event.v1.json`;
 * từ chối payload domain phẳng, tên webhook `device.connectivity`, transition cùng trạng thái,
 * `clockStatus` bị chèn vào v1 và số `revision` không an toàn.
 * Input
 * Param: raw — đối tượng JSON frame WS chưa tin cậy.
 * Output: `WsDevicePresenceChangedEvent` đã xác thực đầy đủ envelope và dữ liệu chuyển trạng thái.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu vi phạm bất kỳ quy tắc schema v1 nào.
 */
export function parseDevicePresenceChangedFrame(raw: unknown): WsDevicePresenceChangedEvent {
  const envelopeAndData = parseDevicePresenceChangedEnvelopeAndData(raw);
  const revision = (raw as Record<string, unknown>).revision;
  if (!isPositiveInt(revision)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    ...envelopeAndData,
    revision,
  };
}

/**
 * Giải mã và xác thực chuỗi JSON thô của frame WS v1 `device.presence.changed` trước khi `JSON.parse` làm tròn revision lớn.
 * Input
 * Param: rawText — chuỗi text WS v1 nguyên bản.
 * Output: `WsDevicePresenceChangedEvent` đã xác thực schema và độ an toàn số nguyên.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu JSON hỏng, trùng khóa, unsafe revision hoặc sai hợp đồng v1.
 */
export function parseDevicePresenceChangedFrameJsonText(rawText: string): WsDevicePresenceChangedEvent {
  return parseDevicePresenceChangedFrame(parsePresenceJsonText(rawText));
}

/**
 * Kiểm tra các trường cốt lõi của `DevicePresenceSnapshot` v1 dùng chung giữa snapshot v1 và bản mở rộng v2 có `clockStatus`.
 * Input
 * Param: raw — đối tượng JSON snapshot đã qua kiểm tra tập key cho phép.
 * Output: `DevicePresenceSnapshotDto` chuẩn G1.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai UUID, enum, timestamp UTC hoặc `presenceVersion`.
 */
function parseCoreDevicePresenceSnapshot(raw: Record<string, unknown>): DevicePresenceSnapshotDto {
  if (
    !isContractUuid(raw.workspaceId)
    || !isContractUuid(raw.deviceId)
    || typeof raw.lifecycle !== 'string' || !DEVICE_LIFECYCLES.has(raw.lifecycle)
    || typeof raw.connectivity !== 'string' || !DEVICE_CONNECTIVITIES.has(raw.connectivity)
    || !(raw.lastSeen === null || isStrictUtcTimestamp(raw.lastSeen))
    || !isNonNegativeInt(raw.presenceVersion)
    || !isStrictUtcTimestamp(raw.snapshotTime)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    workspaceId: raw.workspaceId,
    deviceId: raw.deviceId,
    lifecycle: raw.lifecycle as DeviceLifecycle,
    connectivity: raw.connectivity as DeviceConnectivity,
    lastSeen: raw.lastSeen,
    presenceVersion: raw.presenceVersion,
    snapshotTime: raw.snapshotTime,
  };
}

/**
 * Parse `DevicePresenceSnapshot` v1 nghiêm ngặt theo `device-presence-event.v1.json`; từ chối `clockStatus` trên v1.
 * Input
 * Param: raw — payload snapshot JSON v1.
 * Output: `DevicePresenceSnapshotDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu chứa trường lạ (gồm `clockStatus`) hoặc sai kiểu.
 */
export function parseDevicePresenceSnapshot(raw: unknown): DevicePresenceSnapshotDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, PRESENCE_SNAPSHOT_V1_KEYS);
  return parseCoreDevicePresenceSnapshot(raw);
}

/**
 * Parse snapshot có mang `clockStatus` theo đúng wire draft `DevicePresenceSnapshotV2Draft`;
 * phân biệt với v1 bằng trường bắt buộc `clockStatus` (không có `schemaVersion` trên wire) và giữ `clockStatus`
 * là chuỗi không rỗng hoặc `null` mà không giả định enum chưa được duyệt.
 * Input
 * Param: raw — payload snapshot bản nháp v2 mang `clockStatus`.
 * Output: `ClockBearingDevicePresenceSnapshotDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu/lạ trường hoặc `clockStatus` rỗng/sai kiểu.
 */
export function parseClockBearingDevicePresenceSnapshot(raw: unknown): ClockBearingDevicePresenceSnapshotDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, PRESENCE_SNAPSHOT_V2_KEYS);
  if (!isClockBearingSnapshotRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const base = parseCoreDevicePresenceSnapshot(raw);
  const { clockStatus } = raw;
  if (clockStatus !== null && (typeof clockStatus !== 'string' || clockStatus.length < 1)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    ...base,
    clockStatus,
  };
}

/**
 * Giải mã snapshot presence từ chuỗi JSON thô; tự chọn parser v1 hoặc bản v2 có `clockStatus` dựa trên
 * trường `clockStatus` theo `DevicePresenceSnapshotV2Draft` và chặn `presenceVersion` vượt safe integer trước khi `JSON.parse` làm tròn.
 * Input
 * Param: rawText — chuỗi JSON UTF-8 của snapshot presence có thẩm quyền.
 * Output: `DevicePresenceSnapshotDto` hoặc `ClockBearingDevicePresenceSnapshotDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu JSON lỗi, trùng khóa, unsafe integer hoặc sai schema.
 */
export function parseDevicePresenceSnapshotJsonText(
  rawText: string,
): DevicePresenceSnapshotDto | ClockBearingDevicePresenceSnapshotDto {
  const parsed = parsePresenceJsonText(rawText);
  if (!isJsonRecord(parsed)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return isClockBearingSnapshotRecord(parsed)
    ? parseClockBearingDevicePresenceSnapshot(parsed)
    : parseDevicePresenceSnapshot(parsed);
}

/**
 * Hiển thị `clockStatus` trung tính từ snapshot có thẩm quyền; giá trị `null` hoặc vắng luôn hiển thị là `UNKNOWN`.
 * Input
 * Param: clockStatus — chuỗi trạng thái đồng hồ opaque hoặc `null`/`undefined` khi thiếu bằng chứng.
 * Output: chuỗi hiển thị trung tính (`'UNKNOWN'` khi vắng/null).
 */
export function formatDeviceClockStatus(clockStatus: string | null | undefined): string {
  if (typeof clockStatus !== 'string') {
    return 'UNKNOWN';
  }
  const trimmed = clockStatus.trim();
  return trimmed.length > 0 ? trimmed : 'UNKNOWN';
}

/**
 * Đọc đồng hồ monotonic hiện tại tính bằng mili-giây (`performance.now()`),
 * fallback về `Date.now()` nếu môi trường chạy không cung cấp `performance.now`.
 * Output: số mili-giây monotonic dùng để cộng phần trôi kể từ lúc nhận `snapshotTime`.
 */
export function getMonotonicNowMs(): number {
  if (typeof performance !== 'undefined' && typeof performance.now === 'function') {
    return performance.now();
  }
  return Date.now();
}

/**
 * Ước lượng mốc thời gian server hiện hành từ `snapshotTime` và đồng hồ monotonic cục bộ,
 * tránh lệ thuộc sai lệch đồng hồ wall-clock của trình duyệt khi kiểm tra cửa sổ `lastSeen` 0..30s.
 * Input
 * Param: state — trạng thái presence đã lưu `snapshotTime` và mốc monotonic lúc nhận.
 * Param: currentMonotonicMs — mốc monotonic hiện tại (mặc định `getMonotonicNowMs()`).
 * Output: epoch UTC ước lượng (ms), hoặc `null` nếu chưa có snapshot hợp lệ.
 */
export function estimatePresenceServerNowMs(
  state: Pick<DevicePresenceClientState, 'snapshotTime' | 'snapshotReceivedMonotonicMs'>,
  currentMonotonicMs = getMonotonicNowMs(),
): number | null {
  if (!state.snapshotTime || state.snapshotReceivedMonotonicMs === null) {
    return null;
  }
  const snapshotMs = Date.parse(state.snapshotTime);
  if (!Number.isFinite(snapshotMs)) {
    return null;
  }
  const elapsedMs = Math.max(0, currentMonotonicMs - state.snapshotReceivedMonotonicMs);
  return snapshotMs + elapsedMs;
}

/**
 * Khởi tạo state presence thuần túy ở chế độ fail-closed, khóa theo `(authGeneration, workspaceId, deviceId)`.
 * Input
 * Param: contextKey — bộ định danh thế hệ xác thực, workspace và thiết bị.
 * Param: options — tùy chọn cờ `wsReady` ban đầu (mặc định `false`; chỉ bật `true` sau khi qua AUTHENTICATED và subscription ack).
 * Output: `DevicePresenceClientState` ở trạng thái `UNKNOWN`, chưa sẵn sàng transport và chờ snapshot có thẩm quyền.
 */
export function createDevicePresenceClientState(
  contextKey: DevicePresenceContextKey,
  options: { wsReady?: boolean } = {},
): DevicePresenceClientState {
  assertValidPresenceContextKey(contextKey);
  return {
    contextKey: { ...contextKey },
    wsReady: options.wsReady ?? false,
    recoveryGeneration: 0,
    lifecycle: null,
    connectivity: 'UNKNOWN',
    lastSeen: null,
    appliedVersion: null,
    highestObservedRevision: null,
    snapshotTime: null,
    snapshotReceivedMonotonicMs: null,
    hasClockProjection: false,
    clockStatus: null,
    clockSnapshotInvalidated: false,
    seenEventIds: [],
    requiresSnapshotRefetch: true,
    lastTransitionReason: null,
    lastMaintenanceJobId: null,
  };
}

/**
 * Chụp ngữ cảnh fetch snapshot gồm `(authGeneration, workspaceId, deviceId, recoveryGeneration)` lúc bắt đầu request HTTP
 * để loại mọi phản hồi snapshot trễ phát sinh trước sự kiện reconnect.
 * Input
 * Param: state — trạng thái presence client hiện tại.
 * Output: `DevicePresenceSnapshotFetchContext` gắn `recoveryGeneration` hiện hành.
 */
export function captureDevicePresenceSnapshotFetchContext(
  state: DevicePresenceClientState,
): DevicePresenceSnapshotFetchContext & { recoveryGeneration: number } {
  return {
    ...state.contextKey,
    recoveryGeneration: state.recoveryGeneration,
  };
}

/**
 * Cập nhật trạng thái sẵn sàng của kênh WS sau khi hoàn tất first-frame auth (`AUTHENTICATED`) và ack subscription theo scope.
 * Input
 * Param: state — trạng thái presence hiện tại của thiết bị.
 * Param: wsReady — `true` khi transport đã được xác thực và ack đúng scope; `false` khi ngắt kết nối/thu hồi.
 * Output: state mới giữ nguyên dữ liệu đã áp dụng.
 */
export function setDevicePresenceTransportReady(
  state: DevicePresenceClientState,
  wsReady: boolean,
): DevicePresenceClientState {
  return { ...state, wsReady };
}

/**
 * Đánh dấu thiết bị cần tải lại snapshot có thẩm quyền sau sự kiện reconnect WS mà không tự hạ cấp trạng thái cũ,
 * đồng thời tăng `recoveryGeneration` để chặn các snapshot đang bay trước khi mất kết nối.
 * Input
 * Param: state — trạng thái presence hiện tại của thiết bị.
 * Output: state mới với `requiresSnapshotRefetch: true` và `recoveryGeneration` tăng thêm 1.
 */
export function markDevicePresenceReconnect(state: DevicePresenceClientState): DevicePresenceClientState {
  return {
    ...state,
    recoveryGeneration: state.recoveryGeneration + 1,
    requiresSnapshotRefetch: true,
  };
}

/**
 * Xóa ngay quyền sẵn sàng điều khiển khi fetch snapshot gặp lỗi/thiếu hoặc sau khi bị server từ chối (409/403),
 * giữ fail-closed và yêu cầu đồng bộ lại snapshot mới nhất trước khi mở lại điều khiển.
 * Input
 * Param: state — trạng thái presence hiện tại của thiết bị.
 * Param: bumpRecoveryGeneration — `true` khi cần vô hiệu mọi fetch đang bay trước đó (vd. sau reject/relock).
 * Output: state mới với `clockStatus: null`, `hasClockProjection: false`, `clockSnapshotInvalidated: true` và `requiresSnapshotRefetch: true`.
 */
export function invalidateDevicePresenceSnapshotReadiness(
  state: DevicePresenceClientState,
  bumpRecoveryGeneration = false,
): DevicePresenceClientState {
  return {
    ...state,
    recoveryGeneration: bumpRecoveryGeneration ? state.recoveryGeneration + 1 : state.recoveryGeneration,
    snapshotReceivedMonotonicMs: null,
    hasClockProjection: false,
    clockStatus: null,
    clockSnapshotInvalidated: true,
    requiresSnapshotRefetch: true,
  };
}

/**
 * Đánh giá và áp dụng một frame WS v1 `device.presence.changed` (object hoặc raw JSON text) lên state hiện tại:
 * chặn context cũ/ngoại lai, kiểm tra cổng `wsReady`, dedupe `eventId`, bỏ `revision <= appliedVersion`,
 * áp dụng tuần tự `appliedVersion + 1` khi `from` khớp trạng thái trước, và yêu cầu refetch snapshot khi gap/mismatch/unsafe revision.
 * Input
 * Param: state — trạng thái presence client hiện tại.
 * Param: rawFrameOrText — object frame hoặc chuỗi JSON WS thô.
 * Param: frameContext — ngữ cảnh auth/scope gắn với kênh nhận frame (tùy chọn, dùng để chặn delayed frame từ authGeneration cũ).
 * Output: `PresenceWsFrameDecision` gồm `outcome`, cờ `shouldRefetchSnapshot` và `state` kế tiếp.
 */
export function applyDevicePresenceWsFrame(
  state: DevicePresenceClientState,
  rawFrameOrText: unknown,
  frameContext?: DevicePresenceContextKey,
): PresenceWsFrameDecision {
  if (
    frameContext
    && (
      frameContext.authGeneration !== state.contextKey.authGeneration
      || frameContext.workspaceId !== state.contextKey.workspaceId
      || frameContext.deviceId !== state.contextKey.deviceId
    )
  ) {
    return { outcome: 'STALE_CONTEXT_REJECTED', shouldRefetchSnapshot: false, state };
  }

  let candidate: unknown = rawFrameOrText;
  if (typeof rawFrameOrText === 'string') {
    try {
      candidate = parsePresenceJsonText(rawFrameOrText);
    } catch {
      return { outcome: 'INVALID_FRAME_REJECTED', shouldRefetchSnapshot: false, state };
    }
  }

  if (isJsonRecord(candidate)) {
    const hasWorkspace = typeof candidate.workspaceId === 'string';
    const hasResource = typeof candidate.resourceId === 'string';
    if (
      (hasWorkspace && candidate.workspaceId !== state.contextKey.workspaceId)
      || (hasResource && candidate.resourceId !== state.contextKey.deviceId)
    ) {
      return { outcome: 'FOREIGN_SCOPE_REJECTED', shouldRefetchSnapshot: false, state };
    }
  }
  // Chặn mọi xử lý frame (kể cả nhánh unsafe revision có thể đặt requiresSnapshotRefetch) trước khi transport được xác thực và ack.
  if (!state.wsReady) {
    return { outcome: 'TRANSPORT_NOT_READY_DROPPED', shouldRefetchSnapshot: false, state };
  }

  let validatedEnvelope: Omit<WsDevicePresenceChangedEvent, 'revision'>;
  try {
    validatedEnvelope = parseDevicePresenceChangedEnvelopeAndData(candidate);
  } catch {
    return { outcome: 'INVALID_FRAME_REJECTED', shouldRefetchSnapshot: false, state };
  }

  if (validatedEnvelope.workspaceId !== state.contextKey.workspaceId || validatedEnvelope.resourceId !== state.contextKey.deviceId) {
    return { outcome: 'FOREIGN_SCOPE_REJECTED', shouldRefetchSnapshot: false, state };
  }

  const rawRevision = (candidate as Record<string, unknown>).revision;
  // Chỉ kích hoạt recovery khi envelope và transition data đều hợp lệ nhưng `revision` là số không an toàn hoặc <= 0.
  if (
    rawRevision instanceof UnsafeNumericRevisionToken
    || (typeof rawRevision === 'number' && !isPositiveInt(rawRevision))
  ) {
    return {
      outcome: 'UNSAFE_REVISION_REFETCH_SNAPSHOT',
      shouldRefetchSnapshot: true,
      state: { ...state, requiresSnapshotRefetch: true },
    };
  }
  if (!isPositiveInt(rawRevision)) {
    return { outcome: 'INVALID_FRAME_REJECTED', shouldRefetchSnapshot: false, state };
  }

  const frame: WsDevicePresenceChangedEvent = {
    ...validatedEnvelope,
    revision: rawRevision,
  };
  if (state.seenEventIds.includes(frame.eventId)) {
    return { outcome: 'DUPLICATE_EVENT_ID_DROPPED', shouldRefetchSnapshot: false, state };
  }
  if (state.appliedVersion === null || state.requiresSnapshotRefetch) {
    // Giữ revision hợp lệ cao nhất từng thấy trong lúc chờ refetch để snapshot cũ hơn không thể xóa cờ gap sớm.
    return {
      outcome: 'SNAPSHOT_REFETCH_PENDING_DROPPED',
      shouldRefetchSnapshot: true,
      state: {
        ...state,
        highestObservedRevision: maxObservedRevision(state.highestObservedRevision, frame.revision),
        requiresSnapshotRefetch: true,
      },
    };
  }
  if (frame.revision <= state.appliedVersion) {
    return { outcome: 'STALE_REVISION_DROPPED', shouldRefetchSnapshot: false, state };
  }
  if (frame.revision > state.appliedVersion + 1) {
    return {
      outcome: 'GAP_DETECTED_REFETCH_SNAPSHOT',
      shouldRefetchSnapshot: true,
      state: {
        ...state,
        highestObservedRevision: maxObservedRevision(state.highestObservedRevision, frame.revision),
        requiresSnapshotRefetch: true,
      },
    };
  }
  if (frame.data.from !== state.connectivity) {
    return {
      outcome: 'INCONSISTENT_PRIOR_STATE_REFETCH_SNAPSHOT',
      shouldRefetchSnapshot: true,
      state: {
        ...state,
        highestObservedRevision: maxObservedRevision(state.highestObservedRevision, frame.revision),
        requiresSnapshotRefetch: true,
      },
    };
  }

  const nextSeen = [...state.seenEventIds, frame.eventId].slice(-MAX_SEEN_PRESENCE_EVENT_IDS);
  return {
    outcome: 'TRANSITION_APPLIED',
    shouldRefetchSnapshot: false,
    state: {
      ...state,
      connectivity: frame.data.to,
      lastSeen: frame.data.lastSeen,
      appliedVersion: frame.revision,
      highestObservedRevision: maxObservedRevision(state.highestObservedRevision, frame.revision),
      // Mọi V2 projection (kể cả `clockStatus: null`) đều mất hiệu lực sau transition vì transition V1 không mang đồng hồ.
      clockSnapshotInvalidated: state.hasClockProjection,
      seenEventIds: nextSeen,
      requiresSnapshotRefetch: false,
      lastTransitionReason: frame.data.reason,
      lastMaintenanceJobId: frame.data.maintenanceJobId,
    },
  };
}

/**
 * Áp dụng snapshot presence có thẩm quyền (v1 hoặc v2 mang `clockStatus`) sau khi đối chiếu ngữ cảnh gốc và `recoveryGeneration` của fetch,
 * bảo đảm phủ đủ `presenceVersion` cao nhất đã thấy trong lúc phục hồi và không nhận `snapshotTime` cũ hơn ở cùng version.
 * Input
 * Param: state — trạng thái presence hiện tại của thiết bị.
 * Param: fetchContext — ngữ cảnh `(authGeneration, workspaceId, deviceId, recoveryGeneration?)` lúc khởi tạo request fetch snapshot.
 * Param: rawSnapshotOrText — snapshot object hoặc chuỗi JSON thô từ endpoint có thẩm quyền.
 * Output: `PresenceSnapshotDecision` với `outcome` và `state` mới (hoặc giữ nguyên khi fetch đã lỗi thời).
 * Errors: ném `WorkspaceApiError('VALIDATION_ERROR' | 'PROTOCOL_ERROR')` nếu ngữ cảnh không hợp lệ hoặc payload snapshot vi phạm hợp đồng v1/v2.
 */
export function applyDevicePresenceSnapshot(
  state: DevicePresenceClientState,
  fetchContext: DevicePresenceSnapshotFetchContext,
  rawSnapshotOrText: unknown,
  receivedMonotonicMs = getMonotonicNowMs(),
): PresenceSnapshotDecision {
  assertValidPresenceContextKey(fetchContext);
  if (fetchContext.recoveryGeneration !== undefined && !isNonNegativeInt(fetchContext.recoveryGeneration)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422);
  }
  const fetchRecoveryGeneration = fetchContext.recoveryGeneration ?? 0;
  if (
    fetchContext.authGeneration !== state.contextKey.authGeneration
    || fetchContext.workspaceId !== state.contextKey.workspaceId
    || fetchContext.deviceId !== state.contextKey.deviceId
    || fetchRecoveryGeneration !== state.recoveryGeneration
  ) {
    return { outcome: 'STALE_CONTEXT_FETCH_IGNORED', state };
  }

  let snapshot: DevicePresenceSnapshotDto | ClockBearingDevicePresenceSnapshotDto;
  if (typeof rawSnapshotOrText === 'string') {
    snapshot = parseDevicePresenceSnapshotJsonText(rawSnapshotOrText);
  } else if (isJsonRecord(rawSnapshotOrText) && isClockBearingSnapshotRecord(rawSnapshotOrText)) {
    snapshot = parseClockBearingDevicePresenceSnapshot(rawSnapshotOrText);
  } else {
    snapshot = parseDevicePresenceSnapshot(rawSnapshotOrText);
  }

  if (snapshot.workspaceId !== state.contextKey.workspaceId || snapshot.deviceId !== state.contextKey.deviceId) {
    return { outcome: 'FOREIGN_SNAPSHOT_REJECTED', state };
  }
  // Snapshot phải phủ cả `appliedVersion` lẫn `highestObservedRevision` từng thấy khi gap/recovery, tránh xóa cờ refetch sớm.
  const minRequiredVersion = Math.max(state.appliedVersion ?? 0, state.highestObservedRevision ?? 0);
  if (
    (state.appliedVersion !== null || state.highestObservedRevision !== null)
    && snapshot.presenceVersion < minRequiredVersion
  ) {
    return { outcome: 'STALE_SNAPSHOT_IGNORED', state };
  }
  // Khi bằng `presenceVersion` (ví dụ cập nhật chỉ đổi `clockStatus`), loại snapshot có `snapshotTime` cũ hơn để không ghi đè bằng chứng mới.
  if (
    state.appliedVersion !== null
    && snapshot.presenceVersion === state.appliedVersion
    && state.snapshotTime !== null
    && compareStrictUtcTimestamps(snapshot.snapshotTime, state.snapshotTime) < 0
  ) {
    return { outcome: 'STALE_SNAPSHOT_IGNORED', state };
  }

  const hasClockProjection = 'clockStatus' in snapshot;
  return {
    outcome: 'SNAPSHOT_APPLIED',
    state: {
      ...state,
      lifecycle: snapshot.lifecycle,
      connectivity: snapshot.connectivity,
      lastSeen: snapshot.lastSeen,
      appliedVersion: snapshot.presenceVersion,
      highestObservedRevision: maxObservedRevision(state.highestObservedRevision, snapshot.presenceVersion),
      snapshotTime: snapshot.snapshotTime,
      snapshotReceivedMonotonicMs: receivedMonotonicMs,
      hasClockProjection,
      clockStatus: 'clockStatus' in snapshot ? snapshot.clockStatus : null,
      clockSnapshotInvalidated: false,
      requiresSnapshotRefetch: false,
    },
  };
}
