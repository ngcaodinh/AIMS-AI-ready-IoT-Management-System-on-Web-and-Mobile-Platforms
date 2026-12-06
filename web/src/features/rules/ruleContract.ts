import {
  assertAllowedKeys,
  countCodePoints,
  isContractUuid,
  isJsonRecord,
  isNonNegativeInt,
  isPositiveInt,
  isUtcTimestamp,
  MAX_REST_BODY_BYTES,
  WorkspaceApiError,
  type ApiFieldError,
} from '../workspace/workspaceApi.ts';
import type { DeviceDetailDto } from '../devices/deviceContract.ts';
import { canonicalDecimalIdentity, type StreamOutputDto } from '../templates/templateContract.ts';

export type RuleStatus = 'DRAFT' | 'DISABLED' | 'ENABLED' | 'ERROR_DISABLED' | 'ARCHIVED';
export type RuleOperator = 'EQ' | 'NE' | 'GT' | 'GTE' | 'LT' | 'LTE';
export type RuleEqualityOperator = 'EQ' | 'NE';
export type RuleConnectivityTransition = 'ONLINE_TO_OFFLINE' | 'OFFLINE_TO_ONLINE';
export type RuleDeviceStateValue = 'ONLINE' | 'OFFLINE';
export type RuleScheduleMode = 'ONCE' | 'DAILY' | 'WEEKLY';
export type RulePriority = 'HIGH' | 'NORMAL' | 'LOW';
export type RuleOnFailure = 'STOP' | 'CONTINUE';
export type RuleScalarValue = number | boolean | string;
export type RuleDiffField = 'name' | 'trigger' | 'conditions' | 'actions' | 'policy';

export type RuleTriggerDto =
  | { type: 'MANUAL' }
  | {
      type: 'CONNECTIVITY';
      deviceId: string;
      transition: RuleConnectivityTransition;
    }
  | {
      type: 'THRESHOLD';
      deviceId: string;
      stream: string;
      operator: RuleOperator;
      value: RuleScalarValue;
      clearOperator: RuleOperator;
      clearValue: RuleScalarValue;
      holdSeconds: number;
    }
  | {
      type: 'SCHEDULE';
      mode: 'DAILY';
      timezone: string;
      localTime: string;
    }
  | {
      type: 'SCHEDULE';
      mode: 'WEEKLY';
      timezone: string;
      localTime: string;
      weekdays: number[];
    }
  | {
      type: 'SCHEDULE';
      mode: 'ONCE';
      timezone: string;
      localTime: string;
      date: string;
    };

export interface RuleValueConditionDto {
  type: 'VALUE';
  deviceId: string;
  stream: string;
  operator: RuleOperator;
  value: RuleScalarValue;
}

export interface RuleDeviceStateConditionDto {
  type: 'DEVICE_STATE';
  deviceId: string;
  operator: RuleEqualityOperator;
  value: RuleDeviceStateValue;
}

export interface RuleTimeWindowConditionDto {
  type: 'TIME_WINDOW';
  timezone: string;
  start: string;
  end: string;
  weekdays: number[];
}

export type RuleConditionLeafDto =
  | RuleValueConditionDto
  | RuleDeviceStateConditionDto
  | RuleTimeWindowConditionDto;

export interface RuleConditionGroupDto {
  op: 'AND' | 'OR';
  children: RuleConditionNodeDto[];
}

export type RuleConditionNodeDto = RuleConditionGroupDto | RuleConditionLeafDto;

export type RuleActionDto =
  | {
      id: string;
      type: 'SET_VALUE';
      deviceId: string;
      stream: string;
      value: RuleScalarValue;
    }
  | {
      id: string;
      type: 'WAIT';
      seconds: number;
    }
  | {
      id: string;
      type: 'NOTIFY';
      message: string;
    };

export interface RulePolicyDto {
  priority: RulePriority;
  cooldownSeconds: number;
  onFailure: RuleOnFailure;
  executionDeadlineSeconds: 900;
}

export interface RuleDraftContentDto {
  name: string;
  schemaVersion: 1;
  trigger: RuleTriggerDto;
  conditions: RuleConditionGroupDto;
  actions: RuleActionDto[];
  policy: RulePolicyDto;
}

export interface RuleSummaryDto {
  id: string;
  workspaceId: string;
  ownerId: string;
  name: string;
  status: RuleStatus;
  publishedVersionId: string | null;
  activeVersionId: string | null;
  nextRunAt: string | null;
  revision: number;
  draftRevision: number;
  createdAt: string;
  updatedAt: string;
}

export interface RuleDraftDto extends RuleSummaryDto, RuleDraftContentDto {}

export interface RulePageDto {
  items: RuleSummaryDto[];
  nextCursor: string | null;
}

export type RuleCreateInput = RuleDraftContentDto;

export interface RulePatchInput {
  name?: string;
  schemaVersion?: 1;
  trigger?: RuleTriggerDto;
  conditions?: RuleConditionGroupDto;
  actions?: RuleActionDto[];
  policy?: RulePolicyDto;
}

export interface PinnedRuleDeviceSource {
  device: Pick<DeviceDetailDto, 'id' | 'workspaceId' | 'lifecycle' | 'connectivity' | 'name' | 'serial'>;
  streams: readonly StreamOutputDto[];
  commands: readonly { type: string; stream: string }[];
}

// Các giới hạn FEAT-TN-023 §8.1–8.4 dùng thống nhất giữa client validator và backend Rust.
export const MAX_RULE_REVISION = 9_007_199_254_740_991;
export const MAX_RULE_NAME_CODE_POINTS = 100;
export const MAX_RULE_CONDITION_DEPTH = 2;
export const MAX_RULE_CONDITION_LEAVES = 8;
export const MAX_RULE_DEVICES = 5;
export const MAX_RULE_ACTIONS = 5;
export const MAX_RULE_NOTIFY_ACTIONS = 1;
export const MIN_RULE_WAIT_SECONDS = 5;
export const MAX_RULE_WAIT_SECONDS = 600;
export const MAX_RULE_WAIT_TOTAL_SECONDS = 600;
export const MAX_RULE_HOLD_SECONDS = 300;
export const MIN_RULE_COOLDOWN_SECONDS = 10;
export const MAX_RULE_COOLDOWN_SECONDS = 3600;
export const RULE_EXECUTION_DEADLINE_SECONDS = 900;
export const MAX_RULE_NOTIFY_MESSAGE_CODE_POINTS = 500;
export const MAX_RULE_JSON_DEPTH = 32;
export const CANONICAL_RULE_DIFF_ORDER: readonly RuleDiffField[] = [
  'name',
  'trigger',
  'conditions',
  'actions',
  'policy',
];
export const RULE_NOTIFY_ALLOWED_TOKENS = ['{{rule.name}}', '{{execution.id}}'] as const;

const RULE_STATUSES = new Set<string>(['DRAFT', 'DISABLED', 'ENABLED', 'ERROR_DISABLED', 'ARCHIVED']);
const RULE_OPERATORS = new Set<string>(['EQ', 'NE', 'GT', 'GTE', 'LT', 'LTE']);
const RULE_EQ_OPERATORS = new Set<string>(['EQ', 'NE']);
const RULE_CONNECTIVITY_TRANSITIONS = new Set<string>(['ONLINE_TO_OFFLINE', 'OFFLINE_TO_ONLINE']);
const RULE_DEVICE_STATES = new Set<string>(['ONLINE', 'OFFLINE']);
const RULE_PRIORITIES = new Set<string>(['HIGH', 'NORMAL', 'LOW']);
const RULE_ON_FAILURES = new Set<string>(['STOP', 'CONTINUE']);
const STREAM_KEY_PATTERN = /^[a-z][a-z0-9_]{0,63}$/;
const HH_MM_PATTERN = /^(?:[01]\d|2[0-3]):[0-5]\d$/;
const ISO_DATE_PATTERN = /^\d{4}-\d{2}-\d{2}$/;
const STRICT_UTC_Z_PATTERN = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?Z$/;
const CONTROL_CHAR_PATTERN = /[\u0000-\u001F\u007F-\u009F]/;

const SUMMARY_KEYS = new Set<string>([
  'id',
  'workspaceId',
  'ownerId',
  'name',
  'status',
  'publishedVersionId',
  'activeVersionId',
  'nextRunAt',
  'revision',
  'draftRevision',
  'createdAt',
  'updatedAt',
]);
const DRAFT_KEYS = new Set<string>([
  ...SUMMARY_KEYS,
  'schemaVersion',
  'trigger',
  'conditions',
  'actions',
  'policy',
]);
const PAGE_KEYS = new Set<string>(['items', 'nextCursor']);
const POLICY_KEYS = new Set<string>([
  'priority',
  'cooldownSeconds',
  'onFailure',
  'executionDeadlineSeconds',
]);
const MANUAL_TRIGGER_KEYS = new Set<string>(['type']);
const CONNECTIVITY_TRIGGER_KEYS = new Set<string>(['type', 'deviceId', 'transition']);
const THRESHOLD_TRIGGER_KEYS = new Set<string>([
  'type',
  'deviceId',
  'stream',
  'operator',
  'value',
  'clearOperator',
  'clearValue',
  'holdSeconds',
]);
const SCHEDULE_DAILY_KEYS = new Set<string>(['type', 'mode', 'timezone', 'localTime']);
const SCHEDULE_WEEKLY_KEYS = new Set<string>(['type', 'mode', 'timezone', 'localTime', 'weekdays']);
const SCHEDULE_ONCE_KEYS = new Set<string>(['type', 'mode', 'timezone', 'localTime', 'date']);
const GROUP_KEYS = new Set<string>(['op', 'children']);
const VALUE_LEAF_KEYS = new Set<string>(['type', 'deviceId', 'stream', 'operator', 'value']);
const DEVICE_STATE_LEAF_KEYS = new Set<string>(['type', 'deviceId', 'operator', 'value']);
const TIME_WINDOW_LEAF_KEYS = new Set<string>(['type', 'timezone', 'start', 'end', 'weekdays']);
const SET_VALUE_ACTION_KEYS = new Set<string>(['id', 'type', 'deviceId', 'stream', 'value']);
const WAIT_ACTION_KEYS = new Set<string>(['id', 'type', 'seconds']);
const NOTIFY_ACTION_KEYS = new Set<string>(['id', 'type', 'message']);
const CREATE_KEYS = new Set<string>([
  'name',
  'schemaVersion',
  'trigger',
  'conditions',
  'actions',
  'policy',
]);

let cachedTimezones: ReadonlySet<string> | null = null;

/** Lỗi riêng khi backend trả `schemaVersion` khác 1 để UI bật chế độ chỉ đọc an toàn, không làm mất field mới. */
export class UnsupportedRuleSchemaError extends WorkspaceApiError {
  /** Khởi tạo ngoại lệ schemaVersion chưa hỗ trợ khi đọc RuleDraftDTO từ backend. */
  constructor(public readonly observedSchemaVersion: unknown) {
    super('UNSUPPORTED_RULE_SCHEMA', 200);
  }
}

/**
 * Tạo UUID v4 phía client cho từng action trong draft để giữ ổn định định danh khi đổi thứ tự.
 * Output: chuỗi UUID hợp lệ schema v1.
 */
export function createRuleActionUuid(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return crypto.randomUUID();
  }
  return '00000000-0000-4000-8000-000000000001';
}

