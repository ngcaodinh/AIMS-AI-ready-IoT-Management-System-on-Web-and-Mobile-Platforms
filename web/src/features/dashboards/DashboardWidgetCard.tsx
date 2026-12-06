import { useEffect, useMemo, useRef, useState } from 'react';
import type { SessionMetadata } from '../auth/api.ts';
import type {
  DeviceDetailDto,
  DevicePresenceClientState,
} from '../devices/deviceContract.ts';
import type { StreamOutputDto } from '../templates/templateContract.ts';
import {
  formatUtcTimestampInTimezone,
  resolveSeriesDisplayUnit,
  type RawTelemetryPointDto,
  type TelemetryAggregate,
  type TelemetryBucketDto,
  type TelemetryHistoryDto,
  type TelemetryResolution,
  type TelemetryScalarValue,
} from '../telemetry/telemetryContract.ts';
import { fetchAllTelemetrySeriesApi } from '../telemetry/telemetryApi.ts';
import {
  evaluateAuthoritativeCommandReadiness,
  formatCommandStatusSummary,
  type CommandDto,
} from '../commands/commandContract.ts';
import {
  DEFAULT_CHART_WINDOW_SECONDS,
  type DashboardWidgetDto,
} from './dashboardContract.ts';

export interface BoundDeviceRuntimeState {
  device: DeviceDetailDto | null;
  loading: boolean;
  error: string | null;
  clockStatus: string | null | undefined;
  presenceState?: DevicePresenceClientState | null;
  latestValues: ReadonlyMap<string, TelemetryScalarValue | null>;
  latestTimestamps: ReadonlyMap<string, { utc: string; timeBasis: 'DEVICE' | 'SERVER' }>;
  latestCommandsByStream: ReadonlyMap<string, CommandDto>;
}

export interface WidgetChartFetchParams {
  deviceId: string;
  streamKey: string;
  streamType: StreamOutputDto['type'];
  windowSeconds: number;
  resolution: TelemetryResolution;
  aggregate?: TelemetryAggregate;
}

interface DashboardWidgetCardProps {
  workspaceId: string;
  session: SessionMetadata;
  dashboardId: string;
  dashboardRevision: number;
  widget: DashboardWidgetDto;
  deviceRuntime: BoundDeviceRuntimeState | undefined;
  timeZone: string;
  isMobileLayout: boolean;
  submittingCommand: boolean;
  realtimeSyncReady?: boolean;
  freshnessTick?: number;
  telemetryRefreshNonce?: number;
  fetchWidgetChartSeries?: (
    params: WidgetChartFetchParams,
    signal: AbortSignal,
  ) => Promise<TelemetryHistoryDto>;
  onExecuteWidgetCommand: (
    deviceId: string,
    stream: StreamOutputDto,
    value: number | boolean | string,
  ) => Promise<void>;
}

interface FrozenButtonSnapshot {
  widgetId: string;
  deviceId: string;
  streamKey: string;
  value: number | boolean | string;
  dashboardId: string;
  dashboardRevision: number;
  workspaceId: string;
}

const STALE_TELEMETRY_AGE_MS = 30_000;

/**
 * Tìm stream khớp `binding.stream` trong snapshot template đã pin của thiết bị;
 * đồng thời kiểm tra tính khả dụng/kiểu tương thích giữa widget và schema stream (`FEAT-TN-020`).
 * Input
 * Param: widget — widget đã lưu trên server.
 * Param: device — `DeviceDetailDto` đã tải (hoặc null nếu 404/cross-workspace).
 * Output: mô tả stream hợp lệ hoặc lý do mất liên kết (không tự xóa cấu hình widget).
 */
