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
import type { DeviceDto } from '../devices/deviceContract.ts';
import type { StreamOutputDto } from '../templates/templateContract.ts';
import type { TelemetryAggregate, TelemetryResolution } from '../telemetry/telemetryContract.ts';

export type WidgetType = 'VALUE' | 'GAUGE' | 'STATUS' | 'SWITCH' | 'BUTTON' | 'CHART';

export interface WidgetLayoutDto {
  x: number;
  y: number;
  w: number;
  h: number;
}

export interface StreamWidgetBindingDto {
  deviceId: string;
  stream: string;
}

export interface PresenceWidgetBindingDto {
  deviceId: string;
}

export type ValueWidgetDto = {
  id: string;
  type: 'VALUE';
  binding: StreamWidgetBindingDto;
  layout: WidgetLayoutDto;
  mobileOrder: number;
  config?: Record<string, never>;
};

export type SwitchWidgetDto = {
  id: string;
  type: 'SWITCH';
  binding: StreamWidgetBindingDto;
  layout: WidgetLayoutDto;
  mobileOrder: number;
  config?: Record<string, never>;
};

export type StatusStreamWidgetDto = {
  id: string;
  type: 'STATUS';
  binding: StreamWidgetBindingDto;
  layout: WidgetLayoutDto;
  mobileOrder: number;
  config?: { source: 'STREAM' };
};

export type StatusPresenceWidgetDto = {
  id: string;
  type: 'STATUS';
  binding: PresenceWidgetBindingDto;
  layout: WidgetLayoutDto;
  mobileOrder: number;
  config: { source: 'PRESENCE' };
};

export type GaugeWidgetDto = {
  id: string;
  type: 'GAUGE';
  binding: StreamWidgetBindingDto;
  layout: WidgetLayoutDto;
  mobileOrder: number;
  config?: Record<string, never> | { min: number; max: number };
};

export type ButtonWidgetDto = {
  id: string;
  type: 'BUTTON';
  binding: StreamWidgetBindingDto;
  layout: WidgetLayoutDto;
  mobileOrder: number;
  config: { value: number | boolean | string };
};

export type ChartWidgetDto = {
  id: string;
  type: 'CHART';
  binding: StreamWidgetBindingDto;
  layout: WidgetLayoutDto;
  mobileOrder: number;
  config?: {
    windowSeconds?: number;
    resolution?: TelemetryResolution;
    aggregate?: TelemetryAggregate;
  };
};

export type DashboardWidgetDto =
  | ValueWidgetDto
  | SwitchWidgetDto
  | StatusStreamWidgetDto
  | StatusPresenceWidgetDto
  | GaugeWidgetDto
  | ButtonWidgetDto
  | ChartWidgetDto;

export interface DashboardDto {
  id: string;
  workspaceId: string;
  ownerId: string;
  revision: number;
  createdAt: string;
  updatedAt: string;
  name: string;
  schemaVersion: 1;
  widgets: DashboardWidgetDto[];
}

export interface DashboardListItemDto {
  id: string;
  workspaceId: string;
  ownerId: string;
  name: string;
  schemaVersion: 1;
  revision: number;
  createdAt: string;
  updatedAt: string;
}

export interface DashboardListPageDto {
  items: DashboardListItemDto[];
  nextCursor: string | null;
}

export interface DashboardCreateInput {
  name: string;
  schemaVersion: 1;
  widgets: DashboardWidgetDto[];
}

export interface DashboardPatchInput {
  name?: string;
  schemaVersion?: 1;
  widgets?: DashboardWidgetDto[];
}

export interface PinnedDeviceCapabilitySource {
  device: Pick<DeviceDto, 'id' | 'workspaceId' | 'lifecycle'>;
  streams: readonly StreamOutputDto[];
}

