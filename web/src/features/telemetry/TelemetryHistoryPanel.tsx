import { useEffect, useMemo, useRef, useState } from 'react';
import type { SessionMetadata } from '../auth/api.ts';
import type { DeviceDetailDto } from '../devices/deviceContract.ts';
import { WorkspaceApiError } from '../workspace/workspaceApi.ts';
import {
  computePresetUtcRange,
  formatUtcTimestampInTimezone,
  MAX_EXPORT_STREAMS,
  supportsNumericAggregate,
  type TelemetryAggregate,
  type TelemetryHistoryDto,
  type TelemetryResolution,
} from './telemetryContract.ts';
import {
  exportTelemetryCsvApi,
  fetchAllTelemetrySeriesApi,
  triggerBrowserCsvDownload,
  type TelemetryCsvDownloadResult,
} from './telemetryApi.ts';
import { TelemetryChart } from './TelemetryChart.tsx';

interface TelemetryHistoryPanelProps {
  workspaceId: string;
  session: SessionMetadata;
  device: DeviceDetailDto;
  timeZone: string;
  externalRefreshNonce?: number;
  onTimeZoneChange: (nextTimeZone: string) => void;
  onSessionExpired?: () => void;
}

const TIMEZONE_OPTIONS = [
  'UTC',
  'Asia/Ho_Chi_Minh',
  'Asia/Bangkok',
  'Asia/Tokyo',
  'Europe/London',
  'America/New_York',
];

/**
 * Ghép `timeZone` đang chọn vào danh sách `<option>` để select luôn hiển thị đúng mọi múi giờ IANA hợp lệ từ hồ sơ WB-12.
 * Input
 * Param: activeZone — múi giờ IANA hiện tại.
 * Output: mảng múi giờ không trùng lặp.
 */
function buildTimezoneOptions(activeZone: string): string[] {
  return TIMEZONE_OPTIONS.includes(activeZone) ? TIMEZONE_OPTIONS : [activeZone, ...TIMEZONE_OPTIONS];
}

const SESSION_INVALID_CODES = new Set([
  'SESSION_EXPIRED',
  'SESSION_REVOKED',
  'AUTH_CONTEXT_MISMATCH',
  'CSRF_INVALID',
]);

/**
 * Chuyển mã lỗi `WorkspaceApiError` của nhánh telemetry/CSV sang thông báo tiếng Việt trung thực
 * cho từng giới hạn 014 (`QUERY_TOO_LARGE`, `AGGREGATE_UNSUPPORTED`, `CURSOR_INVALID`) và 015 (10.000 dòng CSV).
 * Input
 * Param: error — ngoại lệ phát sinh từ HTTP client hoặc validator.
 * Param: kind — ngữ cảnh truy vấn biểu đồ (`history`) hoặc xuất CSV (`csv`).
 * Output: chuỗi thông báo rõ ràng hướng dẫn người dùng điều chỉnh bộ lọc.
 */
function formatTelemetryErrorMessage(error: unknown, kind: 'history' | 'csv'): string {
  if (!(error instanceof WorkspaceApiError)) {
    return error instanceof Error ? error.message : 'Lỗi không xác định khi tải dữ liệu telemetry.';
  }
  switch (error.code) {
    case 'QUERY_TOO_LARGE':
      return kind === 'csv'
        ? 'Số dòng xuất CSV vượt giới hạn tối đa 10.000 dòng (422 QUERY_TOO_LARGE). Hãy thu hẹp khoảng thời gian, giảm số stream hoặc đổi sang MINUTE/HOUR.'
        : 'Truy vấn vượt quá giới hạn tối đa 1000 điểm hoặc quá 7 ngày (422 QUERY_TOO_LARGE). Hãy thu hẹp khoảng [from, to) hoặc chuyển sang MINUTE/HOUR.';
    case 'AGGREGATE_UNSUPPORTED':
      return 'Phép tổng hợp min/max/avg/count chỉ áp dụng cho stream kiểu NUMBER (422 AGGREGATE_UNSUPPORTED). Hãy chọn RAW cho stream BOOLEAN/ENUM/STRING.';
    case 'INVALID_STREAM':
      return 'Tên stream không tồn tại trong schema template đã pin của thiết bị (422 INVALID_STREAM).';
    case 'CURSOR_INVALID':
      return 'Con trỏ phân trang đã hết hạn hoặc không khớp bộ lọc (400 CURSOR_INVALID). Hãy tải lại dữ liệu từ đầu.';
    case 'RESOURCE_NOT_FOUND':
    case 'ENDPOINT_NOT_READY':
      return 'Không tìm thấy thiết bị hoặc endpoint telemetry lịch sử/CSV chưa sẵn sàng trên backend hiện tại.';
    case 'VALIDATION_ERROR':
      return 'Tham số truy vấn UTC hoặc danh sách stream chưa hợp lệ. Kiểm tra định dạng RFC3339-Z (from < to).';
    default:
      return `${error.code} (HTTP ${error.status || 0})`;
  }
}

