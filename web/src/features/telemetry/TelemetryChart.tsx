import { useMemo } from 'react';
import {
  formatUtcTimestampInTimezone,
  resolveSeriesDisplayUnit,
  type RawTelemetryPointDto,
  type TelemetryBucketDto,
  type TelemetryHistoryDto,
} from './telemetryContract.ts';
import type { StreamOutputDto } from '../templates/templateContract.ts';

interface TelemetryChartProps {
  history: TelemetryHistoryDto;
  stream?: StreamOutputDto;
  timeZone: string;
}

interface NormalizedSeriesRow {
  id: string;
  utcLabel: string;
  utcTimestamp: string;
  localLabel: string;
  numericValue: number | null;
  displayValue: string;
  isNullValue: boolean;
  isGap: boolean;
  isPartial: boolean;
  isServerTime: boolean;
  min?: number | null;
  max?: number | null;
  avg?: number | null;
  count?: number;
  nullCount?: number;
  qualityNote: string;
}

const SVG_WIDTH = 640;
const SVG_HEIGHT = 220;
const PAD_LEFT = 54;
const PAD_RIGHT = 18;
const PAD_TOP = 18;
const PAD_BOTTOM = 30;

/**
 * Chuẩn hóa một giá trị thô (số, boolean, chuỗi hoặc null) thành nhãn hiển thị trung thực,
 * bảo toàn số `0` thay vì biến thành rỗng.
 * Input
 * Param: value — giá trị đọc từ điểm/bucket telemetry.
 * Param: isGap — true nếu bucket bị thiếu hoàn toàn dữ liệu (`gap: true`).
 * Output: chuỗi hiển thị cho bảng và nhãn truy cập.
 */
function formatTelemetryCellValue(value: number | boolean | string | null, isGap: boolean): string {
  if (isGap) {
    return '— (gap)';
  }
  if (value === null) {
    return 'null';
  }
  if (typeof value === 'boolean') {
    return value ? 'true' : 'false';
  }
  return String(value);
}

/**
 * Chuyển đổi danh sách điểm `RAW` hoặc `BUCKET` thành cấu trúc chuẩn thống nhất cho biểu đồ và bảng.
 * Input
 * Param: history — phản hồi lịch sử telemetry đã xác thực.
 * Param: timeZone — múi giờ IANA người dùng đang chọn để hiển thị song song với UTC.
 * Output: mảng `NormalizedSeriesRow` theo đúng thứ tự thời gian từ phản hồi.
 */
function normalizeHistoryRows(history: TelemetryHistoryDto, timeZone: string): NormalizedSeriesRow[] {
  if (history.resolution === 'RAW') {
    return history.items.map((item: RawTelemetryPointDto) => {
      const numericValue = typeof item.value === 'number' && Number.isFinite(item.value)
        ? item.value
        : null;
      const isServerTime = item.timeBasis === 'SERVER' || item.quality === 'SERVER_TIME';
      const qualityParts: string[] = [item.quality];
      if (isServerTime) {
        qualityParts.push('SERVER_TIME');
      }
      return {
        id: item.pointId,
        utcLabel: item.effectiveAt,
        utcTimestamp: item.effectiveAt,
        localLabel: formatUtcTimestampInTimezone(item.effectiveAt, timeZone),
        numericValue,
        displayValue: formatTelemetryCellValue(item.value, false),
        isNullValue: item.value === null,
        isGap: false,
        isPartial: false,
        isServerTime,
        qualityNote: qualityParts.join(' · '),
      };
    });
  }

  return history.items.map((bucket: TelemetryBucketDto) => {
    const isServerTime = bucket.qualityCounts.SERVER_TIME > 0;
    const notes: string[] = [];
    if (bucket.gap) notes.push('GAP');
    if (bucket.partial) notes.push('PARTIAL');
    if (isServerTime) notes.push(`SERVER_TIME (${bucket.qualityCounts.SERVER_TIME})`);
    if (bucket.nullCount > 0) notes.push(`NULL (${bucket.nullCount})`);
    return {
      id: bucket.bucketStart,
      utcLabel: `${bucket.bucketStart} -> ${bucket.bucketEnd}`,
      utcTimestamp: bucket.bucketStart,
      localLabel: formatUtcTimestampInTimezone(bucket.bucketStart, timeZone),
      numericValue: bucket.gap ? null : bucket.value,
      displayValue: formatTelemetryCellValue(bucket.value, bucket.gap),
      isNullValue: !bucket.gap && bucket.value === null,
      isGap: bucket.gap,
      isPartial: bucket.partial,
      isServerTime,
      min: bucket.min,
      max: bucket.max,
      avg: bucket.avg,
      count: bucket.count,
      nullCount: bucket.nullCount,
      qualityNote: notes.length > 0 ? notes.join(' · ') : 'GOOD',
    };
  });
}

