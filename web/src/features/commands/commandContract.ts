import {
  assertAllowedKeys,
  countCodePoints,
  isContractUuid,
  isJsonRecord,
  isPositiveInt,
  isUtcTimestamp,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import type { StreamOutputDto } from '../templates/templateContract.ts';
import type {
  DeviceDetailDto,
  DeviceDto,
  DevicePresenceClientState,
} from '../devices/deviceContract.ts';
import {
  estimatePresenceServerNowMs,
  getMonotonicNowMs,
} from '../devices/deviceContract.ts';

export type CommandSource = 'MANUAL' | 'INTEGRATION' | 'AUTOMATION';
export type CommandState =
  | 'ADMITTED'
  | 'DISPATCHING'
  | 'DISPATCHED'
  | 'ACCEPTED'
  | 'FAILED'
  | 'EXPIRED_BEFORE_DISPATCH'
  | 'CANCELLED'
  | 'SUCCEEDED'
  | 'TIMED_OUT';
export type CommandOutcome = 'PENDING' | 'SUCCEEDED' | 'FAILED' | 'UNKNOWN';
export type CommandResolutionStatus =
  | 'UNRESOLVED'
  | 'ACKNOWLEDGED_UNKNOWN'
  | 'DEVICE_CONFIRMED_LATE';
export type FailedResultCode =
  | 'EXPIRED'
  | 'CLOCK_UNSYNCED'
  | 'CAPABILITY_INVALID'
  | 'DEVICE_MAINTENANCE'
  | 'APPLY_FAILED'
  | 'READBACK_FAILED'
  | 'READBACK_MISMATCH';

export type WritableCommandValue = number | boolean | string;
export type ReportedReadbackMap = Record<string, WritableCommandValue>;

export interface ManualObservationDto {
  source: 'MANUAL_OBSERVATION';
  value: WritableCommandValue;
  actorId: string;
  recordedAt: string;
}

export interface LateEvidenceDto {
  id: string;
  source: 'DEVICE_RESULT';
  receivedAt: string;
  bodyHash: string;
  state: 'SUCCEEDED' | 'FAILED';
  resultCode: string;
  reported: ReportedReadbackMap | null;
  appliedAt: string | null;
}

export interface CommandDto {
  id: string;
  workspaceId: string;
  deviceId: string;
  actuatorKey: string;
  type: 'SET_VALUE';
  source: CommandSource;
  state: CommandState;
  outcome: CommandOutcome;
  requestedValue: WritableCommandValue;
  reported: ReportedReadbackMap | null;
  issuedAt: string;
  expiresAt: string;
  revision: number;
  resultCode: string | null;
  acceptedAt: string | null;
  completedAt: string | null;
  resultReceivedAt: string | null;
  observedAt: string | null;
  provenance: 'DEVICE_RESULT' | null;
  resolutionStatus: CommandResolutionStatus;
  resolutionReason: string | null;
  resolvedBy: string | null;
  resolvedAt: string | null;
  manualObservation: ManualObservationDto | null;
  lateEvidence: LateEvidenceDto[];
}

export interface CommandRequestInput {
  type: 'SET_VALUE';
  params: {
    key: string;
    value: WritableCommandValue;
  };
}

export interface AcknowledgeUnknownInput {
  reason: string;
  observedValue?: WritableCommandValue;
}

export interface CommandUpdatedEventDto {
  eventId: string;
  type: 'command.updated';
  workspaceId: string;
  resourceId: string;
  revision: number;
  occurredAt: string;
  data: {
    deviceId: string;
  };
}

export interface DeviceControlEligibility {
  eligible: boolean;
  reasons: string[];
}

// Ngưỡng stale của `lastSeen` theo FEAT-TN-016 §8.4 (30 giây).
export const DEVICE_CONTROL_MAX_LAST_SEEN_AGE_MS = 30_000;
// TTL cố định của mỗi Command admission (10 giây) theo FEAT-TN-016/018.
export const COMMAND_TTL_MS = 10_000;
// Thời gian giữ metadata idempotency tối đa phía client (24 giờ) theo FEAT-TN-018 §8.3.
export const COMMAND_DESCRIPTOR_RETENTION_MS = 24 * 60 * 60 * 1000;

const MQTT_MILLI_UTC_PATTERN = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/;
const STRICT_UTC_Z_PATTERN = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?Z$/;
const SHA256_HEX_PATTERN = /^[0-9a-f]{64}$/;
const IDEMPOTENCY_KEY_PATTERN = /^[!-~]{16,128}$/;

const COMMAND_SOURCES = new Set<string>(['MANUAL', 'INTEGRATION', 'AUTOMATION']);
const PENDING_STATES = new Set<string>(['ADMITTED', 'DISPATCHING', 'DISPATCHED', 'ACCEPTED']);
const FAILED_STATES = new Set<string>(['FAILED', 'EXPIRED_BEFORE_DISPATCH', 'CANCELLED']);
const FAILED_RESULT_CODES = new Set<string>([
  'EXPIRED', 'CLOCK_UNSYNCED', 'CAPABILITY_INVALID', 'DEVICE_MAINTENANCE',
  'APPLY_FAILED', 'READBACK_FAILED', 'READBACK_MISMATCH',
]);
const RESOLUTION_STATUSES = new Set<string>([
  'UNRESOLVED', 'ACKNOWLEDGED_UNKNOWN', 'DEVICE_CONFIRMED_LATE',
]);

const COMMAND_DTO_KEYS = new Set<string>([
  'id', 'workspaceId', 'deviceId', 'actuatorKey', 'type', 'source', 'state', 'outcome',
  'requestedValue', 'reported', 'issuedAt', 'expiresAt', 'revision', 'resultCode',
  'acceptedAt', 'completedAt', 'resultReceivedAt', 'observedAt', 'provenance',
  'resolutionStatus', 'resolutionReason', 'resolvedBy', 'resolvedAt',
  'manualObservation', 'lateEvidence',
]);
const MANUAL_OBSERVATION_KEYS = new Set<string>(['source', 'value', 'actorId', 'recordedAt']);
const LATE_EVIDENCE_KEYS = new Set<string>([
  'id', 'source', 'receivedAt', 'bodyHash', 'state', 'resultCode', 'reported', 'appliedAt',
]);
const COMMAND_UPDATED_EVENT_KEYS = new Set<string>([
  'eventId', 'type', 'workspaceId', 'resourceId', 'revision', 'occurredAt', 'data',
]);
const COMMAND_UPDATED_DATA_KEYS = new Set<string>(['deviceId']);

/**
 * Kiểm tra giá trị có phải `WritableValue` (`number` hữu hạn, `boolean` hoặc `string`) theo `command.v1.json`.
 * Input
 * Param: value — giá trị JSON chưa tin cậy.
 * Output: true khi hợp lệ (không nhận `null`, object, array hay `NaN`/`Infinity`).
 */
function isWritableValue(value: unknown): value is WritableCommandValue {
  if (typeof value === 'boolean' || typeof value === 'string') return true;
  return typeof value === 'number' && Number.isFinite(value);
}

/**
 * Kiểm tra chuỗi timestamp UTC chuẩn Z có tối đa 9 chữ số phần thập phân.
 * Input
 * Param: value — chuỗi timestamp cần xác thực.
 * Output: true khi hợp lệ theo `UtcTimestamp`.
 */
function isStrictUtcZ(value: unknown): value is string {
  return typeof value === 'string' && STRICT_UTC_Z_PATTERN.test(value) && isUtcTimestamp(value);
}

/**
 * Kiểm tra chuỗi timestamp MQTT có chính xác 3 chữ số mili giây (`...SSS Z`) theo FEAT-TN-017 §8.4.
 * Input
 * Param: value — chuỗi `appliedAt` từ bằng chứng thiết bị.
 * Output: true khi khớp `MqttTimestamp`.
 */
function isMqttMilliUtc(value: unknown): value is string {
  return typeof value === 'string' && MQTT_MILLI_UTC_PATTERN.test(value) && isUtcTimestamp(value);
}

/**
 * Parse đối tượng `reported` một khóa (key là tên actuator) của bằng chứng thiết bị.
 * Input
 * Param: raw — object JSON `reported` hoặc `null`.
 * Param: expectedActuatorKey — tên actuator của command (tùy chọn, dùng để chặn map sai actuator).
 * Output: `ReportedReadbackMap` sạch gồm đúng 1 key.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu rỗng, >1 key, sai key hoặc value không phải scalar hợp lệ.
 */
function parseReportedMap(raw: unknown, expectedActuatorKey?: string): ReportedReadbackMap {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const keys = Object.keys(raw);
  if (keys.length !== 1 || keys[0].length < 1) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const key = keys[0];
  if (expectedActuatorKey !== undefined && key !== expectedActuatorKey) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const value = raw[key];
  if (!isWritableValue(value)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return { [key]: value };
}

/**
 * Parse đối tượng `ManualObservation` tách riêng khỏi bằng chứng thiết bị (`DEVICE_RESULT`).
 * Input
 * Param: raw — object JSON `manualObservation`.
 * Output: `ManualObservationDto` hợp lệ.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai `source`, `actorId` hoặc `recordedAt`.
 */
function parseManualObservation(raw: unknown): ManualObservationDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, MANUAL_OBSERVATION_KEYS);
  if (
    raw.source !== 'MANUAL_OBSERVATION'
    || !isWritableValue(raw.value)
    || !isContractUuid(raw.actorId)
    || !isStrictUtcZ(raw.recordedAt)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    source: 'MANUAL_OBSERVATION',
    value: raw.value,
    actorId: raw.actorId,
    recordedAt: raw.recordedAt,
  };
}

