import { useEffect, useMemo, useRef, useState } from 'react';
import type { SessionMetadata } from '../auth/api.ts';
import { getDeviceDetailApi, getDevicePresenceSnapshotApi, recoverDeviceBySerialApi } from '../devices/deviceApi.ts';
import {
  applyDevicePresenceSnapshot,
  applyDevicePresenceWsFrame,
  captureDevicePresenceSnapshotFetchContext,
  createDevicePresenceClientState,
  formatDeviceClockStatus,
  invalidateDevicePresenceSnapshotReadiness,
  markDevicePresenceReconnect,
  setDevicePresenceTransportReady,
  type DeviceDetailDto,
  type DevicePresenceClientState,
} from '../devices/deviceContract.ts';
import { getTelemetryHistoryApi } from '../telemetry/telemetryApi.ts';
import {
  computePresetUtcRange,
  formatUtcTimestampInTimezone,
  type TelemetryScalarValue,
} from '../telemetry/telemetryContract.ts';
import {
  evaluateAuthoritativeCommandReadiness,
  type CommandUpdatedEventDto,
} from '../commands/commandContract.ts';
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
  const [presenceState, setPresenceState] = useState<DevicePresenceClientState | null>(null);
  const [freshnessTick, setFreshnessTick] = useState<number>(0);
  const [latestValues, setLatestValues] = useState<Map<string, TelemetryScalarValue | null>>(() => new Map());
  const [wsStatus, setWsStatus] = useState<WorkspaceRealtimeStatus>('disconnected');
  const [realtimeSyncReady, setRealtimeSyncReady] = useState<boolean>(false);
  const [realtimeNotice, setRealtimeNotice] = useState<string | null>(null);
  const [trackedCommandIds, setTrackedCommandIds] = useState<string[]>([]);
  const [commandRefreshNonce, setCommandRefreshNonce] = useState<number>(0);
  const [telemetryRefreshNonce, setTelemetryRefreshNonce] = useState<number>(0);
  const [latestCommandEvent, setLatestCommandEvent] = useState<CommandUpdatedEventDto | null>(null);
  const [timeZone, setTimeZone] = useState<string>(normalizedInitialTimezone);

  // Đồng bộ lại múi giờ hiển thị khi hồ sơ WB-12 thay đổi từ tab Hồ sơ cá nhân.
  useEffect(() => {
    const nextNormalized = normalizeProfileTimezone(displayTimezone);
    if (nextNormalized) {
      setTimeZone(nextNormalized);
    }
  }, [displayTimezone]);

  const contextGenRef = useRef<number>(0);
  const authGenRef = useRef<number>(0);
  const realtimeControllerRef = useRef<WorkspaceRealtimeController | null>(null);
  const coalescedSyncRef = useRef<CoalescedPostAckSyncRunner | null>(null);
  const lastDeviceRevisionRef = useRef<number>(0);
  const activeDeviceRef = useRef<DeviceDetailDto | null>(null);
  activeDeviceRef.current = device;
  const presenceStateRef = useRef<DevicePresenceClientState | null>(null);
  presenceStateRef.current = presenceState;

  /** Cập nhật đồng thời state React và ref để các handler bất đồng bộ luôn đọc đúng `recoveryGeneration`. */
  function commitPresenceState(next: DevicePresenceClientState | null): void {
    presenceStateRef.current = next;
    setPresenceState(next);
  }

  // Xóa sạch thiết bị, telemetry và command event ngay lập tức khi chuyển workspace hoặc phiên auth.
  useEffect(() => {
    contextGenRef.current += 1;
    authGenRef.current += 1;
    setDevice(null);
    commitPresenceState(null);
    setLatestValues(new Map());
    setLatestCommandEvent(null);
    setTrackedCommandIds([]);
    setWsStatus('disconnected');
    setRealtimeSyncReady(false);
    setRealtimeNotice(null);
    setLoadError(null);
    lastDeviceRevisionRef.current = 0;
  }, [workspaceId, accountId, session.contextId]);

  // Kiểm tra định kỳ độ tươi `snapshotTime + monotonic elapsed` để tự khóa khi vượt 30s lúc tab đang mở.
  useEffect(() => {
    if (presenceState?.clockStatus !== 'SYNCED' || presenceState.requiresSnapshotRefetch || presenceState.clockSnapshotInvalidated) {
      return;
    }
    const timer = window.setInterval(() => {
      setFreshnessTick((prev) => prev + 1);
    }, 5000);
    return () => {
      window.clearInterval(timer);
    };
  }, [presenceState]);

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
      lastDeviceRevisionRef.current = detail.revision ?? 0;
      const initialPresence = createDevicePresenceClientState(
        {
          authGeneration: authGenRef.current,
          workspaceId,
          deviceId: detail.id,
        },
        { wsReady: false },
      );
      commitPresenceState(initialPresence);
      setLatestCommandEvent(null);
      setRealtimeNotice(null);

      await probeDeviceLatestValues(detail, expectedGen);
      if (contextGenRef.current !== expectedGen) return;

      await fetchAndApplyAuthoritativePresence(detail.id, expectedGen);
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
   * Thăm dò lại giá trị telemetry RAW mới nhất cho toàn bộ stream đã pin của thiết bị đang mở.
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
    const allStreams = targetDevice.templateSnapshot.streams;
    for (let idx = 0; idx < allStreams.length; idx += 6) {
      const chunk = allStreams.slice(idx, idx + 6);
      await Promise.all(
        chunk.map(async (stream) => {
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
    }
    if (contextGenRef.current === expectedGen) {
      setLatestValues(snapshotMap);
    }
  }

  /**
   * Đọc snapshot `/api/v1/devices/{id}/presence` (`cache: no-store`) với fence
   * `(authGeneration, workspaceId, deviceId, recoveryGeneration)` và xóa sẵn sàng ngay khi lỗi/thiếu.
   * Input
   * Param: targetDeviceId — UUID thiết bị đang mở.
   * Param: expectedGen — thế hệ context lúc khởi tạo request.
   * Output: `DevicePresenceClientState` mới nhất hoặc `null` nếu ngữ cảnh đã thay đổi.
   */
  async function fetchAndApplyAuthoritativePresence(
    targetDeviceId: string,
    expectedGen: number,
  ): Promise<DevicePresenceClientState | null> {
    const baseState = presenceStateRef.current;
    if (!baseState || baseState.contextKey.deviceId !== targetDeviceId) {
      return null;
    }
    const fetchCtx = captureDevicePresenceSnapshotFetchContext(baseState);
    try {
      const snap = await getDevicePresenceSnapshotApi({ workspaceId, session }, targetDeviceId);
      if (contextGenRef.current !== expectedGen) return null;
      const currentState = presenceStateRef.current;
      if (!currentState || currentState.contextKey.deviceId !== targetDeviceId) return null;
      const decision = applyDevicePresenceSnapshot(currentState, fetchCtx, snap);
      if (decision.outcome === 'SNAPSHOT_APPLIED') {
        commitPresenceState(decision.state);
        setDevice((prev) =>
          prev && prev.id === targetDeviceId
            ? {
                ...prev,
                lifecycle: decision.state.lifecycle ?? prev.lifecycle,
                connectivity: decision.state.connectivity,
                lastSeen: decision.state.lastSeen,
              }
            : prev,
        );
        return decision.state;
      }
      return currentState;
    } catch (error) {
      if (contextGenRef.current !== expectedGen) return null;
      if (
        error instanceof WorkspaceApiError
        && [401, 409].includes(error.status)
        && SESSION_INVALID_CODES.has(error.code)
      ) {
        onSessionExpired?.();
        return null;
      }
      const currentState = presenceStateRef.current;
      if (currentState && currentState.contextKey.deviceId === targetDeviceId) {
        const cleared = invalidateDevicePresenceSnapshotReadiness(currentState, false);
        commitPresenceState(cleared);
        return cleared;
      }
      return null;
    }
  }

  /**
   * Thăm dò lại toàn bộ GET `GET /devices/{id}/presence` mới trước khi phát `POST /commands` mới,
   * đảm bảo không bao giờ gửi lệnh bằng snapshot cũ, thiếu `clockStatus` hoặc quá 30s.
   * Output: `{ ok: true }` nếu mọi cổng 589 đạt; ngược lại khóa ngay sẵn sàng và trả lý do.
   */
  async function preflightCommandReadiness(): Promise<{ ok: true } | { ok: false; reason: string }> {
    const activeDev = activeDeviceRef.current;
    if (!activeDev) {
      return { ok: false, reason: 'Chưa có thiết bị được chọn trong workspace.' };
    }
    const expectedGen = contextGenRef.current;
    const appliedPresence = await fetchAndApplyAuthoritativePresence(activeDev.id, expectedGen);
    if (contextGenRef.current !== expectedGen) {
      return { ok: false, reason: 'Ngữ cảnh thiết bị/workspace đã thay đổi.' };
    }
    const check = evaluateAuthoritativeCommandReadiness({
      device: activeDeviceRef.current,
      presenceState: appliedPresence,
      realtimeSyncReady,
      hasControlAccess: true,
      hasWritableTarget: true,
    });
    if (!check.eligible) {
      if (presenceStateRef.current) {
        commitPresenceState(invalidateDevicePresenceSnapshotReadiness(presenceStateRef.current, false));
      }
      return { ok: false, reason: check.reasons.join(' ') };
    }
    return { ok: true };
  }

  /**
   * Khóa lại quyền điều khiển và kích hoạt resync ngay khi `POST /commands` bị server từ chối
   * (`409 CLOCK_UNSYNCED`, `DEVICE_OFFLINE`, `DEVICE_MAINTENANCE`, `DEVICE_BUSY` hoặc `403`).
   */
  function handleCommandRejectedRelock(): void {
    const current = presenceStateRef.current;
    if (current) {
      commitPresenceState(invalidateDevicePresenceSnapshotReadiness(current, true));
    }
    if (coalescedSyncRef.current) {
      coalescedSyncRef.current.requestSync();
    } else if (activeDeviceRef.current) {
      void fetchAndApplyAuthoritativePresence(activeDeviceRef.current.id, contextGenRef.current);
    }
  }

  /**
   * Đồng bộ lại toàn bộ GET theo phạm vi thiết bị ngay sau khi nhận `subscribe.ack`
   * hoặc khi có sự kiện `device.updated` cần làm mới `DeviceDetailDto`.
   * Input
   * Param: targetId — UUID thiết bị đang mở.
   * Param: expectedGen — contextGeneration chống rò dữ liệu khi đổi workspace.
   * Side effects: cập nhật `device`, `presenceState`, `latestValues` và tăng nonce cho lệnh/telemetry.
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
    await fetchAndApplyAuthoritativePresence(latestDetail.id, expectedGen);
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
          const current = presenceStateRef.current;
          if (current) {
            const disconnected = setDevicePresenceTransportReady(current, false);
            commitPresenceState(
              status === 'reconnecting' || status === 'disconnected'
                ? markDevicePresenceReconnect(disconnected)
                : disconnected,
            );
          }
        }
      },
      onSubscribed: ({ isInitialForSocket, isReconnect }) => {
        if (contextGenRef.current !== expectedGen) return;
        setRealtimeNotice(null);
        const current = presenceStateRef.current;
        if (current) {
          const withReconnect = isReconnect ? markDevicePresenceReconnect(current) : current;
          commitPresenceState(setDevicePresenceTransportReady(withReconnect, true));
        }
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
        commitPresenceState(null);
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
          const current = presenceStateRef.current;
          if (!current) return;
          const decision = applyDevicePresenceWsFrame(current, event.event, {
            authGeneration: authGenRef.current,
            workspaceId,
            deviceId: activeDeviceId,
          });
          commitPresenceState(decision.state);
          if (decision.outcome === 'TRANSITION_APPLIED') {
            const data = event.event.data;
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
            // Mọi transition hợp lệ xóa clock projection v2 cũ và yêu cầu refetch coalesced hậu ACK.
            syncRunner.requestSync();
          } else if (decision.shouldRefetchSnapshot) {
            syncRunner.requestSync();
          }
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
              <span className="dev-badge dev-badge-neutral">
                Clock: {formatDeviceClockStatus(presenceState?.clockStatus)}
              </span>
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
            clockStatus={presenceState?.clockStatus}
            presenceState={presenceState}
            freshnessTick={freshnessTick}
            timeZone={timeZone}
            latestValues={latestValues}
            incomingCommandEvent={latestCommandEvent}
            realtimeSyncReady={realtimeSyncReady}
            externalCommandRefreshNonce={commandRefreshNonce}
            onPreflightCommandReadiness={preflightCommandReadiness}
            onCommandRejectedRelock={handleCommandRejectedRelock}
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