// Hằng số giới hạn lưới Web và số widget theo FEAT-TN-020 §8.3.
export const MAX_DASHBOARD_WIDGETS = 20;
export const DASHBOARD_GRID_COLUMNS = 12;
export const DASHBOARD_GRID_MAX_ROWS = 1000;
export const MAX_MOBILE_ORDER = 2_147_483_647;
export const MIN_CHART_WINDOW_SECONDS = 1;
export const DEFAULT_CHART_WINDOW_SECONDS = 3600;
export const MAX_CHART_WINDOW_SECONDS = 604_800;

const WIDGET_ID_PATTERN = /^[A-Za-z0-9_-]{1,64}$/;
const STRICT_UTC_Z_PATTERN = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?Z$/;

const DASHBOARD_DTO_KEYS = new Set<string>([
  'id', 'workspaceId', 'ownerId', 'revision', 'createdAt', 'updatedAt', 'name', 'schemaVersion', 'widgets',
]);
const DASHBOARD_LIST_ITEM_KEYS = new Set<string>([
  'id', 'workspaceId', 'ownerId', 'name', 'schemaVersion', 'revision', 'createdAt', 'updatedAt',
]);
const DASHBOARD_LIST_PAGE_KEYS = new Set<string>(['items', 'nextCursor']);
const WIDGET_KEYS = new Set<string>(['id', 'type', 'binding', 'layout', 'mobileOrder', 'config']);
const LAYOUT_KEYS = new Set<string>(['x', 'y', 'w', 'h']);
const STREAM_BINDING_KEYS = new Set<string>(['deviceId', 'stream']);
const PRESENCE_BINDING_KEYS = new Set<string>(['deviceId']);
const CHART_CONFIG_KEYS = new Set<string>(['windowSeconds', 'resolution', 'aggregate']);
const GAUGE_CONFIG_KEYS = new Set<string>(['min', 'max']);
const BUTTON_CONFIG_KEYS = new Set<string>(['value']);
const STATUS_CONFIG_KEYS = new Set<string>(['source']);
const RESOLUTIONS = new Set<string>(['RAW', 'MINUTE', 'HOUR']);
const AGGREGATES = new Set<string>(['min', 'max', 'avg', 'count']);

/** Lỗi riêng khi backend trả `schemaVersion` khác 1 hoặc payload dashboard đọc về sai cấu trúc, kích hoạt chế độ chỉ đọc an toàn. */
export class UnsupportedDashboardSchemaError extends WorkspaceApiError {
  constructor(public readonly observedSchemaVersion: unknown) {
    super('UNSUPPORTED_DASHBOARD_SCHEMA', 200);
  }
}

/**
 * Chuẩn hóa tên dashboard theo quy tắc FEAT-TN-020 §8.3 (NFC + trim, 1–100 Unicode code points).
 * Input
 * Param: rawName — chuỗi tên dashboard từ input người dùng.
 * Output: tên đã chuẩn hóa hoặc `null` nếu rỗng / vượt 100 code points.
 */
export function normalizeDashboardName(rawName: string): string | null {
  const normalized = rawName.normalize('NFC').trim();
  const len = countCodePoints(normalized);
  if (len < 1 || len > 100) return null;
  return normalized;
}

/**
 * Kiểm tra chuỗi timestamp UTC hợp lệ theo schema dashboard.
 * Input
 * Param: value — giá trị JSON cần kiểm tra.
 * Output: true khi khớp UtcTimestamp.
 */
function isStrictUtcZ(value: unknown): value is string {
  return typeof value === 'string' && STRICT_UTC_Z_PATTERN.test(value) && isUtcTimestamp(value);
}

/**
 * Parse tọa độ và kích thước `Layout` trong lưới 12 cột (`0 <= x < 12`, `x + w <= 12`, `y + h <= 1000`).
 * Input
 * Param: raw — object JSON layout của một widget.
 * Output: `WidgetLayoutDto` hợp lệ.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu vượt biên lưới hoặc không phải số nguyên.
 */