/**
 * Parse một phần tử `LateEvidence` đến sau khi lệnh đã `TIMED_OUT`/`UNKNOWN`.
 * Bảo đảm `SUCCEEDED` bắt buộc có `reported` + `appliedAt` (3 chữ số mili giây), còn `FAILED` cho phép nullable.
 * Input
 * Param: raw — phần tử trong mảng `lateEvidence`.
 * Param: expectedActuatorKey — tên actuator của command cha.
 * Output: `LateEvidenceDto` đã kiểm định đầy đủ provenance và hash.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai schema hoặc `appliedAt` thiếu mili giây.
 */
function parseLateEvidence(raw: unknown, expectedActuatorKey: string): LateEvidenceDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, LATE_EVIDENCE_KEYS);
  if (
    !isContractUuid(raw.id)
    || raw.source !== 'DEVICE_RESULT'
    || !isStrictUtcZ(raw.receivedAt)
    || typeof raw.bodyHash !== 'string' || !SHA256_HEX_PATTERN.test(raw.bodyHash)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  if (raw.state === 'SUCCEEDED') {
    if (
      raw.resultCode !== 'APPLIED'
      || raw.reported === null
      || !isMqttMilliUtc(raw.appliedAt)
    ) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    return {
      id: raw.id,
      source: 'DEVICE_RESULT',
      receivedAt: raw.receivedAt,
      bodyHash: raw.bodyHash,
      state: 'SUCCEEDED',
      resultCode: 'APPLIED',
      reported: parseReportedMap(raw.reported, expectedActuatorKey),
      appliedAt: raw.appliedAt,
    };
  }

  if (raw.state === 'FAILED') {
    if (
      typeof raw.resultCode !== 'string' || !FAILED_RESULT_CODES.has(raw.resultCode)
      || !(raw.appliedAt === null || isMqttMilliUtc(raw.appliedAt))
    ) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    const reported = raw.reported === null ? null : parseReportedMap(raw.reported, expectedActuatorKey);
    return {
      id: raw.id,
      source: 'DEVICE_RESULT',
      receivedAt: raw.receivedAt,
      bodyHash: raw.bodyHash,
      state: 'FAILED',
      resultCode: raw.resultCode,
      reported,
      appliedAt: raw.appliedAt,
    };
  }

  throw new WorkspaceApiError('PROTOCOL_ERROR');
}

