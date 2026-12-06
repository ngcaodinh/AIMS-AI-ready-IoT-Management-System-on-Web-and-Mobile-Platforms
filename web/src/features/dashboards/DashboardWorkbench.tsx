import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import type { SessionMetadata } from '../auth/api.ts';
import type { StreamOutputDto } from '../templates/templateContract.ts';
import { getDeviceDetailApi, getDevicePresenceSnapshotApi, recoverDeviceBySerialApi } from '../devices/deviceApi.ts';
import {
  applyDevicePresenceSnapshot,
  applyDevicePresenceWsFrame,
  captureDevicePresenceSnapshotFetchContext,
  createDevicePresenceClientState,
  invalidateDevicePresenceSnapshotReadiness,
  markDevicePresenceReconnect,
  setDevicePresenceTransportReady,
  type DeviceDetailDto,
  type DevicePresenceClientState,
} from '../devices/deviceContract.ts';
import { fetchAllTelemetrySeriesApi, getTelemetryHistoryApi } from '../telemetry/telemetryApi.ts';
import {
  computePresetUtcRange,
  type TelemetryAggregate,
  type TelemetryHistoryDto,
  type TelemetryResolution,
  type TelemetryScalarValue,
} from '../telemetry/telemetryContract.ts';
import {
  buildCommandRequestPayload,
  evaluateAuthoritativeCommandReadiness,
  mergeCommandRevision,
  type CommandDto,
} from '../commands/commandContract.ts';
import { getCommandApi, submitDeviceCommandApi } from '../commands/commandApi.ts';
import {
  createCoalescedPostAckSync,
  createWorkspaceRealtimeController,
  type CoalescedPostAckSyncRunner,
  type RealtimeResourceRef,
  type WorkspaceRealtimeController,
  type WorkspaceRealtimeStatus,
} from '../workspace/realtimeClient.ts';
import { isContractUuid, WorkspaceApiError } from '../workspace/workspaceApi.ts';
import {
  normalizeProfileTimezone,
  resolveDisplayTimezoneOptions,
} from '../preferences/timezoneFormatter.ts';
import {
  buildChartWidgetConfig,
  DASHBOARD_GRID_COLUMNS,
  DEFAULT_CHART_WINDOW_SECONDS,
  MAX_CHART_WINDOW_SECONDS,
  MAX_DASHBOARD_WIDGETS,
  MIN_CHART_WINDOW_SECONDS,
  sortWidgetsByMobileOrder,
  UnsupportedDashboardSchemaError,
  validateDashboardWidgetsAggregate,
  type DashboardDto,
  type DashboardListItemDto,
  type DashboardWidgetDto,
  type PinnedDeviceCapabilitySource,
  type WidgetType,
} from './dashboardContract.ts';
import {
  createDashboardApi,
  deleteDashboardApi,
  getDashboardApi,
  listDashboardsApi,
  patchDashboardApi,
} from './dashboardApi.ts';
import {
  DashboardWidgetCard,
  type BoundDeviceRuntimeState,
  type WidgetChartFetchParams,
} from './DashboardWidgetCard.tsx';
import './dashboards.css';

interface DashboardWorkbenchProps {
  workspaceId: string;
  workspaceRole: 'ADMIN' | 'USER';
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
 * Tạo UUID mới phía client cho widget thêm vào builder (`AT-DASH-020`).
 * Output: chuỗi UUID v4 hợp lệ schema 0.1.2.
 */
function createWidgetUuid(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return crypto.randomUUID();
  }
  return '00000000-0000-4000-8000-000000000001';
}

/**
 * Tìm vị trí `y` trống tiếp theo bên dưới các widget hiện có trên lưới 12 cột
 * để widget mới không bị chồng chéo (`no-overlap`) khi thêm nhanh.
 * Input
 * Param: widgets — danh sách widget hiện có trong bản nháp builder.
 * Output: chỉ số hàng `y` không chồng chéo và giá trị `mobileOrder` kế tiếp.
 */
function findNextSlot(widgets: readonly DashboardWidgetDto[]): { y: number; mobileOrder: number } {
  let maxRowEnd = 0;
  let maxMobile = 0;
  for (const w of widgets) {
    maxRowEnd = Math.max(maxRowEnd, w.layout.y + w.layout.h);
    maxMobile = Math.max(maxMobile, w.mobileOrder);
  }
  return { y: maxRowEnd, mobileOrder: maxMobile + 1 };
}

/**
 * Diễn giải mã lỗi từ API Dashboard sang thông báo tiếng Việt cụ thể theo hợp đồng `020`.
 * Input
 * Param: error — ngoại lệ từ API hoặc validator.
 * Output: chuỗi thông báo lỗi rõ ràng.
 */
function formatDashboardError(error: unknown): string {
  if (error instanceof UnsupportedDashboardSchemaError) {
    return `Dashboard sử dụng schemaVersion=${String(error.observedSchemaVersion)} chưa được phiên bản Web này hỗ trợ (chế độ chỉ đọc an toàn).`;
  }
  if (!(error instanceof WorkspaceApiError)) {
    return error instanceof Error ? error.message : 'Lỗi không xác định khi làm việc với dashboard.';
  }
  switch (error.code) {
    case 'VERSION_CONFLICT':
      return '412 VERSION_CONFLICT: Dashboard vừa được cập nhật ở phiên/tab khác. Bản nháp của bạn vẫn được giữ nguyên.';
    case 'PRECONDITION_REQUIRED':
      return '428 PRECONDITION_REQUIRED: Thiếu header If-Match revision.';
    case 'WIDGET_INVALID':
      return `422 WIDGET_INVALID: Cấu hình widget hoặc liên kết thiết bị/stream chưa hợp lệ (${error.fieldErrors[0]?.path ?? ''}).`;
    case 'DASHBOARD_NOT_FOUND':
    case 'RESOURCE_NOT_FOUND':
      return '404 DASHBOARD_NOT_FOUND: Không tìm thấy dashboard trong phạm vi chủ sở hữu và workspace hiện hành.';
    case 'ENDPOINT_NOT_READY':
      return 'Endpoint dashboard này chưa được mount đầy đủ trên backend hiện tại (404/405).';
    case 'DEVICE_OFFLINE':
      return '409 DEVICE_OFFLINE: Thiết bị đang ngoại tuyến hoặc vượt quá cửa sổ lastSeen.';
    case 'DEVICE_MAINTENANCE':
      return '409 DEVICE_MAINTENANCE: Thiết bị đang ở chế độ bảo trì OTA.';
    case 'DEVICE_BUSY':
      return '409 DEVICE_BUSY: Thiết bị đang xử lý một lệnh khác chưa xong.';
    case 'CLOCK_UNSYNCED':
      return '409 CLOCK_UNSYNCED: Đồng hồ thiết bị chưa xác nhận SYNCED. Hệ thống đã khóa lại nút điều khiển để resync.';
    case 'COMMAND_INVALID':
      return '422 COMMAND_INVALID: Tham số lệnh không hợp lệ theo template đã pin.';
    case 'SERVICE_UNAVAILABLE':
      return '503 SERVICE_UNAVAILABLE: Dịch vụ tiếp nhận lệnh hoặc đọc snapshot tạm thời chưa sẵn sàng.';
    default:
      return `${error.code} (HTTP ${error.status || 0})`;
  }
}

/**
 * Bảng điều khiển Thiết kế & Vận hành Dashboard 6 widget (`FEAT-TN-020`) cho cả ADMIN và USER owner.
 * Tách biệt cấu hình đã lưu (Runtime View) với bản nháp đang chỉnh (Builder Mode),
 * hỗ trợ lưới 12 cột, preview Mobile 1 cột theo `mobileOrder`, CAS `If-Match`, `DELETE` và realtime WebSocket.
 * Input
 * Param: props — ngữ cảnh workspace, vai trò và metadata phiên hiện hành.
 * Output: JSX workbench đầy đủ cho quản lý và vận hành dashboard.
 */