function parseWidgetLayout(raw: unknown): WidgetLayoutDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, LAYOUT_KEYS);
  const { x, y, w, h } = raw;
  if (
    !isNonNegativeInt(x) || x > 11
    || !isNonNegativeInt(y) || y > 999
    || !isPositiveInt(w) || w > 12
    || !isPositiveInt(h) || h > 1000
    || x + w > DASHBOARD_GRID_COLUMNS
    || y + h > DASHBOARD_GRID_MAX_ROWS
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return { x, y, w, h };
}

/**
 * Kiểm tra hai hình chữ nhật trên lưới 12 cột có giao nhau (overlap) hay không; chạm cạnh được phép.
 * Input
 * Param: a — hình chữ nhật thứ nhất.
 * Param: b — hình chữ nhật thứ hai.
 * Output: true nếu diện tích phần giao dương.
 */
export function layoutsOverlap(a: WidgetLayoutDto, b: WidgetLayoutDto): boolean {
  return a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h;
}

/**
 * Parse đối tượng `binding` có cả `deviceId` và `stream` (dùng cho mọi widget trừ `STATUS` nguồn `PRESENCE`).
 * Input
 * Param: raw — object JSON binding.
 * Output: `StreamWidgetBindingDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu hoặc chứa trường lạ.
 */
function parseStreamBinding(raw: unknown): StreamWidgetBindingDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, STREAM_BINDING_KEYS);
  if (!isContractUuid(raw.deviceId) || typeof raw.stream !== 'string' || raw.stream.length < 1) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return { deviceId: raw.deviceId, stream: raw.stream };
}

/**
 * Parse một widget đơn lẻ theo đúng union 6 loại của `dashboard.v1.json` (`0.1.2`).
 * Tách rạch ròi `STATUS` nguồn `PRESENCE` (cấm `stream`) và `STREAM`, kiểm config allowlist của từng loại.
 * Input
 * Param: raw — object JSON một phần tử trong `widgets[]`.
 * Output: `DashboardWidgetDto` chuẩn hóa.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai loại, sai config hoặc thiếu `mobileOrder`.
 */