/**
 * Parse và xác thực nghiêm ngặt toàn bộ bất biến của `CommandDTO` theo `command.v1.json` (`0.1.2`).
 * Chặn mọi trạng thái pha trộn vô lý (như `PENDING` kèm `reported`, `TIMED_OUT` bị đổi `outcome` thành `SUCCEEDED`,
 * hoặc có `observedAt`/`provenance` khi `reported` đang `null`).
 * Input
 * Param: raw — object JSON `CommandDTO` từ POST 202, GET `/commands/{id}`, GET lookup hoặc POST acknowledge-unknown.
 * Output: `CommandDto` chuẩn hóa và an toàn.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu bất kỳ bất biến nào của schema 0.1.2 bị vi phạm.
 */
export function parseCommandDto(raw: unknown): CommandDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, COMMAND_DTO_KEYS);
  if (
    !isContractUuid(raw.id)
    || !isContractUuid(raw.workspaceId)
    || !isContractUuid(raw.deviceId)
    || typeof raw.actuatorKey !== 'string' || raw.actuatorKey.length < 1
    || raw.type !== 'SET_VALUE'
    || typeof raw.source !== 'string' || !COMMAND_SOURCES.has(raw.source)
    || typeof raw.state !== 'string'
    || typeof raw.outcome !== 'string'
    || !isWritableValue(raw.requestedValue)
    || !isStrictUtcZ(raw.issuedAt)
    || !isStrictUtcZ(raw.expiresAt)
    || !isPositiveInt(raw.revision)
    || !(raw.resultCode === null || (typeof raw.resultCode === 'string' && raw.resultCode.length >= 1))
    || !(raw.acceptedAt === null || isStrictUtcZ(raw.acceptedAt))
    || !(raw.completedAt === null || isStrictUtcZ(raw.completedAt))
    || !(raw.resultReceivedAt === null || isStrictUtcZ(raw.resultReceivedAt))
    || !(raw.observedAt === null || isStrictUtcZ(raw.observedAt))
    || !(raw.provenance === null || raw.provenance === 'DEVICE_RESULT')
    || typeof raw.resolutionStatus !== 'string' || !RESOLUTION_STATUSES.has(raw.resolutionStatus)
    || !(raw.resolutionReason === null || (typeof raw.resolutionReason === 'string' && countCodePoints(raw.resolutionReason) >= 1 && countCodePoints(raw.resolutionReason) <= 1000))
    || !(raw.resolvedBy === null || isContractUuid(raw.resolvedBy))
    || !(raw.resolvedAt === null || isStrictUtcZ(raw.resolvedAt))
    || !Array.isArray(raw.lateEvidence)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  const actuatorKey = raw.actuatorKey;
  const reported = raw.reported === null ? null : parseReportedMap(raw.reported, actuatorKey);
  const manualObservation = raw.manualObservation === null ? null : parseManualObservation(raw.manualObservation);
  const lateEvidence = raw.lateEvidence.map((item) => parseLateEvidence(item, actuatorKey));

  // Kiểm tra bất biến giữa state, outcome và completedAt.
  if (PENDING_STATES.has(raw.state)) {
    if (raw.outcome !== 'PENDING' || raw.completedAt !== null) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
  } else if (raw.state === 'SUCCEEDED') {
    if (
      raw.outcome !== 'SUCCEEDED'
      || raw.completedAt === null
      || reported === null
      || raw.observedAt === null
      || raw.provenance !== 'DEVICE_RESULT'
      || raw.resultReceivedAt === null
      || raw.resultCode !== 'APPLIED'
    ) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
  } else if (FAILED_STATES.has(raw.state)) {
    if (raw.outcome !== 'FAILED' || raw.completedAt === null) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
  } else if (raw.state === 'TIMED_OUT') {
    if (raw.outcome !== 'UNKNOWN' || raw.completedAt === null) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
  } else {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  // Các trạng thái chưa có hoặc không được phép gắn read-back phải giữ null đồng bộ.
  if (raw.state !== 'SUCCEEDED' && raw.state !== 'FAILED') {
    if (reported !== null || raw.observedAt !== null || raw.provenance !== null) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
  }

  // Bất biến read-back: không có `reported` thì `observedAt` và `provenance` phải null.
  if (reported === null) {
    if (raw.observedAt !== null || raw.provenance !== null) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
  } else if (raw.provenance !== 'DEVICE_RESULT' || raw.resultReceivedAt === null) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  // Bất biến đối soát UNKNOWN và bằng chứng muộn.
  if (raw.resolutionStatus === 'DEVICE_CONFIRMED_LATE') {
    if (raw.state !== 'TIMED_OUT' || lateEvidence.length < 1) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
  } else if (lateEvidence.length > 0) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  if (raw.resolutionStatus === 'UNRESOLVED') {
    if (
      raw.resolutionReason !== null
      || raw.resolvedBy !== null
      || raw.resolvedAt !== null
      || manualObservation !== null
    ) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
  } else if (raw.resolutionStatus === 'ACKNOWLEDGED_UNKNOWN') {
    if (
      raw.state !== 'TIMED_OUT'
      || raw.resolutionReason === null
      || raw.resolvedBy === null
      || raw.resolvedAt === null
    ) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
  }

  return {
    id: raw.id,
    workspaceId: raw.workspaceId,
    deviceId: raw.deviceId,
    actuatorKey,
    type: 'SET_VALUE',
    source: raw.source as CommandSource,
    state: raw.state as CommandState,
    outcome: raw.outcome as CommandOutcome,
    requestedValue: raw.requestedValue,
    reported,
    issuedAt: raw.issuedAt,
    expiresAt: raw.expiresAt,
    revision: raw.revision,
    resultCode: raw.resultCode,
    acceptedAt: raw.acceptedAt,
    completedAt: raw.completedAt,
    resultReceivedAt: raw.resultReceivedAt,
    observedAt: raw.observedAt,
    provenance: raw.provenance,
    resolutionStatus: raw.resolutionStatus as CommandResolutionStatus,
    resolutionReason: raw.resolutionReason,
    resolvedBy: raw.resolvedBy,
    resolvedAt: raw.resolvedAt,
    manualObservation,
    lateEvidence,
  };
}

/**
 * Giải mã chuỗi JSON thô của `CommandDTO`.
 * Input
 * Param: rawText — chuỗi JSON UTF-8 từ API lệnh.
 * Output: `CommandDto` đã xác thực schema 0.1.2.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu JSON lỗi hoặc sai contract.
 */
export function parseCommandDtoJsonText(rawText: string): CommandDto {
  let parsed: unknown;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return parseCommandDto(parsed);
}

/**
 * Kiểm tra stream đã pin có thể nhận lệnh `SET_VALUE` hay không và xác thực giá trị nhập vào.
 * Chặn stream chỉ đọc (`READ`), kiểu `STRING`, giá trị `null`, `NaN`/`Infinity`, số ngoài min/max hoặc enum ngoài danh sách.
 * Input
 * Param: stream — định nghĩa datastream từ `templateSnapshot.streams` của thiết bị.
 * Param: rawValue — giá trị người dùng muốn gửi.
 * Output: `CommandRequestInput` chuẩn `{ type: 'SET_VALUE', params: { key, value } }`.
 * Errors: ném `WorkspaceApiError('COMMAND_INVALID', 422)` kèm JSON Pointer `/params/value` hoặc `/params/key`.
 */
export function buildCommandRequestPayload(
  stream: StreamOutputDto,
  rawValue: unknown,
): CommandRequestInput {
  if (stream.direction !== 'WRITE' && stream.direction !== 'READ_WRITE') {
    throw new WorkspaceApiError('COMMAND_INVALID', 422, [{ path: '/params/key', code: 'READ_ONLY' }]);
  }
  if (rawValue === null || rawValue === undefined) {
    throw new WorkspaceApiError('COMMAND_INVALID', 422, [{ path: '/params/value', code: 'REQUIRED' }]);
  }

  if (stream.type === 'BOOLEAN') {
    if (typeof rawValue !== 'boolean') {
      throw new WorkspaceApiError('COMMAND_INVALID', 422, [{ path: '/params/value', code: 'TYPE' }]);
    }
    return { type: 'SET_VALUE', params: { key: stream.key, value: rawValue } };
  }

  if (stream.type === 'NUMBER') {
    if (typeof rawValue !== 'number' || !Number.isFinite(rawValue)) {
      throw new WorkspaceApiError('COMMAND_INVALID', 422, [{ path: '/params/value', code: 'TYPE' }]);
    }
    if (stream.min !== undefined && rawValue < stream.min) {
      throw new WorkspaceApiError('COMMAND_INVALID', 422, [{ path: '/params/value', code: 'RANGE' }]);
    }
    if (stream.max !== undefined && rawValue > stream.max) {
      throw new WorkspaceApiError('COMMAND_INVALID', 422, [{ path: '/params/value', code: 'RANGE' }]);
    }
    return { type: 'SET_VALUE', params: { key: stream.key, value: rawValue } };
  }

  if (stream.type === 'ENUM') {
    if (typeof rawValue !== 'string') {
      throw new WorkspaceApiError('COMMAND_INVALID', 422, [{ path: '/params/value', code: 'TYPE' }]);
    }
    if (!stream.enumValues || !stream.enumValues.includes(rawValue)) {
      throw new WorkspaceApiError('COMMAND_INVALID', 422, [{ path: '/params/value', code: 'ENUM' }]);
    }
    return { type: 'SET_VALUE', params: { key: stream.key, value: rawValue } };
  }

  throw new WorkspaceApiError('COMMAND_INVALID', 422, [{ path: '/params/key', code: 'UNSUPPORTED_TYPE' }]);
}

/**
 * Chuẩn hóa và kiểm tra payload `POST /api/v1/commands/{id}/acknowledge-unknown`.
 * `reason` dùng NFC + trim (1–1000 code points); `observedValue` nếu truyền vào phải hợp kiểu/biên của actuator và không được là `null`.
 * Input
 * Param: rawReason — lý do đối soát của người dùng.
 * Param: observedValue — giá trị quan sát thủ công (bỏ qua nếu `undefined`).
 * Param: stream — định nghĩa stream của actuator (tùy chọn để kiểm tra chặt biên `observedValue`).
 * Output: `AcknowledgeUnknownInput` sạch, không chứa `source` hay `outcome` từ client.
 * Errors: ném `WorkspaceApiError('VALIDATION_ERROR', 422)` khi `reason` rỗng/quá dài hoặc `observedValue` không hợp lệ.
 */
export function buildAcknowledgeUnknownPayload(
  rawReason: string,
  observedValue?: unknown,
  stream?: StreamOutputDto,
): AcknowledgeUnknownInput {
  const reason = rawReason.normalize('NFC').trim();
  const len = countCodePoints(reason);
  if (len < 1 || len > 1000) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/reason', code: 'LENGTH' }]);
  }

  if (observedValue === undefined) {
    return { reason };
  }
  if (observedValue === null || !isWritableValue(observedValue)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/observedValue', code: 'TYPE' }]);
  }
  if (stream) {
    // Tái sử dụng rule kiểm tra kiểu và miền của actuator (chỉ bỏ qua kiểm tra direction nếu cần).
    if (stream.type === 'BOOLEAN' && typeof observedValue !== 'boolean') {
      throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/observedValue', code: 'TYPE' }]);
    }
    if (stream.type === 'NUMBER') {
      if (typeof observedValue !== 'number' || !Number.isFinite(observedValue)) {
        throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/observedValue', code: 'TYPE' }]);
      }
      if ((stream.min !== undefined && observedValue < stream.min)
        || (stream.max !== undefined && observedValue > stream.max)) {
        throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/observedValue', code: 'RANGE' }]);
      }
    }
    if (stream.type === 'ENUM') {
      if (typeof observedValue !== 'string' || !stream.enumValues?.includes(observedValue)) {
        throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/observedValue', code: 'ENUM' }]);
      }
    }
  }
  return { reason, observedValue };
}

