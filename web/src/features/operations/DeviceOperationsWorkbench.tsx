import { useEffect, useMemo, useRef, useState } from 'react';
import type { SessionMetadata } from '../auth/api.ts';
import { getDeviceDetailApi, getDevicePresenceSnapshotApi, recoverDeviceBySerialApi } from '../devices/deviceApi.ts';
import type { DeviceDetailDto } from '../devices/deviceContract.ts';
import { getTelemetryHistoryApi } from '../telemetry/telemetryApi.ts';
import {
  computePresetUtcRange,
  formatUtcTimestampInTimezone,
  type TelemetryScalarValue,
} from '../telemetry/telemetryContract.ts';
import type { CommandUpdatedEventDto } from '../commands/commandContract.ts';
import { CommandControlPanel } from '../commands/CommandControlPanel.tsx';
import { TelemetryHistoryPanel } from '../telemetry/TelemetryHistoryPanel.tsx';
import { connectWorkspaceRealtime } from '../workspace/realtimeClient.ts';
import { isContractUuid, WorkspaceApiError } from '../workspace/workspaceApi.ts';
import '../dashboards/dashboards.css';

interface DeviceOperationsWorkbenchProps {
  workspaceId: string;
  workspaceRole: 'ADMIN' | 'USER';
  accountId: string | null;
  session: SessionMetadata;
  onSessionExpired?: () => void;
}

const SESSION_INVALID_CODES = new Set([
  'SESSION_EXPIRED',
  'SESSION_REVOKED',
  'AUTH_CONTEXT_MISMATCH',
  'CSRF_INVALID',
]);

/**
 * Bàn làm việc Vận hành Thiết bị (`FEAT-TN-014`–`019`) cho cả ADMIN và USER chủ sở hữu:
 * nạp chi tiết thiết bị theo UUID (`GET /devices/{id}`) hoặc Serial (ADMIN), theo dõi WS `device.presence.changed`,
 * xem lịch sử/xuất CSV (`014`/`015`) và điều khiển lệnh an toàn (`016`–`019`).
 * Input
 * Param: props — ngữ cảnh workspace, vai trò, tài khoản và phiên hiện hành.
 * Output: JSX workbench vận hành thiết bị cô lập hoàn toàn theo workspace.
 */