/**
 * Tạo bản sao `RuleDraftContentDto` mặc định tối thiểu (`MANUAL` + `NOTIFY`) cho lát cắt 023-B.
 * Input
 * Param: name — tên rule khởi tạo (mặc định `'Rule mới'`).
 * Output: draft schemaVersion 1 hợp lệ cả trên UI lẫn `POST /api/v1/rules`.
 */
export function createDefaultRuleDraftContent(name = 'Rule mới'): RuleDraftContentDto {
  return {
    name,
    schemaVersion: 1,
    trigger: { type: 'MANUAL' },
    conditions: { op: 'AND', children: [] },
    actions: [
      {
        id: createRuleActionUuid(),
        type: 'NOTIFY',
        message: 'Cảnh báo từ {{rule.name}} ({{execution.id}})',
      },
    ],
    policy: {
      priority: 'NORMAL',
      cooldownSeconds: 60,
      onFailure: 'STOP',
      executionDeadlineSeconds: RULE_EXECUTION_DEADLINE_SECONDS,
    },
  };
}

/**
 * Chuẩn hóa tên rule theo `DashboardName::new` (NFC + trim, 1–100 code points, không chứa ký tự điều khiển).
 * Input
 * Param: rawName — chuỗi tên rule từ người dùng.
 * Output: tên đã chuẩn hóa hoặc `null` nếu rỗng / quá dài / chứa ký tự điều khiển.
 */
export function normalizeRuleName(rawName: string): string | null {
  if (typeof rawName !== 'string') return null;
  const normalized = rawName.normalize('NFC').trim();
  const len = countCodePoints(normalized);
  if (len < 1 || len > MAX_RULE_NAME_CODE_POINTS || CONTROL_CHAR_PATTERN.test(normalized)) {
    return null;
  }
  return normalized;
}

/**
 * Kiểm tra định dạng giờ địa phương `HH:mm` chính xác 5 ký tự (`00:00` đến `23:59`).
 * Input
 * Param: value — chuỗi giờ địa phương.
 * Output: true nếu đúng `HH:mm`.
 */
export function isValidHhMm(value: unknown): value is string {
  return typeof value === 'string' && HH_MM_PATTERN.test(value);
}

/**
 * Kiểm tra ngày `YYYY-MM-DD` hợp lệ theo lịch Gregorian (loại ngày ảo như `2026-02-30`).
 * Input
 * Param: value — chuỗi ngày lịch.
 * Output: true nếu là ngày lịch có thật.
 */
export function isValidIsoDate(value: unknown): value is string {
  if (typeof value !== 'string' || !ISO_DATE_PATTERN.test(value)) return false;
  const [yearRaw, monthRaw, dayRaw] = value.split('-');
  const year = Number.parseInt(yearRaw, 10);
  const month = Number.parseInt(monthRaw, 10);
  const day = Number.parseInt(dayRaw, 10);
  const dt = new Date(Date.UTC(year, month - 1, day));
  return (
    dt.getUTCFullYear() === year
    && dt.getUTCMonth() === month - 1
    && dt.getUTCDate() === day
  );
}

/**
 * Kiểm tra múi giờ IANA chuẩn trên runtime trình duyệt/Node (bổ sung `UTC` và loại offset `UTC+7`).
 * Input
 * Param: value — tên múi giờ IANA cần kiểm.
 * Output: true nếu nằm trong tập IANA được hỗ trợ.
 */
export function validateIanaTimezone(value: unknown): value is string {
  if (typeof value !== 'string' || value.length < 1 || value.length > 100 || /\s/.test(value)) {
    return false;
  }
  if (!cachedTimezones) {
    const zones = new Set<string>(['UTC']);
    const intl = Intl as unknown as { supportedValuesOf?: (key: string) => string[] };
    if (typeof intl.supportedValuesOf === 'function') {
      try {
        for (const zone of intl.supportedValuesOf('timeZone')) {
          zones.add(zone);
        }
      } catch {
        // Giữ fallback qua `Intl.DateTimeFormat` bên dưới nếu `supportedValuesOf` không khả dụng.
      }
    }
    cachedTimezones = zones;
  }
  if (cachedTimezones.size > 1) {
    return cachedTimezones.has(value);
  }
  try {
    new Intl.DateTimeFormat('en-US', { timeZone: value });
    return value === 'UTC' || value.includes('/');
  } catch {
    return false;
  }
}

/**
 * Kiểm tra danh sách thứ trong tuần `0..6` (Chủ nhật = 0), không rỗng và không trùng lặp.
 * Input
 * Param: weekdays — mảng chỉ số ngày trong tuần.
 * Output: true nếu có 1–7 giá trị nguyên phân biệt trong `[0, 6]`.
 */
export function isValidWeekdays(weekdays: unknown): weekdays is number[] {
  if (!Array.isArray(weekdays) || weekdays.length < 1 || weekdays.length > 7) {
    return false;
  }
  const seen = new Set<number>();
  for (const day of weekdays) {
    if (typeof day !== 'number' || !Number.isInteger(day) || day < 0 || day > 6 || seen.has(day)) {
      return false;
    }
    seen.add(day);
  }
  return true;
}

/**
 * Kiểm tra nội dung `NOTIFY.message` (1–500 code points, không toàn khoảng trắng, không NUL,
 * chỉ chấp nhận token `{{rule.name}}` và `{{execution.id}}`).
 * Input
 * Param: message — chuỗi nội dung thông báo của action NOTIFY.
 * Output: true nếu hợp lệ cả độ dài lẫn allowlist placeholder.
 */
export function validateNotifyMessage(message: unknown): message is string {
  if (typeof message !== 'string') return false;
  if (message.trim().length === 0 || countCodePoints(message) > MAX_RULE_NOTIFY_MESSAGE_CODE_POINTS || message.includes('\0')) {
    return false;
  }
  let remaining = message;
  while (true) {
    const openIdx = remaining.indexOf('{{');
    if (openIdx === -1) {
      return !remaining.includes('}}');
    }
    const prefix = remaining.slice(0, openIdx);
    if (prefix.includes('}}')) {
      return false;
    }
    const afterOpen = remaining.slice(openIdx + 2);
    const closeIdx = afterOpen.indexOf('}}');
    if (closeIdx === -1) {
      return false;
    }
    const token = afterOpen.slice(0, closeIdx);
    if (token !== 'rule.name' && token !== 'execution.id') {
      return false;
    }
    remaining = afterOpen.slice(closeIdx + 2);
  }
}

/**
 * Kiểm tra giá trị scalar v1 dùng cho trigger/condition/action (số hữu hạn, boolean hoặc string).
 * Input
 * Param: value — giá trị literal cần kiểm.
 * Output: true khi là scalar hợp lệ (số nguyên không vượt ±MAX_SAFE_INTEGER).
 */
function isValidRuleScalar(value: unknown): value is RuleScalarValue {
  if (typeof value === 'boolean' || typeof value === 'string') {
    return true;
  }
  if (typeof value === 'number') {
    if (!Number.isFinite(value)) return false;
    if (Number.isInteger(value) && Math.abs(value) > MAX_RULE_REVISION) return false;
    return true;
  }
  return false;
}

/**
 * Kiểm tra timestamp UTC có dấu `Z` chặt chẽ cho metadata rule.
 * Input
 * Param: value — giá trị thời gian cần kiểm.
 * Output: true nếu khớp RFC3339 UTC.
 */
function isStrictUtcZ(value: unknown): value is string {
  return typeof value === 'string' && STRICT_UTC_Z_PATTERN.test(value) && isUtcTimestamp(value);
}

/**
 * Phân tích header `ETag` mạnh dạng số nguyên dương có dấu nháy kép (`"7"`) thành revision aggregate.
 * Input
 * Param: rawHeader — giá trị header `ETag` nhận từ HTTP response.
 * Output: số revision hợp lệ hoặc `null` nếu weak/wildcard/dư số 0/vượt giới hạn.
 */
export function parseRuleEtagRevision(rawHeader: string | null): number | null {
  if (typeof rawHeader !== 'string') return null;
  const trimmed = rawHeader.trim();
  if (!/^"[1-9][0-9]*"$/.test(trimmed)) return null;
  const parsed = Number(trimmed.slice(1, -1));
  return isPositiveInt(parsed) && parsed <= MAX_RULE_REVISION ? parsed : null;
}

/**
 * So sánh hai giá trị số decimal canonical (khớp `DecimalLiteral::numeric_cmp` phía backend) không qua `f64`.
 * Input
 * Param: left — chuỗi số hoặc giá trị số bên trái.
 * Param: right — chuỗi số hoặc giá trị số bên phải.
 * Output: `-1`, `0`, `1` hoặc `null` nếu không phải số decimal hợp lệ.
 */
export function compareCanonicalDecimals(left: number | string, right: number | string): -1 | 0 | 1 | null {
  const leftCanon = canonicalDecimalIdentity(typeof left === 'number' ? (Object.is(left, -0) ? '0' : String(left)) : left);
  const rightCanon = canonicalDecimalIdentity(typeof right === 'number' ? (Object.is(right, -0) ? '0' : String(right)) : right);
  if (!leftCanon || !rightCanon) return null;
  if (leftCanon === rightCanon) return 0;

  /** Tách chuỗi canonical (`[-]digits[eExp]`) thành dấu, dãy chữ số nguyên và số mũ. */
  function decompose(canon: string): { negative: boolean; digits: string; exponent: number } {
    const negative = canon.startsWith('-');
    const unsigned = negative ? canon.slice(1) : canon;
    const eIdx = unsigned.indexOf('e');
    const digits = eIdx === -1 ? unsigned : unsigned.slice(0, eIdx);
    const exponent = eIdx === -1 ? 0 : Number.parseInt(unsigned.slice(eIdx + 1), 10);
    return { negative, digits, exponent };
  }

  const a = decompose(leftCanon);
  const b = decompose(rightCanon);
  if (a.digits === '0' && b.digits === '0') return 0;
  if (a.negative !== b.negative) {
    return a.negative ? -1 : 1;
  }

  // So sánh bậc độ lớn (digits.length + exponent) trước khi căn chỉnh chiều dài mantissa.
  const aMagnitude = a.digits.length + a.exponent;
  const bMagnitude = b.digits.length + b.exponent;
  let absCmp: -1 | 0 | 1 = 0;
  if (aMagnitude !== bMagnitude) {
    absCmp = aMagnitude < bMagnitude ? -1 : 1;
  } else {
    const maxLen = Math.max(a.digits.length, b.digits.length);
    const aPad = a.digits.padEnd(maxLen, '0');
    const bPad = b.digits.padEnd(maxLen, '0');
    absCmp = aPad === bPad ? 0 : aPad < bPad ? -1 : 1;
  }
  if (absCmp === 0) return 0;
  return a.negative ? (absCmp === 1 ? -1 : 1) : absCmp;
}

/**
 * So sánh đồng nhất hai literal JSON theo kiểu dữ liệu và danh tính decimal cho số.
 * Input
 * Param: left — giá trị JSON thứ nhất.
 * Param: right — giá trị JSON thứ hai.
 * Output: true nếu cùng kiểu và cùng giá trị canonical.
 */
function sameRuleLiteral(left: unknown, right: unknown): boolean {
  if (typeof left === 'number' && typeof right === 'number') {
    return compareCanonicalDecimals(left, right) === 0;
  }
  return left === right;
}

/**
 * Kiểm tra sâu hai cấu trúc JSON theo quy tắc canonical của `backend/src/http/rules.rs:canonical_equal`
 * (bỏ qua thứ tự key trong object, giữ thứ tự mảng, chuẩn hóa số theo decimal canonical).
 * Input
 * Param: left — giá trị JSON thứ nhất.
 * Param: right — giá trị JSON thứ hai.
 * Output: true nếu hai giá trị tương đương về mặt lưu trữ.
 */