/**
 * Parse frame WebSocket `command.updated` chỉ chứa metadata điều phối (`deviceId`).
 * Từ chối mọi frame chèn `reported`, đổi `type` sang `command.completed` hoặc thừa field.
 * Input
 * Param: raw — object JSON frame WS chưa tin cậy.
 * Output: `CommandUpdatedEventDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai cấu trúc `CommandUpdatedEvent` 0.1.2.
 */
export function parseCommandUpdatedEvent(raw: unknown): CommandUpdatedEventDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, COMMAND_UPDATED_EVENT_KEYS);
  if (
    !isContractUuid(raw.eventId)
    || raw.type !== 'command.updated'
    || !isContractUuid(raw.workspaceId)
    || !isContractUuid(raw.resourceId)
    || !isPositiveInt(raw.revision)
    || !isStrictUtcZ(raw.occurredAt)
    || !isJsonRecord(raw.data)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw.data, COMMAND_UPDATED_DATA_KEYS);
  if (!isContractUuid(raw.data.deviceId)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    eventId: raw.eventId,
    type: 'command.updated',
    workspaceId: raw.workspaceId,
    resourceId: raw.resourceId,
    revision: raw.revision,
    occurredAt: raw.occurredAt,
    data: {
      deviceId: raw.data.deviceId,
    },
  };
}