function resolveWidgetBinding(
  widget: DashboardWidgetDto,
  device: DeviceDetailDto | null,
): { available: true; stream?: StreamOutputDto } | { available: false; reason: string } {
  if (!device) {
    return {
      available: false,
      reason: 'Không tìm thấy thiết bị trong workspace hiện hành (có thể đã thu hồi quyền hoặc xóa).',
    };
  }
  if (device.lifecycle === 'SUSPENDED' || device.lifecycle === 'ARCHIVED') {
    return {
      available: false,
      reason: `Thiết bị đang ở trạng thái ${device.lifecycle}; binding bị khóa an toàn.`,
    };
  }
  if (widget.type === 'STATUS' && widget.config?.source === 'PRESENCE') {
    return { available: true };
  }
  const bindingStreamKey = 'stream' in widget.binding ? widget.binding.stream : '';
  const stream = device.templateSnapshot.streams.find((item) => item.key === bindingStreamKey);
  if (!stream) {
    return {
      available: false,
      reason: `Stream "${bindingStreamKey}" không tồn tại trong template đã pin của thiết bị.`,
    };
  }
  if (widget.type === 'GAUGE' && stream.type !== 'NUMBER') {
    return { available: false, reason: 'Gauge chỉ hỗ trợ stream kiểu NUMBER.' };
  }
  if (widget.type === 'CHART' && stream.type !== 'NUMBER') {
    return { available: false, reason: 'Chart chỉ hỗ trợ stream kiểu NUMBER.' };
  }
  if (
    widget.type === 'SWITCH'
    && (stream.type !== 'BOOLEAN' || (stream.direction !== 'WRITE' && stream.direction !== 'READ_WRITE'))
  ) {
    return { available: false, reason: 'Switch yêu cầu actuator BOOLEAN ghi được.' };
  }
  if (
    widget.type === 'BUTTON'
    && (stream.direction !== 'WRITE' && stream.direction !== 'READ_WRITE')
  ) {
    return { available: false, reason: 'Button yêu cầu stream cho phép ghi.' };
  }
  return { available: true, stream };
}

/**
 * Định dạng giá trị widget thành chuỗi ngắn gọn, bảo toàn số `0` và phân biệt rõ `null` / `Chưa có dữ liệu`.
 * Input
 * Param: value — giá trị scalar hoặc null/undefined.
 * Output: chuỗi hiển thị cho thẻ widget.
 */
function formatWidgetValue(value: TelemetryScalarValue | null | undefined): string {
  if (value === undefined) return 'Chưa có dữ liệu';
  if (value === null) return 'null';
  if (typeof value === 'boolean') return value ? 'true (BẬT)' : 'false (TẮT)';
  return String(value);
}

/**
 * Tạo khối badge chất lượng nguồn thời gian (`SERVER_TIME`), cảnh báo dữ liệu cũ (`>30s`)
 * và mốc UTC đã định dạng dùng chung cho các widget đọc (`VALUE`, `GAUGE`, `STATUS STREAM`).
 * Input
 * Param: meta — metadata mốc thời gian mới nhất của stream (hoặc undefined).
 * Param: isStale — true nếu dữ liệu đọc vượt quá 30 giây.
 * Param: timeZone — múi giờ IANA đang chọn.
 * Output: JSX hiển thị nhãn thời gian và badge chất lượng nếu có.
 */
function renderStreamReadingMeta(
  meta: { utc: string; timeBasis: 'DEVICE' | 'SERVER' } | undefined,
  isStale: boolean,
  timeZone: string,
) {
  if (!meta && !isStale) return null;
  return (
    <>
      <div className="dev-badge-row">
        {meta?.timeBasis === 'SERVER' && (
          <span className="dev-badge dev-badge-warn">SERVER_TIME</span>
        )}
        {isStale && (
          <span className="dev-badge dev-badge-warn">Dữ liệu cũ (&gt;30s)</span>
        )}
      </div>
      {meta && (
        <p className="op-hint-line">{formatUtcTimestampInTimezone(meta.utc, timeZone)}</p>
      )}
    </>
  );
}

/**
 * Thẻ widget runtime hiển thị đúng một trong 6 loại (`VALUE`, `GAUGE`, `STATUS`, `SWITCH`, `BUTTON`, `CHART`)
 * dựa trên cấu hình đã lưu; tách biệt hoàn toàn khỏi bản nháp builder và giữ nguyên cấu hình khi mất binding.
 * Input
 * Param: props — cấu hình widget đã lưu, runtime thiết bị, múi giờ và callback gửi lệnh.
 * Output: JSX `<article>` đặt theo tọa độ 12 cột (desktop) hoặc xếp 1 cột (mobile).
 */