export function canonicalRuleJsonEqual(left: unknown, right: unknown): boolean {
  if (typeof left === 'number' && typeof right === 'number') {
    return compareCanonicalDecimals(left, right) === 0;
  }
  if (Array.isArray(left) && Array.isArray(right)) {
    return left.length === right.length && left.every((item, idx) => canonicalRuleJsonEqual(item, right[idx]));
  }
  if (isJsonRecord(left) && isJsonRecord(right)) {
    const leftKeys = Object.keys(left);
    const rightKeys = Object.keys(right);
    if (leftKeys.length !== rightKeys.length) return false;
    return leftKeys.every(
      /** Kiểm tra từng cặp key/value của object đối chiếu. */
      (key) => Object.prototype.hasOwnProperty.call(right, key) && canonicalRuleJsonEqual(left[key], right[key]),
    );
  }
  return left === right;
}

/**
 * Kiểm tra cấu trúc `RuleSummary` (không chứa trigger/conditions/actions/policy) theo `draft.v1.json`.
 * Input
 * Param: raw — object JSON phần tử trong `GET /api/v1/rules`.
 * Output: `RuleSummaryDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu field, sai kiểu hoặc chứa key lạ.
 */
export function parseRuleSummaryDto(raw: unknown): RuleSummaryDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, SUMMARY_KEYS);
  if (
    !isContractUuid(raw.id)
    || !isContractUuid(raw.workspaceId)
    || !isContractUuid(raw.ownerId)
    || typeof raw.name !== 'string' || normalizeRuleName(raw.name) === null
    || typeof raw.status !== 'string' || !RULE_STATUSES.has(raw.status)
    || !(raw.publishedVersionId === null || isContractUuid(raw.publishedVersionId))
    || !(raw.activeVersionId === null || isContractUuid(raw.activeVersionId))
    || !(raw.nextRunAt === null || isStrictUtcZ(raw.nextRunAt))
    || !isPositiveInt(raw.revision) || raw.revision > MAX_RULE_REVISION
    || !isPositiveInt(raw.draftRevision) || raw.draftRevision > MAX_RULE_REVISION
    || !isStrictUtcZ(raw.createdAt)
    || !isStrictUtcZ(raw.updatedAt)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    id: raw.id,
    workspaceId: raw.workspaceId,
    ownerId: raw.ownerId,
    name: raw.name,
    status: raw.status as RuleStatus,
    publishedVersionId: raw.publishedVersionId,
    activeVersionId: raw.activeVersionId,
    nextRunAt: raw.nextRunAt,
    revision: raw.revision,
    draftRevision: raw.draftRevision,
    createdAt: raw.createdAt,
    updatedAt: raw.updatedAt,
  };
}

/**
 * Kiểm tra phản hồi phân trang `GET /api/v1/rules` (`items` chỉ gồm metadata an toàn, `nextCursor` string|null).
 * Input
 * Param: raw — payload JSON phản hồi từ list API.
 * Output: `RulePageDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu vượt 100 phần tử hoặc chứa nội dung draft riêng tư.
 */
export function parseRulePageDto(raw: unknown): RulePageDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, PAGE_KEYS);
  if (
    !Array.isArray(raw.items)
    || raw.items.length > 100
    || !(raw.nextCursor === null || typeof raw.nextCursor === 'string')
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    items: raw.items.map(parseRuleSummaryDto),
    nextCursor: raw.nextCursor,
  };
}

/**
 * Parse nút `trigger` từ wire DTO theo đúng bốn variant v1 (`MANUAL`, `CONNECTIVITY`, `THRESHOLD`, `SCHEDULE`).
 * Input
 * Param: raw — object JSON `trigger` chưa tin cậy.
 * Output: `RuleTriggerDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu variant không hợp lệ hoặc thừa field.
 */