/**
 * Áp dụng nguyên tắc revision đơn điệu tăng cho `CommandDto`: không bao giờ để HTTP admission snapshot cũ
 * (ví dụ revision 1) ghi đè trạng thái terminal/realtime mới hơn (ví dụ revision 4).
 * Input
 * Param: current — bản ghi `CommandDto` hiện giữ trên client (hoặc null).
 * Param: incoming — bản ghi `CommandDto` mới nhận từ HTTP hoặc lookup.
 * Output: `CommandDto` giữ revision lớn hơn (hoặc `incoming` nếu bằng/mới hơn).
 */
export function mergeCommandRevision(current: CommandDto | null, incoming: CommandDto): CommandDto {
  if (!current || current.id !== incoming.id) {
    return incoming;
  }
  return incoming.revision >= current.revision ? incoming : current;
}

/**
 * Đánh giá frame invalidation `command.updated` theo generation, workspace hiện hành và revision đang giữ.
 * Input
 * Param: event — frame `CommandUpdatedEventDto` đã xác thực.
 * Param: expectedWorkspaceId — workspace đang mở hiện tại.
 * Param: sameGeneration — true nếu frame thuộc cùng `contextGeneration` hiện hành.
 * Param: currentRevision — revision đang hiển thị của command (0 nếu chưa có trên client).
 * Output: `'SCOPED_GET'` khi cần refetch `GET /commands/{id}`, ngược lại `'IGNORE'`.
 */