/**
 * Hiển thị biểu đồ SVG đường gãy khúc (tự ngắt qua điểm `null` và vùng `gap`) kèm bảng dòng thời gian
 * tách biệt rõ số `0`, `null`, khoảng thiếu (`gap`), `SERVER_TIME` và `partial`.
 * Input
 * Param: props — đối tượng chứa `history`, `stream` (tùy chọn) và `timeZone` hiển thị.
 * Output: JSX `<section>` gồm biểu đồ trực quan (với stream `NUMBER` / `count`) và bảng chi tiết UTC/local.
 */
export function TelemetryChart({ history, stream, timeZone }: TelemetryChartProps) {
  const unitLabel = resolveSeriesDisplayUnit(history.unit ?? stream?.unit ?? null, history.aggregate);
  const rows = useMemo(
    /** Tính lại bảng điểm chuẩn hóa khi dữ liệu series hoặc múi giờ thay đổi. */
    () => normalizeHistoryRows(history, timeZone),
    [history, timeZone],
  );

  const numericValues = useMemo(
    /** Lọc riêng các giá trị số hợp lệ để tính miền trục Y mà vẫn giữ `0`. */
    () => rows.map((row) => row.numericValue).filter((val): val is number => val !== null),
    [rows],
  );

  const canPlotNumericSvg = numericValues.length > 0
    && (history.aggregate === 'count' || stream === undefined || stream.type === 'NUMBER');

  const chartGeometry = useMemo(() => {
    /** Tính tọa độ điểm SVG, dải gap và các đoạn polyline tách rời khi gặp null/gap. */
    if (!canPlotNumericSvg || rows.length === 0) {
      return null;
    }
    const rawMin = Math.min(...numericValues);
    const rawMax = Math.max(...numericValues);
    const span = rawMax - rawMin;
    const minVal = span === 0 ? rawMin - 1 : rawMin - span * 0.08;
    const maxVal = span === 0 ? rawMax + 1 : rawMax + span * 0.08;
    const plotWidth = SVG_WIDTH - PAD_LEFT - PAD_RIGHT;
    const plotHeight = SVG_HEIGHT - PAD_TOP - PAD_BOTTOM;

    const stepX = rows.length > 1 ? plotWidth / (rows.length - 1) : 0;
    const toX = (index: number) => (rows.length === 1 ? PAD_LEFT + plotWidth / 2 : PAD_LEFT + index * stepX);
    const toY = (val: number) => PAD_TOP + plotHeight - ((val - minVal) / (maxVal - minVal)) * plotHeight;

    const segments: string[] = [];
    let activeSegment: string[] = [];
    const points: Array<{
      id: string;
      x: number;
      y: number;
      row: NormalizedSeriesRow;
    }> = [];
    const missingMarkers: Array<{
      id: string;
      x: number;
      width: number;
      row: NormalizedSeriesRow;
    }> = [];

    rows.forEach((row, index) => {
      const x = toX(index);
      if (row.numericValue !== null && !row.isGap) {
        const y = toY(row.numericValue);
        activeSegment.push(`${x.toFixed(1)},${y.toFixed(1)}`);
        points.push({ id: row.id, x, y, row });
      } else {
        if (activeSegment.length > 0) {
          segments.push(activeSegment.join(' '));
          activeSegment = [];
        }
        const bandWidth = Math.max(8, stepX || 18);
        missingMarkers.push({
          id: row.id,
          x: Math.max(PAD_LEFT, x - bandWidth / 2),
          width: bandWidth,
          row,
        });
      }
    });
    if (activeSegment.length > 0) {
      segments.push(activeSegment.join(' '));
    }

    const zeroInRange = minVal <= 0 && maxVal >= 0;
    const zeroY = zeroInRange ? toY(0) : null;

    return {
      minLabel: Number(rawMin.toFixed(2)),
      midLabel: Number(((rawMin + rawMax) / 2).toFixed(2)),
      maxLabel: Number(rawMax.toFixed(2)),
      zeroY,
      segments,
      points,
      missingMarkers,
      plotHeight,
      plotWidth,
    };
  }, [canPlotNumericSvg, numericValues, rows]);

  return (
    <section className="op-chart-card" aria-label={`Chuỗi lịch sử ${history.stream}`}>
      <div className="op-chart-head">
        <div>
          <strong>{stream?.key ?? history.stream}</strong>{' '}
          <span className="dev-badge dev-badge-neutral">{history.resolution}</span>{' '}
          {history.aggregate && (
            <span className="dev-badge dev-badge-info">{history.aggregate}</span>
          )}{' '}
          {unitLabel !== null && (
            <span className="dev-badge dev-badge-neutral">Đơn vị: {unitLabel}</span>
          )}
        </div>
        <div className="op-chart-meta">
          <span>{rows.length} mục</span>
          <span>Múi giờ hiển thị: {timeZone}</span>
        </div>
      </div>

      {chartGeometry && (
        <figure className="op-svg-figure">
          <svg
            viewBox={`0 0 ${SVG_WIDTH} ${SVG_HEIGHT}`}
            className="op-svg-canvas"
            role="img"
            aria-label={`Biểu đồ ${history.stream} (${history.resolution}${history.aggregate ? ` ${history.aggregate}` : ''})`}
          >
            {/* Lưới ngang chuẩn min / mid / max */}
            <line x1={PAD_LEFT} y1={PAD_TOP} x2={SVG_WIDTH - PAD_RIGHT} y2={PAD_TOP} className="op-grid-line" />
            <line
              x1={PAD_LEFT}
              y1={PAD_TOP + chartGeometry.plotHeight / 2}
              x2={SVG_WIDTH - PAD_RIGHT}
              y2={PAD_TOP + chartGeometry.plotHeight / 2}
              className="op-grid-line"
            />
            <line
              x1={PAD_LEFT}
              y1={PAD_TOP + chartGeometry.plotHeight}
              x2={SVG_WIDTH - PAD_RIGHT}
              y2={PAD_TOP + chartGeometry.plotHeight}
              className="op-grid-line"
            />
            {chartGeometry.zeroY !== null && (
              <line
                x1={PAD_LEFT}
                y1={chartGeometry.zeroY}
                x2={SVG_WIDTH - PAD_RIGHT}
                y2={chartGeometry.zeroY}
                className="op-zero-line"
              />
            )}

            <text x={PAD_LEFT - 8} y={PAD_TOP + 4} textAnchor="end" className="op-axis-text">
              {chartGeometry.maxLabel}
            </text>
            <text
              x={PAD_LEFT - 8}
              y={PAD_TOP + chartGeometry.plotHeight / 2 + 4}
              textAnchor="end"
              className="op-axis-text"
            >
              {chartGeometry.midLabel}
            </text>
            <text
              x={PAD_LEFT - 8}
              y={PAD_TOP + chartGeometry.plotHeight + 4}
              textAnchor="end"
              className="op-axis-text"
            >
              {chartGeometry.minLabel}
            </text>

            {/* Dải nền đánh dấu gap (thiếu bucket) hoặc điểm NULL tách rời khỏi đường giá trị */}
            {chartGeometry.missingMarkers.map((marker) => (
              <rect
                key={marker.id}
                x={marker.x}
                y={PAD_TOP}
                width={marker.width}
                height={chartGeometry.plotHeight}
                className={marker.row.isGap ? 'op-gap-band' : 'op-null-band'}
              >
                <title>{`${marker.row.localLabel}: ${marker.row.displayValue}`}</title>
              </rect>
            ))}

            {/* Chỉ nối các đoạn có dữ liệu số thực; tuyệt đối không nối băng qua gap/null */}
            {chartGeometry.segments.map((polylinePoints, idx) => (
              <polyline
                key={`seg-${idx}`}
                fill="none"
                points={polylinePoints}
                className="op-series-line"
              />
            ))}

            {chartGeometry.points.map((pt) => (
              <circle
                key={pt.id}
                cx={pt.x}
                cy={pt.y}
                r={pt.row.isPartial ? 4.5 : 3.5}
                className={pt.row.isServerTime ? 'op-point-server-time' : 'op-point-good'}
              >
                <title>{`${pt.row.localLabel} | UTC ${pt.row.utcTimestamp} => ${pt.row.displayValue}`}</title>
              </circle>
            ))}

            {rows.length > 0 && (
              <>
                <text x={PAD_LEFT} y={SVG_HEIGHT - 8} textAnchor="start" className="op-axis-text">
                  {rows[0].localLabel}
                </text>
                <text x={SVG_WIDTH - PAD_RIGHT} y={SVG_HEIGHT - 8} textAnchor="end" className="op-axis-text">
                  {rows[rows.length - 1].localLabel}
                </text>
              </>
            )}
          </svg>
          <figcaption className="op-svg-legend">
            <span>
              <i className="op-legend-swatch op-legend-line" aria-hidden="true" /> Giá trị số (kể cả 0)
            </span>
            <span>
              <i className="op-legend-swatch op-legend-null" aria-hidden="true" /> Điểm null (ngắt đoạn)
            </span>
            <span>
              <i className="op-legend-swatch op-legend-gap" aria-hidden="true" /> Khoảng thiếu bucket (gap)
            </span>
            <span>
              <i className="op-legend-swatch op-legend-server" aria-hidden="true" /> Mốc SERVER_TIME fallback
            </span>
          </figcaption>
        </figure>
      )}

      {rows.length > 0 && (
        <div className="op-table-scroll">
          <table className="op-data-table">
            <thead>
              <tr>
                <th>Thời gian ({timeZone})</th>
                <th>Mốc UTC gốc</th>
                <th>Giá trị</th>
                {history.resolution !== 'RAW' && <th>Min / Max / Avg / Count</th>}
                <th>Chất lượng / Cờ</th>
              </tr>
            </thead>
            <tbody>
              {rows.map((row) => (
                <tr key={row.id} className={row.isGap ? 'op-row-gap' : row.isNullValue ? 'op-row-null' : undefined}>
                  <td>{row.localLabel}</td>
                  <td><code>{row.utcLabel}</code></td>
                  <td>
                    <strong data-telemetry-state={row.isGap ? 'gap' : row.isNullValue ? 'null' : 'value'}>
                      {row.displayValue}
                    </strong>
                    {unitLabel && !row.isGap && !row.isNullValue ? ` ${unitLabel}` : ''}
                  </td>
                  {history.resolution !== 'RAW' && (
                    <td>
                      {row.isGap
                        ? '—'
                        : `${row.min ?? 'null'} / ${row.max ?? 'null'} / ${row.avg ?? 'null'} / ${row.count ?? 0}`}
                    </td>
                  )}
                  <td>
                    {row.qualityNote}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </section>
  );
}