export function parseRuleTrigger(raw: unknown): RuleTriggerDto {
  if (!isJsonRecord(raw) || typeof raw.type !== 'string') {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  switch (raw.type) {
    case 'MANUAL': {
      assertAllowedKeys(raw, MANUAL_TRIGGER_KEYS);
      return { type: 'MANUAL' };
    }
    case 'CONNECTIVITY': {
      assertAllowedKeys(raw, CONNECTIVITY_TRIGGER_KEYS);
      if (
        !isContractUuid(raw.deviceId)
        || typeof raw.transition !== 'string'
        || !RULE_CONNECTIVITY_TRANSITIONS.has(raw.transition)
      ) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      return {
        type: 'CONNECTIVITY',
        deviceId: raw.deviceId,
        transition: raw.transition as RuleConnectivityTransition,
      };
    }
    case 'THRESHOLD': {
      assertAllowedKeys(raw, THRESHOLD_TRIGGER_KEYS);
      if (
        !isContractUuid(raw.deviceId)
        || typeof raw.stream !== 'string' || !STREAM_KEY_PATTERN.test(raw.stream)
        || typeof raw.operator !== 'string' || !RULE_OPERATORS.has(raw.operator)
        || !isValidRuleScalar(raw.value)
        || typeof raw.clearOperator !== 'string' || !RULE_OPERATORS.has(raw.clearOperator)
        || !isValidRuleScalar(raw.clearValue)
        || !isNonNegativeInt(raw.holdSeconds) || raw.holdSeconds > MAX_RULE_HOLD_SECONDS
      ) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      return {
        type: 'THRESHOLD',
        deviceId: raw.deviceId,
        stream: raw.stream,
        operator: raw.operator as RuleOperator,
        value: raw.value,
        clearOperator: raw.clearOperator as RuleOperator,
        clearValue: raw.clearValue,
        holdSeconds: raw.holdSeconds,
      };
    }
    case 'SCHEDULE': {
      if (
        typeof raw.mode !== 'string'
        || typeof raw.timezone !== 'string' || raw.timezone.length < 1 || raw.timezone.length > 100
        || !isValidHhMm(raw.localTime)
      ) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      if (raw.mode === 'DAILY') {
        assertAllowedKeys(raw, SCHEDULE_DAILY_KEYS);
        return {
          type: 'SCHEDULE',
          mode: 'DAILY',
          timezone: raw.timezone,
          localTime: raw.localTime,
        };
      }
      if (raw.mode === 'WEEKLY') {
        assertAllowedKeys(raw, SCHEDULE_WEEKLY_KEYS);
        if (!isValidWeekdays(raw.weekdays)) {
          throw new WorkspaceApiError('PROTOCOL_ERROR');
        }
        return {
          type: 'SCHEDULE',
          mode: 'WEEKLY',
          timezone: raw.timezone,
          localTime: raw.localTime,
          weekdays: [...raw.weekdays],
        };
      }
      if (raw.mode === 'ONCE') {
        assertAllowedKeys(raw, SCHEDULE_ONCE_KEYS);
        if (!isValidIsoDate(raw.date)) {
          throw new WorkspaceApiError('PROTOCOL_ERROR');
        }
        return {
          type: 'SCHEDULE',
          mode: 'ONCE',
          timezone: raw.timezone,
          localTime: raw.localTime,
          date: raw.date,
        };
      }
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    default:
      throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
}

/**
 * Parse đệ quy nhóm điều kiện `AND`/`OR` và lá điều kiện (`VALUE`/`DEVICE_STATE`/`TIME_WINDOW`) ở tối đa 2 tầng nhóm.
 * Input
 * Param: raw — node JSON điều kiện.
 * Param: depth — độ sâu nhóm hiện tại (gốc = 1).
 * Output: `RuleConditionGroupDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu vượt tầng hoặc sai cấu trúc lá.
 */
function parseRuleConditionGroup(raw: unknown, depth: number): RuleConditionGroupDto {
  if (!isJsonRecord(raw) || depth > MAX_RULE_CONDITION_DEPTH) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, GROUP_KEYS);
  if ((raw.op !== 'AND' && raw.op !== 'OR') || !Array.isArray(raw.children)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (raw.children.length === 0 && !(depth === 1 && raw.op === 'AND')) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const children: RuleConditionNodeDto[] = raw.children.map(
    /** Parse từng nút con trong nhóm điều kiện theo nhóm con hoặc lá v1. */
    (child) => {
      if (!isJsonRecord(child)) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      if ('op' in child) {
        return parseRuleConditionGroup(child, depth + 1);
      }
      switch (child.type) {
        case 'VALUE': {
          assertAllowedKeys(child, VALUE_LEAF_KEYS);
          if (
            !isContractUuid(child.deviceId)
            || typeof child.stream !== 'string' || !STREAM_KEY_PATTERN.test(child.stream)
            || typeof child.operator !== 'string' || !RULE_OPERATORS.has(child.operator)
            || !isValidRuleScalar(child.value)
          ) {
            throw new WorkspaceApiError('PROTOCOL_ERROR');
          }
          return {
            type: 'VALUE',
            deviceId: child.deviceId,
            stream: child.stream,
            operator: child.operator as RuleOperator,
            value: child.value,
          };
        }
        case 'DEVICE_STATE': {
          assertAllowedKeys(child, DEVICE_STATE_LEAF_KEYS);
          if (
            !isContractUuid(child.deviceId)
            || typeof child.operator !== 'string' || !RULE_EQ_OPERATORS.has(child.operator)
            || typeof child.value !== 'string' || !RULE_DEVICE_STATES.has(child.value)
          ) {
            throw new WorkspaceApiError('PROTOCOL_ERROR');
          }
          return {
            type: 'DEVICE_STATE',
            deviceId: child.deviceId,
            operator: child.operator as RuleEqualityOperator,
            value: child.value as RuleDeviceStateValue,
          };
        }
        case 'TIME_WINDOW': {
          assertAllowedKeys(child, TIME_WINDOW_LEAF_KEYS);
          if (
            typeof child.timezone !== 'string' || child.timezone.length < 1 || child.timezone.length > 100
            || !isValidHhMm(child.start)
            || !isValidHhMm(child.end)
            || child.start === child.end
            || !isValidWeekdays(child.weekdays)
          ) {
            throw new WorkspaceApiError('PROTOCOL_ERROR');
          }
          return {
            type: 'TIME_WINDOW',
            timezone: child.timezone,
            start: child.start,
            end: child.end,
            weekdays: [...child.weekdays],
          };
        }
        default:
          throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
    },
  );
  return { op: raw.op, children };
}

/**
 * Parse một hành động (`SET_VALUE` / `WAIT` / `NOTIFY`) từ wire DTO.
 * Input
 * Param: raw — object JSON action.
 * Output: `RuleActionDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu ID UUID hoặc trường không hợp lệ.
 */
function parseRuleAction(raw: unknown): RuleActionDto {
  if (!isJsonRecord(raw) || !isContractUuid(raw.id) || typeof raw.type !== 'string') {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  switch (raw.type) {
    case 'SET_VALUE': {
      assertAllowedKeys(raw, SET_VALUE_ACTION_KEYS);
      if (
        !isContractUuid(raw.deviceId)
        || typeof raw.stream !== 'string' || !STREAM_KEY_PATTERN.test(raw.stream)
        || !isValidRuleScalar(raw.value)
      ) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      return {
        id: raw.id,
        type: 'SET_VALUE',
        deviceId: raw.deviceId,
        stream: raw.stream,
        value: raw.value,
      };
    }
    case 'WAIT': {
      assertAllowedKeys(raw, WAIT_ACTION_KEYS);
      if (!isPositiveInt(raw.seconds) || raw.seconds < MIN_RULE_WAIT_SECONDS || raw.seconds > MAX_RULE_WAIT_SECONDS) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      return { id: raw.id, type: 'WAIT', seconds: raw.seconds };
    }
    case 'NOTIFY': {
      assertAllowedKeys(raw, NOTIFY_ACTION_KEYS);
      if (typeof raw.message !== 'string') {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      return { id: raw.id, type: 'NOTIFY', message: raw.message };
    }
    default:
      throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
}

/**
 * Parse đối tượng `RulePolicy` v1 (`priority`, `cooldownSeconds`, `onFailure`, `executionDeadlineSeconds=900`).
 * Input
 * Param: raw — object JSON policy.
 * Output: `RulePolicyDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai kiểu hoặc thiếu field.
 */
function parseRulePolicy(raw: unknown): RulePolicyDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, POLICY_KEYS);
  if (
    typeof raw.priority !== 'string' || !RULE_PRIORITIES.has(raw.priority)
    || !isPositiveInt(raw.cooldownSeconds)
    || raw.cooldownSeconds < MIN_RULE_COOLDOWN_SECONDS
    || raw.cooldownSeconds > MAX_RULE_COOLDOWN_SECONDS
    || typeof raw.onFailure !== 'string' || !RULE_ON_FAILURES.has(raw.onFailure)
    || raw.executionDeadlineSeconds !== RULE_EXECUTION_DEADLINE_SECONDS
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    priority: raw.priority as RulePriority,
    cooldownSeconds: raw.cooldownSeconds,
    onFailure: raw.onFailure as RuleOnFailure,
    executionDeadlineSeconds: RULE_EXECUTION_DEADLINE_SECONDS,
  };
}

/**
 * Parse phản hồi chi tiết `RuleDraftDTO` phẳng từ `POST /api/v1/rules`, `GET/PATCH /api/v1/rules/{id}/draft`.
 * Nếu `schemaVersion !== 1`, ném `UnsupportedRuleSchemaError` để UI khóa lưu và giữ nguyên bản đọc an toàn.
 * Input
 * Param: raw — JSON response chưa tin cậy.
 * Output: `RuleDraftDto` hợp chuẩn v1.
 * Errors: `UnsupportedRuleSchemaError` hoặc `WorkspaceApiError('PROTOCOL_ERROR')`.
 */
export function parseRuleDraftDto(raw: unknown): RuleDraftDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (raw.schemaVersion !== 1) {
    throw new UnsupportedRuleSchemaError(raw.schemaVersion);
  }
  assertAllowedKeys(raw, DRAFT_KEYS);
  const summarySource: Record<string, unknown> = {};
  for (const key of SUMMARY_KEYS) {
    summarySource[key] = raw[key];
  }
  const summary = parseRuleSummaryDto(summarySource);
  if (!Array.isArray(raw.actions) || raw.actions.length < 1 || raw.actions.length > MAX_RULE_ACTIONS) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    ...summary,
    schemaVersion: 1,
    trigger: parseRuleTrigger(raw.trigger),
    conditions: parseRuleConditionGroup(raw.conditions, 1),
    actions: raw.actions.map(parseRuleAction),
    policy: parseRulePolicy(raw.policy),
  };
}

/**
 * Giải mã chuỗi JSON thô của `RuleDraftDTO` từ response text.
 * Input
 * Param: rawText — chuỗi JSON UTF-8 nhận từ HTTP API.
 * Output: `RuleDraftDto`.
 * Errors: `WorkspaceApiError('PROTOCOL_ERROR')` hoặc `UnsupportedRuleSchemaError`.
 */
export function parseRuleDraftJsonText(rawText: string): RuleDraftDto {
  let parsed: unknown;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return parseRuleDraftDto(parsed);
}

/**
 * Đếm tổng số lá điều kiện trong cây `conditions` để phục vụ badge `X / 8` trên giao diện.
 * Input
 * Param: group — nhóm gốc `RuleConditionGroupDto`.
 * Output: số lượng lá `VALUE` + `DEVICE_STATE` + `TIME_WINDOW`.
 */
export function countConditionLeaves(group: RuleConditionGroupDto): number {
  let count = 0;
  for (const child of group.children) {
    if ('op' in child) {
      count += countConditionLeaves(child);
    } else {
      count += 1;
    }
  }
  return count;
}

/**
 * Thu thập tập UUID thiết bị duy nhất trên toàn bộ trigger, conditions và action `SET_VALUE` (`OQ-RULE-004`).
 * Input
 * Param: content — toàn bộ định nghĩa rule draft.
 * Output: danh sách UUID chữ thường không trùng lặp theo thứ tự xuất hiện.
 */
export function collectDistinctDeviceIds(
  content: Pick<RuleDraftContentDto, 'trigger' | 'conditions' | 'actions'>,
): string[] {
  const seen = new Set<string>();
  const ordered: string[] = [];

  /** Ghi nhận một `deviceId` hợp lệ vào tập union nếu chưa xuất hiện. */
  function pushDevice(deviceId: string): void {
    if (!isContractUuid(deviceId)) return;
    const key = deviceId.toLowerCase();
    if (!seen.has(key)) {
      seen.add(key);
      ordered.push(key);
    }
  }

  if (content.trigger.type === 'THRESHOLD' || content.trigger.type === 'CONNECTIVITY') {
    pushDevice(content.trigger.deviceId);
  }

  /** Duyệt DFS nhóm điều kiện để thu thập thiết bị từ lá `VALUE` và `DEVICE_STATE`. */
  function walkGroup(group: RuleConditionGroupDto): void {
    for (const child of group.children) {
      if ('op' in child) {
        walkGroup(child);
      } else if (child.type === 'VALUE' || child.type === 'DEVICE_STATE') {
        pushDevice(child.deviceId);
      }
    }
  }
  walkGroup(content.conditions);

  for (const action of content.actions) {
    if (action.type === 'SET_VALUE') {
      pushDevice(action.deviceId);
    }
  }
  return ordered;
}

/**
 * Tính tổng thời gian `WAIT` (giây) của toàn bộ danh sách `actions`.
 * Input
 * Param: actions — danh sách hành động trong draft.
 * Output: tổng số giây WAIT.
 */
export function computeTotalWaitSeconds(actions: readonly RuleActionDto[]): number {
  let total = 0;
  for (const action of actions) {
    if (action.type === 'WAIT') {
      total += action.seconds;
    }
  }
  return total;
}

/**
 * Kiểm tra toán tử có hợp lệ cho kiểu datastream đã pin (`STRING` luôn bị từ chối trong rule v1).
 * Input
 * Param: kind — kiểu datastream (`NUMBER` | `BOOLEAN` | `ENUM` | `STRING`).
 * Param: op — toán tử so sánh.
 * Output: true nếu toán tử được hỗ trợ cho kiểu tương ứng.
 */
export function isOperatorAllowedForStreamType(kind: StreamOutputDto['type'], op: RuleOperator): boolean {
  if (kind === 'STRING') return false;
  if (op === 'EQ' || op === 'NE') return true;
  return kind === 'NUMBER';
}

/**
 * Kiểm tra giá trị literal có thuộc miền giá trị hợp lệ của stream đã pin hay không.
 * Input
 * Param: stream — định nghĩa datastream bất biến của thiết bị.
 * Param: value — giá trị người dùng cấu hình.
 * Output: true nếu literal khớp kiểu, range `min..max` hoặc tập `enumValues`.
 */
export function isValueValidForStream(stream: StreamOutputDto, value: unknown): value is RuleScalarValue {
  if (!isValidRuleScalar(value)) return false;
  if (stream.type === 'NUMBER') {
    if (typeof value !== 'number') return false;
    if (stream.min !== undefined && compareCanonicalDecimals(value, stream.min) === -1) return false;
    if (stream.max !== undefined && compareCanonicalDecimals(value, stream.max) === 1) return false;
    return true;
  }
  if (stream.type === 'BOOLEAN') {
    return typeof value === 'boolean';
  }
  if (stream.type === 'ENUM') {
    return Array.isArray(stream.enumValues)
      && stream.enumValues.some((member) => sameRuleLiteral(member, value));
  }
  return false;
}

/**
 * Ánh xạ quan hệ thứ tự `order` với toán tử so sánh `op`.
 * Input
 * Param: order — kết quả so sánh (`-1` nhỏ hơn, `0` bằng, `1` lớn hơn).
 * Param: op — toán tử rule v1.
 * Output: true nếu quan hệ thỏa mãn toán tử.
 */
function evaluateOrderPredicate(order: -1 | 0 | 1, op: RuleOperator): boolean {
  switch (op) {
    case 'EQ':
      return order === 0;
    case 'NE':
      return order !== 0;
    case 'GT':
      return order === 1;
    case 'GTE':
      return order !== -1;
    case 'LT':
      return order === -1;
    case 'LTE':
      return order !== 1;
  }
}

/**
 * Kiểm tra hai điều kiện trigger và clear của `THRESHOLD` có tập giá trị thỏa không rỗng và không giao nhau
 * trên miền stream đã pin (`FEAT-TN-023` §8.3, khớp 1-1 với `validation.rs:disjoint`).
 * Input
 * Param: stream — thông số datastream (`NUMBER`, `BOOLEAN`, `ENUM`), hoặc `null` khi chưa hydrate device.
 * Param: triggerOp — toán tử kích hoạt.
 * Param: triggerValue — ngưỡng kích hoạt.
 * Param: clearOp — toán tử re-arm (clear).
 * Param: clearValue — ngưỡng clear.
 * Output: true khi cả hai tập đều khả thi và rời nhau hoàn toàn.
 */
export function validateThresholdDisjoint(
  stream: StreamOutputDto | null,
  triggerOp: RuleOperator,
  triggerValue: RuleScalarValue,
  clearOp: RuleOperator,
  clearValue: RuleScalarValue,
): boolean {
  if (stream) {
    if (
      !isOperatorAllowedForStreamType(stream.type, triggerOp)
      || !isOperatorAllowedForStreamType(stream.type, clearOp)
      || !isValueValidForStream(stream, triggerValue)
      || !isValueValidForStream(stream, clearValue)
    ) {
      return false;
    }
  } else if (typeof triggerValue !== typeof clearValue) {
    return false;
  }

  const kind: StreamOutputDto['type'] = stream
    ? stream.type
    : typeof triggerValue === 'number'
      ? 'NUMBER'
      : typeof triggerValue === 'boolean'
        ? 'BOOLEAN'
        : 'ENUM';

  let anyLeft = false;
  let anyRight = false;
  let overlap = false;

  /** Ghi nhận một điểm thử trên miền vào tập kiểm chứng rời nhau. */
  function record(left: boolean, right: boolean): void {
    if (left) anyLeft = true;
    if (right) anyRight = true;
    if (left && right) overlap = true;
  }

  if (kind === 'NUMBER') {
    if (typeof triggerValue !== 'number' || typeof clearValue !== 'number') return false;
    const order = compareCanonicalDecimals(triggerValue, clearValue);
    if (order === null) return false;
    const revOrder: -1 | 0 | 1 = order === 0 ? 0 : order === 1 ? -1 : 1;

    /** Kiểm tra một phân vùng của trục số theo quan hệ với `triggerValue` và `clearValue`. */
    function partition(orderToLeft: -1 | 0 | 1, orderToRight: -1 | 0 | 1): void {
      record(
        evaluateOrderPredicate(orderToLeft, triggerOp),
        evaluateOrderPredicate(orderToRight, clearOp),
      );
    }

    // Thử tại đúng hai mốc và khoảng giữa (nếu khác nhau), rồi hai đầu mở nếu `min`/`max` cho phép.
    partition(0, order);
    partition(revOrder, 0);
    if (order !== 0) {
      partition(revOrder, order);
    }
    const minVal = stream?.min;
    const maxVal = stream?.max;
    const minAllowsBelow = minVal === undefined
      || (compareCanonicalDecimals(minVal, triggerValue) === -1
        && compareCanonicalDecimals(minVal, clearValue) === -1);
    const maxAllowsAbove = maxVal === undefined
      || (compareCanonicalDecimals(maxVal, triggerValue) === 1
        && compareCanonicalDecimals(maxVal, clearValue) === 1);
    if (minAllowsBelow) {
      partition(-1, -1);
    }
    if (maxAllowsAbove) {
      partition(1, 1);
    }
    return anyLeft && anyRight && !overlap;
  }

  if (kind === 'BOOLEAN') {
    if (!RULE_EQ_OPERATORS.has(triggerOp) || !RULE_EQ_OPERATORS.has(clearOp)) {
      return false;
    }
    for (const candidate of [false, true]) {
      const left = (triggerOp === 'EQ') === sameRuleLiteral(candidate, triggerValue);
      const right = (clearOp === 'EQ') === sameRuleLiteral(candidate, clearValue);
      record(left, right);
    }
    return anyLeft && anyRight && !overlap;
  }

  if (kind === 'ENUM') {
    if (!RULE_EQ_OPERATORS.has(triggerOp) || !RULE_EQ_OPERATORS.has(clearOp)) {
      return false;
    }
    if (!stream?.enumValues || stream.enumValues.length === 0) {
      if (triggerOp === 'EQ' && clearOp === 'EQ') {
        return !sameRuleLiteral(triggerValue, clearValue);
      }
      return !(triggerOp === 'NE' && clearOp === 'NE');
    }
    for (const candidate of stream.enumValues) {
      const left = (triggerOp === 'EQ') === sameRuleLiteral(candidate, triggerValue);
      const right = (clearOp === 'EQ') === sameRuleLiteral(candidate, clearValue);
      record(left, right);
    }
    return anyLeft && anyRight && !overlap;
  }

  return false;
}

/**
 * Kiểm tra toàn bộ ứng viên `RuleDraftContentDto` theo đúng quy tắc schema v1, giới hạn AST/Action/Policy,
 * union tối đa 5 thiết bị, ràng buộc JSON depth và quyền/kiểu binding đã nạp (nếu có).
 * Input
 * Param: candidate — định nghĩa draft người dùng chuẩn bị lưu.
 * Param: deviceSources — map thông tin thiết bị + stream đã nạp trong workspace (tùy chọn).
 * Output: danh sách lỗi `ApiFieldError` với JSON Pointer chuẩn, thứ tự tất định.
 */
export function validateRuleDraftCandidate(
  candidate: RuleDraftContentDto,
  deviceSources?: ReadonlyMap<string, PinnedRuleDeviceSource>,
): ApiFieldError[] {
  const errors: ApiFieldError[] = [];

  /** Thêm một lỗi vào danh sách kết quả kèm đường dẫn JSON Pointer. */
  function pushError(path: string, code: string): void {
    if (errors.length < 50) {
      errors.push({ path, code });
    }
  }

  if (normalizeRuleName(candidate.name) === null) {
    pushError('/name', 'FORMAT');
  }
  if (candidate.schemaVersion !== 1) {
    pushError('/schemaVersion', 'SCHEMA_VERSION');
  }

  // Kiểm tra trigger theo từng variant v1.
  const trigger = candidate.trigger;
  if (trigger.type === 'CONNECTIVITY') {
    if (!isContractUuid(trigger.deviceId)) {
      pushError('/trigger/deviceId', 'FORMAT');
    }
    if (!RULE_CONNECTIVITY_TRANSITIONS.has(trigger.transition)) {
      pushError('/trigger/transition', 'ENUM');
    }
  } else if (trigger.type === 'THRESHOLD') {
    if (!isContractUuid(trigger.deviceId)) {
      pushError('/trigger/deviceId', 'FORMAT');
    }
    if (!STREAM_KEY_PATTERN.test(trigger.stream)) {
      pushError('/trigger/stream', 'FORMAT');
    }
    if (!isNonNegativeInt(trigger.holdSeconds) || trigger.holdSeconds > MAX_RULE_HOLD_SECONDS) {
      pushError('/trigger/holdSeconds', 'RANGE');
    }
    if (!RULE_OPERATORS.has(trigger.operator) || !RULE_OPERATORS.has(trigger.clearOperator)) {
      pushError('/trigger/operator', 'ENUM');
    }
    if (!isValidRuleScalar(trigger.value) || !isValidRuleScalar(trigger.clearValue)) {
      pushError('/trigger/value', 'TYPED_VALUE');
    } else if (typeof trigger.value === 'string' && typeof trigger.clearValue === 'string') {
      // Nếu không có schema ENUM đã pin, chỉ dùng disjoint logic khi biết stream hoặc giá trị hợp lệ.
    }
  } else if (trigger.type === 'SCHEDULE') {
    if (!validateIanaTimezone(trigger.timezone)) {
      pushError('/trigger/timezone', 'TIMEZONE');
    }
    if (!isValidHhMm(trigger.localTime)) {
      pushError('/trigger/localTime', 'INVALID_SCHEDULE');
    }
    if (trigger.mode === 'ONCE') {
      if (!isValidIsoDate(trigger.date)) {
        pushError('/trigger/date', 'INVALID_SCHEDULE');
      }
    } else if (trigger.mode === 'WEEKLY') {
      if (!isValidWeekdays(trigger.weekdays)) {
        pushError('/trigger/weekdays', 'INVALID_SCHEDULE');
      }
    }
  }

  // Duyệt cây điều kiện AND/OR (tối đa 2 tầng nhóm, tối đa 8 lá).
  let leafCount = 0;
  /** Duyệt DFS và kiểm tra hình dạng nhóm + từng lá điều kiện. */
  function walkConditions(group: RuleConditionGroupDto, path: string, depth: number): void {
    if (depth > MAX_RULE_CONDITION_DEPTH) {
      pushError(path, 'GROUP_SHAPE');
      return;
    }
    if (group.op !== 'AND' && group.op !== 'OR') {
      pushError(`${path}/op`, 'ENUM');
    }
    if (group.children.length === 0 && !(depth === 1 && group.op === 'AND')) {
      pushError(path, 'GROUP_SHAPE');
      return;
    }
    group.children.forEach(
      /** Kiểm tra từng phần tử con (nhóm lồng hoặc lá) theo chỉ số mảng. */
      (child, index) => {
        const childPath = `${path}/children/${index}`;
        if ('op' in child) {
          walkConditions(child, childPath, depth + 1);
          return;
        }
        leafCount += 1;
        if (leafCount > MAX_RULE_CONDITION_LEAVES) {
          pushError(childPath, 'LEAF_LIMIT');
          return;
        }
        if (child.type === 'VALUE') {
          if (!isContractUuid(child.deviceId)) {
            pushError(`${childPath}/deviceId`, 'FORMAT');
          }
          if (!STREAM_KEY_PATTERN.test(child.stream)) {
            pushError(`${childPath}/stream`, 'FORMAT');
          }
          if (!RULE_OPERATORS.has(child.operator)) {
            pushError(`${childPath}/operator`, 'ENUM');
          }
          if (!isValidRuleScalar(child.value)) {
            pushError(`${childPath}/value`, 'TYPED_VALUE');
          }
        } else if (child.type === 'DEVICE_STATE') {
          if (!isContractUuid(child.deviceId)) {
            pushError(`${childPath}/deviceId`, 'FORMAT');
          }
          if (!RULE_EQ_OPERATORS.has(child.operator) || !RULE_DEVICE_STATES.has(child.value)) {
            pushError(childPath, 'DEVICE_STATE');
          }
        } else if (child.type === 'TIME_WINDOW') {
          if (!validateIanaTimezone(child.timezone)) {
            pushError(`${childPath}/timezone`, 'TIMEZONE');
          }
          if (!isValidHhMm(child.start) || !isValidHhMm(child.end) || child.start === child.end) {
            pushError(childPath, 'TIME_WINDOW');
          }
          if (!isValidWeekdays(child.weekdays)) {
            pushError(`${childPath}/weekdays`, 'TIME_WINDOW');
          }
        }
      },
    );
  }
  walkConditions(candidate.conditions, '/conditions', 1);

  // Kiểm tra actions (1–5, UUID không trùng, tối đa 1 NOTIFY, WAIT 5–600s và tổng <= 600s).
  if (candidate.actions.length < 1 || candidate.actions.length > MAX_RULE_ACTIONS) {
    pushError('/actions', 'ACTION_COUNT');
  }
  const seenActionIds = new Set<string>();
  let totalWait = 0;
  let notifyCount = 0;
  candidate.actions.forEach(
    /** Kiểm tra từng hành động theo thứ tự array và tính tổng WAIT/NOTIFY. */
    (action, index) => {
      const actionPath = `/actions/${index}`;
      if (!isContractUuid(action.id)) {
        pushError(`${actionPath}/id`, 'FORMAT');
      } else {
        const lowerId = action.id.toLowerCase();
        if (seenActionIds.has(lowerId)) {
          pushError(`${actionPath}/id`, 'DUPLICATE_ID');
        }
        seenActionIds.add(lowerId);
      }

      if (action.type === 'SET_VALUE') {
        if (!isContractUuid(action.deviceId)) {
          pushError(`${actionPath}/deviceId`, 'FORMAT');
        }
        if (!STREAM_KEY_PATTERN.test(action.stream)) {
          pushError(`${actionPath}/stream`, 'FORMAT');
        }
        if (!isValidRuleScalar(action.value)) {
          pushError(`${actionPath}/value`, 'TYPED_VALUE');
        }
      } else if (action.type === 'WAIT') {
        if (
          !isPositiveInt(action.seconds)
          || action.seconds < MIN_RULE_WAIT_SECONDS
          || action.seconds > MAX_RULE_WAIT_SECONDS
        ) {
          pushError(actionPath, 'WAIT_RANGE');
        } else {
          totalWait += action.seconds;
          if (totalWait > MAX_RULE_WAIT_TOTAL_SECONDS) {
            pushError(actionPath, 'WAIT_RANGE');
          }
        }
      } else if (action.type === 'NOTIFY') {
        notifyCount += 1;
        if (notifyCount > MAX_RULE_NOTIFY_ACTIONS) {
          pushError(actionPath, 'NOTIFY_COUNT');
        }
        if (!validateNotifyMessage(action.message)) {
          pushError(`${actionPath}/message`, 'MESSAGE_INVALID');
        }
      }
    },
  );

  // Kiểm tra policy bắt buộc đủ 4 trường theo FEAT-TN-023 §8.3.
  const policy = candidate.policy;
  if (
    !RULE_PRIORITIES.has(policy.priority)
    || !isPositiveInt(policy.cooldownSeconds)
    || policy.cooldownSeconds < MIN_RULE_COOLDOWN_SECONDS
    || policy.cooldownSeconds > MAX_RULE_COOLDOWN_SECONDS
    || !RULE_ON_FAILURES.has(policy.onFailure)
    || policy.executionDeadlineSeconds !== RULE_EXECUTION_DEADLINE_SECONDS
  ) {
    pushError('/policy', 'INVALID_POLICY');
  }

  // Kiểm tra giới hạn union tối đa 5 thiết bị duy nhất.
  const distinctDevices = collectDistinctDeviceIds(candidate);
  if (distinctDevices.length > MAX_RULE_DEVICES) {
    pushError('/conditions', 'DEVICE_LIMIT');
  }

  // Kiểm tra capability/domain đối với những thiết bị đã tải metadata chi tiết vào workspace catalog.
  if (deviceSources) {
    /** Kiểm tra tính khả dụng của device binding và capability stream tương ứng. */
    function checkDeviceStreamBinding(
      path: string,
      deviceId: string,
      streamKey: string | null,
      mode: 'read' | 'command' | 'deviceOnly',
    ): StreamOutputDto | null {
      const source = deviceSources?.get(deviceId.toLowerCase()) ?? deviceSources?.get(deviceId);
      if (!source) return null;
      if (source.device.lifecycle === 'ARCHIVED') {
        pushError(path, 'BINDING_UNAVAILABLE');
        return null;
      }
      if (mode === 'deviceOnly' || streamKey === null) {
        return null;
      }
      const stream = source.streams.find((item) => item.key === streamKey);
      if (!stream || stream.type === 'STRING') {
        pushError(path, 'BINDING_UNAVAILABLE');
        return null;
      }
      if (mode === 'read' && stream.direction === 'WRITE') {
        pushError(path, 'BINDING_UNAVAILABLE');
        return null;
      }
      if (mode === 'command') {
        const hasSetValueCap = source.commands.some(
          (cmd) => cmd.type === 'SET_VALUE' && cmd.stream === streamKey,
        );
        if (stream.direction === 'READ' || !hasSetValueCap) {
          pushError(path, 'BINDING_UNAVAILABLE');
          return null;
        }
      }
      return stream;
    }

    if (trigger.type === 'CONNECTIVITY') {
      checkDeviceStreamBinding('/trigger', trigger.deviceId, null, 'deviceOnly');
    } else if (trigger.type === 'THRESHOLD') {
      const stream = checkDeviceStreamBinding('/trigger', trigger.deviceId, trigger.stream, 'read');
      if (stream) {
        if (!validateThresholdDisjoint(
          stream,
          trigger.operator,
          trigger.value,
          trigger.clearOperator,
          trigger.clearValue,
        )) {
          pushError('/trigger/value', 'TYPED_VALUE');
        }
      }
    }

    /** Duyệt lại cây điều kiện để kiểm capability/operator/value của từng lá `VALUE`/`DEVICE_STATE`. */
    function checkConditionBindings(group: RuleConditionGroupDto, path: string): void {
      group.children.forEach(
        /** Kiểm tra binding từng con của nhóm điều kiện. */
        (child, index) => {
          const childPath = `${path}/children/${index}`;
          if ('op' in child) {
            checkConditionBindings(child, childPath);
            return;
          }
          if (child.type === 'DEVICE_STATE') {
            checkDeviceStreamBinding(childPath, child.deviceId, null, 'deviceOnly');
          } else if (child.type === 'VALUE') {
            const stream = checkDeviceStreamBinding(childPath, child.deviceId, child.stream, 'read');
            if (stream) {
              if (
                !isOperatorAllowedForStreamType(stream.type, child.operator)
                || !isValueValidForStream(stream, child.value)
              ) {
                pushError(`${childPath}/value`, 'TYPED_VALUE');
              }
            }
          }
        },
      );
    }
    checkConditionBindings(candidate.conditions, '/conditions');

    candidate.actions.forEach(
      /** Kiểm tra quyền ghi `SET_VALUE` và domain giá trị của action. */
      (action, index) => {
        if (action.type !== 'SET_VALUE') return;
        const actionPath = `/actions/${index}`;
        const stream = checkDeviceStreamBinding(actionPath, action.deviceId, action.stream, 'command');
        if (stream && !isValueValidForStream(stream, action.value)) {
          pushError(`${actionPath}/value`, 'TYPED_VALUE');
        }
      },
    );
  }

  // Nếu chưa có thông tin stream cho THRESHOLD, vẫn kiểm cơ bản trigger/clear không đồng thời không có miền chung.
  if (trigger.type === 'THRESHOLD') {
    const hasLoadedStream = deviceSources?.get(trigger.deviceId.toLowerCase())?.streams.some(
      (s) => s.key === trigger.stream,
    );
    if (!hasLoadedStream && isValidRuleScalar(trigger.value) && isValidRuleScalar(trigger.clearValue)) {
      if (!validateThresholdDisjoint(null, trigger.operator, trigger.value, trigger.clearOperator, trigger.clearValue)) {
        pushError('/trigger/value', 'TYPED_VALUE');
      }
    }
  }

  return errors;
}

/**
 * Chuẩn hóa `RuleDraftContentDto` trước khi tạo mới hoặc PATCH (chuẩn hóa NFC+trim cho `name`, giữ nguyên literal).
 * Input
 * Param: candidate — nội dung draft cần gửi.
 * Param: deviceSources — metadata thiết bị đã tải để kiểm ràng buộc binding.
 * Output: `RuleCreateInput` hợp lệ sẵn sàng serialize JSON.
 * Errors: ném `WorkspaceApiError('VALIDATION_ERROR', 422, fieldErrors)` nếu có lỗi hoặc vượt 64 KiB.
 */
export function buildRuleCreatePayload(
  candidate: RuleDraftContentDto,
  deviceSources?: ReadonlyMap<string, PinnedRuleDeviceSource>,
): RuleCreateInput {
  const fieldErrors = validateRuleDraftCandidate(candidate, deviceSources);
  if (fieldErrors.length > 0) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, fieldErrors);
  }
  const normalizedName = normalizeRuleName(candidate.name)!;
  const payload: RuleCreateInput = {
    name: normalizedName,
    schemaVersion: 1,
    trigger: candidate.trigger,
    conditions: candidate.conditions,
    actions: candidate.actions,
    policy: candidate.policy,
  };
  const byteSize = new TextEncoder().encode(JSON.stringify(payload)).length;
  if (byteSize > MAX_REST_BODY_BYTES) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 413, [{ path: '/', code: 'PAYLOAD_TOO_LARGE' }]);
  }
  return payload;
}