export function evaluateCommandInvalidation(
  event: CommandUpdatedEventDto,
  expectedWorkspaceId: string,
  sameGeneration: boolean,
  currentRevision: number,
): 'SCOPED_GET' | 'IGNORE' {
  if (!sameGeneration || event.workspaceId !== expectedWorkspaceId) {
    return 'IGNORE';
  }
  return event.revision > currentRevision ? 'SCOPED_GET' : 'IGNORE';
}

/**
 * Kiểm tra điều kiện UI cho phép mở thao tác gửi lệnh trên thiết bị theo FEAT-TN-016 §8.4:
 * `lifecycle === 'ACTIVE'`, `connectivity === 'ONLINE'`, `lastSeen <= 30s`, `maintenance === 'NONE'` và `clockStatus === 'SYNCED'`.
 * Input
 * Param: device — bản ghi thiết bị hiện tại (hoặc null khi chưa tải).
 * Param: clockStatus — trạng thái đồng hồ từ presence snapshot (`null`/`undefined` coi là `UNKNOWN`).
 * Param: nowMs — mốc thời gian UTC kiểm tra độ tươi `lastSeen` (mặc định `Date.now()`).
 * Output: `DeviceControlEligibility` kèm danh sách lý do chặn rõ ràng bằng tiếng Việt.
 */
export function evaluateDeviceControlEligibility(
  device: Pick<DeviceDto, 'lifecycle' | 'connectivity' | 'lastSeen' | 'maintenance'> | null,
  clockStatus: string | null | undefined,
  nowMs = Date.now(),
): DeviceControlEligibility {
  if (!device) {
    return { eligible: false, reasons: ['Chưa tải thông tin thiết bị.'] };
  }
  const reasons: string[] = [];
  if (device.lifecycle !== 'ACTIVE') {
    reasons.push(`Vòng đời thiết bị đang là ${device.lifecycle} (yêu cầu ACTIVE).`);
  }
  if (device.maintenance !== 'NONE') {
    reasons.push(`Thiết bị đang bảo trì (${device.maintenance}).`);
  }
  if (device.connectivity !== 'ONLINE') {
    reasons.push(`Trạng thái kết nối là ${device.connectivity} (yêu cầu ONLINE).`);
  } else {
    const parsedLastSeen = device.lastSeen ? Date.parse(device.lastSeen) : Number.NaN;
    const ageMs = Number.isFinite(parsedLastSeen) ? nowMs - parsedLastSeen : Number.NaN;
    if (!Number.isFinite(ageMs) || ageMs < 0 || ageMs > DEVICE_CONTROL_MAX_LAST_SEEN_AGE_MS) {
      reasons.push('Tín hiệu lastSeen không nằm trong cửa sổ tươi 0–30 giây (stale hoặc lệch mốc).');
    }
  }
  if (clockStatus !== 'SYNCED') {
    reasons.push(`Đồng hồ thiết bị chưa xác nhận đồng bộ (${clockStatus ?? 'UNKNOWN'}).`);
  }
  return { eligible: reasons.length === 0, reasons };
}