export function DashboardWorkbench({
  workspaceId,
  workspaceRole,
  session,
  displayTimezone = 'Asia/Bangkok',
  onSessionExpired,
}: DashboardWorkbenchProps) {
  const normalizedInitialTimezone = normalizeProfileTimezone(displayTimezone) ?? 'UTC';
  const [items, setItems] = useState<DashboardListItemDto[]>([]);
  const [nextCursor, setNextCursor] = useState<string | null>(null);
  const [loadingList, setLoadingList] = useState<boolean>(false);
  const [listError, setListError] = useState<string | null>(null);

  const [newDashboardName, setNewDashboardName] = useState<string>('');
  const [creatingDashboard, setCreatingDashboard] = useState<boolean>(false);

  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [savedDashboard, setSavedDashboard] = useState<DashboardDto | null>(null);
  const [unsupportedSchemaVersion, setUnsupportedSchemaVersion] = useState<unknown>(null);
  const [loadingDetail, setLoadingDetail] = useState<boolean>(false);
  const [detailError, setDetailError] = useState<string | null>(null);

  const [previewMode, setPreviewMode] = useState<'desktop' | 'mobile'>('desktop');
  const [builderOpen, setBuilderOpen] = useState<boolean>(false);
  const [draftName, setDraftName] = useState<string>('');
  const [draftWidgets, setDraftWidgets] = useState<DashboardWidgetDto[]>([]);
  const [draftDirty, setDraftDirty] = useState<boolean>(false);
  const [savingPatch, setSavingPatch] = useState<boolean>(false);
  const [conflictActive, setConflictActive] = useState<boolean>(false);
  const [conflictServerSnapshot, setConflictServerSnapshot] = useState<DashboardDto | null>(null);
  const [loadingConflictServer, setLoadingConflictServer] = useState<boolean>(false);
  const [confirmDeleteOpen, setConfirmDeleteOpen] = useState<boolean>(false);
  const [deletingDashboard, setDeletingDashboard] = useState<boolean>(false);

  // Kho thiết bị cục bộ trong scope workspace hiện hành (nạp bằng UUID hoặc Serial).
  const [deviceUuidInput, setDeviceUuidInput] = useState<string>('');
  const [serialLookupInput, setSerialLookupInput] = useState<string>('');
  const [devicesRuntime, setDevicesRuntime] = useState<Record<string, BoundDeviceRuntimeState>>({});
  const [catalogNotice, setCatalogNotice] = useState<string | null>(null);

  // State biểu mẫu thêm/sửa widget trong Builder Mode.
  const [editingWidgetId, setEditingWidgetId] = useState<string | null>(null);
  const [newWidgetType, setNewWidgetType] = useState<WidgetType>('VALUE');
  const [newStatusSource, setNewStatusSource] = useState<'STREAM' | 'PRESENCE'>('STREAM');
  const [newWidgetDeviceId, setNewWidgetDeviceId] = useState<string>('');
  const [newWidgetStreamKey, setNewWidgetStreamKey] = useState<string>('');
  const [newButtonValue, setNewButtonValue] = useState<string>('true');
  const [newGaugeMin, setNewGaugeMin] = useState<string>('0');
  const [newGaugeMax, setNewGaugeMax] = useState<string>('100');
  const [newChartWindowSeconds, setNewChartWindowSeconds] = useState<string>(String(DEFAULT_CHART_WINDOW_SECONDS));
  const [newChartResolution, setNewChartResolution] = useState<TelemetryResolution>('MINUTE');
  const [newChartAggregate, setNewChartAggregate] = useState<TelemetryAggregate>('avg');

  const [timeZone, setTimeZone] = useState<string>(normalizedInitialTimezone);
  const [wsStatus, setWsStatus] = useState<WorkspaceRealtimeStatus>('disconnected');
  const [realtimeSyncReady, setRealtimeSyncReady] = useState<boolean>(false);
  const [realtimeNotice, setRealtimeNotice] = useState<string | null>(null);
  const [telemetryRefreshNonce, setTelemetryRefreshNonce] = useState<number>(0);
  const [freshnessTick, setFreshnessTick] = useState<number>(0);
  const [trackedCommandIds, setTrackedCommandIds] = useState<string[]>([]);
  const [submittingCommand, setSubmittingCommand] = useState<boolean>(false);
  const [actionStatus, setActionStatus] = useState<string | null>(null);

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
  const savedDashboardRef = useRef<DashboardDto | null>(null);
  savedDashboardRef.current = savedDashboard;
  const draftDirtyRef = useRef<boolean>(false);
  draftDirtyRef.current = draftDirty;
  const devicesRuntimeRef = useRef<Record<string, BoundDeviceRuntimeState>>({});
  devicesRuntimeRef.current = devicesRuntime;
  const trackedCommandIdsRef = useRef<string[]>([]);
  trackedCommandIdsRef.current = trackedCommandIds;
  const deviceRevisionRef = useRef<Record<string, number>>({});
  const commandRevisionRef = useRef<Record<string, number>>({});
  const chartInflightCacheRef = useRef<Map<string, Promise<TelemetryHistoryDto>>>(new Map());

  // Reset hoàn toàn toàn bộ state dashboard + thiết bị khi đổi workspace hoặc auth context để chặn rò rỉ chéo workspace.
  useEffect(() => {
    contextGenRef.current += 1;
    authGenRef.current += 1;
    chartInflightCacheRef.current.clear();
    setItems([]);
    setNextCursor(null);
    setListError(null);
    setSelectedId(null);
    setSavedDashboard(null);
    setUnsupportedSchemaVersion(null);
    setDetailError(null);
    setBuilderOpen(false);
    setEditingWidgetId(null);
    setDraftName('');
    setDraftWidgets([]);
    setDraftDirty(false);
    setConflictActive(false);
    setConflictServerSnapshot(null);
    setConfirmDeleteOpen(false);
    setDevicesRuntime({});
    setTrackedCommandIds([]);
    setWsStatus('disconnected');
    setRealtimeSyncReady(false);
    setRealtimeNotice(null);
    deviceRevisionRef.current = {};
    commandRevisionRef.current = {};
    setCatalogNotice(null);
    setActionStatus(null);
  }, [workspaceId, session.contextId]);

  // Kiểm tra định kỳ độ tươi `snapshotTime + monotonic elapsed` 0..30s cho các thiết bị đang mở SYNCED trên dashboard.
  useEffect(() => {
    const hasSyncedDevice = Object.values(devicesRuntime).some(
      (item) =>
        item.presenceState?.clockStatus === 'SYNCED'
        && !item.presenceState.requiresSnapshotRefetch
        && !item.presenceState.clockSnapshotInvalidated,
    );
    if (!hasSyncedDevice) return;
    const timer = window.setInterval(() => {
      setFreshnessTick((prev) => prev + 1);
    }, 5000);
    return () => {
      window.clearInterval(timer);
    };
  }, [devicesRuntime]);

  // Nạp danh sách dashboard owner khi mở tab hoặc đổi workspace.
  useEffect(() => {
    const controller = new AbortController();
    let active = true;
    const expectedGen = contextGenRef.current;

    /** Tải trang đầu danh sách dashboard thuộc người dùng trong workspace hiện tại. */
    async function loadInitialList(): Promise<void> {
      setLoadingList(true);
      setListError(null);
      try {
        const page = await listDashboardsApi({ workspaceId, session }, { limit: 20, signal: controller.signal });
        if (!active || controller.signal.aborted || contextGenRef.current !== expectedGen) return;
        setItems(page.items);
        setNextCursor(page.nextCursor);
        if (page.items.length > 0) {
          setSelectedId((prev) => prev ?? page.items[0].id);
        }
      } catch (error) {
        if (!active || controller.signal.aborted || contextGenRef.current !== expectedGen) return;
        if (
          error instanceof WorkspaceApiError
          && [401, 409].includes(error.status)
          && SESSION_INVALID_CODES.has(error.code)
        ) {
          onSessionExpired?.();
          return;
        }
        setListError(formatDashboardError(error));
      } finally {
        if (active && !controller.signal.aborted) {
          setLoadingList(false);
        }
      }
    }

    void loadInitialList();
    return () => {
      active = false;
      controller.abort();
    };
  }, [workspaceId, session, onSessionExpired]);

  /**
   * Thăm dò giá trị RAW mới nhất cho tất cả stream đã pin của một thiết bị gắn widget (chia lô 6 stream).
   * Input
   * Param: detail — chi tiết thiết bị đã pin template.
   * Output: đối tượng `{ latestValues, latestTimestamps }`.
   */
  async function probeDeviceTelemetrySnapshots(detail: DeviceDetailDto): Promise<{
    latestValues: Map<string, TelemetryScalarValue | null>;
    latestTimestamps: Map<string, { utc: string; timeBasis: 'DEVICE' | 'SERVER' }>;
  }> {
    const latestValues = new Map<string, TelemetryScalarValue | null>();
    const latestTimestamps = new Map<string, { utc: string; timeBasis: 'DEVICE' | 'SERVER' }>();
    const { from, to } = computePresetUtcRange('24h');
    const allStreams = detail.templateSnapshot.streams;
    for (let idx = 0; idx < allStreams.length; idx += 6) {
      const chunk = allStreams.slice(idx, idx + 6);
      await Promise.all(
        chunk.map(async (stream) => {
          try {
            const history = await getTelemetryHistoryApi(
              { workspaceId, session },
              detail.id,
              { from, to, stream: stream.key, resolution: 'RAW', limit: 20 },
              undefined,
              stream.type,
            );
            if (history.resolution === 'RAW' && history.items.length > 0) {
              const latestPoint = history.items[history.items.length - 1];
              latestValues.set(stream.key, latestPoint.value);
              latestTimestamps.set(stream.key, {
                utc: latestPoint.effectiveAt,
                timeBasis: latestPoint.timeBasis,
              });
            }
          } catch {
            // Bỏ qua nếu endpoint telemetry lịch sử chưa sẵn sàng trên backend hiện tại.
          }
        }),
      );
    }
    return { latestValues, latestTimestamps };
  }

  /**
   * Đọc và áp dụng snapshot `/api/v1/devices/{id}/presence` cho một thiết bị gắn widget
   * với fence `(authGeneration, workspaceId, deviceId, recoveryGeneration)` và fail-closed khi lỗi.
   * Input
   * Param: deviceId — UUID thiết bị gắn widget.
   * Param: expectedGen — thế hệ context khi bắt đầu gọi HTTP.
   * Param: basePresenceOverride — state presence khởi tạo nếu chưa có trong `devicesRuntimeRef`.
   * Output: `DevicePresenceClientState` sau áp dụng hoặc `null` nếu ngữ cảnh đã đổi.
   */
  async function fetchAndApplyDevicePresence(
    deviceId: string,
    expectedGen: number,
    basePresenceOverride?: DevicePresenceClientState,
  ): Promise<DevicePresenceClientState | null> {
    const baseState =
      basePresenceOverride
      ?? devicesRuntimeRef.current[deviceId]?.presenceState
      ?? createDevicePresenceClientState(
        { authGeneration: authGenRef.current, workspaceId, deviceId },
        { wsReady: realtimeControllerRef.current !== null && wsStatus === 'authenticated' },
      );
    const fetchCtx = captureDevicePresenceSnapshotFetchContext(baseState);
    try {
      const presenceSnap = await getDevicePresenceSnapshotApi({ workspaceId, session }, deviceId);
      if (contextGenRef.current !== expectedGen) return null;
      const latestRuntime = devicesRuntimeRef.current[deviceId];
      const targetBase = latestRuntime?.presenceState ?? baseState;
      const decision = applyDevicePresenceSnapshot(targetBase, fetchCtx, presenceSnap);
      const nextState = decision.outcome === 'SNAPSHOT_APPLIED' ? decision.state : targetBase;
      setDevicesRuntime((prev) => {
        const cur = prev[deviceId];
        if (!cur) return prev;
        return {
          ...prev,
          [deviceId]: {
            ...cur,
            clockStatus: nextState.clockStatus,
            presenceState: nextState,
            device:
              decision.outcome === 'SNAPSHOT_APPLIED' && cur.device
                ? {
                    ...cur.device,
                    lifecycle: nextState.lifecycle ?? cur.device.lifecycle,
                    connectivity: nextState.connectivity,
                    lastSeen: nextState.lastSeen,
                  }
                : cur.device,
          },
        };
      });
      return nextState;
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
      const targetBase = devicesRuntimeRef.current[deviceId]?.presenceState ?? baseState;
      const cleared = invalidateDevicePresenceSnapshotReadiness(targetBase, false);
      setDevicesRuntime((prev) => {
        const cur = prev[deviceId];
        if (!cur) return prev;
        return {
          ...prev,
          [deviceId]: {
            ...cur,
            clockStatus: null,
            presenceState: cleared,
          },
        };
      });
      return cleared;
    }
  }

  /** Nạp chi tiết một thiết bị qua UUID (`GET /devices/{id}`) kèm snapshot presence 589 và telemetry gần nhất. */
  async function loadBoundDevice(deviceId: string, expectedGen: number): Promise<void> {
    if (!isContractUuid(deviceId)) return;
    const seedPresence =
      devicesRuntimeRef.current[deviceId]?.presenceState
      ?? createDevicePresenceClientState(
        { authGeneration: authGenRef.current, workspaceId, deviceId },
        { wsReady: wsStatus === 'authenticated' },
      );

    setDevicesRuntime((prev) => ({
      ...prev,
      [deviceId]: prev[deviceId]
        ? { ...prev[deviceId], loading: true, error: null }
        : {
            device: null,
            loading: true,
            error: null,
            clockStatus: seedPresence.clockStatus,
            presenceState: seedPresence,
            latestValues: new Map(),
            latestTimestamps: new Map(),
            latestCommandsByStream: new Map(),
          },
    }));

    try {
      const detail = await getDeviceDetailApi({ workspaceId, session }, deviceId);
      if (contextGenRef.current !== expectedGen) return;

      const { latestValues, latestTimestamps } = await probeDeviceTelemetrySnapshots(detail);
      if (contextGenRef.current !== expectedGen) return;

      const currentRuntimePresence = devicesRuntimeRef.current[deviceId]?.presenceState ?? seedPresence;
      setDevicesRuntime((prev) => ({
        ...prev,
        [deviceId]: {
          device: detail,
          loading: false,
          error: null,
          clockStatus: currentRuntimePresence.clockStatus,
          presenceState: currentRuntimePresence,
          latestValues,
          latestTimestamps,
          latestCommandsByStream: prev[deviceId]?.latestCommandsByStream ?? new Map(),
        },
      }));
      if (detail.revision) {
        deviceRevisionRef.current[deviceId] = Math.max(
          deviceRevisionRef.current[deviceId] ?? 0,
          detail.revision,
        );
      }
      setNewWidgetDeviceId((prev) => prev || detail.id);

      await fetchAndApplyDevicePresence(detail.id, expectedGen, currentRuntimePresence);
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
      setDevicesRuntime((prev) => ({
        ...prev,
        [deviceId]: {
          device: null,
          loading: false,
          error: formatDashboardError(error),
          clockStatus: null,
          presenceState: prev[deviceId]?.presenceState
            ? invalidateDevicePresenceSnapshotReadiness(prev[deviceId].presenceState, false)
            : seedPresence,
          latestValues: new Map(),
          latestTimestamps: new Map(),
          latestCommandsByStream: new Map(),
        },
      }));
    }
  }

  /** Nạp chi tiết dashboard được chọn và tự động nạp trước các thiết bị được widget tham chiếu. */
  async function loadDashboardDetail(dashboardId: string, preserveDraft: boolean): Promise<void> {
    const expectedGen = contextGenRef.current;
    setLoadingDetail(true);
    setDetailError(null);
    setUnsupportedSchemaVersion(null);
    try {
      const dto = await getDashboardApi({ workspaceId, session }, dashboardId);
      if (contextGenRef.current !== expectedGen) return;

      setSavedDashboard(dto);
      setConflictServerSnapshot(null);
      if (!preserveDraft) {
        setDraftName(dto.name);
        setDraftWidgets(dto.widgets);
        setDraftDirty(false);
        setConflictActive(false);
        setEditingWidgetId(null);
      }

      const uniqueDeviceIds = Array.from(new Set(dto.widgets.map((w) => w.binding.deviceId)));
      for (const devId of uniqueDeviceIds) {
        if (!devicesRuntime[devId]?.device && !devicesRuntime[devId]?.loading) {
          void loadBoundDevice(devId, expectedGen);
        }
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
      if (error instanceof UnsupportedDashboardSchemaError) {
        setSavedDashboard(null);
        setUnsupportedSchemaVersion(error.observedSchemaVersion);
      }
      setDetailError(formatDashboardError(error));
    } finally {
      if (contextGenRef.current === expectedGen) {
        setLoadingDetail(false);
      }
    }
  }

  // Nạp chi tiết khi đổi `selectedId`.
  useEffect(() => {
    if (!selectedId) {
      setSavedDashboard(null);
      return;
    }
    void loadDashboardDetail(selectedId, false);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [selectedId, workspaceId]);

  /**
   * Làm mới riêng các giá trị telemetry RAW mới nhất của một thiết bị gắn widget khi nhận `telemetry.stored`.
   * Input
   * Param: deviceId — UUID thiết bị vừa phát sinh bản ghi telemetry.
   * Param: expectedGen — thế hệ context hiện tại để hủy kết quả cũ nếu vừa chuyển workspace.
   * Side effects: cập nhật `latestValues`/`latestTimestamps` cho thiết bị và kích hoạt refresh widget CHART.
   */
  async function refreshBoundDeviceTelemetry(deviceId: string, expectedGen: number): Promise<void> {
    const detail = devicesRuntimeRef.current[deviceId]?.device;
    if (!detail) return;
    const { latestValues, latestTimestamps } = await probeDeviceTelemetrySnapshots(detail);
    if (contextGenRef.current !== expectedGen) return;
    setDevicesRuntime((prev) => {
      const current = prev[deviceId];
      if (!current?.device) return prev;
      return {
        ...prev,
        [deviceId]: {
          ...current,
          latestValues,
          latestTimestamps,
        },
      };
    });
    setTelemetryRefreshNonce((prev) => prev + 1);
  }

  /**
   * Đồng bộ lại toàn bộ GET hậu `subscribe.ack` cho dashboard đang mở, các thiết bị gắn widget và các lệnh theo dõi.
   * Input
   * Param: dashboardId — UUID dashboard đang đăng ký WS.
   * Param: expectedGen — `contextGeneration` chống rò dữ liệu khi chuyển workspace.
   * Side effects: refetch detail, từng thiết bị bound, command tracking và kích hoạt làm mới CHART.
   */
  async function runDashboardPostAckSync(dashboardId: string, expectedGen: number): Promise<void> {
    const latestDashboard = await getDashboardApi({ workspaceId, session }, dashboardId);
    if (contextGenRef.current !== expectedGen) return;
    setSavedDashboard(latestDashboard);
    setItems((prev) =>
      prev.map((item) =>
        item.id === latestDashboard.id
          ? {
              ...item,
              name: latestDashboard.name,
              revision: latestDashboard.revision,
              updatedAt: latestDashboard.updatedAt,
            }
          : item,
      ),
    );
    if (!draftDirtyRef.current) {
      setDraftName(latestDashboard.name);
      setDraftWidgets(latestDashboard.widgets);
      setConflictActive(false);
    }

    const uniqueDeviceIds = Array.from(new Set(latestDashboard.widgets.map((w) => w.binding.deviceId)));
    await Promise.all(uniqueDeviceIds.map((devId) => loadBoundDevice(devId, expectedGen)));
    if (contextGenRef.current !== expectedGen) return;

    await Promise.all(
      trackedCommandIdsRef.current.map(async (cmdId) => {
        try {
          const cmdDto = await getCommandApi({ workspaceId, session }, cmdId);
          if (contextGenRef.current !== expectedGen) return;
          commandRevisionRef.current[cmdDto.id] = Math.max(
            commandRevisionRef.current[cmdDto.id] ?? 0,
            cmdDto.revision,
          );
          setDevicesRuntime((prev) => {
            const current = prev[cmdDto.deviceId];
            if (!current) return prev;
            const nextCmdMap = new Map(current.latestCommandsByStream);
            nextCmdMap.set(
              cmdDto.actuatorKey,
              mergeCommandRevision(nextCmdMap.get(cmdDto.actuatorKey) ?? null, cmdDto),
            );
            return {
              ...prev,
              [cmdDto.deviceId]: {
                ...current,
                latestCommandsByStream: nextCmdMap,
              },
            };
          });
        } catch {
          // Không chặn vòng đồng bộ chung nếu một lệnh đã hết quyền hoặc không tồn tại.
        }
      }),
    );

    if (contextGenRef.current === expectedGen) {
      setTelemetryRefreshNonce((prev) => prev + 1);
    }
  }

  const activeDashboardId = savedDashboard?.id ?? null;
  const boundDeviceSignature = useMemo(() => {
    /** Tạo chữ ký ổn định từ tập UUID thiết bị gắn widget để cập nhật diff WS khi layout thay đổi. */
    if (!savedDashboard) return '';
    return Array.from(new Set(savedDashboard.widgets.map((w) => w.binding.deviceId.toLowerCase())))
      .sort()
      .join(',');
  }, [savedDashboard]);

  const realtimeResources = useMemo((): RealtimeResourceRef[] => {
    /** Gom tài nguyên WS gồm `DASHBOARD`, các `DEVICE` gắn widget và các `COMMAND` đang theo dõi. */
    if (!activeDashboardId) return [];
    const deviceIds = boundDeviceSignature ? boundDeviceSignature.split(',') : [];
    return [
      { resourceType: 'DASHBOARD', resourceId: activeDashboardId },
      ...deviceIds.map((id) => ({ resourceType: 'DEVICE' as const, resourceId: id })),
      ...trackedCommandIds.map((id) => ({ resourceType: 'COMMAND' as const, resourceId: id })),
    ];
  }, [activeDashboardId, boundDeviceSignature, trackedCommandIds]);

  // Cập nhật diff subscribe/unsubscribe trên socket hiện tại khi widget thêm thiết bị mới hoặc có lệnh mới.
  useEffect(() => {
    realtimeControllerRef.current?.setResources(realtimeResources);
  }, [realtimeResources]);

  // Đăng ký WebSocket `subscribe` / `subscribe.ack` cho dashboard đang mở; không ngắt socket chỉ vì revision đổi.
  useEffect(() => {
    if (!activeDashboardId) {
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
          await runDashboardPostAckSync(activeDashboardId, expectedGen);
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
      resources: realtimeResources,
      onStatusChange: (status) => {
        if (contextGenRef.current !== expectedGen) return;
        setWsStatus(status);
        if (status !== 'authenticated') {
          setRealtimeSyncReady(false);
          setDevicesRuntime((prev) => {
            const next: Record<string, BoundDeviceRuntimeState> = {};
            for (const [devId, item] of Object.entries(prev)) {
              if (!item.presenceState) {
                next[devId] = item;
                continue;
              }
              const disconnected = setDevicePresenceTransportReady(item.presenceState, false);
              const updatedPresence =
                status === 'reconnecting' || status === 'disconnected'
                  ? markDevicePresenceReconnect(disconnected)
                  : disconnected;
              next[devId] = {
                ...item,
                presenceState: updatedPresence,
                clockStatus: updatedPresence.clockStatus,
              };
            }
            return next;
          });
        }
      },
      onSubscribed: ({ resources, isInitialForSocket, isReconnect }) => {
        if (contextGenRef.current !== expectedGen) return;
        setRealtimeNotice(null);
        setDevicesRuntime((prev) => {
          const next: Record<string, BoundDeviceRuntimeState> = {};
          for (const [devId, item] of Object.entries(prev)) {
            if (!item.presenceState) {
              next[devId] = item;
              continue;
            }
            const withReconnect = isReconnect ? markDevicePresenceReconnect(item.presenceState) : item.presenceState;
            const readyPresence = setDevicePresenceTransportReady(withReconnect, true);
            next[devId] = {
              ...item,
              presenceState: readyPresence,
              clockStatus: readyPresence.clockStatus,
            };
          }
          return next;
        });
        if (isInitialForSocket) {
          syncRunner.requestSync();
          return;
        }
        // Khi mới subscribe thêm `COMMAND` hoặc `DEVICE` hậu ACK, refetch ngay đúng tài nguyên mới.
        for (const ref of resources) {
          if (ref.resourceType === 'DEVICE') {
            void loadBoundDevice(ref.resourceId, expectedGen);
          } else if (ref.resourceType === 'COMMAND') {
            void getCommandApi({ workspaceId, session }, ref.resourceId)
              .then((cmdDto) => {
                if (contextGenRef.current !== expectedGen) return;
                commandRevisionRef.current[cmdDto.id] = Math.max(
                  commandRevisionRef.current[cmdDto.id] ?? 0,
                  cmdDto.revision,
                );
                setDevicesRuntime((prev) => {
                  const current = prev[cmdDto.deviceId];
                  if (!current) return prev;
                  const nextCmdMap = new Map(current.latestCommandsByStream);
                  nextCmdMap.set(
                    cmdDto.actuatorKey,
                    mergeCommandRevision(nextCmdMap.get(cmdDto.actuatorKey) ?? null, cmdDto),
                  );
                  return {
                    ...prev,
                    [cmdDto.deviceId]: {
                      ...current,
                      latestCommandsByStream: nextCmdMap,
                    },
                  };
                });
              })
              .catch(() => {
                // Bỏ qua lỗi refetch tạm thời của từng command.
              });
          }
        }
      },
      onSubscriptionError: (frame) => {
        if (contextGenRef.current !== expectedGen) return;
        setRealtimeSyncReady(false);
        setRealtimeNotice(
          `Đăng ký WebSocket dashboard bị từ chối (${frame.code}${frame.requestId ? `, req ${frame.requestId}` : ''}).`,
        );
      },
      onPolicyClose: ({ code, reason }) => {
        if (contextGenRef.current !== expectedGen) return;
        syncRunner.dispose();
        setRealtimeSyncReady(false);
        // Mã 1008: xóa cache cục bộ trong RAM và đối soát lại quyền truy cập dashboard qua HTTP.
        setSavedDashboard(null);
        setDevicesRuntime({});
        setTrackedCommandIds([]);
        setRealtimeNotice(`Kết nối WS đóng theo chính sách/xác thực (${String(code)}: ${reason}).`);
        void loadDashboardDetail(activeDashboardId, false);
      },
      onEvent: (event) => {
        if (contextGenRef.current !== expectedGen) return;
        syncRunner.notifyInvalidation();

        if (event.kind === 'dashboard' && event.event.resourceId === activeDashboardId) {
          const activeRev = savedDashboardRef.current?.revision ?? 0;
          if (event.event.revision < activeRev) {
            return;
          }
          if (event.event.data.changeKind === 'DELETED') {
            // Khi server báo DELETED kèm revision dương, gỡ ngay dashboard đang mở và danh sách owner.
            syncRunner.dispose();
            setRealtimeSyncReady(false);
            setSavedDashboard(null);
            setDraftDirty(false);
            setDraftWidgets([]);
            setConflictActive(false);
            setSelectedId(null);
            setItems((prev) => prev.filter((item) => item.id !== activeDashboardId));
            setActionStatus(
              `Dashboard ${activeDashboardId} đã bị xóa (config.updated DELETED rev ${event.event.revision}).`,
            );
            return;
          }
          if (event.event.revision > activeRev) {
            const preserveDraft = draftDirtyRef.current;
            if (preserveDraft) {
              setConflictActive(true);
              setLoadingConflictServer(true);
              void getDashboardApi({ workspaceId, session }, activeDashboardId)
                .then((serverSnap) => {
                  if (contextGenRef.current !== expectedGen) return;
                  setConflictServerSnapshot(serverSnap);
                  setLoadingConflictServer(false);
                })
                .catch(() => {
                  if (contextGenRef.current === expectedGen) {
                    setLoadingConflictServer(false);
                  }
                });
            } else {
              void loadDashboardDetail(activeDashboardId, false);
            }
          }
          return;
        }

        if (event.kind === 'presence') {
          const presence = event.event;
          const current = devicesRuntimeRef.current[presence.resourceId];
          if (!current?.presenceState) return;
          const decision = applyDevicePresenceWsFrame(current.presenceState, presence, {
            authGeneration: authGenRef.current,
            workspaceId,
            deviceId: presence.resourceId,
          });
          setDevicesRuntime((prev) => {
            const cur = prev[presence.resourceId];
            if (!cur) return prev;
            return {
              ...prev,
              [presence.resourceId]: {
                ...cur,
                presenceState: decision.state,
                clockStatus: decision.state.clockStatus,
                device:
                  decision.outcome === 'TRANSITION_APPLIED' && cur.device
                    ? {
                        ...cur.device,
                        connectivity: decision.state.connectivity,
                        maintenance: presence.data.maintenanceJobId ? 'OTA' : 'NONE',
                        lastSeen: decision.state.lastSeen,
                      }
                    : cur.device,
              },
            };
          });
          if (decision.outcome === 'TRANSITION_APPLIED' || decision.shouldRefetchSnapshot) {
            // Mọi transition hợp lệ hoặc gap đều xóa sẵn sàng clock cũ và gom refetch hậu ACK.
            syncRunner.requestSync();
          }
          return;
        }

        if (event.kind === 'device_updated') {
          const prevDevRev = deviceRevisionRef.current[event.event.resourceId] ?? 0;
          if (event.event.revision <= prevDevRev) {
            return;
          }
          deviceRevisionRef.current[event.event.resourceId] = event.event.revision;
          if (devicesRuntimeRef.current[event.event.resourceId]) {
            void loadBoundDevice(event.event.resourceId, expectedGen);
          }
          return;
        }

        if (event.kind === 'telemetry') {
          // `telemetry.stored` mang `revision: null` (khử trùng theo `eventId`); luôn refetch telemetry thiết bị tương ứng.
          if (devicesRuntimeRef.current[event.event.resourceId]) {
            void refreshBoundDeviceTelemetry(event.event.resourceId, expectedGen);
          }
          return;
        }

        if (event.kind === 'command') {
          const cmdEvent = event.event;
          const prevCmdRev = commandRevisionRef.current[cmdEvent.resourceId] ?? 0;
          if (cmdEvent.revision <= prevCmdRev) {
            return;
          }
          commandRevisionRef.current[cmdEvent.resourceId] = cmdEvent.revision;
          void getCommandApi({ workspaceId, session }, cmdEvent.resourceId)
            .then((cmdDto) => {
              if (contextGenRef.current !== expectedGen) return;
              setDevicesRuntime((prev) => {
                const current = prev[cmdDto.deviceId];
                if (!current) return prev;
                const nextCmdMap = new Map(current.latestCommandsByStream);
                nextCmdMap.set(
                  cmdDto.actuatorKey,
                  mergeCommandRevision(nextCmdMap.get(cmdDto.actuatorKey) ?? null, cmdDto),
                );
                return {
                  ...prev,
                  [cmdDto.deviceId]: {
                    ...current,
                    latestCommandsByStream: nextCmdMap,
                  },
                };
              });
            })
            .catch(() => {
              // Bỏ qua lỗi refetch tạm thời khi WS báo invalidation.
            });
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
  }, [workspaceId, session, activeDashboardId, onSessionExpired]);

  const loadedDeviceSources = useMemo(() => {
    /** Tạo map capability thiết bị đã tải để kiểm tra trước cấu hình widget trong builder. */
    const map = new Map<string, PinnedDeviceCapabilitySource>();
    for (const [devId, runtime] of Object.entries(devicesRuntime)) {
      if (runtime.device) {
        map.set(devId, {
          device: runtime.device,
          streams: runtime.device.templateSnapshot.streams,
        });
      }
    }
    return map;
  }, [devicesRuntime]);

  const draftValidationErrors = useMemo(
    /** Kiểm tra toàn bộ bất biến lưới 12 cột, <=20 widget và capability tương thích của bản nháp. */
    () => validateDashboardWidgetsAggregate(draftWidgets, loadedDeviceSources),
    [draftWidgets, loadedDeviceSources],
  );

  const selectedCatalogDevice: DeviceDetailDto | null =
    devicesRuntime[newWidgetDeviceId]?.device ?? null;

  const availableStreamsForBuilder = useMemo(() => {
    /** Lọc danh sách stream hợp lệ với loại widget đang định thêm trong builder. */
    if (!selectedCatalogDevice) return [];
    const streams = selectedCatalogDevice.templateSnapshot.streams;
    if (newWidgetType === 'GAUGE' || newWidgetType === 'CHART') {
      return streams.filter((s) => s.type === 'NUMBER');
    }
    if (newWidgetType === 'STATUS' && newStatusSource === 'STREAM') {
      return streams.filter((s) => s.type === 'BOOLEAN' || s.type === 'ENUM');
    }
    if (newWidgetType === 'SWITCH') {
      return streams.filter(
        (s) => s.type === 'BOOLEAN' && (s.direction === 'WRITE' || s.direction === 'READ_WRITE'),
      );
    }
    if (newWidgetType === 'BUTTON') {
      return streams.filter(
        (s) =>
          (s.direction === 'WRITE' || s.direction === 'READ_WRITE')
          && (s.type === 'BOOLEAN' || s.type === 'NUMBER' || s.type === 'ENUM'),
      );
    }
    return streams;
  }, [selectedCatalogDevice, newWidgetType, newStatusSource]);

  // Đồng bộ lựa chọn stream mặc định trong form thêm/sửa widget khi đổi loại widget hoặc đổi thiết bị.
  useEffect(() => {
    if (availableStreamsForBuilder.length === 0) {
      setNewWidgetStreamKey('');
      return;
    }
    if (!availableStreamsForBuilder.some((item) => item.key === newWidgetStreamKey)) {
      const nextStream = availableStreamsForBuilder[0];
      setNewWidgetStreamKey(nextStream.key);
      if (newWidgetType === 'BUTTON') {
        if (nextStream.type === 'BOOLEAN') setNewButtonValue('true');
        else if (nextStream.type === 'ENUM') setNewButtonValue(String(nextStream.enumValues?.[0] ?? ''));
        else setNewButtonValue(String(nextStream.min ?? 0));
      }
    }
  }, [availableStreamsForBuilder, newWidgetStreamKey, newWidgetType]);

  const selectedBuilderStream = useMemo(
    /** Stream đang được chọn trong biểu mẫu Builder để render ô nhập giá trị nút theo đúng kiểu. */
    () => availableStreamsForBuilder.find((s) => s.key === newWidgetStreamKey) ?? null,
    [availableStreamsForBuilder, newWidgetStreamKey],
  );

  /** Tạo mới dashboard rỗng (`widgets: []`) và đưa thẳng vào workspace/danh sách owner. */
  async function handleCreateDashboard(): Promise<void> {
    const expectedGen = contextGenRef.current;
    setCreatingDashboard(true);
    setActionStatus(null);
    setListError(null);
    try {
      const created = await createDashboardApi(
        { workspaceId, session },
        { name: newDashboardName, widgets: [] },
      );
      if (contextGenRef.current !== expectedGen) return;
      setNewDashboardName('');
      setItems((prev) => [
        {
          id: created.id,
          workspaceId: created.workspaceId,
          ownerId: created.ownerId,
          name: created.name,
          schemaVersion: created.schemaVersion,
          revision: created.revision,
          createdAt: created.createdAt,
          updatedAt: created.updatedAt,
        },
        ...prev.filter((item) => item.id !== created.id),
      ]);
      setSelectedId(created.id);
      setSavedDashboard(created);
      setDraftName(created.name);
      setDraftWidgets(created.widgets);
      setDraftDirty(false);
      setActionStatus(`Đã tạo dashboard "${created.name}" (revision ${created.revision}).`);
    } catch (error) {
      if (contextGenRef.current !== expectedGen) return;
      setListError(
        `${formatDashboardError(error)} Nếu vừa gửi tạo mới và bị rớt mạng, bấm "Tải lại danh sách" để đối chiếu (không tự gửi lại POST).`,
      );
    } finally {
      if (contextGenRef.current === expectedGen) {
        setCreatingDashboard(false);
      }
    }
  }

  /** Tải thêm trang danh sách dashboard tiếp theo bằng cursor. */
  async function handleLoadMoreDashboards(): Promise<void> {
    if (!nextCursor) return;
    const expectedGen = contextGenRef.current;
    setLoadingList(true);
    try {
      const page = await listDashboardsApi({ workspaceId, session }, { limit: 20, cursor: nextCursor });
      if (contextGenRef.current !== expectedGen) return;
      setItems((prev) => [...prev, ...page.items]);
      setNextCursor(page.nextCursor);
    } catch (error) {
      if (contextGenRef.current === expectedGen) {
        setListError(formatDashboardError(error));
      }
    } finally {
      if (contextGenRef.current === expectedGen) {
        setLoadingList(false);
      }
    }
  }

  /** Làm mới danh sách owner dashboard từ trang đầu để đối chiếu thủ công. */
  async function handleReloadDashboards(): Promise<void> {
    const expectedGen = contextGenRef.current;
    setLoadingList(true);
    setListError(null);
    try {
      const page = await listDashboardsApi({ workspaceId, session }, { limit: 20 });
      if (contextGenRef.current !== expectedGen) return;
      setItems(page.items);
      setNextCursor(page.nextCursor);
    } catch (error) {
      if (contextGenRef.current === expectedGen) {
        setListError(formatDashboardError(error));
      }
    } finally {
      if (contextGenRef.current === expectedGen) {
        setLoadingList(false);
      }
    }
  }

  /** Nạp thiết bị vào bộ đệm builder bằng UUID (hoạt động cho cả ADMIN và USER owner). */
  async function handleAddDeviceByUuid(): Promise<void> {
    const trimmed = deviceUuidInput.trim();
    if (!isContractUuid(trimmed)) {
      setCatalogNotice('UUID thiết bị chưa đúng chuẩn UUID v4/canonical.');
      return;
    }
    setCatalogNotice(null);
    await loadBoundDevice(trimmed, contextGenRef.current);
    setNewWidgetDeviceId(trimmed);
    setDeviceUuidInput('');
  }

  /** Tra cứu thiết bị theo Serial (dành cho ADMIN) rồi nạp chi tiết `DeviceDetailDTO`. */
  async function handleLookupDeviceBySerial(): Promise<void> {
    const trimmed = serialLookupInput.trim();
    if (!trimmed) return;
    setCatalogNotice(null);
    const expectedGen = contextGenRef.current;
    try {
      const page = await recoverDeviceBySerialApi({ workspaceId, session }, trimmed);
      if (contextGenRef.current !== expectedGen) return;
      if (page.items.length === 0) {
        setCatalogNotice(`Không tìm thấy thiết bị nào có serial "${trimmed}" trong workspace.`);
        return;
      }
      await loadBoundDevice(page.items[0].id, expectedGen);
      setNewWidgetDeviceId(page.items[0].id);
      setSerialLookupInput('');
    } catch (error) {
      if (contextGenRef.current === expectedGen) {
        setCatalogNotice(formatDashboardError(error));
      }
    }
  }

  /**
   * Đưa thông tin widget hiện có trong bản nháp vào biểu mẫu Builder để chỉnh sửa tại chỗ.
   * Param: widget — Widget bản nháp cần nạp lại thông số lên form.
   * Output: Không trả về; cập nhật state biểu mẫu và cờ `editingWidgetId`.
   */
  function handleStartEditDraftWidget(widget: DashboardWidgetDto): void {
    setEditingWidgetId(widget.id);
    setNewWidgetType(widget.type);
    setNewWidgetDeviceId(widget.binding.deviceId);
    if ('stream' in widget.binding) {
      setNewWidgetStreamKey(widget.binding.stream);
    }
    if (widget.type === 'STATUS') {
      setNewStatusSource(widget.config?.source ?? ('stream' in widget.binding ? 'STREAM' : 'PRESENCE'));
    } else if (widget.type === 'GAUGE') {
      setNewGaugeMin(widget.config?.min !== undefined ? String(widget.config.min) : '0');
      setNewGaugeMax(widget.config?.max !== undefined ? String(widget.config.max) : '100');
    } else if (widget.type === 'BUTTON') {
      setNewButtonValue(String(widget.config.value));
    } else if (widget.type === 'CHART') {
      setNewChartWindowSeconds(String(widget.config?.windowSeconds ?? DEFAULT_CHART_WINDOW_SECONDS));
      setNewChartResolution(widget.config?.resolution ?? 'MINUTE');
      setNewChartAggregate(widget.config?.aggregate ?? 'avg');
    }
    setActionStatus(`Đang sửa cấu hình widget ${widget.type} (${widget.id.slice(0, 8)}).`);
  }

  /**
   * Thoát khỏi chế độ sửa widget trong Builder mà không làm mất bản nháp.
   * Output: Không trả về; đặt lại `editingWidgetId` về null.
   */
  function handleCancelEditDraftWidget(): void {
    setEditingWidgetId(null);
    setActionStatus('Đã hủy chế độ sửa widget.');
  }

  /**
   * Thêm mới hoặc cập nhật widget đang sửa trong bản nháp Builder (`draftWidgets`), chưa gửi server tới khi Save.
   * Output: Không trả về; cập nhật `draftWidgets` và `draftDirty`.
   */
  function handleAddWidgetToDraft(): void {
    const existingEditing = editingWidgetId
      ? draftWidgets.find((item) => item.id === editingWidgetId) ?? null
      : null;

    if (!existingEditing && draftWidgets.length >= MAX_DASHBOARD_WIDGETS) {
      setActionStatus(`Đã đạt giới hạn tối đa ${MAX_DASHBOARD_WIDGETS} widget cho một dashboard.`);
      return;
    }
    if (!selectedCatalogDevice) {
      setActionStatus('Hãy nạp ít nhất một thiết bị hợp lệ vào kho thiết bị trước khi thêm widget.');
      return;
    }

    const fallbackSlot = findNextSlot(draftWidgets);
    const id = existingEditing ? existingEditing.id : createWidgetUuid();
    const layout = existingEditing
      ? existingEditing.layout
      : newWidgetType === 'CHART'
        ? { x: 0, y: fallbackSlot.y, w: DASHBOARD_GRID_COLUMNS, h: 3 }
        : { x: 0, y: fallbackSlot.y, w: 6, h: 2 };
    const mobileOrder = existingEditing ? existingEditing.mobileOrder : fallbackSlot.mobileOrder;

    let nextWidget: DashboardWidgetDto;
    if (newWidgetType === 'STATUS' && newStatusSource === 'PRESENCE') {
      nextWidget = {
        id,
        type: 'STATUS',
        binding: { deviceId: selectedCatalogDevice.id },
        layout,
        mobileOrder,
        config: { source: 'PRESENCE' },
      };
    } else {
      const stream = availableStreamsForBuilder.find((s) => s.key === newWidgetStreamKey);
      if (!stream) {
        setActionStatus('Thiết bị đã chọn chưa có stream tương thích với loại widget này.');
        return;
      }
      if (newWidgetType === 'VALUE') {
        nextWidget = { id, type: 'VALUE', binding: { deviceId: selectedCatalogDevice.id, stream: stream.key }, layout, mobileOrder };
      } else if (newWidgetType === 'SWITCH') {
        nextWidget = { id, type: 'SWITCH', binding: { deviceId: selectedCatalogDevice.id, stream: stream.key }, layout, mobileOrder };
      } else if (newWidgetType === 'STATUS') {
        nextWidget = {
          id,
          type: 'STATUS',
          binding: { deviceId: selectedCatalogDevice.id, stream: stream.key },
          layout,
          mobileOrder,
          config: { source: 'STREAM' },
        };
      } else if (newWidgetType === 'GAUGE') {
        const min = Number(newGaugeMin);
        const max = Number(newGaugeMax);
        nextWidget = {
          id,
          type: 'GAUGE',
          binding: { deviceId: selectedCatalogDevice.id, stream: stream.key },
          layout,
          mobileOrder,
          ...(Number.isFinite(min) && Number.isFinite(max) && max > min ? { config: { min, max } } : {}),
        };
      } else if (newWidgetType === 'BUTTON') {
        let typedVal: number | boolean | string = newButtonValue;
        if (stream.type === 'BOOLEAN') {
          typedVal = newButtonValue === 'true';
        } else if (stream.type === 'NUMBER') {
          const numericVal = Number(newButtonValue);
          if (!Number.isFinite(numericVal)) {
            setActionStatus('Giá trị nút nhấn kiểu NUMBER phải là số hợp lệ.');
            return;
          }
          typedVal = numericVal;
        }
        nextWidget = {
          id,
          type: 'BUTTON',
          binding: { deviceId: selectedCatalogDevice.id, stream: stream.key },
          layout,
          mobileOrder,
          config: { value: typedVal },
        };
      } else {
        const trimmedWindow = newChartWindowSeconds.trim();
        if (!/^\d+$/.test(trimmedWindow)) {
          setActionStatus(
            `Cửa sổ CHART (giây) phải là số nguyên từ ${MIN_CHART_WINDOW_SECONDS} đến ${MAX_CHART_WINDOW_SECONDS}.`,
          );
          return;
        }
        const parsedWindow = Number(trimmedWindow);
        if (
          !Number.isSafeInteger(parsedWindow)
          || parsedWindow < MIN_CHART_WINDOW_SECONDS
          || parsedWindow > MAX_CHART_WINDOW_SECONDS
        ) {
          setActionStatus(
            `Cửa sổ CHART (giây) phải nằm trong khoảng ${MIN_CHART_WINDOW_SECONDS}–${MAX_CHART_WINDOW_SECONDS} giây.`,
          );
          return;
        }
        nextWidget = {
          id,
          type: 'CHART',
          binding: { deviceId: selectedCatalogDevice.id, stream: stream.key },
          layout,
          mobileOrder,
          config: buildChartWidgetConfig(parsedWindow, newChartResolution, newChartAggregate),
        };
      }
    }

    if (existingEditing) {
      setDraftWidgets((prev) => prev.map((item) => (item.id === existingEditing.id ? nextWidget : item)));
      setEditingWidgetId(null);
      setActionStatus(`Đã cập nhật widget ${nextWidget.type} trong bản nháp (bấm Lưu Dashboard để gửi PATCH).`);
    } else {
      setDraftWidgets((prev) => [...prev, nextWidget]);
      setActionStatus(`Đã thêm widget ${nextWidget.type} vào bản nháp (bấm Lưu Dashboard để gửi PATCH).`);
    }
    setDraftDirty(true);
  }

  /** Cập nhật một trường bố cục (`x`, `y`, `w`, `h`) hoặc `mobileOrder` của widget trong bản nháp. */
  function handleUpdateDraftWidgetField(
    widgetId: string,
    field: 'x' | 'y' | 'w' | 'h' | 'mobileOrder',
    rawValue: string,
  ): void {
    const parsed = Number.parseInt(rawValue, 10);
    if (!Number.isFinite(parsed)) return;
    setDraftWidgets((prev) =>
      prev.map((widget) => {
        if (widget.id !== widgetId) return widget;
        if (field === 'mobileOrder') {
          return { ...widget, mobileOrder: Math.max(0, parsed) };
        }
        return {
          ...widget,
          layout: {
            ...widget.layout,
            [field]: parsed,
          },
        };
      }),
    );
    setDraftDirty(true);
  }

  /** Đổi chỗ `mobileOrder` bằng nút bàn phím ↑ / ↓ cho thao tác không cần kéo thả. */
  function handleStepMobileOrder(widgetId: string, delta: -1 | 1): void {
    setDraftWidgets((prev) => {
      const sorted = sortWidgetsByMobileOrder(prev);
      const index = sorted.findIndex((item) => item.id === widgetId);
      const swapIndex = index + delta;
      if (index < 0 || swapIndex < 0 || swapIndex >= sorted.length) {
        return prev;
      }
      const currentOrder = sorted[index].mobileOrder;
      const neighborOrder = sorted[swapIndex].mobileOrder;
      const currentId = sorted[index].id;
      const neighborId = sorted[swapIndex].id;
      return prev.map((item) => {
        if (item.id === currentId) {
          return { ...item, mobileOrder: neighborOrder === currentOrder ? Math.max(0, currentOrder + delta) : neighborOrder };
        }
        if (item.id === neighborId) {
          return { ...item, mobileOrder: currentOrder };
        }
        return item;
      });
    });
    setDraftDirty(true);
  }

  /**
   * Tải bản snapshot mới nhất từ server khi gặp 412 VERSION_CONFLICT để đối chiếu nhưng vẫn giữ nguyên bản nháp.
   * Param: dashboardId — UUID dashboard đang xung đột.
   * Param: expectedGen — Generation ngữ cảnh để loại bỏ phản hồi cũ nếu đổi workspace.
   * Output: Promise<void>.
   */
  async function loadConflictServerSnapshot(dashboardId: string, expectedGen: number): Promise<void> {
    setLoadingConflictServer(true);
    try {
      const serverSnap = await getDashboardApi({ workspaceId, session }, dashboardId);
      if (contextGenRef.current !== expectedGen) return;
      setConflictServerSnapshot(serverSnap);
    } catch {
      // Bỏ qua lỗi phụ khi nạp snapshot so sánh; thông báo lỗi chính vẫn hiển thị.
    } finally {
      if (contextGenRef.current === expectedGen) {
        setLoadingConflictServer(false);
      }
    }
  }

  /**
   * Áp lại bản nháp hiện tại lên revision server mới nhất vừa tải để người dùng có thể bấm Lưu CAS tiếp.
   * Output: Không trả về; cập nhật `savedDashboard` sang snapshot server mới và giữ nguyên `draftName`/`draftWidgets`.
   */
  function handleReapplyDraftOntoServer(): void {
    if (!conflictServerSnapshot) return;
    setSavedDashboard(conflictServerSnapshot);
    setConflictActive(false);
    setConflictServerSnapshot(null);
    setDraftDirty(true);
    setDetailError(null);
    setActionStatus(
      `Đã cập nhật mốc revision=${conflictServerSnapshot.revision} của server mà vẫn giữ nguyên bản nháp; hãy kiểm tra và bấm Lưu Dashboard.`,
    );
  }

  /** Gửi `PATCH /api/v1/dashboards/{id}` kèm `If-Match` revision; giữ nguyên bản nháp nếu gặp 412. */
  async function handleSaveDashboardPatch(): Promise<void> {
    if (!savedDashboard) return;
    const expectedGen = contextGenRef.current;
    setSavingPatch(true);
    setDetailError(null);
    setActionStatus(null);
    try {
      const updated = await patchDashboardApi(
        { workspaceId, session },
        savedDashboard.id,
        savedDashboard.revision,
        { name: draftName, widgets: draftWidgets },
        loadedDeviceSources,
      );
      if (contextGenRef.current !== expectedGen) return;
      setSavedDashboard(updated);
      setDraftName(updated.name);
      setDraftWidgets(updated.widgets);
      setDraftDirty(false);
      setConflictActive(false);
      setConflictServerSnapshot(null);
      setItems((prev) =>
        prev.map((item) =>
          item.id === updated.id
            ? { ...item, name: updated.name, revision: updated.revision, updatedAt: updated.updatedAt }
            : item,
        ),
      );
      setActionStatus(`Đã lưu dashboard "${updated.name}" (revision ${updated.revision}).`);
    } catch (error) {
      if (contextGenRef.current !== expectedGen) return;
      if (error instanceof WorkspaceApiError && error.status === 412 && error.code === 'VERSION_CONFLICT') {
        setConflictActive(true);
        void loadConflictServerSnapshot(savedDashboard.id, expectedGen);
      }
      setDetailError(formatDashboardError(error));
    } finally {
      if (contextGenRef.current === expectedGen) {
        setSavingPatch(false);
      }
    }
  }

  /** Thực thi `DELETE /api/v1/dashboards/{id}` kèm `If-Match` sau khi người dùng xác nhận trong modal. */
  async function handleConfirmDeleteDashboard(): Promise<void> {
    if (!savedDashboard) return;
    const expectedGen = contextGenRef.current;
    const targetId = savedDashboard.id;
    setDeletingDashboard(true);
    setDetailError(null);
    try {
      await deleteDashboardApi({ workspaceId, session }, targetId, savedDashboard.revision);
      if (contextGenRef.current !== expectedGen) return;
      setConfirmDeleteOpen(false);
      setSavedDashboard(null);
      setDraftDirty(false);
      setItems((prev) => prev.filter((item) => item.id !== targetId));
      setSelectedId(null);
      setActionStatus(`Đã xóa dashboard ${targetId}.`);
    } catch (error) {
      if (contextGenRef.current === expectedGen) {
        setConfirmDeleteOpen(false);
        setDetailError(formatDashboardError(error));
      }
    } finally {
      if (contextGenRef.current === expectedGen) {
        setDeletingDashboard(false);
      }
    }
  }

  /**
   * Gộp các yêu cầu truy vấn lịch sử cho widget `CHART` có cùng tham số trong một lượt render để tránh gọi lặp API.
   * Param: params — Thiết bị, stream, khung thời gian, độ phân giải và aggregate của widget CHART.
   * Param: signal — Tín hiệu hủy cục bộ của từng card đang mount.
   * Output: Promise<TelemetryHistoryDto> đã gộp theo chữ ký truy vấn.
   */
  const fetchDeduplicatedChartSeries = useCallback(
    function fetchDeduplicatedChartSeriesImpl(
      params: WidgetChartFetchParams,
      signal: AbortSignal,
    ): Promise<TelemetryHistoryDto> {
      const cacheKey = `${authGenRef.current}:${workspaceId}:${params.deviceId}:${params.streamKey}:${params.streamType}:${params.windowSeconds}:${params.resolution}:${params.aggregate ?? 'none'}:${telemetryRefreshNonce}`;
      let requestPromise = chartInflightCacheRef.current.get(cacheKey);
      if (!requestPromise) {
        const nowMs = Date.now();
        const to = new Date(nowMs).toISOString();
        const from = new Date(nowMs - params.windowSeconds * 1000).toISOString();
        requestPromise = fetchAllTelemetrySeriesApi(
          { workspaceId, session },
          params.deviceId,
          {
            stream: params.streamKey,
            from,
            to,
            resolution: params.resolution,
            ...(params.aggregate ? { aggregate: params.aggregate } : {}),
            limit: 60,
          },
          undefined,
          params.streamType,
        ).finally(() => {
          if (chartInflightCacheRef.current.get(cacheKey) === requestPromise) {
            chartInflightCacheRef.current.delete(cacheKey);
          }
        });
        chartInflightCacheRef.current.set(cacheKey, requestPromise);
      }
      if (signal.aborted) {
        return Promise.reject(new DOMException('Yêu cầu biểu đồ widget đã bị hủy.', 'AbortError'));
      }
      return requestPromise;
    },
    [workspaceId, session, telemetryRefreshNonce],
  );

  /** Gửi lệnh `SET_VALUE` từ widget `SWITCH` hoặc `BUTTON` trên runtime canvas sau preflight 589 fail-closed. */
  async function handleExecuteWidgetCommand(
    deviceId: string,
    stream: StreamOutputDto,
    value: number | boolean | string,
  ): Promise<void> {
    const expectedGen = contextGenRef.current;
    setSubmittingCommand(true);
    setActionStatus(null);
    try {
      const runtimeBefore = devicesRuntimeRef.current[deviceId];
      const freshPresence = await fetchAndApplyDevicePresence(
        deviceId,
        expectedGen,
        runtimeBefore?.presenceState ?? undefined,
      );
      if (contextGenRef.current !== expectedGen) return;

      const latestRuntime = devicesRuntimeRef.current[deviceId] ?? runtimeBefore;
      const readiness = evaluateAuthoritativeCommandReadiness({
        device: latestRuntime?.device ?? null,
        presenceState: freshPresence,
        realtimeSyncReady,
        hasWritableTarget: stream.direction === 'WRITE' || stream.direction === 'READ_WRITE',
      });
      if (!readiness.eligible) {
        setActionStatus(
          `Bị khóa bởi kiểm tra an toàn 589 trước khi gửi lệnh: ${readiness.reasons.join('; ')}`,
        );
        return;
      }

      const payload = buildCommandRequestPayload(stream, value);
      const key = typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function'
        ? crypto.randomUUID()
        : `dash-cmd-${Date.now()}-${Math.random().toString(16).slice(2, 12)}`;
      const cmdDto: CommandDto = await submitDeviceCommandApi(
        { workspaceId, session },
        deviceId,
        payload,
        key,
      );
      if (contextGenRef.current !== expectedGen) return;

      commandRevisionRef.current[cmdDto.id] = Math.max(
        commandRevisionRef.current[cmdDto.id] ?? 0,
        cmdDto.revision,
      );
      setTrackedCommandIds((prev) => (prev.includes(cmdDto.id) ? prev : [...prev, cmdDto.id]));
      setDevicesRuntime((prev) => {
        const current = prev[deviceId];
        if (!current) return prev;
        const nextCmdMap = new Map(current.latestCommandsByStream);
        nextCmdMap.set(
          stream.key,
          mergeCommandRevision(nextCmdMap.get(stream.key) ?? null, cmdDto),
        );
        return {
          ...prev,
          [deviceId]: {
            ...current,
            latestCommandsByStream: nextCmdMap,
          },
        };
      });
      setActionStatus(
        `Đã gửi lệnh ${cmdDto.id} (${cmdDto.state}/${cmdDto.outcome}) tới ${stream.key}=${String(value)}.`,
      );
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
      if (error instanceof WorkspaceApiError && (error.status === 409 || error.status === 403)) {
        setDevicesRuntime((prev) => {
          const current = prev[deviceId];
          if (!current) return prev;
          return {
            ...prev,
            [deviceId]: {
              ...current,
              clockStatus: null,
              presenceState: current.presenceState
                ? invalidateDevicePresenceSnapshotReadiness(current.presenceState, false)
                : current.presenceState,
            },
          };
        });
        void loadBoundDevice(deviceId, expectedGen);
      }
      setActionStatus(formatDashboardError(error));
    } finally {
      if (contextGenRef.current === expectedGen) {
        setSubmittingCommand(false);
      }
    }
  }

  const runtimeWidgets = useMemo(() => {
    /** Giữ nguyên thứ tự trên Desktop 12 cột và sắp theo `mobileOrder` ở chế độ xem trước App 1 cột. */
    if (!savedDashboard) return [];
    return previewMode === 'mobile'
      ? sortWidgetsByMobileOrder(savedDashboard.widgets)
      : savedDashboard.widgets;
  }, [savedDashboard, previewMode]);

  return (
    <div className="db-shell" aria-label="Dashboard Builder và Vận hành 6 Widget">
      <div className="db-panel">
        <div className="op-panel-header">
          <div>
            <h3>Dashboards Workspace</h3>
            <p className="op-subtitle">
              Thiết kế bố cục 12 cột trên Web và tự động đồng bộ thứ tự hiển thị 1 cột trên ứng dụng di động.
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
              {realtimeSyncReady ? 'WS: ready' : `WS: ${wsStatus}`}
            </span>
            {activeDashboardId && wsStatus === 'disconnected' && (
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
            <label className="op-field db-tz-inline">
              <span>Múi giờ</span>
              <select value={timeZone} onChange={(e) => setTimeZone(e.target.value)}>
                {resolveDisplayTimezoneOptions(timeZone).map((tz) => (
                  <option key={tz} value={tz}>
                    {tz}
                  </option>
                ))}
              </select>
            </label>
          </div>
        </div>

        {realtimeNotice && (
          <div className="dev-notice dev-notice-warning" role="status">
            {realtimeNotice}
          </div>
        )}

        <div className="op-filter-grid">
          <label className="op-field">
            <span>Tên Dashboard mới</span>
            <input
              type="text"
              value={newDashboardName}
              onChange={(e) => setNewDashboardName(e.target.value)}
              placeholder="Ví dụ: Phòng Server Tầng 2"
            />
          </label>
          <div className="dev-actions-row">
            <button
              type="button"
              className="dev-btn dev-btn-primary"
              disabled={creatingDashboard || newDashboardName.trim().length === 0}
              onClick={() => {
                void handleCreateDashboard();
              }}
            >
              {creatingDashboard ? 'Đang tạo...' : 'Tạo Dashboard mới'}
            </button>
            <button
              type="button"
              className="dev-btn"
              disabled={loadingList}
              onClick={() => {
                void handleReloadDashboards();
              }}
            >
              Tải lại danh sách
            </button>
          </div>
        </div>

        {listError && (
          <div className="dev-notice dev-notice-error" role="alert">
            {listError}
          </div>
        )}
        {actionStatus && (
          <div className="dev-notice" role="status">
            {actionStatus}
          </div>
        )}
      </div>

      <div className="db-split-layout">
        <aside className="db-panel" aria-label="Danh sách Dashboard của bạn">
          <div className="op-panel-header">
            <h4>Danh sách Dashboard ({items.length})</h4>
            {loadingList && <span className="op-hint-line">Đang tải...</span>}
          </div>

          {items.length === 0 && !loadingList && (
            <p className="op-hint-line">Chưa có dashboard nào trong workspace này.</p>
          )}

          <div className="db-sidebar-list">
            {items.map((item) => (
              <button
                key={item.id}
                type="button"
                className={`db-list-btn ${selectedId === item.id ? 'db-list-btn-active' : ''}`}
                onClick={() => setSelectedId(item.id)}
              >
                <strong>{item.name}</strong>
                <span className="op-hint-line">Phiên bản {item.revision}</span>
              </button>
            ))}
          </div>

          {nextCursor && (
            <button
              type="button"
              className="dev-btn"
              onClick={() => {
                void handleLoadMoreDashboards();
              }}
              disabled={loadingList}
            >
              Tải thêm dashboard
            </button>
          )}
        </aside>

        <div className="db-panel">
          {!selectedId && (
            <p className="op-hint-line">Chọn một dashboard bên trái hoặc tạo mới để thiết kế và theo dõi thiết bị.</p>
          )}

          {loadingDetail && <p className="op-hint-line">Đang tải chi tiết dashboard...</p>}

          {detailError && (
            <div className="dev-notice dev-notice-error" role="alert">
              {detailError}
            </div>
          )}

          {unsupportedSchemaVersion !== null && (
            <div className="dev-notice dev-notice-warning" role="status">
              <strong>Chế độ chỉ đọc an toàn:</strong> Dashboard có <code>schemaVersion</code> ={' '}
              <code>{String(unsupportedSchemaVersion)}</code>. Mọi thao tác sửa/lưu bị vô hiệu để tránh hỏng cấu trúc.
            </div>
          )}

          {conflictActive && savedDashboard && (
            <div className="dev-notice dev-notice-warning" role="alert">
              <strong>Xung đột phiên bản (412 VERSION_CONFLICT):</strong> Server đang ở revision mới hơn. Bản nháp chưa lưu vẫn giữ nguyên.
              {loadingConflictServer && <p className="op-hint-line">Đang tải bản snapshot mới nhất từ server để đối chiếu...</p>}
              {conflictServerSnapshot && (
                <div className="op-hint-line">
                  <div>
                    <strong>Server rev {conflictServerSnapshot.revision}:</strong> &ldquo;{conflictServerSnapshot.name}&rdquo; ·{' '}
                    {conflictServerSnapshot.widgets.length} widget ({conflictServerSnapshot.updatedAt})
                  </div>
                  <div>
                    <strong>Bản nháp cục bộ (gốc rev {savedDashboard.revision}):</strong> &ldquo;{draftName}&rdquo; ·{' '}
                    {draftWidgets.length} widget
                  </div>
                </div>
              )}
              <div className="dev-actions-row">
                {conflictServerSnapshot && (
                  <button
                    type="button"
                    className="dev-btn dev-btn-primary"
                    onClick={handleReapplyDraftOntoServer}
                  >
                    Áp nháp lên rev {conflictServerSnapshot.revision} (tiếp tục sửa)
                  </button>
                )}
                <button
                  type="button"
                  className="dev-btn"
                  onClick={() => {
                    void loadDashboardDetail(savedDashboard.id, false);
                  }}
                >
                  Tải bản mới nhất từ server (bỏ nháp)
                </button>
                <button
                  type="button"
                  className="dev-btn"
                  disabled={loadingConflictServer}
                  onClick={() => {
                    void loadConflictServerSnapshot(savedDashboard.id, contextGenRef.current);
                  }}
                >
                  Làm mới bản server để so sánh
                </button>
                <button
                  type="button"
                  className="dev-btn"
                  onClick={() => setConflictActive(false)}
                >
                  Đóng cảnh báo (giữ nháp)
                </button>
              </div>
            </div>
          )}

          {savedDashboard && unsupportedSchemaVersion === null && (
            <>
              <div className="op-panel-header">
                <div>
                  <h3>{savedDashboard.name}</h3>
                  <p className="op-hint-line">
                    {savedDashboard.widgets.length} widget đã lưu · Phiên bản {savedDashboard.revision}
                    {draftDirty ? ' · (Có thay đổi nháp chưa lưu)' : ''}
                  </p>
                </div>
                <div className="dev-actions-row">
                  <button
                    type="button"
                    className={`dev-btn ${previewMode === 'desktop' ? 'dev-btn-primary' : ''}`}
                    onClick={() => setPreviewMode('desktop')}
                  >
                    Web 12 cột
                  </button>
                  <button
                    type="button"
                    className={`dev-btn ${previewMode === 'mobile' ? 'dev-btn-primary' : ''}`}
                    onClick={() => setPreviewMode('mobile')}
                  >
                    App 1 cột
                  </button>
                  <button
                    type="button"
                    className={`dev-btn ${builderOpen ? 'dev-btn-primary' : ''}`}
                    onClick={() => setBuilderOpen((open) => !open)}
                  >
                    {builderOpen ? 'Đóng Builder' : 'Mở Builder'}
                  </button>
                  <button
                    type="button"
                    className="dev-btn dev-btn-danger"
                    onClick={() => setConfirmDeleteOpen(true)}
                  >
                    Xóa Dashboard
                  </button>
                </div>
              </div>

              {builderOpen && (
                <section className="op-subsection" aria-label="Trình thiết kế Builder">
                  <h4>Builder (Nháp — tách biệt khỏi Runtime đang chạy)</h4>

                  <div className="op-filter-grid">
                    <label className="op-field">
                      <span>Tên Dashboard (nháp)</span>
                      <input
                        type="text"
                        value={draftName}
                        onChange={(e) => {
                          setDraftName(e.target.value);
                          setDraftDirty(true);
                        }}
                      />
                    </label>

                    <label className="op-field">
                      <span>Nạp thiết bị theo UUID</span>
                      <div className="dev-actions-row">
                        <input
                          type="text"
                          value={deviceUuidInput}
                          onChange={(e) => setDeviceUuidInput(e.target.value)}
                          placeholder="UUID thiết bị trong workspace"
                        />
                        <button
                          type="button"
                          className="dev-btn"
                          onClick={() => {
                            void handleAddDeviceByUuid();
                          }}
                        >
                          Nạp UUID
                        </button>
                      </div>
                    </label>

                    {workspaceRole === 'ADMIN' && (
                      <label className="op-field">
                        <span>Tìm thiết bị theo Serial (ADMIN)</span>
                        <div className="dev-actions-row">
                          <input
                            type="text"
                            value={serialLookupInput}
                            onChange={(e) => setSerialLookupInput(e.target.value)}
                            placeholder="Serial thiết bị"
                          />
                          <button
                            type="button"
                            className="dev-btn"
                            onClick={() => {
                              void handleLookupDeviceBySerial();
                            }}
                          >
                            Tìm Serial
                          </button>
                        </div>
                      </label>
                    )}
                  </div>

                  {catalogNotice && (
                    <div className="dev-notice dev-notice-warning" role="status">
                      {catalogNotice}
                    </div>
                  )}

                  <div className="op-filter-grid">
                    <label className="op-field">
                      <span>Loại widget</span>
                      <select
                        value={newWidgetType}
                        onChange={(e) => setNewWidgetType(e.target.value as WidgetType)}
                      >
                        <option value="VALUE">VALUE</option>
                        <option value="GAUGE">GAUGE</option>
                        <option value="STATUS">STATUS</option>
                        <option value="SWITCH">SWITCH</option>
                        <option value="BUTTON">BUTTON</option>
                        <option value="CHART">CHART</option>
                      </select>
                    </label>

                    {newWidgetType === 'STATUS' && (
                      <label className="op-field">
                        <span>Nguồn STATUS</span>
                        <select
                          value={newStatusSource}
                          onChange={(e) => setNewStatusSource(e.target.value as 'STREAM' | 'PRESENCE')}
                        >
                          <option value="STREAM">STREAM</option>
                          <option value="PRESENCE">PRESENCE</option>
                        </select>
                      </label>
                    )}

                    <label className="op-field">
                      <span>Thiết bị gắn widget</span>
                      <select
                        value={newWidgetDeviceId}
                        onChange={(e) => setNewWidgetDeviceId(e.target.value)}
                      >
                        <option value="">-- Chọn thiết bị đã nạp --</option>
                        {Object.values(devicesRuntime)
                          .map((item) => item.device)
                          .filter((dev): dev is DeviceDetailDto => dev !== null)
                          .map((dev) => (
                            <option key={dev.id} value={dev.id}>
                              {dev.name} ({dev.serial})
                            </option>
                          ))}
                      </select>
                    </label>

                    {!(newWidgetType === 'STATUS' && newStatusSource === 'PRESENCE') && (
                      <label className="op-field">
                        <span>Stream tương thích</span>
                        <select
                          value={newWidgetStreamKey}
                          onChange={(e) => setNewWidgetStreamKey(e.target.value)}
                        >
                          {availableStreamsForBuilder.map((st) => (
                            <option key={st.key} value={st.key}>
                              {st.key} ({st.type})
                            </option>
                          ))}
                        </select>
                      </label>
                    )}

                    {newWidgetType === 'BUTTON' && (
                      <label className="op-field">
                        <span>Giá trị cố định nút nhấn</span>
                        {selectedBuilderStream?.type === 'BOOLEAN' ? (
                          <select
                            value={newButtonValue === 'false' ? 'false' : 'true'}
                            onChange={(e) => setNewButtonValue(e.target.value)}
                          >
                            <option value="true">true</option>
                            <option value="false">false</option>
                          </select>
                        ) : selectedBuilderStream?.type === 'ENUM' && selectedBuilderStream.enumValues?.length ? (
                          <select
                            value={
                              selectedBuilderStream.enumValues.map(String).includes(newButtonValue)
                                ? newButtonValue
                                : String(selectedBuilderStream.enumValues[0])
                            }
                            onChange={(e) => setNewButtonValue(e.target.value)}
                          >
                            {selectedBuilderStream.enumValues.map((opt) => {
                              const strOpt = String(opt);
                              return (
                                <option key={strOpt} value={strOpt}>
                                  {strOpt}
                                </option>
                              );
                            })}
                          </select>
                        ) : selectedBuilderStream?.type === 'NUMBER' ? (
                          <input
                            type="number"
                            value={newButtonValue}
                            onChange={(e) => setNewButtonValue(e.target.value)}
                          />
                        ) : (
                          <input
                            type="text"
                            value={newButtonValue}
                            onChange={(e) => setNewButtonValue(e.target.value)}
                          />
                        )}
                      </label>
                    )}

                    {newWidgetType === 'GAUGE' && (
                      <>
                        <label className="op-field">
                          <span>Gauge Min</span>
                          <input
                            type="number"
                            value={newGaugeMin}
                            onChange={(e) => setNewGaugeMin(e.target.value)}
                          />
                        </label>
                        <label className="op-field">
                          <span>Gauge Max</span>
                          <input
                            type="number"
                            value={newGaugeMax}
                            onChange={(e) => setNewGaugeMax(e.target.value)}
                          />
                        </label>
                      </>
                    )}

                    {newWidgetType === 'CHART' && (
                      <>
                        <label className="op-field">
                          <span>Cửa sổ CHART (giây)</span>
                          <input
                            type="number"
                            min={MIN_CHART_WINDOW_SECONDS}
                            max={MAX_CHART_WINDOW_SECONDS}
                            value={newChartWindowSeconds}
                            onChange={(e) => setNewChartWindowSeconds(e.target.value)}
                          />
                        </label>
                        <label className="op-field">
                          <span>Độ phân giải</span>
                          <select
                            value={newChartResolution}
                            onChange={(e) => setNewChartResolution(e.target.value as TelemetryResolution)}
                          >
                            <option value="RAW">RAW</option>
                            <option value="MINUTE">MINUTE</option>
                            <option value="HOUR">HOUR</option>
                          </select>
                        </label>
                        <label className="op-field">
                          <span>Hàm tổng hợp</span>
                          <select
                            value={newChartAggregate}
                            disabled={newChartResolution === 'RAW'}
                            onChange={(e) => setNewChartAggregate(e.target.value as TelemetryAggregate)}
                          >
                            <option value="avg">avg</option>
                            <option value="min">min</option>
                            <option value="max">max</option>
                          </select>
                        </label>
                      </>
                    )}
                  </div>

                  <div className="dev-actions-row">
                    <button
                      type="button"
                      className="dev-btn"
                      onClick={handleAddWidgetToDraft}
                    >
                      {editingWidgetId
                        ? `Cập nhật widget đang sửa (${editingWidgetId.slice(0, 8)})`
                        : `+ Thêm widget vào nháp (${draftWidgets.length}/${MAX_DASHBOARD_WIDGETS})`}
                    </button>
                    {editingWidgetId && (
                      <button
                        type="button"
                        className="dev-btn"
                        onClick={handleCancelEditDraftWidget}
                      >
                        Hủy sửa widget
                      </button>
                    )}
                    <button
                      type="button"
                      className="dev-btn dev-btn-primary"
                      disabled={savingPatch || !draftDirty || draftValidationErrors.length > 0}
                      onClick={() => {
                        void handleSaveDashboardPatch();
                      }}
                    >
                      {savingPatch ? 'Đang lưu CAS...' : `Lưu Dashboard (If-Match rev ${savedDashboard.revision})`}
                    </button>
                  </div>

                  {draftValidationErrors.length > 0 && (
                    <div className="dev-notice dev-notice-error" role="alert">
                      <strong>Lỗi bố cục/liên kết nháp:</strong>
                      <ul className="op-reason-list">
                        {draftValidationErrors.map((err, idx) => (
                          <li key={`${err.path}-${idx}`}>
                            <code>{err.path}</code>: {err.code}
                          </li>
                        ))}
                      </ul>
                    </div>
                  )}

                  {draftWidgets.length > 0 && (
                    <div className="db-builder-list">
                      {draftWidgets.map((widget) => (
                        <div key={`draft-${widget.id}`} className="db-builder-item">
                          <div className="op-panel-header">
                            <strong>
                              {widget.type} ·{' '}
                              <code>
                                {'stream' in widget.binding ? `${widget.binding.deviceId.slice(0, 8)}:${widget.binding.stream}` : `${widget.binding.deviceId.slice(0, 8)}:PRESENCE`}
                              </code>
                            </strong>
                            <div className="dev-actions-row">
                              <button
                                type="button"
                                className="dev-btn"
                                onClick={() => handleStartEditDraftWidget(widget)}
                              >
                                Sửa cấu hình
                              </button>
                              <button
                                type="button"
                                className="dev-btn"
                                onClick={() => handleStepMobileOrder(widget.id, -1)}
                                aria-label={`Đưa widget ${widget.type} lên trước trên App`}
                              >
                                ↑ Mobile
                              </button>
                              <button
                                type="button"
                                className="dev-btn"
                                onClick={() => handleStepMobileOrder(widget.id, 1)}
                                aria-label={`Đưa widget ${widget.type} xuống sau trên App`}
                              >
                                ↓ Mobile
                              </button>
                              <button
                                type="button"
                                className="dev-btn dev-btn-danger"
                                onClick={() => {
                                  if (editingWidgetId === widget.id) {
                                    setEditingWidgetId(null);
                                  }
                                  setDraftWidgets((prev) => prev.filter((item) => item.id !== widget.id));
                                  setDraftDirty(true);
                                }}
                              >
                                Gỡ khỏi nháp
                              </button>
                            </div>
                          </div>

                          <div className="db-geometry-grid">
                            <label className="op-field">
                              <span>x (0–11)</span>
                              <input
                                type="number"
                                min={0}
                                max={11}
                                value={widget.layout.x}
                                onChange={(e) => handleUpdateDraftWidgetField(widget.id, 'x', e.target.value)}
                              />
                            </label>
                            <label className="op-field">
                              <span>y</span>
                              <input
                                type="number"
                                min={0}
                                value={widget.layout.y}
                                onChange={(e) => handleUpdateDraftWidgetField(widget.id, 'y', e.target.value)}
                              />
                            </label>
                            <label className="op-field">
                              <span>w (1–12)</span>
                              <input
                                type="number"
                                min={1}
                                max={12}
                                value={widget.layout.w}
                                onChange={(e) => handleUpdateDraftWidgetField(widget.id, 'w', e.target.value)}
                              />
                            </label>
                            <label className="op-field">
                              <span>h (&ge;1)</span>
                              <input
                                type="number"
                                min={1}
                                value={widget.layout.h}
                                onChange={(e) => handleUpdateDraftWidgetField(widget.id, 'h', e.target.value)}
                              />
                            </label>
                            <label className="op-field">
                              <span>mobileOrder</span>
                              <input
                                type="number"
                                min={0}
                                value={widget.mobileOrder}
                                onChange={(e) =>
                                  handleUpdateDraftWidgetField(widget.id, 'mobileOrder', e.target.value)
                                }
                              />
                            </label>
                          </div>
                        </div>
                      ))}
                    </div>
                  )}
                </section>
              )}

              <section aria-label="Runtime Dashboard">
                {runtimeWidgets.length === 0 ? (
                  <div className="dev-notice" role="status">
                    Dashboard hiện chưa có widget nào. Mở Builder để bắt đầu thiết kế.
                  </div>
                ) : (
                  <div className={previewMode === 'mobile' ? 'db-canvas-mobile' : 'db-canvas-grid'}>
                    {runtimeWidgets.map((widget) => (
                      <DashboardWidgetCard
                        key={widget.id}
                        workspaceId={workspaceId}
                        session={session}
                        dashboardId={savedDashboard.id}
                        dashboardRevision={savedDashboard.revision}
                        widget={widget}
                        deviceRuntime={devicesRuntime[widget.binding.deviceId]}
                        timeZone={timeZone}
                        isMobileLayout={previewMode === 'mobile'}
                        submittingCommand={submittingCommand}
                        realtimeSyncReady={realtimeSyncReady}
                        telemetryRefreshNonce={telemetryRefreshNonce}
                        freshnessTick={freshnessTick}
                        fetchWidgetChartSeries={fetchDeduplicatedChartSeries}
                        onExecuteWidgetCommand={handleExecuteWidgetCommand}
                      />
                    ))}
                  </div>
                )}
              </section>
            </>
          )}
        </div>
      </div>

      {confirmDeleteOpen && savedDashboard && (
        <div className="db-modal-backdrop" role="dialog" aria-modal="true" aria-label="Xác nhận xóa Dashboard">
          <div className="db-modal-card">
            <h4>Xóa Dashboard &ldquo;{savedDashboard.name}&rdquo;?</h4>
            <p>
              Thao tác này gửi <code>DELETE /api/v1/dashboards/{savedDashboard.id}</code> với{' '}
              <code>If-Match: &quot;{savedDashboard.revision}&quot;</code> và không thể hoàn tác.
            </p>
            <div className="dev-actions-row">
              <button
                type="button"
                className="dev-btn dev-btn-danger"
                disabled={deletingDashboard}
                onClick={() => {
                  void handleConfirmDeleteDashboard();
                }}
              >
                {deletingDashboard ? 'Đang xóa...' : 'Xác nhận xóa vĩnh viễn'}
              </button>
              <button
                type="button"
                className="dev-btn"
                disabled={deletingDashboard}
                onClick={() => setConfirmDeleteOpen(false)}
              >
                Hủy
              </button>
            </div>
          </div>
        </div>
      )}
    </div>
  );
}
