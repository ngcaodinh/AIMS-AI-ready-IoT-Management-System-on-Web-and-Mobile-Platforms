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
import {
  createCoalescedPostAckSync,
  createWorkspaceRealtimeController,
  type CoalescedPostAckSyncRunner,
  type WorkspaceRealtimeController,
  type WorkspaceRealtimeStatus,
} from '../workspace/realtimeClient.ts';
import { isContractUuid, WorkspaceApiError } from '../workspace/workspaceApi.ts';
import { normalizeProfileTimezone } from '../preferences/timezoneFormatter.ts';
import '../dashboards/dashboards.css';

interface DeviceOperationsWorkbenchProps {
  workspaceId: string;
  workspaceRole: 'ADMIN' | 'USER';
  accountId: string | null;
  session: SessionMetadata;
  displayTimezone?: string;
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
  displayTimezone = 'Asia/Bangkok',
  onSessionExpired,
}: DeviceOperationsWorkbenchProps) {
  const normalizedInitialTimezone = normalizeProfileTimezone(displayTimezone) ?? 'UTC';
  const [deviceIdInput, setDeviceIdInput] = useState<string>('');
  const [serialInput, setSerialInput] = useState<string>('');
  const [loadingDevice, setLoadingDevice] = useState<boolean>(false);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [device, setDevice] = useState<DeviceDetailDto | null>(null);
  const [clockStatus, setClockStatus] = useState<string | null | undefined>(undefined);
  const [latestValues, setLatestValues] = useState<Map<string, TelemetryScalarValue | null>>(() => new Map());
  const [wsStatus, setWsStatus] = useState<WorkspaceRealtimeStatus>('disconnected');
  const [realtimeSyncReady, setRealtimeSyncReady] = useState<boolean>(false);
  const [realtimeNotice, setRealtimeNotice] = useState<string | null>(null);
  const [trackedCommandIds, setTrackedCommandIds] = useState<string[]>([]);
  const [commandRefreshNonce, setCommandRefreshNonce] = useState<number>(0);
  const [telemetryRefreshNonce, setTelemetryRefreshNonce] = useState<number>(0);
  const [latestCommandEvent, setLatestCommandEvent] = useState<CommandUpdatedEventDto | null>(null);
  const [timeZone, setTimeZone] = useState<string>(normalizedInitialTimezone);

  // Đồng bộ lại múi giờ hiển thị khi hồ sơ WB-12 thay đổi từ tab Hồ sơ cá nhân (`FEAT-TN-041`).
  useEffect(
    /** Cập nhật `timeZone` hiển thị của workbench Vận hành khi `displayTimezone` hồ sơ đổi sang giá trị IANA hợp lệ. */
    () => {
      const nextNormalized = normalizeProfileTimezone(displayTimezone);
      if (nextNormalized) {
        setTimeZone(nextNormalized);
      }
    },
    [displayTimezone],
  );

  const contextGenRef = useRef<number>(0);
  const realtimeControllerRef = useRef<WorkspaceRealtimeController | null>(null);
  const coalescedSyncRef = useRef<CoalescedPostAckSyncRunner | null>(null);
  const lastPresenceRevisionRef = useRef<number>(0);
  const lastDeviceRevisionRef = useRef<number>(0);
  const activeDeviceRef = useRef<DeviceDetailDto | null>(null);
  activeDeviceRef.current = device;

  // Xóa sạch thiết bị, telemetry và command event ngay lập tức khi chuyển workspace.
  useEffect(() => {
    contextGenRef.current += 1;
    setDevice(null);
    setClockStatus(undefined);
    setLatestValues(new Map());
    setLatestCommandEvent(null);
    setTrackedCommandIds([]);
    setWsStatus('disconnected');
    setRealtimeSyncReady(false);
    setRealtimeNotice(null);
    setLoadError(null);
    lastPresenceRevisionRef.current = 0;
    lastDeviceRevisionRef.current = 0;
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
      lastPresenceRevisionRef.current = 0;
      lastDeviceRevisionRef.current = detail.revision ?? 0;
      setClockStatus(undefined);
      setLatestCommandEvent(null);
      setRealtimeNotice(null);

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

  const activeDeviceId = device?.id ?? null;

  /**
   * Thăm dò lại giá trị telemetry RAW mới nhất cho tối đa 6 stream đầu tiên của thiết bị đang mở.
   * Input
   * Param: targetDevice — snapshot thiết bị hiện hành chứa template stream đã pin.
   * Param: expectedGen — thế hệ context tại thời điểm bắt đầu gọi HTTP.
   * Side effects: cập nhật `latestValues` khi cùng context generation.
   */
  async function probeDeviceLatestValues(
    targetDevice: DeviceDetailDto,
    expectedGen: number,
  ): Promise<void> {
    const snapshotMap = new Map<string, TelemetryScalarValue | null>();
    const { from, to } = computePresetUtcRange('24h');
    await Promise.all(
      targetDevice.templateSnapshot.streams.slice(0, 6).map(async (stream) => {
        try {
          const history = await getTelemetryHistoryApi(
            { workspaceId, session },
            targetDevice.id,
            { from, to, stream: stream.key, resolution: 'RAW', limit: 10 },
            undefined,
            stream.type,
          );
          if (history.resolution === 'RAW' && history.items.length > 0) {
            snapshotMap.set(stream.key, history.items[history.items.length - 1].value);
          }
        } catch {
          // Không chặn luồng chính nếu endpoint telemetry lịch sử đang chưa mount.
        }
      }),
    );
    if (contextGenRef.current === expectedGen) {
      setLatestValues(snapshotMap);
    }
  }

  /**
   * Đồng bộ lại toàn bộ GET theo phạm vi thiết bị ngay sau khi nhận `subscribe.ack`
   * hoặc khi có sự kiện `device.updated` cần làm mới `DeviceDetailDto`.
   * Input
   * Param: targetId — UUID thiết bị đang mở.
   * Param: expectedGen — contextGeneration chống rò dữ liệu khi đổi workspace.
   * Side effects: cập nhật `device`, `clockStatus`, `latestValues` và tăng nonce cho lệnh/telemetry.
   */
  async function refetchDeviceScope(targetId: string, expectedGen: number): Promise<void> {
    const latestDetail = await getDeviceDetailApi({ workspaceId, session }, targetId);
    if (contextGenRef.current !== expectedGen) return;
    setDevice(latestDetail);
    if (latestDetail.revision) {
      lastDeviceRevisionRef.current = Math.max(lastDeviceRevisionRef.current, latestDetail.revision);
    }
    await probeDeviceLatestValues(latestDetail, expectedGen);
    if (contextGenRef.current !== expectedGen) return;
    try {
      const presenceSnap = await getDevicePresenceSnapshotApi({ workspaceId, session }, latestDetail.id);
      if (contextGenRef.current === expectedGen && 'clockStatus' in presenceSnap) {
        setClockStatus(presenceSnap.clockStatus);
      }
    } catch {
      // Giữ nguyên clockStatus nếu endpoint presence snapshot chưa mount.
    }
    if (contextGenRef.current === expectedGen) {
      setCommandRefreshNonce((prev) => prev + 1);
      setTelemetryRefreshNonce((prev) => prev + 1);
    }
  }

  const realtimeResources = useMemo(
    /** Đăng ký kênh invalidation cho `DEVICE` đang mở và các `COMMAND` đang theo dõi (tối đa 64). */
    () => {
      if (!activeDeviceId) return [];
      return [
        { resourceType: 'DEVICE' as const, resourceId: activeDeviceId },
        ...trackedCommandIds.map((id) => ({ resourceType: 'COMMAND' as const, resourceId: id })),
      ];
    },
    [activeDeviceId, trackedCommandIds],
  );

  // Cập nhật diff subscribe/unsubscribe `COMMAND` trên socket hiện có mà không ngắt kết nối.
  useEffect(() => {
    realtimeControllerRef.current?.setResources(realtimeResources);
  }, [realtimeResources]);

  // Mở WebSocket khi đang theo dõi một thiết bị cụ thể; giữ nguyên kết nối khi chỉ cập nhật field của cùng `device.id`.
  useEffect(() => {
    if (!activeDeviceId) {
      setWsStatus('disconnected');
      setRealtimeSyncReady(false);
      realtimeControllerRef.current = null;
      coalescedSyncRef.current?.dispose();
      coalescedSyncRef.current = null;
      return;
    }

    const expectedGen = contextGenRef.current;
    setRealtimeSyncReady(false);
    setRealtimeNotice(null);

    const syncRunner = createCoalescedPostAckSync(
      async () => {
        if (contextGenRef.current !== expectedGen) return;
        try {
          await refetchDeviceScope(activeDeviceId, expectedGen);
        } catch (error) {
          if (
            contextGenRef.current === expectedGen
            && error instanceof WorkspaceApiError
            && [401, 409].includes(error.status)
            && SESSION_INVALID_CODES.has(error.code)
          ) {
            onSessionExpired?.();
          }
        }
      },
      (phase) => {
        if (contextGenRef.current !== expectedGen) return;
        setRealtimeSyncReady(phase === 'ready');
      },
    );
    coalescedSyncRef.current = syncRunner;

    const controller = createWorkspaceRealtimeController({
      workspaceId,
      session,
      resources: [
        { resourceType: 'DEVICE', resourceId: activeDeviceId },
        ...trackedCommandIds.map((id) => ({ resourceType: 'COMMAND' as const, resourceId: id })),
      ],
      onStatusChange: (status) => {
        if (contextGenRef.current !== expectedGen) return;
        setWsStatus(status);
        if (status !== 'authenticated') {
          setRealtimeSyncReady(false);
        }
      },
      onSubscribed: ({ isInitialForSocket }) => {
        if (contextGenRef.current !== expectedGen) return;
        setRealtimeNotice(null);
        if (isInitialForSocket) {
          // Chờ `subscribe.ack` đầu tiên (hoặc sau reconnect) rồi mới chạy refetch hậu ACK có coalescing.
          syncRunner.requestSync();
          return;
        }
        // Khi mới subscribe thêm `COMMAND` phát sinh từ POST/lookup, refetch command hậu ACK ngay.
        setCommandRefreshNonce((prev) => prev + 1);
      },
      onSubscriptionError: (frame) => {
        if (contextGenRef.current !== expectedGen) return;
        setRealtimeSyncReady(false);
        setRealtimeNotice(
          `Đăng ký WebSocket bị từ chối (${frame.code}${frame.requestId ? `, req ${frame.requestId}` : ''}).`,
        );
      },
      onPolicyClose: ({ code, reason }) => {
        if (contextGenRef.current !== expectedGen) return;
        // Đóng mã 1008 hoặc thu hồi phiên: xóa cache thiết bị trong RAM và kiểm tra lại quyền qua HTTP.
        syncRunner.dispose();
        setRealtimeSyncReady(false);
        setDevice(null);
        setLatestValues(new Map());
        setClockStatus(undefined);
        setRealtimeNotice(`Kết nối WebSocket bị đóng vì chính sách/xác thực (${String(code)}: ${reason}).`);
        void getDeviceDetailApi({ workspaceId, session }, activeDeviceId)
          .then((freshDetail) => {
            if (contextGenRef.current === expectedGen) {
              setDevice(freshDetail);
            }
          })
          .catch((error) => {
            if (contextGenRef.current !== expectedGen) return;
            if (
              error instanceof WorkspaceApiError
              && [401, 409].includes(error.status)
              && SESSION_INVALID_CODES.has(error.code)
            ) {
              onSessionExpired?.();
              return;
            }
            setLoadError('Không còn quyền truy cập thiết bị hoặc phiên WS đã bị thu hồi (1008).');
          });
      },
      onEvent: (event) => {
        if (contextGenRef.current !== expectedGen) return;
        syncRunner.notifyInvalidation();

        if (event.kind === 'presence' && event.event.resourceId === activeDeviceId) {
          if (event.event.revision <= lastPresenceRevisionRef.current) {
            return;
          }
          lastPresenceRevisionRef.current = event.event.revision;
          const data = event.event.data;
          // Frame v1 xóa clock projection cũ cho tới khi refetch snapshot hoàn tất.
          setClockStatus(null);
          setDevice((prev) =>
            prev && prev.id === activeDeviceId
              ? {
                  ...prev,
                  connectivity: data.to,
                  maintenance: data.maintenanceJobId ? 'OTA' : 'NONE',
                  lastSeen: data.lastSeen,
                }
              : prev,
          );
          void getDevicePresenceSnapshotApi({ workspaceId, session }, activeDeviceId)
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

        if (event.kind === 'device_updated' && event.event.resourceId === activeDeviceId) {
          if (event.event.revision <= lastDeviceRevisionRef.current) {
            return;
          }
          lastDeviceRevisionRef.current = event.event.revision;
          void getDeviceDetailApi({ workspaceId, session }, activeDeviceId)
            .then((latestDetail) => {
              if (contextGenRef.current === expectedGen) {
                setDevice(latestDetail);
              }
            })
            .catch(() => {
              // Giữ state hiện tại nếu HTTP chi tiết lỗi tạm thời.
            });
          return;
        }

        if (event.kind === 'telemetry' && event.event.resourceId === activeDeviceId) {
          // `telemetry.stored` dùng `revision: null`, đã khử trùng theo `eventId`; luôn refetch view telemetry khớp device.
          if (activeDeviceRef.current) {
            void probeDeviceLatestValues(activeDeviceRef.current, expectedGen);
          }
          setTelemetryRefreshNonce((prev) => prev + 1);
          return;
        }

        if (event.kind === 'command' && event.event.data.deviceId === activeDeviceId) {
          setLatestCommandEvent(event.event);
        }
      },
    });
    realtimeControllerRef.current = controller;

    return () => {
      syncRunner.dispose();
      coalescedSyncRef.current = null;
      controller.close();
      if (realtimeControllerRef.current === controller) {
        realtimeControllerRef.current = null;
      }
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [workspaceId, session, activeDeviceId, onSessionExpired]);

  return (
    <div className="op-shell" aria-label="Vận hành Thiết bị 014–019">
      <section className="op-panel">
        <div className="op-panel-header">
          <div>
            <h3>Vận hành Thiết bị, Lịch sử &amp; Điều khiển</h3>
            <p className="op-subtitle">
              Mở thiết bị theo mã UUID hoặc tra cứu nhanh theo Serial.
            </p>
          </div>
          <div className="dev-badge-row">
            <span className="dev-badge dev-badge-neutral">Múi giờ: {timeZone}</span>
            <span className={`dev-badge ${
              realtimeSyncReady
                ? 'dev-badge-ok'
                : wsStatus === 'connecting' || wsStatus === 'subscribing' || wsStatus === 'reconnecting' || wsStatus === 'authenticated'
                  ? 'dev-badge-warn'
                  : 'dev-badge-neutral'
            }`}>
              {realtimeSyncReady
                ? 'Thời gian thực: Đã kết nối'
                : wsStatus === 'disconnected'
                  ? 'Thời gian thực: Chưa kết nối'
                  : 'Thời gian thực: Đang kết nối…'}
            </span>
            {activeDeviceId && wsStatus === 'disconnected' && (
              <button
                type="button"
                className="dev-btn"
                onClick={() => {
                  realtimeControllerRef.current?.reconnectNow();
                }}
              >
                Kết nối lại WS
              </button>
            )}
          </div>
        </div>

        {realtimeNotice && (
          <div className="dev-notice dev-notice-warning" role="status">
            {realtimeNotice}
          </div>
        )}

        <div className="op-filter-grid">
          <label className="op-field">
            <span>Mã UUID thiết bị</span>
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
              <span>Tra cứu theo Serial</span>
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
            realtimeSyncReady={realtimeSyncReady}
            externalCommandRefreshNonce={commandRefreshNonce}
            onTrackedCommandIdsChange={setTrackedCommandIds}
            onSessionExpired={onSessionExpired}
          />
          <TelemetryHistoryPanel
            workspaceId={workspaceId}
            session={session}
            device={device}
            timeZone={timeZone}
            externalRefreshNonce={telemetryRefreshNonce}
            onTimeZoneChange={setTimeZone}
            onSessionExpired={onSessionExpired}
          />
        </>
      )}
    </div>
  );
}