export interface AuthoritativeCommandReadinessInput {
  device: Pick<DeviceDetailDto, 'lifecycle' | 'connectivity' | 'lastSeen' | 'maintenance' | 'credentialStatus'> | null;
  presenceState: DevicePresenceClientState | null;
  realtimeSyncReady: boolean;
  hasControlAccess?: boolean;
  hasWritableTarget?: boolean;
  monotonicNowMs?: number;
}

/**
 * Đánh giá quyền sẵn sàng điều khiển theo đúng quyết định 589:
 * kết hợp `DeviceDetailDto`, `DevicePresenceClientState` đã gắn fence (v2 có `clockStatus === 'SYNCED'`,
 * `v1` chỉ hiển thị, xóa sẵn sàng sau transition/gap/reconnect/lỗi), đồng bộ WS hậu ACK,
 * quyền truy cập/stream ghi được, và độ tươi `lastSeen` 0..30s tính theo `snapshotTime + monotonic elapsed`.
 * Input
 * Param: input — tập trạng thái thiết bị, presence state, cờ WS hậu ACK và quyền ghi.
 * Output: `DeviceControlEligibility` kèm mọi lý do chặn rõ ràng.
 */
export function evaluateAuthoritativeCommandReadiness(
  input: AuthoritativeCommandReadinessInput,
): DeviceControlEligibility {
  const {
    device,
    presenceState,
    realtimeSyncReady,
    hasControlAccess = true,
    hasWritableTarget = true,
    monotonicNowMs = getMonotonicNowMs(),
  } = input;

  const reasons: string[] = [];
  if (!hasControlAccess) {
    reasons.push('Vai trò/quyền hiện tại không được phép gửi lệnh điều khiển.');
  }
  if (!hasWritableTarget) {
    reasons.push('Thiết bị/widget chưa gắn actuator ghi được (WRITE hoặc READ_WRITE).');
  }
  if (!realtimeSyncReady) {
    reasons.push('Kênh đồng bộ WS hậu subscribe.ack chưa hoàn tất.');
  }
  if (!device) {
    reasons.push('Chưa tải thông tin chi tiết thiết bị.');
    return { eligible: false, reasons };
  }
  if (device.lifecycle !== 'ACTIVE') {
    reasons.push(`Vòng đời thiết bị đang là ${device.lifecycle} (yêu cầu ACTIVE).`);
  }
  if (device.maintenance !== 'NONE') {
    reasons.push(`Thiết bị đang bảo trì (${device.maintenance}).`);
  }
  if (device.credentialStatus !== 'ACTIVE') {
    reasons.push(`Chứng thực thiết bị đang là ${device.credentialStatus} (yêu cầu ACTIVE).`);
  }

  if (!presenceState) {
    reasons.push('Chưa có trạng thái presence theo ngữ cảnh hiện tại.');
    return { eligible: false, reasons };
  }
  if (presenceState.requiresSnapshotRefetch) {
    reasons.push('Đang chờ đồng bộ snapshot /devices/{id}/presence mới nhất sau kết nối lại hoặc chuyển trạng thái.');
  }
  if (presenceState.clockSnapshotInvalidated) {
    reasons.push('Bằng chứng clockStatus cũ đã mất hiệu lực sau chuyển trạng thái WS v1; cần refetch snapshot v2.');
  }
  if (!presenceState.hasClockProjection) {
    reasons.push('Snapshot presence hiện tại là v1 chỉ-hiển-thị (thiếu bằng chứng clockStatus v2).');
  } else if (presenceState.clockStatus !== 'SYNCED') {
    reasons.push(`Đồng hồ thiết bị chưa đạt trạng thái SYNCED (${presenceState.clockStatus ?? 'UNKNOWN'}).`);
  }

  if (presenceState.lifecycle !== null && presenceState.lifecycle !== 'ACTIVE') {
    reasons.push(`Vòng đời trong snapshot presence là ${presenceState.lifecycle} (yêu cầu ACTIVE).`);
  }
  const effectiveConnectivity = presenceState.appliedVersion !== null ? presenceState.connectivity : device.connectivity;
  if (effectiveConnectivity !== 'ONLINE') {
    reasons.push(`Trạng thái kết nối là ${effectiveConnectivity} (yêu cầu ONLINE).`);
  } else {
    const serverNowMs = estimatePresenceServerNowMs(presenceState, monotonicNowMs);
    const effectiveLastSeen = presenceState.lastSeen ?? device.lastSeen;
    const lastSeenMs = effectiveLastSeen ? Date.parse(effectiveLastSeen) : Number.NaN;
    const ageMs = serverNowMs !== null && Number.isFinite(lastSeenMs) ? serverNowMs - lastSeenMs : Number.NaN;
    if (!Number.isFinite(ageMs) || ageMs < 0 || ageMs > DEVICE_CONTROL_MAX_LAST_SEEN_AGE_MS) {
      reasons.push('Tín hiệu lastSeen vượt ngoài cửa sổ tươi 0–30 giây theo snapshotTime + đồng hồ monotonic.');
    }
  }

  return { eligible: reasons.length === 0, reasons };
}