/**
 * Tính danh sách tên top-level field thay đổi giữa hai bản draft theo đúng thứ tự chuẩn `f2efa1a8`
 * (`name`, `trigger`, `conditions`, `actions`, `policy`).
 * Input
 * Param: before — bản gốc trên server (`base`).
 * Param: after — bản làm việc hiện tại (`working`).
 * Output: mảng tên field thay đổi theo đúng thứ tự quy chuẩn (rỗng nếu hai bản tương đương canonical).
 */
export function computeChangedRuleFields(
  before: RuleDraftContentDto,
  after: RuleDraftContentDto,
): RuleDiffField[] {
  const changed: RuleDiffField[] = [];
  const beforeName = normalizeRuleName(before.name) ?? before.name;
  const afterName = normalizeRuleName(after.name) ?? after.name;
  if (beforeName !== afterName) {
    changed.push('name');
  }
  if (!canonicalRuleJsonEqual(before.trigger, after.trigger)) {
    changed.push('trigger');
  }
  if (!canonicalRuleJsonEqual(before.conditions, after.conditions)) {
    changed.push('conditions');
  }
  if (!canonicalRuleJsonEqual(before.actions, after.actions)) {
    changed.push('actions');
  }
  if (!canonicalRuleJsonEqual(before.policy, after.policy)) {
    changed.push('policy');
  }
  return changed;
}

