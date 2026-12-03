import {
  assertAllowedKeys,
  isContractUuid,
  isJsonRecord,
  isUtcTimestamp,
  WorkspaceApiError,
} from '../workspace/workspaceApi.ts';
import {
  canonicalDecimalIdentity,
  getCommandSafeValueDescriptor,
  getStreamDefaultDescriptor,
  getStreamEnumDescriptors,
  parseStreamOutput,
  parseTemplateCommand,
  type StreamOutputDto,
  type TemplateCommandDto,
} from '../templates/templateContract.ts';
import {
  parseDeviceDto,
  type DeviceDto,
} from './deviceContract.ts';
import type { Workspace } from '../auth/api.ts';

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

export interface DeviceControlSyncState {
  isSynced: boolean;
  hasControlPermission: boolean;
  clockEligible: boolean;
}

export type DeviceControlBlockReason =
  | 'NO_PERMISSION'
  | 'NOT_SYNCED'
  | 'LIFECYCLE_NOT_ACTIVE'
  | 'CONNECTIVITY_UNKNOWN'
  | 'DEVICE_OFFLINE'
  | 'CREDENTIAL_NOT_ACTIVE'
  | 'OTA_MAINTENANCE'
  | 'CLOCK_NOT_ELIGIBLE'
  | 'NO_CAPABILITIES';

export interface DeviceControlEligibility {
  eligible: boolean;
  reasons: DeviceControlBlockReason[];
}

export interface DeviceDetailBlockedDependency {
  capability: 'LATEST_TELEMETRY' | 'COMMAND_DISPATCH';
  status: 'BLOCKED_DEPENDENCY';
  endpoint: string;
  reason: string;
}

export interface DeviceDetailCacheKeyInput {
  accountId: string;
  contextId: string;
  workspaceId: string;
  deviceId: string;
  templateVersionId: string;
}

export interface DeviceDetailClientState {
  generation: number;
  workspaceId: string;
  deviceId: string;
  status: 'idle' | 'loading' | 'ready' | 'error';
  detail: DeviceDetailDto | null;
  errorCode: string;
  errorMessage: string;
}

export type DeepLinkWorkspaceAssessment =
  | { kind: 'SAME_WORKSPACE'; workspaceId: string }
  | { kind: 'SWITCH_REQUIRED'; targetWorkspace: Workspace }
  | { kind: 'NOT_PERMITTED' };

// Các năng lực 010 chưa có endpoint tương ứng trên origin/dev; ghi BLOCKED_DEPENDENCY và không mock fallback.
export const DEVICE_010_BLOCKED_CAPABILITIES: Record<
  'latestTelemetry' | 'commandDispatch',
  DeviceDetailBlockedDependency
> = {
  latestTelemetry: {
    capability: 'LATEST_TELEMETRY',
    status: 'BLOCKED_DEPENDENCY',
    endpoint: 'GET /api/v1/devices/{id}/telemetry/latest',
    reason: 'Endpoint telemetry latest (FEAT-TN-012/013) chưa có trên origin/dev; không tạo dữ liệu telemetry giả.',
  },
  commandDispatch: {
    capability: 'COMMAND_DISPATCH',
    status: 'BLOCKED_DEPENDENCY',
    endpoint: 'POST /api/v1/devices/{id}/commands',
    reason: 'Endpoint gửi lệnh điều khiển (FEAT-TN-016) chưa có trên origin/dev; giữ khóa nút thao tác.',
  },
};

const DEVICE_DETAIL_KEYS = new Set<string>([
  'id',
  'workspaceId',
  'ownerId',
  'templateVersionId',
  'serial',
  'name',
  'model',
  'room',
  'tags',
  'lifecycle',
  'connectivity',
  'lastSeen',
  'firmwareVersion',
  'firmwareDigest',
  'hardwareRevision',
  'credentialStatus',
  'maintenance',
  'capabilities',
  'revision',
  'createdAt',
  'updatedAt',
  'templateSnapshot',
  'snapshotAt',
]);

const BASE_DEVICE_KEYS = new Set<string>([
  'id',
  'workspaceId',
  'ownerId',
  'templateVersionId',
  'serial',
  'name',
  'model',
  'room',
  'tags',
  'lifecycle',
  'connectivity',
  'lastSeen',
  'firmwareVersion',
  'firmwareDigest',
  'hardwareRevision',
  'credentialStatus',
  'maintenance',
  'capabilities',
  'revision',
  'createdAt',
  'updatedAt',
]);