export function DashboardWidgetCard({
  workspaceId,
  session,
  dashboardId,
  dashboardRevision,
  widget,
  deviceRuntime,
  timeZone,
  isMobileLayout,
  submittingCommand,
  realtimeSyncReady = true,
  freshnessTick = 0,
  telemetryRefreshNonce = 0,
  fetchWidgetChartSeries,
  onExecuteWidgetCommand,
}: DashboardWidgetCardProps) {
  const [chartHistory, setChartHistory] = useState<TelemetryHistoryDto | null>(null);
  const [chartError, setChartError] = useState<string | null>(null);
  const [loadingChart, setLoadingChart] = useState<boolean>(false);
  const [buttonConfirmSnapshot, setButtonConfirmSnapshot] = useState<FrozenButtonSnapshot | null>(null);
  const buttonTriggerRef = useRef<HTMLButtonElement | null>(null);
  const confirmCancelRef = useRef<HTMLButtonElement | null>(null);
  const wasConfirmOpenRef = useRef<boolean>(false);

  const bindingCheck = useMemo(
    /** Kiểm tra tính tương thích liên kết của widget với thiết bị hiện hành. */
    () => resolveWidgetBinding(widget, deviceRuntime?.device ?? null),
    [widget, deviceRuntime?.device],
  );

  // Hủy ngay hộp thoại xác nhận BUTTON nếu workspace, revision hoặc binding/giá trị widget thay đổi (`AT-DASH-020`).
  useEffect(() => {
    if (!buttonConfirmSnapshot) return;
    const sameWidget =
      buttonConfirmSnapshot.workspaceId === workspaceId
      && buttonConfirmSnapshot.dashboardId === dashboardId
      && buttonConfirmSnapshot.dashboardRevision === dashboardRevision
      && buttonConfirmSnapshot.widgetId === widget.id
      && buttonConfirmSnapshot.deviceId === widget.binding.deviceId
      && widget.type === 'BUTTON'
      && 'stream' in widget.binding
      && buttonConfirmSnapshot.streamKey === widget.binding.stream
      && buttonConfirmSnapshot.value === widget.config.value;
    if (!sameWidget) {
      setButtonConfirmSnapshot(null);
    }
  }, [buttonConfirmSnapshot, workspaceId, dashboardId, dashboardRevision, widget]);

  // Nạp chuỗi dữ liệu cho widget CHART theo cửa sổ cấu hình đã lưu.
  useEffect(() => {
    if (widget.type !== 'CHART' || !bindingCheck.available || !bindingCheck.stream) {
      setChartHistory(null);
      setChartError(null);
      return;
    }
    const controller = new AbortController();
    let active = true;
    const boundStream = bindingCheck.stream;
    const windowSeconds = widget.config?.windowSeconds ?? DEFAULT_CHART_WINDOW_SECONDS;
    const resolution = widget.config?.resolution ?? 'MINUTE';
    const aggregate = resolution === 'RAW' ? undefined : (widget.config?.aggregate ?? 'avg');
    const nowMs = Date.now();
    const to = new Date(nowMs).toISOString();
    const from = new Date(nowMs - windowSeconds * 1000).toISOString();
    const streamKey = 'stream' in widget.binding ? widget.binding.stream : '';

    /** Gọi API đọc dữ liệu biểu đồ rút gọn cho widget CHART trên dashboard. */
    async function loadWidgetChart(): Promise<void> {
      setLoadingChart(true);
      setChartError(null);
      try {
        const res = fetchWidgetChartSeries
          ? await fetchWidgetChartSeries(
              {
                deviceId: widget.binding.deviceId,
                streamKey,
                streamType: boundStream.type,
                windowSeconds,
                resolution,
                ...(aggregate ? { aggregate } : {}),
              },
              controller.signal,
            )
          : await fetchAllTelemetrySeriesApi(
              { workspaceId, session },
              widget.binding.deviceId,
              {
                from,
                to,
                stream: streamKey,
                resolution,
                ...(aggregate ? { aggregate } : {}),
                limit: 60,
              },
              controller.signal,
              boundStream.type,
            );
        if (!active || controller.signal.aborted) return;
        setChartHistory(res);
      } catch (error) {
        if (!active || controller.signal.aborted) return;
        const msg = error instanceof Error ? error.message : 'Không tải được dữ liệu biểu đồ.';
        setChartError(msg);
      } finally {
        if (active && !controller.signal.aborted) {
          setLoadingChart(false);
        }
      }
    }

    void loadWidgetChart();
    return () => {
      active = false;
      controller.abort();
    };
  }, [workspaceId, session, widget, bindingCheck, telemetryRefreshNonce, fetchWidgetChartSeries]);

  const cardStyle = isMobileLayout
    ? undefined
    : {
        gridColumn: `${widget.layout.x + 1} / span ${widget.layout.w}`,
        gridRow: `${widget.layout.y + 1} / span ${widget.layout.h}`,
      };

  const device = deviceRuntime?.device ?? null;
  const stream = bindingCheck.available ? bindingCheck.stream : undefined;
  const streamKey = 'stream' in widget.binding ? widget.binding.stream : undefined;
  const latestValue = streamKey ? deviceRuntime?.latestValues.get(streamKey) : undefined;
  const latestMeta = streamKey ? deviceRuntime?.latestTimestamps.get(streamKey) : undefined;
  const latestCmd = streamKey ? deviceRuntime?.latestCommandsByStream.get(streamKey) : undefined;
  const isStaleReading = latestMeta
    ? (Date.now() - Date.parse(latestMeta.utc)) > STALE_TELEMETRY_AGE_MS
    : false;

  const eligibility = useMemo(
    /** Kiểm tra toàn bộ cổng sẵn sàng lệnh theo quyết định 589 trước khi bật thao tác SWITCH/BUTTON. */
    () => {
      void freshnessTick;
      return evaluateAuthoritativeCommandReadiness({
        device,
        presenceState: deviceRuntime?.presenceState ?? null,
        realtimeSyncReady,
        hasControlAccess: true,
        hasWritableTarget: bindingCheck.available && Boolean(stream),
      });
    },
    [device, deviceRuntime?.presenceState, realtimeSyncReady, bindingCheck.available, stream, freshnessTick],
  );
  const canDispatchControl = eligibility.eligible && realtimeSyncReady;

  // Đóng hộp thoại xác nhận BUTTON nếu cổng đồng bộ realtime bị khóa lại (mất kết nối / đang refetch hậu ACK).
  useEffect(() => {
    if (!canDispatchControl && buttonConfirmSnapshot) {
      setButtonConfirmSnapshot(null);
    }
  }, [canDispatchControl, buttonConfirmSnapshot]);

  // Chuyển focus an toàn vào modal xác nhận BUTTON khi mở và trả focus về nút mở khi đóng (`OQ-DASH-006`).
  useEffect(() => {
    const isOpen = Boolean(buttonConfirmSnapshot);
    if (isOpen && !wasConfirmOpenRef.current) {
      confirmCancelRef.current?.focus();
    } else if (!isOpen && wasConfirmOpenRef.current) {
      buttonTriggerRef.current?.focus();
    }
    wasConfirmOpenRef.current = isOpen;
  }, [buttonConfirmSnapshot]);

  // Hỗ trợ đóng hộp thoại xác nhận BUTTON bằng phím Escape.
  useEffect(() => {
    if (!buttonConfirmSnapshot) return;
    /** Đóng hộp thoại khi người dùng bấm Escape mà không gửi lệnh. */
    function handleKeyDown(event: KeyboardEvent): void {
      if (event.key === 'Escape') {
        event.preventDefault();
        setButtonConfirmSnapshot(null);
      }
    }
    window.addEventListener('keydown', handleKeyDown);
    return () => {
      window.removeEventListener('keydown', handleKeyDown);
    };
  }, [buttonConfirmSnapshot]);

  // Vẽ SVG gọn cho widget CHART (cũng ngắt nét qua điểm null hoặc bucket gap).
  const miniChartSvg = useMemo(() => {
    /** Tính polyline SVG ngắt nét khi gặp null/gap cho widget CHART. */
    if (!chartHistory || chartHistory.items.length === 0) return null;
    const rawValues: Array<{ val: number | null; gap: boolean }> =
      chartHistory.resolution === 'RAW'
        ? chartHistory.items.map((pt: RawTelemetryPointDto) => ({
            val: typeof pt.value === 'number' && Number.isFinite(pt.value) ? pt.value : null,
            gap: false,
          }))
        : chartHistory.items.map((bk: TelemetryBucketDto) => ({
            val: bk.gap ? null : bk.value,
            gap: bk.gap,
          }));
    const nums = rawValues.map((item) => item.val).filter((v): v is number => v !== null);
    if (nums.length === 0) return null;

    const width = 320;
    const height = 110;
    const pad = 10;
    const min = Math.min(...nums);
    const max = Math.max(...nums);
    const span = max - min || 2;
    const stepX = rawValues.length > 1 ? (width - pad * 2) / (rawValues.length - 1) : 0;

    const segments: string[] = [];
    let currentSeg: string[] = [];
    rawValues.forEach((item, index) => {
      const x = rawValues.length === 1 ? width / 2 : pad + index * stepX;
      if (item.val !== null && !item.gap) {
        const y = pad + (height - pad * 2) - ((item.val - min) / span) * (height - pad * 2);
        currentSeg.push(`${x.toFixed(1)},${y.toFixed(1)}`);
      } else if (currentSeg.length > 0) {
        segments.push(currentSeg.join(' '));
        currentSeg = [];
      }
    });
    if (currentSeg.length > 0) {
      segments.push(currentSeg.join(' '));
    }
    return { width, height, segments, min, max, count: rawValues.length };
  }, [chartHistory]);

  return (
    <article
      className={`db-widget-card ${!bindingCheck.available ? 'db-widget-unavailable' : ''}`}
      style={cardStyle}
      data-widget-id={widget.id}
      data-widget-type={widget.type}
    >
      <div className="op-panel-header">
        <div>
          <strong>{widget.type}</strong>{' '}
          <span className="dev-badge dev-badge-neutral">
            #{widget.mobileOrder} · {widget.layout.x},{widget.layout.y} ({widget.layout.w}x{widget.layout.h})
          </span>
        </div>
        {device && (
          <span className="op-hint-line">{device.name}</span>
        )}
      </div>

      {deviceRuntime?.loading && (
        <p className="op-hint-line">Đang tải thiết bị liên kết...</p>
      )}

      {!deviceRuntime?.loading && !bindingCheck.available && (
        <div role="status">
          <strong>Liên kết không khả dụng</strong>
          <p className="op-hint-line">{deviceRuntime?.error ?? bindingCheck.reason}</p>
        </div>
      )}

      {bindingCheck.available && widget.type === 'VALUE' && (
        <div>
          <p className="op-hint-line">{stream?.key ?? streamKey}</p>
          <div className="db-widget-value">
            {formatWidgetValue(latestValue)}
            {typeof latestValue === 'number' && stream?.unit ? ` ${stream.unit}` : ''}
          </div>
          {renderStreamReadingMeta(latestMeta, isStaleReading, timeZone)}
        </div>
      )}

      {bindingCheck.available && widget.type === 'GAUGE' && (() => {
        const cfgMin = widget.config && 'min' in widget.config ? widget.config.min : undefined;
        const cfgMax = widget.config && 'max' in widget.config ? widget.config.max : undefined;
        const gaugeMin = cfgMin ?? stream?.min ?? 0;
        const gaugeMax = cfgMax ?? stream?.max ?? 100;
        const numericVal = typeof latestValue === 'number' && Number.isFinite(latestValue)
          ? latestValue
          : null;
        const outOfRange = numericVal !== null && (numericVal < gaugeMin || numericVal > gaugeMax);
        const span = gaugeMax - gaugeMin;
        const pct = numericVal === null || span <= 0
          ? 0
          : Math.max(0, Math.min(100, ((numericVal - gaugeMin) / span) * 100));
        return (
          <div>
            <p className="op-hint-line">
              {stream?.key ?? streamKey} (Thang [{gaugeMin} .. {gaugeMax}])
            </p>
            <div className="db-widget-value">
              {numericVal === null ? 'Chưa có số đo' : `${numericVal}${stream?.unit ? ` ${stream.unit}` : ''}`}
            </div>
            <div className="db-gauge-track" aria-hidden="true">
              <div
                className={`db-gauge-fill ${outOfRange ? 'db-gauge-fill-over' : ''}`}
                style={{ width: `${pct}%` }}
              />
            </div>
            {outOfRange && (
              <span className="dev-badge dev-badge-error">Ngoài thang đo [{gaugeMin}, {gaugeMax}]</span>
            )}
            {renderStreamReadingMeta(latestMeta, isStaleReading, timeZone)}
          </div>
        );
      })()}

      {bindingCheck.available && widget.type === 'STATUS' && (
        widget.config?.source === 'PRESENCE' && device ? (
          <div>
            <div className="dev-badge-row">
              <span className={`dev-badge ${
                device.connectivity === 'ONLINE'
                  ? 'dev-badge-ok'
                  : device.connectivity === 'OFFLINE'
                    ? 'dev-badge-error'
                    : 'dev-badge-neutral'
              }`}>
                {device.connectivity}
              </span>
              <span className="dev-badge dev-badge-neutral">{device.lifecycle}</span>
              <span className="dev-badge dev-badge-neutral">
                Clock: {deviceRuntime?.clockStatus ?? 'UNKNOWN'}
              </span>
            </div>
            <p className="op-hint-line">
              lastSeen: {device.lastSeen ? formatUtcTimestampInTimezone(device.lastSeen, timeZone) : 'Chưa từng kết nối'}
            </p>
            <p className="op-hint-line">Bảo trì: {device.maintenance}</p>
          </div>
        ) : (
          <div>
            <p className="op-hint-line">{stream?.key ?? streamKey} (STREAM)</p>
            <div className="db-widget-value">{formatWidgetValue(latestValue)}</div>
            {renderStreamReadingMeta(latestMeta, isStaleReading, timeZone)}
          </div>
        )
      )}

      {bindingCheck.available && widget.type === 'SWITCH' && stream && (
        <div>
          <p className="op-hint-line">{stream.key}</p>
          <div className="op-state-split">
            <div>
              <span className="op-state-label">Reported</span>
              <strong>{formatWidgetValue(latestCmd?.reported?.[stream.key] ?? latestValue)}</strong>
            </div>
            <div>
              <span className="op-state-label">Requested</span>
              <strong>{latestCmd ? formatWidgetValue(latestCmd.requestedValue) : 'Chưa gửi'}</strong>
            </div>
          </div>
          {latestCmd && <p className="op-hint-line">{formatCommandStatusSummary(latestCmd)}</p>}
          <div className="dev-actions-row">
            <button
              type="button"
              className="dev-btn dev-btn-primary"
              disabled={!canDispatchControl || submittingCommand}
              onClick={() => {
                void onExecuteWidgetCommand(widget.binding.deviceId, stream, true);
              }}
            >
              BẬT (true)
            </button>
            <button
              type="button"
              className="dev-btn"
              disabled={!canDispatchControl || submittingCommand}
              onClick={() => {
                void onExecuteWidgetCommand(widget.binding.deviceId, stream, false);
              }}
            >
              TẮT (false)
            </button>
          </div>
          {!realtimeSyncReady && (
            <p className="op-hint-line">Chờ WebSocket subscribe.ack &amp; đồng bộ hậu ACK trước khi điều khiển.</p>
          )}
          {realtimeSyncReady && !eligibility.eligible && (
            <p className="op-hint-line">{eligibility.reasons[0]}</p>
          )}
        </div>
      )}

      {bindingCheck.available && widget.type === 'BUTTON' && stream && (
        <div>
          <p className="op-hint-line">
            {stream.key} {'->'} Giá trị gán: <code>{String(widget.config.value)}</code>
          </p>
          {latestCmd && <p className="op-hint-line">{formatCommandStatusSummary(latestCmd)}</p>}
          <button
            ref={buttonTriggerRef}
            type="button"
            className="dev-btn dev-btn-primary"
            disabled={!canDispatchControl || submittingCommand}
            onClick={() => {
              setButtonConfirmSnapshot({
                widgetId: widget.id,
                deviceId: widget.binding.deviceId,
                streamKey: stream.key,
                value: widget.config.value,
                dashboardId,
                dashboardRevision,
                workspaceId,
              });
            }}
          >
            Thực thi nút nhấn ({String(widget.config.value)})
          </button>
          {!realtimeSyncReady && (
            <p className="op-hint-line">Chờ WebSocket subscribe.ack &amp; đồng bộ hậu ACK trước khi điều khiển.</p>
          )}
          {realtimeSyncReady && !eligibility.eligible && (
            <p className="op-hint-line">{eligibility.reasons[0]}</p>
          )}
        </div>
      )}

      {bindingCheck.available && widget.type === 'CHART' && (
        <div>
          <p className="op-hint-line">
            {stream?.key ?? streamKey} · {widget.config?.resolution ?? 'MINUTE'}{' '}
            {widget.config?.aggregate ?? 'avg'} (
            {resolveSeriesDisplayUnit(stream?.unit ?? null, widget.config?.aggregate ?? 'avg') ?? 'không đơn vị'})
          </p>
          {loadingChart && <p className="op-hint-line">Đang tải chuỗi biểu đồ...</p>}
          {chartError && <p className="op-hint-line">{chartError}</p>}
          {!loadingChart && !chartError && chartHistory?.coverageRange === null && (
            <p className="op-hint-line">Chưa có mẫu trong cửa sổ thời gian của biểu đồ.</p>
          )}
          {miniChartSvg && (
            <svg
              viewBox={`0 0 ${miniChartSvg.width} ${miniChartSvg.height}`}
              className="op-svg-canvas"
              role="img"
              aria-label={`Biểu đồ thu gọn ${stream?.key ?? streamKey}`}
            >
              {miniChartSvg.segments.map((points, idx) => (
                <polyline key={`mini-${idx}`} fill="none" points={points} className="op-series-line" />
              ))}
            </svg>
          )}
        </div>
      )}

      {buttonConfirmSnapshot && stream && (
        <div className="db-modal-backdrop" role="dialog" aria-modal="true" aria-label="Xác nhận nút điều khiển">
          <div className="db-modal-card">
            <h4>Xác nhận gửi lệnh từ nút bấm</h4>
            <p>
              Thiết bị: <strong>{device?.name}</strong> (<code>{buttonConfirmSnapshot.deviceId}</code>)
            </p>
            <p>
              Actuator: <code>{buttonConfirmSnapshot.streamKey}</code> ={' '}
              <code>{String(buttonConfirmSnapshot.value)}</code> (dashboard rev {buttonConfirmSnapshot.dashboardRevision})
            </p>
            <p className="op-hint-line">
              Hệ thống chốt snapshot tham số tại thời điểm mở hộp thoại; đổi workspace hoặc cập nhật widget sẽ tự hủy xác nhận.
            </p>
            <div className="dev-actions-row">
              <button
                type="button"
                className="dev-btn dev-btn-primary"
                disabled={submittingCommand || !eligibility.eligible}
                onClick={() => {
                  const frozen = buttonConfirmSnapshot;
                  setButtonConfirmSnapshot(null);
                  void onExecuteWidgetCommand(frozen.deviceId, stream, frozen.value);
                }}
              >
                Xác nhận gửi SET_VALUE
              </button>
              <button
                ref={confirmCancelRef}
                type="button"
                className="dev-btn"
                onClick={() => setButtonConfirmSnapshot(null)}
              >
                Hủy
              </button>
            </div>
          </div>
        </div>
      )}
    </article>
  );
}