/**
 * Tạo body cho `PATCH /api/v1/rules/{id}/draft` (gửi chỉ các top-level field thay đổi;
 * nếu là lưu no-op hợp lệ khi nội dung không đổi, gửi `{ name }` không rỗng để giữ ngữ nghĩa CAS `noOp: true`).
 * Input
 * Param: base — bản server đang làm chuẩn so sánh.
 * Param: working — bản nháp người dùng muốn lưu.
 * Param: deviceSources — metadata thiết bị đã nạp.
 * Param: allowNoOp — cho phép tạo PATCH không rỗng khi chưa có field nào đổi (mặc định `true`).
 * Output: `RulePatchInput` sạch và hợp lệ schema `Patch`.
 * Errors: ném `WorkspaceApiError(422|413)` nếu candidate không hợp lệ hoặc vượt 64 KiB.
 */
export function buildRulePatchPayload(
  base: RuleDraftContentDto,
  working: RuleDraftContentDto,
  deviceSources?: ReadonlyMap<string, PinnedRuleDeviceSource>,
  allowNoOp = true,
): RulePatchInput {
  const normalized = buildRuleCreatePayload(working, deviceSources);
  const changed = computeChangedRuleFields(base, normalized);
  if (changed.length === 0) {
    if (!allowNoOp) {
      throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/', code: 'EMPTY_PATCH' }]);
    }
    return { name: normalized.name };
  }
  const patch: RulePatchInput = {};
  for (const field of changed) {
    if (field === 'name') patch.name = normalized.name;
    if (field === 'trigger') patch.trigger = normalized.trigger;
    if (field === 'conditions') patch.conditions = normalized.conditions;
    if (field === 'actions') patch.actions = normalized.actions;
    if (field === 'policy') patch.policy = normalized.policy;
  }
  const byteSize = new TextEncoder().encode(JSON.stringify(patch)).length;
  if (byteSize > MAX_REST_BODY_BYTES) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 413, [{ path: '/', code: 'PAYLOAD_TOO_LARGE' }]);
  }
  return patch;
}

/**
 * Kiểm tra chặt payload `RuleCreate` hoặc `RulePatch` bất kỳ xem chỉ chứa top-level field hợp lệ hay không.
 * Input
 * Param: payload — object JSON trước khi gửi hoặc kiểm tra fixture.
 * Output: true khi toàn bộ key đều thuộc allowlist create/patch.
 */
export function hasOnlyAllowedRuleTopLevelKeys(payload: Record<string, unknown>): boolean {
  return Object.keys(payload).every((key) => CREATE_KEYS.has(key));
}

// --- Hợp đồng ứng viên Dry-Run v1 (FEAT-TN-029) & Publish/RunNow v1 (FEAT-TN-030) ---

export const MAX_DRY_RUN_SAMPLES = 1000;

export type DryRunTruth = 'TRUE' | 'FALSE' | 'UNKNOWN';
export type DryRunSampleQuality = 'GOOD' | 'SERVER_TIME' | 'NULL';
export type DryRunTimeBasis = 'DEVICE' | 'SERVER';
export type DryRunActionPredictedOutcome = 'WOULD_ADMIT' | 'WOULD_SKIP' | 'WOULD_WAIT' | 'WOULD_FAIL';
export type DryRunTriggerOutcome = 'ELIGIBLE' | 'INELIGIBLE' | 'UNKNOWN';

export interface DryRunSampleInput {
  deviceId: string;
  stream: string;
  receivedAt: string;
  observedAt: string | null;
  quality: DryRunSampleQuality;
  timeBasis: DryRunTimeBasis;
  value: RuleScalarValue | null;
}

export type RuleDryRunRequestInput = (
  | { draft: RuleDraftContentDto }
  | { versionId: string }
) & (
  | { liveSnapshot: true }
  | { samples: readonly DryRunSampleInput[] }
) & {
  simulatedClock?: string;
};

export interface RuleDryRunPointRefDto {
  deviceId: string;
  stream: string;
  envelopeId: string;
  pointIndex: number;
  receivedAt: string;
}