export function parseDashboardWidget(raw: unknown): DashboardWidgetDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, WIDGET_KEYS);
  if (
    typeof raw.id !== 'string' || !WIDGET_ID_PATTERN.test(raw.id)
    || typeof raw.type !== 'string'
    || !isNonNegativeInt(raw.mobileOrder) || raw.mobileOrder > MAX_MOBILE_ORDER
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const layout = parseWidgetLayout(raw.layout);
  const config = raw.config;

  switch (raw.type) {
    case 'VALUE':
    case 'SWITCH': {
      const binding = parseStreamBinding(raw.binding);
      if (config !== undefined) {
        if (!isJsonRecord(config) || Object.keys(config).length !== 0) {
          throw new WorkspaceApiError('PROTOCOL_ERROR');
        }
      }
      return {
        id: raw.id,
        type: raw.type,
        binding,
        layout,
        mobileOrder: raw.mobileOrder,
        ...(config !== undefined ? { config: {} } : {}),
      };
    }
    case 'STATUS': {
      if (isJsonRecord(config) && config.source === 'PRESENCE') {
        assertAllowedKeys(config, STATUS_CONFIG_KEYS);
        if (!isJsonRecord(raw.binding)) {
          throw new WorkspaceApiError('PROTOCOL_ERROR');
        }
        assertAllowedKeys(raw.binding, PRESENCE_BINDING_KEYS);
        if (!isContractUuid(raw.binding.deviceId)) {
          throw new WorkspaceApiError('PROTOCOL_ERROR');
        }
        return {
          id: raw.id,
          type: 'STATUS',
          binding: { deviceId: raw.binding.deviceId },
          layout,
          mobileOrder: raw.mobileOrder,
          config: { source: 'PRESENCE' },
        };
      }
      const binding = parseStreamBinding(raw.binding);
      if (config !== undefined) {
        if (!isJsonRecord(config)) {
          throw new WorkspaceApiError('PROTOCOL_ERROR');
        }
        assertAllowedKeys(config, STATUS_CONFIG_KEYS);
        if (config.source !== 'STREAM') {
          throw new WorkspaceApiError('PROTOCOL_ERROR');
        }
      }
      return {
        id: raw.id,
        type: 'STATUS',
        binding,
        layout,
        mobileOrder: raw.mobileOrder,
        ...(config !== undefined ? { config: { source: 'STREAM' as const } } : {}),
      };
    }
    case 'GAUGE': {
      const binding = parseStreamBinding(raw.binding);
      if (config === undefined) {
        return { id: raw.id, type: 'GAUGE', binding, layout, mobileOrder: raw.mobileOrder };
      }
      if (!isJsonRecord(config)) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      if (Object.keys(config).length === 0) {
        return { id: raw.id, type: 'GAUGE', binding, layout, mobileOrder: raw.mobileOrder, config: {} };
      }
      assertAllowedKeys(config, GAUGE_CONFIG_KEYS);
      if (
        typeof config.min !== 'number' || !Number.isFinite(config.min)
        || typeof config.max !== 'number' || !Number.isFinite(config.max)
        || config.min >= config.max
      ) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      return {
        id: raw.id,
        type: 'GAUGE',
        binding,
        layout,
        mobileOrder: raw.mobileOrder,
        config: { min: config.min, max: config.max },
      };
    }
    case 'BUTTON': {
      const binding = parseStreamBinding(raw.binding);
      if (!isJsonRecord(config)) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      assertAllowedKeys(config, BUTTON_CONFIG_KEYS);
      const val = config.value;
      const validVal = (typeof val === 'number' && Number.isFinite(val))
        || typeof val === 'boolean'
        || typeof val === 'string';
      if (!validVal) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      return {
        id: raw.id,
        type: 'BUTTON',
        binding,
        layout,
        mobileOrder: raw.mobileOrder,
        config: { value: val },
      };
    }
    case 'CHART': {
      const binding = parseStreamBinding(raw.binding);
      if (config === undefined) {
        return { id: raw.id, type: 'CHART', binding, layout, mobileOrder: raw.mobileOrder };
      }
      if (!isJsonRecord(config)) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      assertAllowedKeys(config, CHART_CONFIG_KEYS);
      if (config.windowSeconds !== undefined
        && (!isPositiveInt(config.windowSeconds)
          || config.windowSeconds < MIN_CHART_WINDOW_SECONDS
          || config.windowSeconds > MAX_CHART_WINDOW_SECONDS)) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      if (config.resolution !== undefined && (typeof config.resolution !== 'string' || !RESOLUTIONS.has(config.resolution))) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      if (config.aggregate !== undefined && (typeof config.aggregate !== 'string' || !AGGREGATES.has(config.aggregate))) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      if (config.resolution === 'RAW' && config.aggregate !== undefined) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      return {
        id: raw.id,
        type: 'CHART',
        binding,
        layout,
        mobileOrder: raw.mobileOrder,
        config: {
          ...(config.windowSeconds !== undefined ? { windowSeconds: config.windowSeconds } : {}),
          ...(config.resolution !== undefined ? { resolution: config.resolution as TelemetryResolution } : {}),
          ...(config.aggregate !== undefined ? { aggregate: config.aggregate as TelemetryAggregate } : {}),
        },
      };
    }
    default:
      throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
}

/**
 * Chuẩn hóa `config` cho widget `CHART` theo hợp đồng `dashboard.v1.json`:
 * kiểm tra `windowSeconds` trong `[MIN_CHART_WINDOW_SECONDS, MAX_CHART_WINDOW_SECONDS]`
 * và luôn bỏ qua `aggregate` khi `resolution === 'RAW'`.
 * Input
 * Param: windowSeconds — độ rộng cửa sổ lịch sử (giây).
 * Param: resolution — độ phân giải telemetry (`RAW`, `MINUTE`, `HOUR`).
 * Param: aggregate — hàm tổng hợp cho `MINUTE`/`HOUR` (bị bỏ qua với `RAW`).
 * Output: object `config` hợp lệ cho `ChartWidgetDto`.
 * Errors: ném `WorkspaceApiError('VALIDATION_ERROR', 422)` nếu `windowSeconds` không phải số nguyên trong ngưỡng hợp đồng.
 */
export function buildChartWidgetConfig(
  windowSeconds: number,
  resolution: TelemetryResolution,
  aggregate?: TelemetryAggregate,
): NonNullable<ChartWidgetDto['config']> {
  if (
    !Number.isSafeInteger(windowSeconds)
    || windowSeconds < MIN_CHART_WINDOW_SECONDS
    || windowSeconds > MAX_CHART_WINDOW_SECONDS
  ) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/config/windowSeconds', code: 'RANGE' }]);
  }
  if (resolution === 'RAW') {
    return { windowSeconds, resolution };
  }
  return {
    windowSeconds,
    resolution,
    aggregate: aggregate ?? 'avg',
  };
}