/**
 * Tạo chuỗi JSON canonical (khóa object sắp xếp tăng dần theo UTF-16 code unit) và băm SHA-256 hex
 * để gắn vào descriptor idempotency phía client theo profile JCS `013`/`018`.
 * Input
 * Param: payload — payload lệnh `CommandRequestInput` hoặc `AcknowledgeUnknownInput`.
 * Output: chuỗi SHA-256 hex 64 ký tự viết thường.
 */
export async function computeCanonicalBodyHash(payload: unknown): Promise<string> {
  const canonical = canonicalizeJson(payload);
  const bytes = new TextEncoder().encode(canonical);
  const digest = await crypto.subtle.digest('SHA-256', bytes);
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('');
}

/**
 * Chuẩn hóa đệ quy đối tượng JSON bằng cách sắp xếp key tăng dần để hai object cùng nội dung cho cùng chuỗi.
 * Input
 * Param: value — giá trị JSON đã kiểm hợp lệ.
 * Output: chuỗi JSON canonical không khoảng trắng dư.
 */
export function canonicalizeJson(value: unknown): string {
  if (value === null || typeof value === 'boolean' || typeof value === 'number' || typeof value === 'string') {
    return JSON.stringify(value);
  }
  if (Array.isArray(value)) {
    return `[${value.map((item) => canonicalizeJson(item)).join(',')}]`;
  }
  if (isJsonRecord(value)) {
    const keys = Object.keys(value).sort();
    const pairs = keys
      .filter((key) => value[key] !== undefined)
      .map((key) => `${JSON.stringify(key)}:${canonicalizeJson(value[key])}`);
    return `{${pairs.join(',')}}`;
  }
  throw new WorkspaceApiError('VALIDATION_ERROR', 422);
}

/**
 * Kiểm tra chuỗi `Idempotency-Key` hợp lệ theo regex `^[!-~]{16,128}$` (không khoảng trắng/Unicode).
 * Input
 * Param: key — chuỗi khóa idempotency.
 * Output: true khi hợp lệ.
 */
export function isValidIdempotencyKey(key: string): boolean {
  return IDEMPOTENCY_KEY_PATTERN.test(key);
}

/**
 * Diễn giải trạng thái và nguồn chứng cứ của `CommandDTO` thành nhãn trung thực theo `AT-WF-017-03`:
 * không khẳng định quạt cơ khí đang quay khi chỉ có read-back GPIO/relay (`APPLIED`).
 * Input
 * Param: command — `CommandDto` hiện hành.
 * Output: nhãn mô tả trạng thái và giới hạn bằng chứng.
 */
export function formatCommandStatusSummary(command: CommandDto): string {
  switch (command.state) {
    case 'ADMITTED':
    case 'DISPATCHING':
    case 'DISPATCHED':
      return `${command.state} (Đang chờ thiết bị xác nhận và phản hồi)`;
    case 'ACCEPTED':
      return 'ACCEPTED (Thiết bị đã tiếp nhận; chưa áp dụng xong đầu ra)';
    case 'SUCCEEDED':
      return 'Đầu ra GPIO/relay đã áp dụng (DEVICE_RESULT)';
    case 'FAILED':
      return `Thất bại (${command.resultCode ?? 'FAILED'})`;
    case 'EXPIRED_BEFORE_DISPATCH':
      return 'Hết hạn trước khi gửi tới broker — không phát lệnh MQTT';
    case 'CANCELLED':
      return `Đã hủy trước khi hoàn tất (${command.resultCode ?? 'CANCELLED'})`;
    case 'TIMED_OUT':
      if (command.resolutionStatus === 'DEVICE_CONFIRMED_LATE') {
        return 'TIMED_OUT / UNKNOWN — có bằng chứng muộn từ thiết bị (chưa tự khôi phục rule)';
      }
      if (command.resolutionStatus === 'ACKNOWLEDGED_UNKNOWN') {
        return 'TIMED_OUT / UNKNOWN — đã ghi nhận đối soát thủ công (outcome giữ UNKNOWN)';
      }
      return 'TIMED_OUT / UNKNOWN — chưa xác định kết quả vật lý; cần kiểm tra thiết bị thực tế';
  }
}