const SNAPSHOT_KEYS = new Set<string>(['id', 'schemaVersion', 'model', 'streams', 'commands']);

// Danh sách field credential/secret cấm tuyệt đối trong mọi payload chi tiết thiết bị theo contract-testing.
const FORBIDDEN_SECRET_KEYS = new Set<string>([
  'password',
  'username',
  'clientid',
  'token',
  'secret',
  'fingerprint',
  'escrowciphertext',
  'brokeradmin',
]);

const MAX_DETAIL_JSON_DEPTH = 64;
const RFC8259_NUMBER_PREFIX_PATTERN = /-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/y;

/**
 * Bao bọc token số JSON thô tại các slot scalar của `DeviceDetailDTO` để giữ nguyên hiển thị
 * cho số ngoài miền float64 (ví dụ `2^53 + 1` hoặc `1e309`) trước khi JS `Number` làm tròn.
 */
class DetailExactNumberToken {
  constructor(
    public readonly raw: string,
    public readonly safeFinite: number | undefined,
    public readonly canonical: string,
  ) {}
}

// Lưu bảng hiển thị scalar nguyên bản theo từng object `DeviceDetailDto` hoặc `StreamOutputDto`/`TemplateCommandDto`.
const DETAIL_COMMAND_DISPLAY_META = new WeakMap<TemplateCommandDto, string>();
const DETAIL_STREAM_DEFAULT_DISPLAY_META = new WeakMap<StreamOutputDto, string>();
const DETAIL_STREAM_ENUM_DISPLAY_META = new WeakMap<StreamOutputDto, string[]>();

/**
 * Kiểm tra đệ quy để đảm bảo response chi tiết thiết bị không bao giờ rò trường bí mật hoặc credential broker.
 * Input
 * Param: value — nút JSON bất kỳ trong payload chi tiết.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu phát hiện key thuộc danh sách cấm.
 */
function assertNoForbiddenSecretFields(value: unknown): void {
  if (Array.isArray(value)) {
    for (const item of value) assertNoForbiddenSecretFields(item);
    return;
  }
  if (!isJsonRecord(value)) return;
  for (const [key, child] of Object.entries(value)) {
    const normalized = key.replaceAll('_', '').toLowerCase();
    if (FORBIDDEN_SECRET_KEYS.has(normalized) || normalized.endsWith('secret')) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
    assertNoForbiddenSecretFields(child);
  }
}

/**
 * Giải mã chuỗi JSON UTF-8 thô của `GET /api/v1/devices/{id}` theo RFC 8259,
 * chặn trùng key/vượt độ sâu và giữ `DetailExactNumberToken` ở các slot scalar của snapshot và capabilities.
 * Input
 * Param: rawText — chuỗi JSON nguyên bản từ HTTP response body.
 * Output: cây dữ liệu kèm `DetailExactNumberToken` tại các slot scalar được phép.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu JSON hỏng, trùng khóa hoặc quá sâu.
 */