/**
 * Kiểm tra tính hợp lệ toàn cục của danh sách widget: tối đa 20, duy nhất `id`, duy nhất `mobileOrder`,
 * không chồng lấp hình chữ nhật và tương thích với capability của thiết bị (khi có `deviceSources`).
 * Input
 * Param: widgets — danh sách widget đã parse cấu trúc cơ bản.
 * Param: deviceSources — map `deviceId -> PinnedDeviceCapabilitySource` (tùy chọn khi kiểm tác giả).
 * Output: danh sách lỗi field `{ path, code }` theo JSON Pointer (rỗng nếu hợp lệ hoàn toàn).
 */
export function validateDashboardWidgetsAggregate(
  widgets: readonly DashboardWidgetDto[],
  deviceSources?: ReadonlyMap<string, PinnedDeviceCapabilitySource>,
): { path: string; code: string }[] {
  const errors: { path: string; code: string }[] = [];
  if (widgets.length > MAX_DASHBOARD_WIDGETS) {
    errors.push({ path: '/widgets', code: 'MAX_ITEMS' });
  }

  const seenIds = new Set<string>();
  const seenOrders = new Set<number>();

  for (let i = 0; i < widgets.length; i += 1) {
    const widget = widgets[i];
    if (seenIds.has(widget.id)) {
      errors.push({ path: `/widgets/${i}/id`, code: 'DUPLICATE_ID' });
    }
    seenIds.add(widget.id);

    if (seenOrders.has(widget.mobileOrder)) {
      errors.push({ path: `/widgets/${i}/mobileOrder`, code: 'DUPLICATE_ORDER' });
    }
    seenOrders.add(widget.mobileOrder);

    for (let j = i + 1; j < widgets.length; j += 1) {
      if (layoutsOverlap(widget.layout, widgets[j].layout)) {
        errors.push({ path: `/widgets/${j}/layout`, code: 'OVERLAP' });
      }
    }

    if (!deviceSources) continue;
    const source = deviceSources.get(widget.binding.deviceId);
    if (!source) continue;
    if (source.device.lifecycle === 'ARCHIVED') {
      errors.push({ path: `/widgets/${i}/binding`, code: 'BINDING_UNAVAILABLE' });
      continue;
    }
    if (widget.type === 'STATUS' && widget.config?.source === 'PRESENCE') {
      continue;
    }
    const streamKey = 'stream' in widget.binding ? widget.binding.stream : '';
    const stream = source.streams.find((item) => item.key === streamKey);
    if (!stream) {
      errors.push({ path: `/widgets/${i}/binding`, code: 'BINDING_UNAVAILABLE' });
      continue;
    }

    const isWritable = stream.direction === 'WRITE' || stream.direction === 'READ_WRITE';
    if (widget.type === 'GAUGE') {
      if (stream.type !== 'NUMBER') {
        errors.push({ path: `/widgets/${i}/binding`, code: 'TYPE_MISMATCH' });
      } else {
        const hasConfigBounds = widget.config && 'min' in widget.config && 'max' in widget.config;
        const hasStreamBounds = typeof stream.min === 'number' && Number.isFinite(stream.min)
          && typeof stream.max === 'number' && Number.isFinite(stream.max)
          && stream.min < stream.max;
        if (!hasConfigBounds && !hasStreamBounds) {
          errors.push({ path: `/widgets/${i}/config`, code: 'BOUNDS_REQUIRED' });
        }
      }
    } else if (widget.type === 'STATUS') {
      if (stream.type !== 'BOOLEAN' && stream.type !== 'ENUM') {
        errors.push({ path: `/widgets/${i}/binding`, code: 'TYPE_MISMATCH' });
      }
    } else if (widget.type === 'SWITCH') {
      if (stream.type !== 'BOOLEAN' || !isWritable) {
        errors.push({ path: `/widgets/${i}/binding`, code: 'BINDING_UNAVAILABLE' });
      }
    } else if (widget.type === 'BUTTON') {
      if (!isWritable || stream.type === 'STRING') {
        errors.push({ path: `/widgets/${i}/binding`, code: 'BINDING_UNAVAILABLE' });
      } else {
        const val = widget.config.value;
        if (stream.type === 'BOOLEAN' && typeof val !== 'boolean') {
          errors.push({ path: `/widgets/${i}/config/value`, code: 'TYPE_MISMATCH' });
        } else if (stream.type === 'NUMBER') {
          if (typeof val !== 'number' || !Number.isFinite(val)
            || (stream.min !== undefined && val < stream.min)
            || (stream.max !== undefined && val > stream.max)) {
            errors.push({ path: `/widgets/${i}/config/value`, code: 'RANGE' });
          }
        } else if (stream.type === 'ENUM') {
          if (typeof val !== 'string' || !stream.enumValues?.includes(val)) {
            errors.push({ path: `/widgets/${i}/config/value`, code: 'ENUM' });
          }
        }
      }
    } else if (widget.type === 'CHART') {
      if (stream.type !== 'NUMBER') {
        errors.push({ path: `/widgets/${i}/binding`, code: 'TYPE_MISMATCH' });
      }
    }
  }

  return errors;
}