export type RuleConditionTraceNodeDto =
  | {
      path: string;
      kind: 'AND' | 'OR';
      truth: DryRunTruth;
      reasonCode: string;
    }
  | {
      path: string;
      kind: 'VALUE';
      truth: DryRunTruth;
      reasonCode: string;
      inputRef: { kind: 'STREAM'; deviceId: string; stream: string };
    }
  | {
      path: string;
      kind: 'DEVICE_STATE';
      truth: DryRunTruth;
      reasonCode: string;
      inputRef: { kind: 'DEVICE'; deviceId: string };
    }
  | {
      path: string;
      kind: 'TIME_WINDOW';
      truth: DryRunTruth;
      reasonCode: string;
      inputRef: { kind: 'TIMEZONE'; timezone: string };
    };

export interface RuleDryRunConditionTraceDto {
  traceVersion: 1;
  evaluationAt: string;
  rootTruth: DryRunTruth;
  nodes: RuleConditionTraceNodeDto[];
}

export interface RuleDryRunTriggerTraceDto {
  type: RuleTriggerDto['type'];
  outcome: DryRunTriggerOutcome;
  reasonCode: string;
}

export interface RuleDryRunActionStepDto {
  index: number;
  type: RuleActionDto['type'];
  plannedAt: string;
  predictedOutcome: DryRunActionPredictedOutcome;
  reasonCode: string;
  waitUntil?: string;
}

export interface RuleDryRunWarningDto {
  code: string;
  severity: 'INFO' | 'WARNING';
  messageKey: string;
}

export type RuleDryRunSourceDto =
  | { kind: 'DRAFT'; ruleId: string; revision: number }
  | { kind: 'PUBLISHED'; ruleId: string; versionId: string };

export interface RuleDryRunResultDto {
  schemaVersion: 1;
  traceVersion: 1;
  simulation: true;
  workspaceId: string;
  source: RuleDryRunSourceDto;
  input: {
    mode: 'SAMPLES' | 'LIVE_SNAPSHOT';
    snapshotAt: string;
    inputHash: string;
    sampleCount: number;
    pointRefs: RuleDryRunPointRefDto[];
  };
  conditionTrace: RuleDryRunConditionTraceDto;
  triggerTrace: RuleDryRunTriggerTraceDto;
  actionTimeline: RuleDryRunActionStepDto[];
  warnings: RuleDryRunWarningDto[];
  evaluatedAt: string;
}

export interface RuleRunNowResponseDto {
  status: 'ADMITTED' | 'SKIPPED';
  executionId: string | null;
  versionId: string;
  triggerId: string | null;
  correlationId: string;
  reasonCode: string | null;
}

const DRY_RUN_RESULT_KEYS = new Set<string>([
  'schemaVersion',
  'traceVersion',
  'simulation',
  'workspaceId',
  'source',
  'input',
  'conditionTrace',
  'triggerTrace',
  'actionTimeline',
  'warnings',
  'evaluatedAt',
]);
const DRY_RUN_SOURCE_DRAFT_KEYS = new Set<string>(['kind', 'ruleId', 'revision']);
const DRY_RUN_SOURCE_PUBLISHED_KEYS = new Set<string>(['kind', 'ruleId', 'versionId']);
const DRY_RUN_INPUT_KEYS = new Set<string>(['mode', 'snapshotAt', 'inputHash', 'sampleCount', 'pointRefs']);
const DRY_RUN_POINT_REF_KEYS = new Set<string>(['deviceId', 'stream', 'envelopeId', 'pointIndex', 'receivedAt']);
const DRY_RUN_TRACE_KEYS = new Set<string>(['traceVersion', 'evaluationAt', 'rootTruth', 'nodes']);
const DRY_RUN_TRIGGER_KEYS = new Set<string>(['type', 'outcome', 'reasonCode']);
const DRY_RUN_STEP_KEYS = new Set<string>(['index', 'type', 'plannedAt', 'predictedOutcome', 'reasonCode', 'waitUntil']);
const DRY_RUN_WARNING_KEYS = new Set<string>(['code', 'severity', 'messageKey']);
const DRY_RUN_TRUTHS = new Set<string>(['TRUE', 'FALSE', 'UNKNOWN']);
const DRY_RUN_TOKEN_PATTERN = /^[A-Z][A-Z0-9_]{0,63}$/;
const SHA256_HEX_PATTERN = /^[a-f0-9]{64}$/;
const CONDITION_TRACE_PATH_PATTERN = /^\/conditions(?:\/children\/[0-7]){0,2}$/;

/**
 * Kiểm tra và chuẩn hóa payload gửi tới `POST /api/v1/rules/{id}/dry-run` (FEAT-TN-029).
 * Ràng buộc: chọn đúng 1 nguồn (`draft` XOR `versionId`), đúng 1 đầu vào (`liveSnapshot: true` XOR `samples`),
 * tối đa 1000 sample có `receivedAt` không giảm, giữ đúng quy tắc `GOOD`/`SERVER_TIME`/`NULL`, kích thước <= 64 KiB.
 * Input
 * Param: request — cấu hình mô phỏng người dùng chọn.
 * Param: deviceSources — map thiết bị đã nạp (dùng kiểm binding nếu mô phỏng draft).
 * Output: JSON payload sạch sẵn sàng gửi server.
 * Errors: ném `WorkspaceApiError(422|413)` với mã `SIMULATION_INPUT_INVALID` hoặc `VALIDATION_ERROR`.
 */
export function buildRuleDryRunPayload(
  request: RuleDryRunRequestInput,
  deviceSources?: ReadonlyMap<string, PinnedRuleDeviceSource>,
): Record<string, unknown> {
  const payload: Record<string, unknown> = {};
  if ('draft' in request) {
    payload.draft = buildRuleCreatePayload(request.draft, deviceSources);
  } else if ('versionId' in request) {
    if (!isContractUuid(request.versionId)) {
      throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/versionId', code: 'FORMAT' }]);
    }
    payload.versionId = request.versionId.toLowerCase();
  } else {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '', code: 'REQUIRED' }]);
  }

  if ('liveSnapshot' in request) {
    if (request.liveSnapshot !== true) {
      throw new WorkspaceApiError('SIMULATION_INPUT_INVALID', 422, [{ path: '/liveSnapshot', code: 'VALUE' }]);
    }
    payload.liveSnapshot = true;
  } else if ('samples' in request) {
    if (!Array.isArray(request.samples) || request.samples.length > MAX_DRY_RUN_SAMPLES) {
      throw new WorkspaceApiError('SIMULATION_INPUT_INVALID', 422, [{ path: '/samples', code: 'MAX_ITEMS' }]);
    }
    let previousReceivedMs = -Infinity;
    const normalizedSamples = request.samples.map((sample, idx) => {
      const path = `/samples/${idx}`;
      if (!isContractUuid(sample.deviceId) || typeof sample.stream !== 'string' || sample.stream.trim().length === 0) {
        throw new WorkspaceApiError('SIMULATION_INPUT_INVALID', 422, [{ path, code: 'FORMAT' }]);
      }
      if (!isUtcTimestamp(sample.receivedAt)) {
        throw new WorkspaceApiError('SIMULATION_INPUT_INVALID', 422, [{ path: `${path}/receivedAt`, code: 'FORMAT' }]);
      }
      const receivedMs = Date.parse(sample.receivedAt);
      // Không tự sắp xếp hoặc sửa timestamp đi lùi theo FEAT-TN-029 §8.3.
      if (receivedMs < previousReceivedMs) {
        throw new WorkspaceApiError('SIMULATION_INPUT_INVALID', 422, [{ path: `${path}/receivedAt`, code: 'NON_DECREASING' }]);
      }
      previousReceivedMs = receivedMs;

      if (sample.observedAt !== null && !isUtcTimestamp(sample.observedAt)) {
        throw new WorkspaceApiError('SIMULATION_INPUT_INVALID', 422, [{ path: `${path}/observedAt`, code: 'FORMAT' }]);
      }
      const scalarOk =
        sample.value === null
        || typeof sample.value === 'boolean'
        || typeof sample.value === 'string'
        || (typeof sample.value === 'number' && Number.isFinite(sample.value));
      if (!scalarOk) {
        throw new WorkspaceApiError('SIMULATION_INPUT_INVALID', 422, [{ path: `${path}/value`, code: 'TYPE' }]);
      }
      if (sample.quality === 'GOOD') {
        if (sample.timeBasis !== 'DEVICE' || sample.observedAt === null || sample.value === null) {
          throw new WorkspaceApiError('SIMULATION_INPUT_INVALID', 422, [{ path, code: 'QUALITY_MISMATCH' }]);
        }
      } else if (sample.quality === 'SERVER_TIME') {
        if (sample.timeBasis !== 'SERVER' || sample.value === null) {
          throw new WorkspaceApiError('SIMULATION_INPUT_INVALID', 422, [{ path, code: 'QUALITY_MISMATCH' }]);
        }
      } else if (sample.quality === 'NULL') {
        if (sample.value !== null) {
          throw new WorkspaceApiError('SIMULATION_INPUT_INVALID', 422, [{ path, code: 'QUALITY_MISMATCH' }]);
        }
      } else {
        throw new WorkspaceApiError('SIMULATION_INPUT_INVALID', 422, [{ path: `${path}/quality`, code: 'ENUM' }]);
      }

      return {
        deviceId: sample.deviceId.toLowerCase(),
        stream: sample.stream.trim(),
        receivedAt: sample.receivedAt,
        observedAt: sample.observedAt,
        quality: sample.quality,
        timeBasis: sample.timeBasis,
        value: sample.value,
      };
    });
    payload.samples = normalizedSamples;
  } else {
    throw new WorkspaceApiError('SIMULATION_INPUT_INVALID', 422, [{ path: '', code: 'REQUIRED' }]);
  }

  if (request.simulatedClock !== undefined) {
    if (!isUtcTimestamp(request.simulatedClock)) {
      throw new WorkspaceApiError('SIMULATION_INPUT_INVALID', 422, [{ path: '/simulatedClock', code: 'FORMAT' }]);
    }
    payload.simulatedClock = request.simulatedClock;
  }

  const byteSize = new TextEncoder().encode(JSON.stringify(payload)).length;
  if (byteSize > MAX_REST_BODY_BYTES) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 413, [{ path: '', code: 'BODY_TOO_LARGE' }]);
  }
  return payload;
}

/**
 * Parse một node trong `conditionTrace.nodes` theo `condition-trace.v1.json`.
 * Input
 * Param: raw — đối tượng JSON node trong DFS trace.
 * Output: `RuleConditionTraceNodeDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai loại, sai path hoặc sai schema `inputRef`.
 */