export function DeviceOperationsWorkbench({
  workspaceId,
  workspaceRole,
  accountId,
  session,
  onSessionExpired,
}: DeviceOperationsWorkbenchProps) {
  const [deviceIdInput, setDeviceIdInput] = useState<string>('');
  const [serialInput, setSerialInput] = useState<string>('');
  const [loadingDevice, setLoadingDevice] = useState<boolean>(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [device, setDevice] = useState<DeviceDetailDto | null>(null);
  const [clockStatus, setClockStatus] = useState<string | null | undefined>(undefined);
  const [latestValues, setLatestValues] = useState<Map<string, TelemetryScalarValue | null>>(() => new Map());
  const [wsStatus, setWsStatus] = useState<'connecting' | 'authenticated' | 'disconnected'>('disconnected');
  const [latestCommandEvent, setLatestCommandEvent] = useState<CommandUpdatedEventDto | null>(null);
  const [timeZone, setTimeZone] = useState<string>('Asia/Bangkok');

  const contextGenRef = useRef<number>(0);

  // Xóa sạch thiết bị, telemetry và command event ngay lập tức khi chuyển workspace.
  useEffect(() => {
    contextGenRef.current += 1;
    setDevice(null);
    setClockStatus(undefined);
    setLatestValues(new Map());
    setLatestCommandEvent(null);
    setLoadError(null);
  }, [workspaceId, accountId]);

  /** Nạp chi tiết `DeviceDetailDto` theo UUID và thăm dò giá trị gần nhất của các stream (nếu 014 đã mount). */
  async function loadDeviceByUuid(targetId: string): Promise<void> {
    if (!isContractUuid(targetId)) {
      setLoadError('UUID thiết bị không đúng định dạng chuẩn.');
      return;
    }
    const expectedGen = contextGenRef.current;
    setLoadingDevice(true);
    setLoadError(null);
    try {
      const detail = await getDeviceDetailApi({ workspaceId, session }, targetId);
      if (contextGenRef.current !== expectedGen) return;
      setDevice(detail);
      setClockStatus(undefined);
      setLatestCommandEvent(null);

      const snapshotMap = new Map<string, TelemetryScalarValue | null>();
      const { from, to } = computePresetUtcRange('24h');
      await Promise.all(
        detail.templateSnapshot.streams.slice(0, 6).map(async (stream) => {
          try {
            const history = await getTelemetryHistoryApi(
              { workspaceId, session },
              detail.id,
              { from, to, stream: stream.key, resolution: 'RAW', limit: 10 },
              undefined,
              stream.type,
            );
            if (history.resolution === 'RAW' && history.items.length > 0) {
              snapshotMap.set(stream.key, history.items[history.items.length - 1].value);
            }
          } catch {
            // Không chặn nạp thiết bị nếu route lịch sử telemetry đang chưa mount.
          }
        }),
      );
      if (contextGenRef.current !== expectedGen) return;
      setLatestValues(snapshotMap);

      try {
        const presenceSnap = await getDevicePresenceSnapshotApi({ workspaceId, session }, detail.id);
        if (contextGenRef.current !== expectedGen) return;
        if ('clockStatus' in presenceSnap) {
          setClockStatus(presenceSnap.clockStatus);
        }
      } catch {
        // Giữ clockStatus ở undefined nếu endpoint snapshot chưa sẵn sàng trên backend.
      }
    } catch (error) {
      if (contextGenRef.current !== expectedGen) return;
      if (
        error instanceof WorkspaceApiError
        && [401, 409].includes(error.status)
        && SESSION_INVALID_CODES.has(error.code)
      ) {
        onSessionExpired?.();
        return;
      }
      setDevice(null);
      setLoadError(
        error instanceof WorkspaceApiError
          ? `${error.code} (HTTP ${error.status || 0}): Không thể tải thiết bị trong workspace hiện hành.`
          : 'Không thể tải thông tin chi tiết thiết bị.',
      );
    } finally {
      if (contextGenRef.current === expectedGen) {
        setLoadingDevice(false);
      }
    }
  }

  /** Tìm thiết bị qua Serial (chỉ ADMIN) rồi nạp tiếp `DeviceDetailDTO`. */
  async function handleLookupBySerial(): Promise<void> {
    const trimmed = serialInput.trim();
    if (!trimmed) return;
    const expectedGen = contextGenRef.current;
    setLoadingDevice(true);
    setLoadError(null);
    try {
      const page = await recoverDeviceBySerialApi({ workspaceId, session }, trimmed);
      if (contextGenRef.current !== expectedGen) return;
      if (page.items.length === 0) {
        setLoadError(`Không tìm thấy thiết bị serial "${trimmed}" trong workspace hiện tại.`);
        return;
      }
      await loadDeviceByUuid(page.items[0].id);
    } catch (error) {
      if (contextGenRef.current !== expectedGen) return;
      setLoadError(
        error instanceof WorkspaceApiError
          ? `${error.code} (HTTP ${error.status || 0})`
          : 'Lỗi khi tra cứu serial thiết bị.',
      );
    } finally {
      if (contextGenRef.current === expectedGen) {
        setLoadingDevice(false);
      }
    }
  }

  const realtimeResources = useMemo(
    /** Đăng ký kênh invalidation cho thiết bị đang mở. */
    () => (device ? [{ resourceType: 'device' as const, resourceId: device.id }] : []),
    [device],
  );

  // Mở WebSocket khi đang theo dõi một thiết bị cụ thể trong workspace.
  useEffect(() => {
    if (!device) {
      setWsStatus('disconnected');
      return;
    }
    const expectedGen = contextGenRef.current;
    const disconnect = connectWorkspaceRealtime({
      workspaceId,
      session,
      resources: realtimeResources,
      onStatusChange: (status) => {
        if (contextGenRef.current === expectedGen) {
          setWsStatus(status);
        }
      },
      onEvent: (event) => {
        if (contextGenRef.current !== expectedGen) return;
        if (event.kind === 'presence' && event.event.resourceId === device.id) {
          const data = event.event.data;
          // Làm mới projection clock cũ theo quy tắc device-presence-event.v1 rồi tải lại snapshot nếu khả dụng.
          setClockStatus(null);
          setDevice((prev) =>
            prev && prev.id === device.id
              ? {
                  ...prev,
                  connectivity: data.to,
                  maintenance: data.maintenanceJobId ? 'OTA' : 'NONE',
                  lastSeen: data.lastSeen,
                }
              : prev,
          );
          void getDevicePresenceSnapshotApi({ workspaceId, session }, device.id)
            .then((snap) => {
              if (contextGenRef.current === expectedGen && 'clockStatus' in snap) {
                setClockStatus(snap.clockStatus);
              }
            })
            .catch(() => {
              // Bỏ qua nếu endpoint snapshot presence chưa sẵn sàng.
            });
          return;
        }
        if (event.kind === 'command' && event.event.data.deviceId === device.id) {
          setLatestCommandEvent(event.event);
        }
      },
    });
    return () => disconnect();
  }, [workspaceId, session, device, realtimeResources]);

  return (
    <div className="op-shell" aria-label="Vận hành Thiết bị 014–019">
      <section className="op-panel">
        <div className="op-panel-header">
          <div>
            <h3>Vận hành Thiết bị, Lịch sử &amp; Điều khiển (014–019)</h3>
            <p className="op-subtitle">
              Tải thiết bị bằng UUID (ADMIN hoặc USER chủ sở hữu) hoặc tra cứu Serial (ADMIN).
            </p>
          </div>
          <span className={`dev-badge ${
            wsStatus === 'authenticated'
              ? 'dev-badge-ok'
              : wsStatus === 'connecting'
                ? 'dev-badge-warn'
                : 'dev-badge-neutral'
          }`}>
            WS: {wsStatus}
          </span>
        </div>

        <div className="op-filter-grid">
          <label className="op-field">
            <span>Device UUID (`GET /api/v1/devices/&#123;id&#125;`)</span>
            <div className="dev-actions-row">
              <input
                type="text"
                value={deviceIdInput}
                onChange={(e) => setDeviceIdInput(e.target.value)}
                placeholder="Nhập UUID thiết bị"
              />
              <button
                type="button"
                className="dev-btn dev-btn-primary"
                disabled={loadingDevice}
                onClick={() => {
                  void loadDeviceByUuid(deviceIdInput.trim());
                }}
              >
                {loadingDevice ? 'Đang tải...' : 'Mở thiết bị'}
              </button>
            </div>
          </label>

          {workspaceRole === 'ADMIN' && (
            <label className="op-field">
              <span>Tra cứu theo Serial (`GET /devices?serial=...`)</span>
              <div className="dev-actions-row">
                <input
                  type="text"
                  value={serialInput}
                  onChange={(e) => setSerialInput(e.target.value)}
                  placeholder="Ví dụ: SN-1001"
                />
                <button
                  type="button"
                  className="dev-btn"
                  disabled={loadingDevice}
                  onClick={() => {
                    void handleLookupBySerial();
                  }}
                >
                  Tìm Serial
                </button>
              </div>
            </label>
          )}
        </div>

        {loadError && (
          <div className="dev-notice dev-notice-error" role="alert">
            {loadError}
          </div>
        )}

        {device && (
          <div className="dev-notice" role="status">
            <div className="dev-badge-row">
              <strong>{device.name}</strong>
              <span className="dev-badge dev-badge-neutral">{device.serial}</span>
              <span className="dev-badge dev-badge-neutral">{device.model}</span>
              <span className={`dev-badge ${device.connectivity === 'ONLINE' ? 'dev-badge-ok' : 'dev-badge-warn'}`}>
                {device.connectivity}
              </span>
              <span className="dev-badge dev-badge-neutral">{device.lifecycle}</span>
              <span className="dev-badge dev-badge-neutral">Maintenance: {device.maintenance}</span>
              <span className="dev-badge dev-badge-neutral">Clock: {clockStatus ?? 'UNKNOWN'}</span>
            </div>
            <p className="op-hint-line">
              lastSeen: {device.lastSeen ? formatUtcTimestampInTimezone(device.lastSeen, timeZone) : 'Chưa từng kết nối'} |{' '}
              Snapshot template pin: <code>{device.templateSnapshot.id}</code> (v{device.templateSnapshot.schemaVersion})
            </p>
          </div>
        )}
      </section>

      {device && (
        <>
          <CommandControlPanel
            workspaceId={workspaceId}
            accountId={accountId}
            session={session}
            device={device}
            clockStatus={clockStatus}
            timeZone={timeZone}
            latestValues={latestValues}
            incomingCommandEvent={latestCommandEvent}
            onSessionExpired={onSessionExpired}
          />
          <TelemetryHistoryPanel
            workspaceId={workspaceId}
            session={session}
            device={device}
            timeZone={timeZone}
            onTimeZoneChange={setTimeZone}
            onSessionExpired={onSessionExpired}
          />
        </>
      )}
    </div>
  );
}