/**
 * Bảng điều khiển lịch sử telemetry, đổi múi giờ hiển thị (UTC `[from, to)`) và xuất CSV đồng bộ (1–64 stream)
 * cho `FEAT-TN-014` và `FEAT-TN-015`. Tự động hủy request cũ khi đổi workspace, thiết bị hoặc bộ lọc.
 * Input
 * Param: props — ngữ cảnh workspace/session, chi tiết thiết bị đã pin template và lựa chọn múi giờ.
 * Output: JSX section cho vùng Lịch sử & Xuất CSV.
 */
export function TelemetryHistoryPanel({
  workspaceId,
  session,
  device,
  timeZone,
  externalRefreshNonce = 0,
  onTimeZoneChange,
  onSessionExpired,
}: TelemetryHistoryPanelProps) {
  const streams = device.templateSnapshot.streams;
  const initialRange = useMemo(
    /** Khởi tạo khung 24h UTC mặc định chỉ khi panel mới mount. */
    () => computePresetUtcRange('24h'),
    [],
  );

  const [selectedStreamKey, setSelectedStreamKey] = useState<string>(() => streams[0]?.key ?? '');
  const [preset, setPreset] = useState<'1h' | '24h' | '7d' | 'custom'>('24h');
  const [fromUtc, setFromUtc] = useState<string>(initialRange.from);
  const [toUtc, setToUtc] = useState<string>(initialRange.to);
  const [resolution, setResolution] = useState<TelemetryResolution>('MINUTE');
  const [aggregate, setAggregate] = useState<TelemetryAggregate>('avg');
  const [reloadNonce, setReloadNonce] = useState<number>(0);

  const [loadingHistory, setLoadingHistory] = useState<boolean>(false);
  const [historyError, setHistoryError] = useState<string | null>(null);
  const [historyData, setHistoryData] = useState<TelemetryHistoryDto | null>(null);

  const [exportStreamKeys, setExportStreamKeys] = useState<string[]>(() => {
    const numeric = streams.filter((item) => supportsNumericAggregate(item.type)).slice(0, 4);
    return numeric.length > 0
      ? numeric.map((item) => item.key)
      : streams.slice(0, Math.min(4, streams.length)).map((item) => item.key);
  });
  const [exportingCsv, setExportingCsv] = useState<boolean>(false);
  const [exportStatus, setExportStatus] = useState<string | null>(null);
  const [exportError, setExportError] = useState<string | null>(null);
  const [exportMeta, setExportMeta] = useState<TelemetryCsvDownloadResult | null>(null);
  const exportAbortRef = useRef<AbortController | null>(null);

  // Đồng bộ lại stream đang chọn khi đổi thiết bị hoặc đổi danh sách stream đã pin.
  useEffect(() => {
    setSelectedStreamKey((prev) => (streams.some((item) => item.key === prev) ? prev : streams[0]?.key ?? ''));
    const numeric = streams.filter((item) => supportsNumericAggregate(item.type)).slice(0, 4);
    setExportStreamKeys(
      numeric.length > 0
        ? numeric.map((item) => item.key)
        : streams.slice(0, Math.min(4, streams.length)).map((item) => item.key),
    );
    setHistoryData(null);
    setHistoryError(null);
    setExportMeta(null);
    setExportStatus(null);
    setExportError(null);
  }, [device.id, workspaceId, streams]);

  const selectedStream = useMemo(
    /** Tìm định nghĩa stream đã pin tương ứng khóa đang chọn. */
    () => streams.find((item) => item.key === selectedStreamKey),
    [streams, selectedStreamKey],
  );

  const numericAggregateAllowed = selectedStream ? supportsNumericAggregate(selectedStream.type) : true;
  const effectiveResolution: TelemetryResolution = !numericAggregateAllowed && resolution !== 'RAW'
    ? 'RAW'
    : resolution;

  const effectiveExportStreamKeys = useMemo(
    /** Lọc bỏ stream không phải NUMBER khỏi lượt xuất hiện tại nếu đang chọn tổng hợp MINUTE/HOUR. */
    () =>
      effectiveResolution === 'RAW'
        ? exportStreamKeys
        : exportStreamKeys.filter((key) => {
            const st = streams.find((item) => item.key === key);
            return st !== undefined && supportsNumericAggregate(st.type);
          }),
    [effectiveResolution, exportStreamKeys, streams],
  );

  // Hủy phiên export CSV đang chạy nếu rời thiết bị hoặc đổi workspace.
  useEffect(() => () => {
    exportAbortRef.current?.abort();
  }, [device.id, workspaceId]);

  // Nạp lại series lịch sử mỗi khi đổi thiết bị, workspace, stream, khung UTC hoặc độ phân giải.
  useEffect(() => {
    if (!selectedStreamKey) return;
    const controller = new AbortController();
    let active = true;

    /** Gọi API đọc toàn bộ trang lịch sử telemetry trong snapshot hiện hành. */
    async function loadSeries(): Promise<void> {
      setLoadingHistory(true);
      setHistoryError(null);
      try {
        const result = await fetchAllTelemetrySeriesApi(
          { workspaceId, session },
          device.id,
          {
            from: fromUtc.trim(),
            to: toUtc.trim(),
            stream: selectedStreamKey,
            resolution: effectiveResolution,
            ...(effectiveResolution === 'RAW' ? {} : { aggregate }),
          },
          controller.signal,
          selectedStream?.type,
        );
        if (!active || controller.signal.aborted) return;
        setHistoryData(result);
      } catch (error) {
        if (!active || controller.signal.aborted) return;
        if (
          error instanceof WorkspaceApiError
          && [401, 409].includes(error.status)
          && SESSION_INVALID_CODES.has(error.code)
        ) {
          onSessionExpired?.();
          return;
        }
        setHistoryData(null);
        setHistoryError(formatTelemetryErrorMessage(error, 'history'));
      } finally {
        if (active && !controller.signal.aborted) {
          setLoadingHistory(false);
        }
      }
    }

    void loadSeries();
    return () => {
      active = false;
      controller.abort();
    };
  }, [
    workspaceId,
    session,
    device.id,
    selectedStreamKey,
    selectedStream?.type,
    fromUtc,
    toUtc,
    effectiveResolution,
    aggregate,
    reloadNonce,
    externalRefreshNonce,
    onSessionExpired,
  ]);

  /** Cập nhật cặp `[from, to)` UTC chuẩn khi người dùng chọn preset nhanh 1h / 24h / 7 ngày. */
  function handleApplyPreset(nextPreset: '1h' | '24h' | '7d'): void {
    const nextRange = computePresetUtcRange(nextPreset);
    setPreset(nextPreset);
    setFromUtc(nextRange.from);
    setToUtc(nextRange.to);
  }

  /** Bật/tắt một stream trong danh sách stream đưa vào tệp CSV xuất ra. */
  function handleToggleExportStream(key: string): void {
    setExportStreamKeys((prev) => {
      if (prev.includes(key)) {
        return prev.filter((item) => item !== key);
      }
      if (prev.length >= MAX_EXPORT_STREAMS) {
        return prev;
      }
      return [...prev, key];
    });
  }

  /**
   * Gọi API xuất CSV, gắn Blob download một lần và thông báo trung thực kết quả giao cho trình duyệt
   * (không khẳng định đã lưu thành công lên ổ cứng hệ điều hành).
   */
  async function handleExportCsv(): Promise<void> {
    exportAbortRef.current?.abort();
    const controller = new AbortController();
    exportAbortRef.current = controller;

    setExportingCsv(true);
    setExportError(null);
    setExportStatus(null);
    setExportMeta(null);

    try {
      const streamTypesByKey = new Map(streams.map((item) => [item.key, item.type]));
      const result = await exportTelemetryCsvApi(
        { workspaceId, session },
        device.id,
        {
          from: fromUtc.trim(),
          to: toUtc.trim(),
          streams: effectiveExportStreamKeys,
          resolution: effectiveResolution,
          ...(effectiveResolution === 'RAW' ? {} : { aggregate }),
        },
        streamTypesByKey,
        controller.signal,
      );
      if (controller.signal.aborted) return;

      triggerBrowserCsvDownload(result);
      setExportMeta(result);
      if (result.headers.rowCount === 0) {
        setExportStatus(
          `Đã tạo tệp ${result.filename} trên trình duyệt (0 dòng dữ liệu — chỉ gồm dòng tiêu đề CSV).`,
        );
      } else {
        setExportStatus(
          `Đã chuyển tệp ${result.filename} (${result.headers.rowCount} dòng) tới trình duyệt để tải xuống.`,
        );
      }
    } catch (error) {
      if (controller.signal.aborted) {
        setExportStatus('Đã hủy yêu cầu xuất CSV đang chờ.');
        return;
      }
      if (
        error instanceof WorkspaceApiError
        && [401, 409].includes(error.status)
        && SESSION_INVALID_CODES.has(error.code)
      ) {
        onSessionExpired?.();
        return;
      }
      setExportError(formatTelemetryErrorMessage(error, 'csv'));
    } finally {
      if (exportAbortRef.current === controller) {
        exportAbortRef.current = null;
      }
      setExportingCsv(false);
    }
  }

  /** Hủy yêu cầu tải CSV đang thực thi ngay lập tức. */
  function handleAbortCsvExport(): void {
    exportAbortRef.current?.abort();
  }

  return (
    <section className="op-panel" aria-labelledby="telemetry-history-heading">
      <div className="op-panel-header">
        <div>
          <h3 id="telemetry-history-heading">Lịch sử Telemetry &amp; Xuất CSV (014 / 015)</h3>
          <p className="op-subtitle">
            Truy vấn theo cửa sổ nửa mở UTC <code>[from, to)</code>; đổi múi giờ chỉ thay đổi cách hiển thị.
          </p>
        </div>
        <button
          type="button"
          className="dev-btn"
          onClick={() => setReloadNonce((n) => n + 1)}
          disabled={loadingHistory}
        >
          {loadingHistory ? 'Đang tải...' : 'Tải lại'}
        </button>
      </div>

      <div className="op-filter-grid">
        <label className="op-field">
          <span>Stream hiển thị</span>
          <select
            value={selectedStreamKey}
            onChange={(e) => setSelectedStreamKey(e.target.value)}
          >
            {streams.map((item) => (
              <option key={item.key} value={item.key}>
                {item.key} ({item.type})
              </option>
            ))}
          </select>
        </label>

        <label className="op-field">
          <span>Độ phân giải</span>
          <select
            value={effectiveResolution}
            onChange={(e) => setResolution(e.target.value as TelemetryResolution)}
          >
            <option value="RAW">RAW (Điểm gốc)</option>
            <option value="MINUTE" disabled={!numericAggregateAllowed}>
              MINUTE (Theo phút)
            </option>
            <option value="HOUR" disabled={!numericAggregateAllowed}>
              HOUR (Theo giờ)
            </option>
          </select>
        </label>

        {effectiveResolution !== 'RAW' && (
          <label className="op-field">
            <span>Phép tổng hợp (chỉ NUMBER)</span>
            <select
              value={aggregate}
              onChange={(e) => setAggregate(e.target.value as TelemetryAggregate)}
            >
              <option value="avg">avg (Trung bình)</option>
              <option value="min">min (Nhỏ nhất)</option>
              <option value="max">max (Lớn nhất)</option>
              <option value="count">count (Số mẫu)</option>
            </select>
          </label>
        )}

        <label className="op-field">
          <span>Múi giờ hiển thị</span>
          <select
            value={timeZone}
            onChange={
              /** Cập nhật múi giờ hiển thị cục bộ cho biểu đồ và nhãn thời gian telemetry (không sửa UTC gốc). */
              (e) => onTimeZoneChange(e.target.value)
            }
          >
            {buildTimezoneOptions(timeZone).map(
              /** Render từng lựa chọn múi giờ IANA hợp lệ trong bộ lọc lịch sử. */
              (tz) => (
                <option key={tz} value={tz}>
                  {tz}
                </option>
              ),
            )}
          </select>
        </label>
      </div>

      {!numericAggregateAllowed && resolution !== 'RAW' && (
        <div className="dev-notice dev-notice-warning" role="status">
          Stream <strong>{selectedStream?.key}</strong> có kiểu <code>{selectedStream?.type}</code> nên không hỗ trợ tổng hợp
          MINUTE/HOUR; hệ thống tự động giữ chế độ <code>RAW</code>.
        </div>
      )}

      <div className="op-range-row">
        <div className="dev-actions-row">
          <button
            type="button"
            className={`dev-btn ${preset === '1h' ? 'dev-btn-primary' : ''}`}
            onClick={() => handleApplyPreset('1h')}
          >
            1 giờ gần nhất
          </button>
          <button
            type="button"
            className={`dev-btn ${preset === '24h' ? 'dev-btn-primary' : ''}`}
            onClick={() => handleApplyPreset('24h')}
          >
            24 giờ
          </button>
          <button
            type="button"
            className={`dev-btn ${preset === '7d' ? 'dev-btn-primary' : ''}`}
            onClick={() => handleApplyPreset('7d')}
          >
            7 ngày
          </button>
        </div>

        <div className="op-utc-inputs">
          <label className="op-field">
            <span>From (UTC RFC3339-Z)</span>
            <input
              type="text"
              value={fromUtc}
              onChange={(e) => {
                setPreset('custom');
                setFromUtc(e.target.value);
              }}
            />
          </label>
          <label className="op-field">
            <span>To (UTC RFC3339-Z, nửa mở)</span>
            <input
              type="text"
              value={toUtc}
              onChange={(e) => {
                setPreset('custom');
                setToUtc(e.target.value);
              }}
            />
          </label>
        </div>
      </div>

      <p className="op-hint-line">
        Hiển thị tương ứng ({timeZone}):{' '}
        <strong>{formatUtcTimestampInTimezone(fromUtc, timeZone)}</strong> {'->'}{' '}
        <strong>{formatUtcTimestampInTimezone(toUtc, timeZone)}</strong>
      </p>

      {historyError && (
        <div className="dev-notice dev-notice-error" role="alert">
          {historyError}
        </div>
      )}

      {historyData && (
        <>
          {historyData.retentionTruncated && (
            <div className="dev-notice dev-notice-warning" role="status">
              Khoảng dữ liệu vượt giới hạn lưu trữ (<code>retentionTruncated=true</code>). Độ phủ thực tế:{' '}
              <code>
                {historyData.coverageRange
                  ? `${historyData.coverageRange.from} -> ${historyData.coverageRange.to}`
                  : 'không có dữ liệu lưu giữ'}
              </code>
              .
            </div>
          )}

          {historyData.coverageRange === null && historyData.items.length === 0 ? (
            <div className="dev-notice" role="status">
              Không có dữ liệu telemetry trong khoảng <code>[{historyData.requestedRange.from}, {historyData.requestedRange.to})</code>{' '}
              (<code>coverageRange: null</code>).
            </div>
          ) : (
            <TelemetryChart history={historyData} stream={selectedStream} timeZone={timeZone} />
          )}
        </>
      )}

      <div className="op-export-box">
        <div className="op-panel-header">
          <div>
            <h4>Xuất tệp CSV (1–64 stream, tối đa 10.000 dòng)</h4>
            <p className="op-subtitle">
              Chọn danh sách stream xuất cùng khoảng UTC và độ phân giải phía trên.
            </p>
          </div>
          <div className="dev-actions-row">
            <button
              type="button"
              className="dev-btn dev-btn-primary"
              onClick={() => {
                void handleExportCsv();
              }}
              disabled={exportingCsv || effectiveExportStreamKeys.length === 0}
            >
              {exportingCsv ? 'Đang xuất CSV...' : `Xuất CSV (${effectiveExportStreamKeys.length} stream)`}
            </button>
            {exportingCsv && (
              <button type="button" className="dev-btn dev-btn-danger" onClick={handleAbortCsvExport}>
                Hủy tải CSV
              </button>
            )}
          </div>
        </div>

        <div className="op-checkbox-wrap">
          {streams.map((item) => {
            const incompatibleWithAggregate =
              effectiveResolution !== 'RAW' && !supportsNumericAggregate(item.type);
            return (
              <label key={`csv-${item.key}`} className="op-checkbox-pill">
                <input
                  type="checkbox"
                  checked={exportStreamKeys.includes(item.key) && !incompatibleWithAggregate}
                  disabled={incompatibleWithAggregate}
                  onChange={() => handleToggleExportStream(item.key)}
                />
                <span>{item.key}{incompatibleWithAggregate ? ' (cần RAW)' : ''}</span>
              </label>
            );
          })}
        </div>

        {exportError && (
          <div className="dev-notice dev-notice-error" role="alert">
            {exportError}
          </div>
        )}
        {exportStatus && (
          <div className="dev-notice" role="status">
            <p>{exportStatus}</p>
            {exportMeta && (
              <p className="op-hint-line">
                <code>X-Export-Requested-Range</code>: {exportMeta.headers.requestedRangeRaw} |{' '}
                <code>X-Export-Coverage-Range</code>: {exportMeta.headers.coverageRangeRaw} |{' '}
                <code>X-Export-Retention-Truncated</code>: {String(exportMeta.headers.retentionTruncated)} |{' '}
                <code>X-Export-Row-Count</code>: {exportMeta.headers.rowCount}
              </p>
            )}
          </div>
        )}
      </div>
    </section>
  );
}