function parseConditionTraceNode(raw: unknown): RuleConditionTraceNodeDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (
    typeof raw.path !== 'string'
    || !CONDITION_TRACE_PATH_PATTERN.test(raw.path)
    || typeof raw.kind !== 'string'
    || typeof raw.truth !== 'string'
    || !DRY_RUN_TRUTHS.has(raw.truth)
    || typeof raw.reasonCode !== 'string'
    || !DRY_RUN_TOKEN_PATTERN.test(raw.reasonCode)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  if (raw.kind === 'AND' || raw.kind === 'OR') {
    assertAllowedKeys(raw, new Set(['path', 'kind', 'truth', 'reasonCode']));
    return {
      path: raw.path,
      kind: raw.kind,
      truth: raw.truth as DryRunTruth,
      reasonCode: raw.reasonCode,
    };
  }

  assertAllowedKeys(raw, new Set(['path', 'kind', 'truth', 'reasonCode', 'inputRef']));
  if (!isJsonRecord(raw.inputRef)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (raw.kind === 'VALUE') {
    assertAllowedKeys(raw.inputRef, new Set(['kind', 'deviceId', 'stream']));
    if (raw.inputRef.kind !== 'STREAM' || !isContractUuid(raw.inputRef.deviceId) || typeof raw.inputRef.stream !== 'string') {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    return {
      path: raw.path,
      kind: 'VALUE',
      truth: raw.truth as DryRunTruth,
      reasonCode: raw.reasonCode,
      inputRef: { kind: 'STREAM', deviceId: raw.inputRef.deviceId, stream: raw.inputRef.stream },
    };
  }
  if (raw.kind === 'DEVICE_STATE') {
    assertAllowedKeys(raw.inputRef, new Set(['kind', 'deviceId']));
    if (raw.inputRef.kind !== 'DEVICE' || !isContractUuid(raw.inputRef.deviceId)) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    return {
      path: raw.path,
      kind: 'DEVICE_STATE',
      truth: raw.truth as DryRunTruth,
      reasonCode: raw.reasonCode,
      inputRef: { kind: 'DEVICE', deviceId: raw.inputRef.deviceId },
    };
  }
  if (raw.kind === 'TIME_WINDOW') {
    assertAllowedKeys(raw.inputRef, new Set(['kind', 'timezone']));
    if (raw.inputRef.kind !== 'TIMEZONE' || typeof raw.inputRef.timezone !== 'string' || raw.inputRef.timezone.length === 0) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    return {
      path: raw.path,
      kind: 'TIME_WINDOW',
      truth: raw.truth as DryRunTruth,
      reasonCode: raw.reasonCode,
      inputRef: { kind: 'TIMEZONE', timezone: raw.inputRef.timezone },
    };
  }
  throw new WorkspaceApiError('PROTOCOL_ERROR');
}

/**
 * Parse phản hồi 200 của `POST /api/v1/rules/{id}/dry-run` theo `dry-run.v1.json`.
 * Yêu cầu bắt buộc `simulation === true` và khớp `expectedWorkspaceId` để tránh nhầm với execution thật.
 * Input
 * Param: raw — JSON body từ server.
 * Param: expectedWorkspaceId — UUID workspace hiện hành.
 * Output: `RuleDryRunResultDto` đã kiểm toàn vẹn schema.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu `simulation: true`, sai workspace hoặc sai cấu trúc trace.
 */
export function parseRuleDryRunResult(raw: unknown, expectedWorkspaceId: string): RuleDryRunResultDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, DRY_RUN_RESULT_KEYS);
  if (
    raw.schemaVersion !== 1
    || raw.traceVersion !== 1
    || raw.simulation !== true
    || !isContractUuid(raw.workspaceId)
    || raw.workspaceId.toLowerCase() !== expectedWorkspaceId.toLowerCase()
    || !isUtcTimestamp(raw.evaluatedAt)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  if (!isJsonRecord(raw.source) || !isContractUuid(raw.source.ruleId)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  let source: RuleDryRunSourceDto;
  if (raw.source.kind === 'DRAFT') {
    assertAllowedKeys(raw.source, DRY_RUN_SOURCE_DRAFT_KEYS);
    if (!isPositiveInt(raw.source.revision)) throw new WorkspaceApiError('PROTOCOL_ERROR');
    source = { kind: 'DRAFT', ruleId: raw.source.ruleId, revision: raw.source.revision };
  } else if (raw.source.kind === 'PUBLISHED') {
    assertAllowedKeys(raw.source, DRY_RUN_SOURCE_PUBLISHED_KEYS);
    if (!isContractUuid(raw.source.versionId)) throw new WorkspaceApiError('PROTOCOL_ERROR');
    source = { kind: 'PUBLISHED', ruleId: raw.source.ruleId, versionId: raw.source.versionId };
  } else {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  if (!isJsonRecord(raw.input)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw.input, DRY_RUN_INPUT_KEYS);
  if (
    (raw.input.mode !== 'SAMPLES' && raw.input.mode !== 'LIVE_SNAPSHOT')
    || !isUtcTimestamp(raw.input.snapshotAt)
    || typeof raw.input.inputHash !== 'string'
    || !SHA256_HEX_PATTERN.test(raw.input.inputHash)
    || !isNonNegativeInt(raw.input.sampleCount)
    || raw.input.sampleCount > MAX_DRY_RUN_SAMPLES
    || !Array.isArray(raw.input.pointRefs)
    || raw.input.pointRefs.length > MAX_DRY_RUN_SAMPLES
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const pointRefs: RuleDryRunPointRefDto[] = raw.input.pointRefs.map((ref) => {
    if (!isJsonRecord(ref)) throw new WorkspaceApiError('PROTOCOL_ERROR');
    assertAllowedKeys(ref, DRY_RUN_POINT_REF_KEYS);
    if (
      !isContractUuid(ref.deviceId)
      || typeof ref.stream !== 'string'
      || ref.stream.length === 0
      || !isContractUuid(ref.envelopeId)
      || !isNonNegativeInt(ref.pointIndex)
      || ref.pointIndex > 9
      || !isUtcTimestamp(ref.receivedAt)
    ) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    return {
      deviceId: ref.deviceId,
      stream: ref.stream,
      envelopeId: ref.envelopeId,
      pointIndex: ref.pointIndex,
      receivedAt: ref.receivedAt,
    };
  });

  if (!isJsonRecord(raw.conditionTrace)) throw new WorkspaceApiError('PROTOCOL_ERROR');
  assertAllowedKeys(raw.conditionTrace, DRY_RUN_TRACE_KEYS);
  if (
    raw.conditionTrace.traceVersion !== 1
    || !isUtcTimestamp(raw.conditionTrace.evaluationAt)
    || typeof raw.conditionTrace.rootTruth !== 'string'
    || !DRY_RUN_TRUTHS.has(raw.conditionTrace.rootTruth)
    || !Array.isArray(raw.conditionTrace.nodes)
    || raw.conditionTrace.nodes.length < 1
    || raw.conditionTrace.nodes.length > 17
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const nodes = raw.conditionTrace.nodes.map(parseConditionTraceNode);

  if (!isJsonRecord(raw.triggerTrace)) throw new WorkspaceApiError('PROTOCOL_ERROR');
  assertAllowedKeys(raw.triggerTrace, DRY_RUN_TRIGGER_KEYS);
  if (
    !['MANUAL', 'THRESHOLD', 'SCHEDULE', 'CONNECTIVITY'].includes(String(raw.triggerTrace.type))
    || !['ELIGIBLE', 'INELIGIBLE', 'UNKNOWN'].includes(String(raw.triggerTrace.outcome))
    || typeof raw.triggerTrace.reasonCode !== 'string'
    || !DRY_RUN_TOKEN_PATTERN.test(raw.triggerTrace.reasonCode)
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  if (!Array.isArray(raw.actionTimeline) || raw.actionTimeline.length > MAX_RULE_ACTIONS) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const actionTimeline: RuleDryRunActionStepDto[] = raw.actionTimeline.map((step) => {
    if (!isJsonRecord(step)) throw new WorkspaceApiError('PROTOCOL_ERROR');
    assertAllowedKeys(step, DRY_RUN_STEP_KEYS);
    if (
      !isNonNegativeInt(step.index)
      || step.index > MAX_RULE_ACTIONS - 1
      || !['SET_VALUE', 'WAIT', 'NOTIFY'].includes(String(step.type))
      || !isUtcTimestamp(step.plannedAt)
      || !['WOULD_ADMIT', 'WOULD_SKIP', 'WOULD_WAIT', 'WOULD_FAIL'].includes(String(step.predictedOutcome))
      || typeof step.reasonCode !== 'string'
      || !DRY_RUN_TOKEN_PATTERN.test(step.reasonCode)
    ) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    if (step.predictedOutcome === 'WOULD_WAIT') {
      if (step.type !== 'WAIT' || !isUtcTimestamp(step.waitUntil)) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
    } else if (step.waitUntil !== undefined) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    return {
      index: step.index,
      type: step.type as RuleActionDto['type'],
      plannedAt: step.plannedAt,
      predictedOutcome: step.predictedOutcome as DryRunActionPredictedOutcome,
      reasonCode: step.reasonCode,
      ...(step.waitUntil !== undefined ? { waitUntil: step.waitUntil } : {}),
    };
  });

  if (!Array.isArray(raw.warnings) || raw.warnings.length > 32) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const warnings: RuleDryRunWarningDto[] = raw.warnings.map((warn) => {
    if (!isJsonRecord(warn)) throw new WorkspaceApiError('PROTOCOL_ERROR');
    assertAllowedKeys(warn, DRY_RUN_WARNING_KEYS);
    if (
      typeof warn.code !== 'string'
      || !DRY_RUN_TOKEN_PATTERN.test(warn.code)
      || (warn.severity !== 'INFO' && warn.severity !== 'WARNING')
      || typeof warn.messageKey !== 'string'
      || warn.messageKey.length === 0
      || warn.messageKey.length > 128
    ) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    return {
      code: warn.code,
      severity: warn.severity,
      messageKey: warn.messageKey,
    };
  });

  return {
    schemaVersion: 1,
    traceVersion: 1,
    simulation: true,
    workspaceId: raw.workspaceId,
    source,
    input: {
      mode: raw.input.mode,
      snapshotAt: raw.input.snapshotAt,
      inputHash: raw.input.inputHash,
      sampleCount: raw.input.sampleCount,
      pointRefs,
    },
    conditionTrace: {
      traceVersion: 1,
      evaluationAt: raw.conditionTrace.evaluationAt,
      rootTruth: raw.conditionTrace.rootTruth as DryRunTruth,
      nodes,
    },
    triggerTrace: {
      type: raw.triggerTrace.type as RuleTriggerDto['type'],
      outcome: raw.triggerTrace.outcome as DryRunTriggerOutcome,
      reasonCode: raw.triggerTrace.reasonCode,
    },
    actionTimeline,
    warnings,
    evaluatedAt: raw.evaluatedAt,
  };
}

/**
 * Parse phản hồi 202 của `POST /api/v1/rules/{id}/run` (RunNow FEAT-TN-030).
 * Input
 * Param: raw — JSON body từ backend (trạng thái ADMITTED hoặc SKIPPED).
 * Output: `RuleRunNowResponseDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu trường định danh hoặc status lạ.
 */
export function parseRuleRunNowResponse(raw: unknown): RuleRunNowResponseDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, new Set(['executionId', 'status', 'versionId', 'triggerId', 'correlationId', 'reasonCode']));
  if (
    (raw.status !== 'ADMITTED' && raw.status !== 'SKIPPED')
    || !isContractUuid(raw.versionId)
    || !(raw.executionId === undefined || raw.executionId === null || isContractUuid(raw.executionId))
    || !(raw.triggerId === undefined || raw.triggerId === null || isContractUuid(raw.triggerId))
    || !isContractUuid(raw.correlationId)
    || !(raw.reasonCode === undefined || raw.reasonCode === null || typeof raw.reasonCode === 'string')
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (raw.status === 'ADMITTED' && !isContractUuid(raw.executionId)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    status: raw.status,
    executionId: raw.executionId ?? null,
    versionId: raw.versionId,
    triggerId: raw.triggerId ?? null,
    correlationId: raw.correlationId,
    reasonCode: raw.reasonCode ?? null,
  };
}