/**
 * Parse và xác thực `DashboardDTO` hoàn chỉnh từ GET/POST/PATCH.
 * Nếu `schemaVersion !== 1`, ném `UnsupportedDashboardSchemaError` để UI chuyển sang chế độ fallback chỉ đọc an toàn.
 * Input
 * Param: raw — đối tượng JSON `DashboardDTO`.
 * Output: `DashboardDto` đã xác thực hoàn chỉnh và bảo toàn thứ tự mảng trên wire.
 * Errors: `UnsupportedDashboardSchemaError` khi schemaVersion lạ; `WorkspaceApiError('PROTOCOL_ERROR')` khi sai cấu trúc/trùng ID/overlap.
 */
export function parseDashboardDto(raw: unknown): DashboardDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if (raw.schemaVersion !== 1) {
    throw new UnsupportedDashboardSchemaError(raw.schemaVersion);
  }
  assertAllowedKeys(raw, DASHBOARD_DTO_KEYS);
  if (
    !isContractUuid(raw.id)
    || !isContractUuid(raw.workspaceId)
    || !isContractUuid(raw.ownerId)
    || !isPositiveInt(raw.revision)
    || !isStrictUtcZ(raw.createdAt)
    || !isStrictUtcZ(raw.updatedAt)
    || typeof raw.name !== 'string'
    || countCodePoints(raw.name) < 1 || countCodePoints(raw.name) > 100
    || !Array.isArray(raw.widgets)
    || raw.widgets.length > MAX_DASHBOARD_WIDGETS
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }

  const widgets = raw.widgets.map(parseDashboardWidget);
  const aggregateErrors = validateDashboardWidgetsAggregate(widgets);
  if (aggregateErrors.length > 0) {
    throw new WorkspaceApiError('PROTOCOL_ERROR', 200, aggregateErrors);
  }

  return {
    id: raw.id,
    workspaceId: raw.workspaceId,
    ownerId: raw.ownerId,
    revision: raw.revision,
    createdAt: raw.createdAt,
    updatedAt: raw.updatedAt,
    name: raw.name,
    schemaVersion: 1,
    widgets,
  };
}