export function parseDeviceDetailJsonText(rawText: string): unknown {
  let pos = 0;
  const len = rawText.length;

  /** Bỏ qua khoảng trắng JSON hợp lệ (space, tab, LF, CR). */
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

  /** Đọc chuỗi JSON đúng chuẩn RFC 8259. */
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
      if (ch < 0x20) throw new WorkspaceApiError('PROTOCOL_ERROR');
      pos += 1;
    }
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  /** Đọc số RFC 8259 và giữ token gốc khi đang nằm ở slot scalar của capability/stream. */
  function readNumber(preserveExact: boolean): number | DetailExactNumberToken {
    RFC8259_NUMBER_PREFIX_PATTERN.lastIndex = pos;
    const match = RFC8259_NUMBER_PREFIX_PATTERN.exec(rawText);
    if (!match) throw new WorkspaceApiError('PROTOCOL_ERROR');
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
    const num = Number(token);
    if (preserveExact) {
      const canonical = canonicalDecimalIdentity(token);
      if (!canonical) throw new WorkspaceApiError('PROTOCOL_ERROR');
      const normalized = Object.is(num, -0) ? 0 : num;
      const safeFinite =
        Number.isFinite(normalized)
        && (normalized !== 0 || canonical === '0')
        && (!Number.isInteger(normalized) || Number.isSafeInteger(normalized))
        && canonicalDecimalIdentity(String(normalized)) === canonical
          ? normalized
          : undefined;
      return new DetailExactNumberToken(token, safeFinite, canonical);
    }
    return num;
  }

  type ScanCtx = 'root' | 'snapshot' | 'stream' | 'enumValues' | 'command' | 'other';

  /** Giải mã đệ quy giữ ngữ cảnh đường dẫn để chỉ bọc token ở slot scalar mục tiêu. */
  function parseValue(depth: number, ctx: ScanCtx, keyName: string): unknown {
    if (depth > MAX_DETAIL_JSON_DEPTH) throw new WorkspaceApiError('PROTOCOL_ERROR');
    skipWs();
    if (pos >= len) throw new WorkspaceApiError('PROTOCOL_ERROR');
    const ch = rawText.charCodeAt(pos);
    if (ch === 0x22) return readString();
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
        if (pos >= len || rawText.charCodeAt(pos) !== 0x22) throw new WorkspaceApiError('PROTOCOL_ERROR');
        const propKey = readString();
        if (Object.prototype.hasOwnProperty.call(obj, propKey)) {
          throw new WorkspaceApiError('PROTOCOL_ERROR');
        }
        skipWs();
        if (pos >= len || rawText.charCodeAt(pos) !== 0x3a) throw new WorkspaceApiError('PROTOCOL_ERROR');
        pos += 1;
        const childCtx: ScanCtx =
          ctx === 'root' && propKey === 'templateSnapshot' ? 'snapshot' : ctx;
        const val = parseValue(depth + 1, childCtx, propKey);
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
      let elemCtx: ScanCtx = 'other';
      if ((ctx === 'root' && keyName === 'capabilities') || (ctx === 'snapshot' && keyName === 'commands')) {
        elemCtx = 'command';
      } else if (ctx === 'snapshot' && keyName === 'streams') {
        elemCtx = 'stream';
      } else if (ctx === 'stream' && keyName === 'enumValues') {
        elemCtx = 'enumValues';
      }
      while (pos < len) {
        arr.push(parseValue(depth + 1, elemCtx, ''));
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
      const preserve =
        ctx === 'enumValues'
        || (ctx === 'stream' && keyName === 'default')
        || (ctx === 'command' && keyName === 'safeValue');
      return readNumber(preserve);
    }
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  const root = parseValue(0, 'root', '');
  skipWs();
  if (pos !== len) throw new WorkspaceApiError('PROTOCOL_ERROR');
  return root;
}

/**
 * Chuyển đổi một phần tử `Command` có thể chứa `DetailExactNumberToken` sang `TemplateCommandDto`
 * và lưu lại chuỗi số nguyên bản để hiển thị không mất độ chính xác.
 * Input
 * Param: raw — đối tượng command từ `capabilities` hoặc `templateSnapshot.commands`.
 * Output: `TemplateCommandDto` đã qua kiểm tra schema.
 */
function parseDetailCommandWithExactMeta(raw: unknown): TemplateCommandDto {
  if (!isJsonRecord(raw)) throw new WorkspaceApiError('PROTOCOL_ERROR');
  const safeVal = raw.safeValue;
  if (safeVal instanceof DetailExactNumberToken) {
    const parsed = parseTemplateCommand({
      ...raw,
      safeValue: safeVal.safeFinite ?? 0,
    });
    const hydrated: TemplateCommandDto = {
      ...parsed,
      safeValue: safeVal.safeFinite ?? safeVal.raw,
    };
    DETAIL_COMMAND_DISPLAY_META.set(hydrated, safeVal.raw);
    return hydrated;
  }
  return parseTemplateCommand(raw);
}

/**
 * Chuyển đổi một `StreamOutput` có thể chứa `DetailExactNumberToken` ở `default` hoặc `enumValues`
 * sang `StreamOutputDto` chuẩn, giữ danh sách chuỗi hiển thị nguyên bản.
 * Input
 * Param: raw — phần tử stream trong `templateSnapshot.streams`.
 * Output: `StreamOutputDto` hợp lệ.
 */