/**
 * Giải mã chuỗi JSON thô của `DashboardDTO`.
 * Input
 * Param: rawText — chuỗi JSON UTF-8 nhận từ response body.
 * Output: `DashboardDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` hoặc `UnsupportedDashboardSchemaError`.
 */
export function parseDashboardDtoJsonText(rawText: string): DashboardDto {
  let parsed: unknown;
  try {
    parsed = JSON.parse(rawText);
  } catch {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return parseDashboardDto(parsed);
}

/**
 * Parse một phần tử `DashboardListItem` trong phản hồi phân trang;
 * từ chối nếu response chèn thêm `widgets` hoặc trường lạ ngoài projection quy định (`0.1.2`).
 * Input
 * Param: raw — đối tượng item trong danh sách dashboard.
 * Output: `DashboardListItemDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu sai cấu trúc.
 */
export function parseDashboardListItem(raw: unknown): DashboardListItemDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, DASHBOARD_LIST_ITEM_KEYS);
  if (
    !isContractUuid(raw.id)
    || !isContractUuid(raw.workspaceId)
    || !isContractUuid(raw.ownerId)
    || typeof raw.name !== 'string'
    || countCodePoints(raw.name) < 1 || countCodePoints(raw.name) > 100
    || raw.schemaVersion !== 1
    || !isPositiveInt(raw.revision)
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
    schemaVersion: 1,
    revision: raw.revision,
    createdAt: raw.createdAt,
    updatedAt: raw.updatedAt,
  };
}

/**
 * Parse phản hồi danh sách dashboard sở hữu (`{ items, nextCursor }`) từ `GET /api/v1/dashboards`.
 * Input
 * Param: raw — JSON object từ API danh sách.
 * Output: `DashboardListPageDto`.
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR')` nếu thiếu `nextCursor`, `nextCursor === ''` hoặc vượt 100 phần tử.
 */
export function parseDashboardListPageDto(raw: unknown): DashboardListPageDto {
  if (!isJsonRecord(raw)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  assertAllowedKeys(raw, DASHBOARD_LIST_PAGE_KEYS);
  if (
    !Array.isArray(raw.items) || raw.items.length > 100
    || !(raw.nextCursor === null || (typeof raw.nextCursor === 'string' && raw.nextCursor.length >= 1))
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    items: raw.items.map(parseDashboardListItem),
    nextCursor: raw.nextCursor,
  };
}

/**
 * Tạo payload `DashboardCreate` hợp lệ từ tên và danh sách widget, kiểm tra toàn bộ bất biến trước khi gọi POST.
 * Input
 * Param: rawName — tên dashboard người dùng nhập.
 * Param: widgets — danh sách widget (0–20).
 * Param: deviceSources — map capability thiết bị (tùy chọn).
 * Output: `DashboardCreateInput` chuẩn `schemaVersion: 1`.
 * Errors: ném `WorkspaceApiError('WIDGET_INVALID' | 'VALIDATION_ERROR', 422)` khi bất kỳ rule nào không đạt.
 */
export function buildDashboardCreatePayload(
  rawName: string,
  widgets: readonly DashboardWidgetDto[],
  deviceSources?: ReadonlyMap<string, PinnedDeviceCapabilitySource>,
): DashboardCreateInput {
  const name = normalizeDashboardName(rawName);
  if (!name) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/name', code: 'LENGTH' }]);
  }
  const normalizedWidgets = widgets.map((widget) => parseDashboardWidget(widget));
  const widgetErrors = validateDashboardWidgetsAggregate(normalizedWidgets, deviceSources);
  if (widgetErrors.length > 0) {
    throw new WorkspaceApiError('WIDGET_INVALID', 422, widgetErrors);
  }
  return {
    name,
    schemaVersion: 1,
    widgets: normalizedWidgets,
  };
}

/**
 * Tạo payload `DashboardPatch` cho `PATCH /api/v1/dashboards/{id}` (tối thiểu một trường, không chứa field server-owned).
 * Input
 * Param: patch — tên mới (tùy chọn) và/hoặc danh sách `widgets` thay thế toàn mảng (tùy chọn).
 * Param: deviceSources — map capability thiết bị để kiểm trước khi gửi.
 * Output: `DashboardPatchInput` sạch.
 * Errors: ném `WorkspaceApiError` nếu patch rỗng, tên không hợp lệ hoặc widget sai.
 */
const DASHBOARD_PATCH_ALLOWED_KEYS = new Set<string>(['name', 'schemaVersion', 'widgets']);

export function buildDashboardPatchPayload(
  patch: { name?: string; schemaVersion?: 1; widgets?: readonly DashboardWidgetDto[] },
  deviceSources?: ReadonlyMap<string, PinnedDeviceCapabilitySource>,
): DashboardPatchInput {
  if (!isJsonRecord(patch)) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422);
  }
  for (const key of Object.keys(patch)) {
    if (!DASHBOARD_PATCH_ALLOWED_KEYS.has(key)) {
      throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: `/${key}`, code: 'FORBIDDEN_FIELD' }]);
    }
  }
  if (patch.schemaVersion !== undefined && patch.schemaVersion !== 1) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/schemaVersion', code: 'UNSUPPORTED' }]);
  }
  const output: DashboardPatchInput = {};
  if (patch.name !== undefined) {
    const normalizedName = normalizeDashboardName(patch.name);
    if (!normalizedName) {
      throw new WorkspaceApiError('VALIDATION_ERROR', 422, [{ path: '/name', code: 'LENGTH' }]);
    }
    output.name = normalizedName;
  }
  if (patch.widgets !== undefined) {
    const normalizedWidgets = patch.widgets.map((widget) => parseDashboardWidget(widget));
    const widgetErrors = validateDashboardWidgetsAggregate(normalizedWidgets, deviceSources);
    if (widgetErrors.length > 0) {
      throw new WorkspaceApiError('WIDGET_INVALID', 422, widgetErrors);
    }
    output.widgets = normalizedWidgets;
  }
  if (output.name === undefined && output.widgets === undefined) {
    throw new WorkspaceApiError('VALIDATION_ERROR', 422);
  }
  return output;
}

/**
 * Sắp xếp bản sao danh sách widget theo `mobileOrder` tăng dần để hiển thị xem trước App
 * mà không làm thay đổi thứ tự mảng gốc trên wire (`OQ-DASH-003`).
 * Input
 * Param: widgets — danh sách widget gốc của dashboard.
 * Output: mảng widget mới xếp theo `mobileOrder` tăng dần.
 */
export function sortWidgetsByMobileOrder(widgets: readonly DashboardWidgetDto[]): DashboardWidgetDto[] {
  return [...widgets].sort((left, right) => left.mobileOrder - right.mobileOrder);
}

/**
 * Phân giải chuỗi `ETag` dạng `"revision"` trả về từ `GET` hoặc `PATCH` dashboard thành số nguyên dương.
 * Input
 * Param: etag — giá trị header `ETag` hoặc null.
 * Output: số revision nguyên dương hoặc `null` nếu thiếu/sai định dạng.
 */
export function parseDashboardEtagRevision(etag: string | null): number | null {
  if (!etag) return null;
  const match = /^"([1-9][0-9]*)"$/.exec(etag.trim());
  if (!match) return null;
  const parsed = Number(match[1]);
  return Number.isSafeInteger(parsed) && parsed >= 1 ? parsed : null;
}