function parseDetailStreamWithExactMeta(raw: unknown): StreamOutputDto {
  if (!isJsonRecord(raw)) throw new WorkspaceApiError('PROTOCOL_ERROR');
  const cloned: Record<string, unknown> = { ...raw };
  let defaultRawToken: string | undefined;
  let enumRawTokens: string[] | undefined;

  if (raw.default instanceof DetailExactNumberToken) {
    defaultRawToken = raw.default.raw;
    cloned.default = raw.default.safeFinite ?? 0;
  }
  if (Array.isArray(raw.enumValues)) {
    const seen = new Set<string>();
    const safeForSchema: Array<string | number> = [];
    const tokens: string[] = [];
    for (const item of raw.enumValues) {
      if (item instanceof DetailExactNumberToken) {
        const id = `n:${item.canonical}`;
        if (seen.has(id)) throw new WorkspaceApiError('PROTOCOL_ERROR');
        seen.add(id);
        tokens.push(item.raw);
        safeForSchema.push(item.safeFinite ?? item.raw);
      } else if (typeof item === 'string') {
        const id = `s:${item}`;
        if (seen.has(id)) throw new WorkspaceApiError('PROTOCOL_ERROR');
        seen.add(id);
        tokens.push(item);
        safeForSchema.push(item);
      } else if (typeof item === 'number' && Number.isFinite(item)) {
        const canonical = canonicalDecimalIdentity(Object.is(item, -0) ? '0' : String(item));
        if (!canonical) throw new WorkspaceApiError('PROTOCOL_ERROR');
        const id = `n:${canonical}`;
        if (seen.has(id)) throw new WorkspaceApiError('PROTOCOL_ERROR');
        seen.add(id);
        tokens.push(Object.is(item, -0) ? '0' : String(item));
        safeForSchema.push(Object.is(item, -0) ? 0 : item);
      } else {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
    }
    cloned.enumValues = safeForSchema;
    enumRawTokens = tokens;
  }

  const parsed = parseStreamOutput(cloned);
  if (defaultRawToken !== undefined) {
    parsed.default = raw.default instanceof DetailExactNumberToken
      ? (raw.default.safeFinite ?? raw.default.raw)
      : parsed.default;
    DETAIL_STREAM_DEFAULT_DISPLAY_META.set(parsed, defaultRawToken);
  }
  if (enumRawTokens !== undefined) {
    DETAIL_STREAM_ENUM_DISPLAY_META.set(parsed, enumRawTokens);
  }
  return parsed;
}

/**
 * Lấy chuỗi hiển thị chuẩn xác cho `safeValue` của capability trong `DeviceDetailDto`.
 * Input
 * Param: command — lệnh `SET_VALUE` thuộc `DeviceDetailDto`.
 * Output: chuỗi hiển thị chính xác (giữ nguyên literal số lớn nếu có).
 */
export function getDetailCommandSafeValueDisplay(command: TemplateCommandDto): string {
  const exact = DETAIL_COMMAND_DISPLAY_META.get(command);
  if (exact !== undefined) return exact;
  return getCommandSafeValueDescriptor(command).display;
}

/**
 * Lấy chuỗi hiển thị chuẩn xác cho `default` của một stream trong `templateSnapshot`.
 * Input
 * Param: stream — stream đã parse trong `DeviceDetailDto.templateSnapshot.streams`.
 * Output: chuỗi hiển thị hoặc `null` nếu stream không khai báo default.
 */
export function getDetailStreamDefaultDisplay(stream: StreamOutputDto): string | null {
  const exact = DETAIL_STREAM_DEFAULT_DISPLAY_META.get(stream);
  if (exact !== undefined) return exact;
  return getStreamDefaultDescriptor(stream)?.display ?? null;
}

/**
 * Lấy danh sách chuỗi hiển thị các phần tử `enumValues` của stream trong `templateSnapshot`.
 * Input
 * Param: stream — stream thuộc `templateSnapshot.streams`.
 * Output: mảng chuỗi giữ nguyên thứ tự và token số lịch sử nếu có.
 */
export function getDetailStreamEnumDisplays(stream: StreamOutputDto): string[] {
  const exact = DETAIL_STREAM_ENUM_DISPLAY_META.get(stream);
  if (exact !== undefined) return [...exact];
  return getStreamEnumDescriptors(stream).map(
    /** Chuyển descriptor sang chuỗi hiển thị gốc không mất độ chính xác. */
    (d) => d.display,
  );
}

/**
 * Parse và xác thực toàn bộ phản hồi `DeviceDetailDTO` từ `GET /api/v1/devices/{id}` theo `device-detail.v1.json`.
 * Kiểm tra pin `templateSnapshot.id === templateVersionId`, khớp `model`, đồng nhất `commands` với `capabilities`,
 * và từ chối mọi trường secret/credential.
 * Input
 * Param: raw — đối tượng JSON đã decode từ response body.
 * Output: `DeviceDetailDto` hoàn chỉnh, an toàn để hiển thị.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu trường, lệch pin hoặc có secret.
 */
export function parseDeviceDetailDto(raw: unknown): DeviceDetailDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, DEVICE_DETAIL_KEYS);
  assertNoForbiddenSecretFields(raw);

  if (!isJsonRecord(raw.templateSnapshot) || !isUtcTimestamp(raw.snapshotAt)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  // Tách phần base FEAT-TN-007 để kiểm tra qua `parseDeviceDto` dùng chung, thay safeValue token trước nếu cần.
  const baseRaw: Record<string, unknown> = {};
  for (const key of BASE_DEVICE_KEYS) {
    if (key in raw) {
      baseRaw[key] = raw[key];
    }
  }
  const rawCapabilities = Array.isArray(raw.capabilities) ? raw.capabilities : null;
  if (!rawCapabilities) throw new WorkspaceApiError('PROTOCOL_ERROR');
  const hydratedCapabilities = rawCapabilities.map(parseDetailCommandWithExactMeta);
  baseRaw.capabilities = hydratedCapabilities.map(
    /** Chuẩn hóa bản sao phục vụ validator base trong `deviceContract.ts`. */
    (c) => ({
      type: c.type,
      stream: c.stream,
      safeValue: typeof c.safeValue === 'string' || typeof c.safeValue === 'boolean' || typeof c.safeValue === 'number'
        ? c.safeValue
        : 0,
    }),
  );
  const baseDevice = parseDeviceDto(baseRaw);

  const snapRaw = raw.templateSnapshot;
  assertAllowedKeys(snapRaw, SNAPSHOT_KEYS);
  if (
    !isContractUuid(snapRaw.id)
    || snapRaw.id !== baseDevice.templateVersionId
    || snapRaw.schemaVersion !== 1
    || snapRaw.model !== baseDevice.model
    || !Array.isArray(snapRaw.streams)
    || snapRaw.streams.length < 1
    || snapRaw.streams.length > 64
    || !Array.isArray(snapRaw.commands)
    || snapRaw.commands.length > 64
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  const streams = snapRaw.streams.map(parseDetailStreamWithExactMeta);
  const commands = snapRaw.commands.map(parseDetailCommandWithExactMeta);

  // Bảo đảm `capabilities` trên Device khớp với `templateSnapshot.commands` đã pin theo hợp đồng 010.
  if (commands.length !== hydratedCapabilities.length) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  for (let i = 0; i < commands.length; i += 1) {
    if (
      commands[i].type !== hydratedCapabilities[i].type
      || commands[i].stream !== hydratedCapabilities[i].stream
      || getDetailCommandSafeValueDisplay(commands[i]) !== getDetailCommandSafeValueDisplay(hydratedCapabilities[i])
    ) {
      throw new WorkspaceApiError('PROTOCOL_ERROR');
    }
  }

  return {
    ...baseDevice,
    capabilities: hydratedCapabilities,
    templateSnapshot: {
      id: snapRaw.id,
      schemaVersion: 1,
      model: snapRaw.model,
      streams,
      commands,
    },
    snapshotAt: raw.snapshotAt,
  };
}

/**
 * Đánh giá điều kiện cho phép mở UI điều khiển theo `FEAT-TN-010` §8.5 & §18.8:
 * yêu cầu đủ quyền, đã sync sau WS ACK, lifecycle ACTIVE, connectivity ONLINE (không coi UNKNOWN là ONLINE),
 * credentialStatus ACTIVE, maintenance NONE, đồng hồ hợp lệ và có capability.
 * Không cấm toàn cục chỉ vì một sensor khác đang stale (`UT-DETAIL-006`).
 * Input
 * Param: detail — DTO chi tiết thiết bị hiện hành.
 * Param: syncState — trạng thái quyền, đồng bộ realtime và điều kiện đồng hồ của phiên.
 * Output: kết quả `{ eligible, reasons }` giải thích tường minh các lý do khóa control.
 */
export function evaluateDeviceControlEligibility(
  detail: Pick<DeviceDetailDto, 'lifecycle' | 'connectivity' | 'credentialStatus' | 'maintenance' | 'capabilities'>,
  syncState: DeviceControlSyncState,
): DeviceControlEligibility {
  const reasons: DeviceControlBlockReason[] = [];

  if (!syncState.hasControlPermission) reasons.push('NO_PERMISSION');
  if (!syncState.isSynced) reasons.push('NOT_SYNCED');
  if (detail.lifecycle !== 'ACTIVE') reasons.push('LIFECYCLE_NOT_ACTIVE');
  if (detail.connectivity === 'UNKNOWN') reasons.push('CONNECTIVITY_UNKNOWN');
  else if (detail.connectivity !== 'ONLINE') reasons.push('DEVICE_OFFLINE');
  if (detail.credentialStatus !== 'ACTIVE') reasons.push('CREDENTIAL_NOT_ACTIVE');
  if (detail.maintenance !== 'NONE') reasons.push('OTA_MAINTENANCE');
  if (!syncState.clockEligible) reasons.push('CLOCK_NOT_ELIGIBLE');
  if (detail.capabilities.length === 0) reasons.push('NO_CAPABILITIES');

  return {
    eligible: reasons.length === 0,
    reasons,
  };
}

/**
 * Tạo khóa cache trong RAM gắn chặt account/session/workspace/device/templateVersionId;
 * tuyệt đối không lưu dữ liệu detail vào Web Storage (`Cache-Control: private, no-store`).
 * Input
 * Param: input — bộ định danh ngữ cảnh hiện hành.
 * Output: chuỗi khóa cache phân tách rạch ròi theo workspace và phiên bản schema pin.
 */
export function buildDeviceDetailCacheKey(input: DeviceDetailCacheKeyInput): string {
  return [
    input.accountId,
    input.contextId,
    input.workspaceId,
    input.deviceId,
    input.templateVersionId,
  ].join(':');
}

/**
 * Đánh giá điều hướng deep link thiết bị thuộc workspace B khi người dùng đang đứng ở workspace A (`E2` / `MB-DETAIL-004`):
 * chỉ kiểm tra danh sách workspace được phép hiện có, không bao giờ prefetch API thiết bị ở B khi chưa chuyển ngữ cảnh.
 * Input
 * Param: params — `currentWorkspaceId`, `targetWorkspaceId` và danh sách workspace đang được phép.
 * Output: quyết định `SAME_WORKSPACE`, `SWITCH_REQUIRED` hoặc `NOT_PERMITTED`.
 */
export function assessDeepLinkWorkspaceTarget(params: {
  currentWorkspaceId: string;
  targetWorkspaceId: string;
  permittedWorkspaces: readonly Workspace[];
}): DeepLinkWorkspaceAssessment {
  if (!isContractUuid(params.targetWorkspaceId)) {
    return { kind: 'NOT_PERMITTED' };
  }
  if (params.targetWorkspaceId === params.currentWorkspaceId) {
    return { kind: 'SAME_WORKSPACE', workspaceId: params.targetWorkspaceId };
  }
  const match = params.permittedWorkspaces.find(
    /** Chỉ đề nghị chuyển sang workspace đang nằm trong danh sách ACTIVE membership đã xác nhận. */
    (ws) => ws.id === params.targetWorkspaceId && ws.status === 'ACTIVE',
  );
  if (!match) {
    return { kind: 'NOT_PERMITTED' };
  }
  return { kind: 'SWITCH_REQUIRED', targetWorkspace: match };
}

/**
 * Khởi tạo state rỗng cho màn hình chi tiết thiết bị với `generation` khóa chéo workspace.
 * Input
 * Param: workspaceId — UUID workspace đang chọn.
 * Param: deviceId — UUID thiết bị cần đọc.
 * Param: generation — số thế hệ tăng mỗi lần chuyển workspace hoặc đổi thiết bị.
 * Output: `DeviceDetailClientState` sạch, chưa chứa dữ liệu bảo vệ.
 */
export function createDeviceDetailClientState(
  workspaceId: string,
  deviceId: string,
  generation: number,
): DeviceDetailClientState {
  return {
    generation,
    workspaceId,
    deviceId,
    status: 'idle',
    detail: null,
    errorCode: '',
    errorMessage: '',
  };
}

/**
 * Đánh dấu bắt đầu lượt tải chi tiết mới và xóa thông báo lỗi cũ, giữ fail-closed khi chưa có dữ liệu khớp.
 * Input
 * Param: state — trạng thái hiện hành của view chi tiết.
 * Output: state mới ở trạng thái `loading`.
 */
export function beginDeviceDetailLoad(state: DeviceDetailClientState): DeviceDetailClientState {
  return {
    ...state,
    status: 'loading',
    errorCode: '',
    errorMessage: '',
  };
}

/**
 * Áp dụng kết quả `GET /api/v1/devices/{id}` vào state chỉ khi cả `generation`, `workspaceId` và `deviceId` còn khớp;
 * loại bỏ hoàn toàn response cũ từ workspace A đến trễ sau khi người dùng đã chuyển sang B (`WEB-DETAIL-004`).
 * Input
 * Param: state — state hiện tại của màn hình chi tiết.
 * Param: requestGeneration — thế hệ lúc phát request.
 * Param: requestWorkspaceId — workspace lúc phát request.
 * Param: detail — DTO chi tiết đã qua parser.
 * Output: `{ applied, state }` cho biết response có được chấp nhận hay bị hủy bỏ do quá hạn.
 */
export function applyDeviceDetailSuccess(
  state: DeviceDetailClientState,
  requestGeneration: number,
  requestWorkspaceId: string,
  detail: DeviceDetailDto,
): { applied: boolean; state: DeviceDetailClientState } {
  if (
    state.generation !== requestGeneration
    || state.workspaceId !== requestWorkspaceId
    || detail.workspaceId !== state.workspaceId
    || detail.id !== state.deviceId
  ) {
    return { applied: false, state };
  }
  return {
    applied: true,
    state: {
      ...state,
      status: 'ready',
      detail,
      errorCode: '',
      errorMessage: '',
    },
  };
}

/**
 * Chuẩn hóa thông điệp lỗi 010 an toàn: gộp 404 thiếu/ngoài workspace/khác owner thành một thông điệp chung
 * và xóa dữ liệu đã render trước đó để không rò trạng thái cũ.
 * Input
 * Param: state — state hiện tại.
 * Param: requestGeneration — thế hệ lúc phát request.
 * Param: requestWorkspaceId — workspace lúc phát request.
 * Param: error — lỗi thu được từ API hoặc transport.
 * Output: `{ applied, state }` sau khi áp dụng rào generation.
 */
export function applyDeviceDetailError(
  state: DeviceDetailClientState,
  requestGeneration: number,
  requestWorkspaceId: string,
  error: unknown,
): { applied: boolean; state: DeviceDetailClientState } {
  if (state.generation !== requestGeneration || state.workspaceId !== requestWorkspaceId) {
    return { applied: false, state };
  }

  let code = 'NETWORK_ERROR';
  let message = 'Không thể tải chi tiết thiết bị do lỗi kết nối. Vui lòng thử lại.';

  if (error instanceof WorkspaceApiError) {
    code = error.code;
    if (error.status === 404 || error.code === 'RESOURCE_NOT_FOUND') {
      message = 'Không tìm thấy thiết bị hoặc bạn không có quyền truy cập trong workspace hiện tại.';
    } else if (error.status === 400 && error.code === 'WORKSPACE_REQUIRED') {
      message = 'Thiếu ngữ cảnh workspace hợp lệ để đọc thiết bị.';
    } else if (error.status === 403 || error.code === 'FORBIDDEN') {
      message = 'Phiên hoặc quyền thành viên hiện tại không cho phép truy cập tài nguyên này.';
    } else if (error.status >= 500 || error.code === 'SERVICE_UNAVAILABLE') {
      message = 'Dịch vụ thiết bị đang tạm gián đoạn. Vui lòng thử lại sau.';
    } else {
      message = `Chưa thể tải chi tiết thiết bị (${error.code}).`;
    }
  }

  return {
    applied: true,
    state: {
      ...state,
      status: 'error',
      detail: null,
      errorCode: code,
      errorMessage: message,
    },
  };
}
