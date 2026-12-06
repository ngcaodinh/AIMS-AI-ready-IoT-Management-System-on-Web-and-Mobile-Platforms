import { useEffect, useMemo, useRef, useState } from 'react';
import type { SessionMetadata } from '../auth/api.ts';
import type { DeviceDetailDto, DevicePresenceClientState } from '../devices/deviceContract.ts';
import type { StreamOutputDto } from '../templates/templateContract.ts';
import type { TelemetryScalarValue } from '../telemetry/telemetryContract.ts';
import { formatUtcTimestampInTimezone } from '../telemetry/telemetryContract.ts';
import { WorkspaceApiError } from '../workspace/workspaceApi.ts';
import {
  buildAcknowledgeUnknownPayload,
  buildCommandRequestPayload,
  computeCanonicalBodyHash,
  evaluateAuthoritativeCommandReadiness,
  evaluateCommandInvalidation,
  evaluateDeviceControlEligibility,
  formatCommandStatusSummary,
  mergeCommandRevision,
  type CommandDto,
  type CommandRequestInput,
  type CommandUpdatedEventDto,
  type WritableCommandValue,
} from './commandContract.ts';
import {
  acknowledgeUnknownCommandApi,
  getCommandApi,
  lookupDeviceCommandApi,
  submitDeviceCommandApi,
} from './commandApi.ts';
import {
  ScopedPendingCommandStore,
  type PendingCommandDescriptor,
} from './pendingCommandStore.ts';

interface CommandControlPanelProps {
  workspaceId: string;
  accountId: string | null;
  session: SessionMetadata;
  device: DeviceDetailDto;
  clockStatus: string | null | undefined;
  presenceState?: DevicePresenceClientState | null;
  freshnessTick?: number;
  timeZone: string;
  latestValues: ReadonlyMap<string, TelemetryScalarValue | null>;
  incomingCommandEvent?: CommandUpdatedEventDto | null;
  realtimeSyncReady?: boolean;
  externalCommandRefreshNonce?: number;
  onPreflightCommandReadiness?: () => Promise<{ ok: true } | { ok: false; reason: string }>;
  onCommandRejectedRelock?: (error: WorkspaceApiError) => void;
  onTrackedCommandIdsChange?: (commandIds: string[]) => void;
  onSessionExpired?: () => void;
}

interface UnconfirmedIntentState {
  idempotencyKey: string;
  payload: CommandRequestInput;
  bodyHash: string;
  submittedAt: string;
  message: string;
}

const SESSION_INVALID_CODES = new Set([
  'SESSION_EXPIRED',
  'SESSION_REVOKED',
  'AUTH_CONTEXT_MISMATCH',
  'CSRF_INVALID',
]);

const pendingStore = new ScopedPendingCommandStore();

/**
 * Sinh chuỗi `Idempotency-Key` chuẩn ASCII an toàn 16–128 ký tự cho đúng một ý định gửi lệnh hoặc ack.
 * Output: chuỗi UUID ngẫu nhiên từ Web Crypto API.
 */
function createCommandIdempotencyKey(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return crypto.randomUUID();
  }
  return `cmd-${Date.now()}-${Math.random().toString(16).slice(2, 14)}`;
}

/**
 * Lọc danh sách stream từ snapshot đã pin mà Web có thể điều khiển qua `SET_VALUE`
 * (chỉ `WRITE`/`READ_WRITE` và kiểu `BOOLEAN` | `NUMBER` | `ENUM`).
 * Input
 * Param: streams — danh sách stream từ `device.templateSnapshot.streams`.
 * Output: mảng `StreamOutputDto` hợp lệ cho điều khiển.
 */
function selectWritableActuators(streams: readonly StreamOutputDto[]): StreamOutputDto[] {
  return streams.filter(
    (stream) =>
      (stream.direction === 'WRITE' || stream.direction === 'READ_WRITE')
      && (stream.type === 'BOOLEAN' || stream.type === 'NUMBER' || stream.type === 'ENUM'),
  );
}

/**
 * Định dạng giá trị boolean/số/chuỗi ra nhãn ngắn gọn cho giao diện yêu cầu/báo cáo lệnh.
 * Input
 * Param: value — giá trị đọc hoặc gửi.
 * Output: chuỗi hiển thị (bảo toàn số `0` và `false`).
 */
function formatDisplayScalar(value: unknown): string {
  if (value === undefined) return 'Chưa có';
  if (value === null) return 'null';
  if (typeof value === 'boolean') return value ? 'BẬT (true)' : 'TẮT (false)';
  return String(value);
}

/**
 * Chuyển lỗi HTTP/validation từ nhánh điều khiển lệnh sang thông báo tiếng Việt chuẩn 016–019.
 * Input
 * Param: error — ngoại lệ từ API hoặc validator.
 * Output: thông báo lỗi cụ thể cho người vận hành.
 */
function formatCommandApiError(error: unknown): string {
  if (!(error instanceof WorkspaceApiError)) {
    return error instanceof Error ? error.message : 'Lỗi không xác định khi thực thi lệnh.';
  }
  switch (error.code) {
    case 'IDEMPOTENCY_CONFLICT':
      return '409 IDEMPOTENCY_CONFLICT: Khóa Idempotency-Key này đã dùng cho một payload khác. Hãy tạo ý định mới.';
    case 'VERSION_CONFLICT':
      return '412 VERSION_CONFLICT: Trạng thái lệnh vừa thay đổi trên server (có thể thiết bị vừa gửi bằng chứng muộn). Hãy tải lại lệnh trước khi gửi lại.';
    case 'PRECONDITION_REQUIRED':
      return '428 PRECONDITION_REQUIRED: Thiếu header If-Match revision hợp lệ.';
    case 'DEVICE_OFFLINE':
      return '409 DEVICE_OFFLINE: Thiết bị đang ngoại tuyến hoặc hết hạn lastSeen.';
    case 'DEVICE_MAINTENANCE':
      return '409 DEVICE_MAINTENANCE: Thiết bị đang ở chế độ bảo trì OTA.';
    case 'DEVICE_BUSY':
      return '409 DEVICE_BUSY: Thiết bị đang xử lý một lệnh khác chưa xong.';
    case 'CLOCK_UNSYNCED':
      return '409 CLOCK_UNSYNCED: Đồng hồ thiết bị chưa đồng bộ.';
    case 'COMMAND_INVALID':
      return '422 COMMAND_INVALID: Tham số SET_VALUE không khớp schema stream đã pin.';
    case 'SERVICE_UNAVAILABLE':
      return '503 SERVICE_UNAVAILABLE: Dịch vụ tiếp nhận hoặc đối soát lệnh tạm thời chưa sẵn sàng. Bạn có thể giữ nguyên ý định/Idempotency-Key để thử lại.';
    case 'NETWORK_ERROR':
      return 'NETWORK_ERROR: Mất kết nối khi gọi API lệnh — giữ nguyên Idempotency-Key để kiểm tra/thử lại an toàn.';
    case 'RESOURCE_NOT_FOUND':
    case 'ENDPOINT_NOT_READY':
      return `Endpoint lệnh (${error.status || 404} ${error.code}) chưa được mount trên backend hoặc tài nguyên không tồn tại trong workspace.`;
    default:
      return `${error.code} (HTTP ${error.status || 0})`;
  }
}

/**
 * Bảng điều khiển gửi lệnh `SET_VALUE`, đối soát idempotency khi mất phản hồi, theo dõi timeline
 * theo revision đơn điệu tăng, hiển thị `lateEvidence` và xác nhận `acknowledge-unknown` (`FEAT-TN-016`–`019`).
 * Input
 * Param: props — ngữ cảnh workspace/account/session, thiết bị, trạng thái clock, telemetry mới nhất và sự kiện WS.
 * Output: JSX section điều khiển & nhật ký lệnh.
 */
export function CommandControlPanel({
  workspaceId,
  accountId,
  session,
  device,
  clockStatus,
  presenceState,
  freshnessTick = 0,
  timeZone,
  latestValues,
  incomingCommandEvent,
  realtimeSyncReady = true,
  externalCommandRefreshNonce = 0,
  onPreflightCommandReadiness,
  onCommandRejectedRelock,
  onTrackedCommandIdsChange,
  onSessionExpired,
}: CommandControlPanelProps) {
  const actuators = useMemo(
    /** Lọc danh sách actuator hợp lệ theo snapshot template đã pin. */
    () => selectWritableActuators(device.templateSnapshot.streams),
    [device.templateSnapshot.streams],
  );

  const [selectedKey, setSelectedKey] = useState<string>(() => actuators[0]?.key ?? '');
  const [draftValues, setDraftValues] = useState<Record<string, string | boolean>>({});
  const [commandsById, setCommandsById] = useState<Record<string, CommandDto>>({});
  const [pendingDescriptors, setPendingDescriptors] = useState<PendingCommandDescriptor[]>([]);
  const [unconfirmedIntent, setUnconfirmedIntent] = useState<UnconfirmedIntentState | null>(null);
  const [submitting, setSubmitting] = useState<boolean>(false);
  const [reconcilingKey, setReconcilingKey] = useState<string | null>(null);
  const [commandError, setCommandError] = useState<string | null>(null);
  const [commandNotice, setCommandNotice] = useState<string | null>(null);

  const [ackReasons, setAckReasons] = useState<Record<string, string>>({});
  const [ackObservedValues, setAckObservedValues] = useState<Record<string, string>>({});
  const [ackSubmittingId, setAckSubmittingId] = useState<string | null>(null);

  const contextGenRef = useRef<number>(0);
  const ackKeysRef = useRef<Map<string, { idempotencyKey: string; signature: string }>>(new Map());
  const hydratedCommandIdsRef = useRef<Set<string>>(new Set());

  // Làm mới toàn bộ state cục bộ khi chuyển workspace, account hoặc thiết bị.
  useEffect(() => {
    contextGenRef.current += 1;
    ackKeysRef.current.clear();
    hydratedCommandIdsRef.current.clear();
    setSelectedKey(actuators[0]?.key ?? '');
    setDraftValues({});
    setCommandsById({});
    setUnconfirmedIntent(null);
    setCommandError(null);
    setCommandNotice(null);
    setAckReasons({});
    setAckObservedValues({});
    if (accountId) {
      const saved = pendingStore
        .list(accountId, workspaceId)
        .filter((item) => item.deviceId === device.id);
      setPendingDescriptors(saved);
    } else {
      setPendingDescriptors([]);
    }
  }, [workspaceId, accountId, device.id, actuators]);

  // Đồng bộ giá trị nhập mặc định cho mỗi actuator khi danh sách thay đổi.
  useEffect(() => {
    setDraftValues((prev) => {
      const next = { ...prev };
      for (const stream of actuators) {
        if (next[stream.key] !== undefined) continue;
        if (stream.type === 'BOOLEAN') {
          next[stream.key] = false;
        } else if (stream.type === 'ENUM') {
          next[stream.key] = String(stream.enumValues?.[0] ?? '');
        } else {
          next[stream.key] = String(stream.min ?? 0);
        }
      }
      return next;
    });
  }, [actuators]);

  const eligibility = useMemo(
    /** Đánh giá đầy đủ cổng an toàn 589 (hoặc fallback tương thích cho mount độc lập). */
    () => {
      void freshnessTick;
      if (presenceState !== undefined) {
        return evaluateAuthoritativeCommandReadiness({
          device,
          presenceState,
          realtimeSyncReady,
          hasControlAccess: true,
          hasWritableTarget: actuators.length > 0,
        });
      }
      return evaluateDeviceControlEligibility(device, clockStatus);
    },
    [device, clockStatus, presenceState, realtimeSyncReady, actuators.length, freshnessTick],
  );
  const controlAllowed = eligibility.eligible && realtimeSyncReady;

  const trackedCommandIds = useMemo(() => {
    /** Gom danh sách commandId duy nhất cần đăng ký WS `COMMAND` (kể cả lệnh vừa đối soát từ lookup). */
    const ids = new Set<string>(Object.keys(commandsById));
    for (const item of pendingDescriptors) {
      if (item.commandId) {
        ids.add(item.commandId);
      }
    }
    return Array.from(ids).sort();
  }, [commandsById, pendingDescriptors]);

  // Đồng bộ danh sách `COMMAND` cần subscribe tới workbench cha khi có lệnh mới hoặc vừa lookup.
  useEffect(() => {
    onTrackedCommandIdsChange?.(trackedCommandIds);
  }, [onTrackedCommandIdsChange, trackedCommandIds]);

  // Tự động đồng bộ chi tiết các commandId đã lưu từ lượt trước khi mở lại thiết bị (mỗi id tối đa 1 lượt tự động).
  useEffect(() => {
    const missingIds = pendingDescriptors
      .map((item) => item.commandId)
      .filter((id): id is string => typeof id === 'string' && id.length > 0)
      .filter((id) => !commandsById[id] && !hydratedCommandIdsRef.current.has(id));
    if (missingIds.length === 0) return;

    for (const id of missingIds) {
      hydratedCommandIdsRef.current.add(id);
    }
    const controller = new AbortController();
    const expectedGen = contextGenRef.current;

    /** Nạp trạng thái mới nhất từ GET /commands/{id} cho các lệnh đã ghim còn lưu trên trình duyệt. */
    async function hydrateStoredCommands(): Promise<void> {
      await Promise.all(
        missingIds.map(async (commandId) => {
          try {
            const latest = await getCommandApi({ workspaceId, session }, commandId, controller.signal);
            if (controller.signal.aborted || contextGenRef.current !== expectedGen) return;
            setCommandsById((prev) => ({
              ...prev,
              [latest.id]: mergeCommandRevision(prev[latest.id] ?? null, latest),
            }));
          } catch {
            // Giữ descriptor pending để người dùng có thể đối soát hoặc làm mới thủ công.
          }
        }),
      );
    }

    void hydrateStoredCommands();
    return () => {
      controller.abort();
    };
  }, [pendingDescriptors, commandsById, workspaceId, session]);

  // Refetch hậu `subscribe.ack` / reconnect cho các lệnh đang theo dõi để bù mọi chuyển trạng thái trong lúc mất kết nối.
  useEffect(() => {
    if (externalCommandRefreshNonce === 0 || trackedCommandIds.length === 0) {
      return;
    }
    const controller = new AbortController();
    const expectedGen = contextGenRef.current;

    /** Tải lại các lệnh chưa kết thúc hoặc chưa có snapshot đầy đủ sau khi ACK thành công. */
    async function refetchAfterAck(): Promise<void> {
      await Promise.all(
        trackedCommandIds.map(async (commandId) => {
          try {
            const latest = await getCommandApi({ workspaceId, session }, commandId, controller.signal);
            if (controller.signal.aborted || contextGenRef.current !== expectedGen) return;
            setCommandsById((prev) => ({
              ...prev,
              [latest.id]: mergeCommandRevision(prev[latest.id] ?? null, latest),
            }));
          } catch {
            // Giữ trạng thái hiện tại nếu một lệnh không còn khả dụng trong lượt refetch nền.
          }
        }),
      );
    }

    void refetchAfterAck();
    return () => {
      controller.abort();
    };
  }, [externalCommandRefreshNonce, trackedCommandIds, workspaceId, session]);

  const orderedCommands = useMemo(
    /** Sắp xếp các command theo thời điểm phát hành mới nhất lên đầu. */
    () =>
      Object.values(commandsById).sort(
        (left, right) => Date.parse(right.issuedAt) - Date.parse(left.issuedAt),
      ),
    [commandsById],
  );

  // Ghi nhận sự kiện WebSocket `command.updated` đúng device và chỉ refetch nếu revision mới hơn.
  useEffect(() => {
    if (!incomingCommandEvent || incomingCommandEvent.data.deviceId !== device.id) {
      return;
    }
    const existing = commandsById[incomingCommandEvent.resourceId];
    const currentRevision = existing?.revision ?? 0;
    const verdict = evaluateCommandInvalidation(
      incomingCommandEvent,
      workspaceId,
      true,
      currentRevision,
    );
    if (verdict !== 'SCOPED_GET') {
      return;
    }

    const controller = new AbortController();
    const expectedGen = contextGenRef.current;

    /** Gọi GET /commands/{id} khi WS báo có revision mới hơn và gộp đơn điệu. */
    async function refreshCommandFromWs(): Promise<void> {
      try {
        const latest = await getCommandApi(
          { workspaceId, session },
          incomingCommandEvent!.resourceId,
          controller.signal,
        );
        if (controller.signal.aborted || contextGenRef.current !== expectedGen) return;
        setCommandsById((prev) => ({
          ...prev,
          [latest.id]: mergeCommandRevision(prev[latest.id] ?? null, latest),
        }));
      } catch (error) {
        if (controller.signal.aborted) return;
        if (
          error instanceof WorkspaceApiError
          && [401, 409].includes(error.status)
          && SESSION_INVALID_CODES.has(error.code)
        ) {
          onSessionExpired?.();
        }
      }
    }

    void refreshCommandFromWs();
    return () => controller.abort();
  }, [incomingCommandEvent, workspaceId, session, device.id, commandsById, onSessionExpired]);

  // Poll nhẹ các lệnh đang ở trạng thái PENDING phòng trường hợp WS chưa nối hoặc rớt tạm thời.
  useEffect(() => {
    const pendingIds = orderedCommands
      .filter((cmd) => cmd.outcome === 'PENDING')
      .map((cmd) => cmd.id);
    if (pendingIds.length === 0) return;

    const controller = new AbortController();
    const expectedGen = contextGenRef.current;
    const timer = window.setInterval(() => {
      /** Làm mới tuần tự các lệnh còn PENDING mà vẫn tôn trọng gộp revision đơn điệu. */
      void Promise.all(
        pendingIds.map(async (commandId) => {
          try {
            const latest = await getCommandApi({ workspaceId, session }, commandId, controller.signal);
            if (controller.signal.aborted || contextGenRef.current !== expectedGen) return;
            setCommandsById((prev) => ({
              ...prev,
              [latest.id]: mergeCommandRevision(prev[latest.id] ?? null, latest),
            }));
          } catch {
            // Không nâng lỗi nền khi poll; người dùng vẫn có nút Làm mới thủ công.
          }
        }),
      );
    }, 2500);

    return () => {
      controller.abort();
      window.clearInterval(timer);
    };
  }, [orderedCommands, workspaceId, session]);

  /** Lấy giá trị thô người dùng vừa nhập cho một actuator theo kiểu dữ liệu stream. */
  function readTypedDraftValue(stream: StreamOutputDto): unknown {
    const raw = draftValues[stream.key];
    if (stream.type === 'BOOLEAN') {
      return Boolean(raw);
    }
    if (stream.type === 'ENUM') {
      return typeof raw === 'string' ? raw : '';
    }
    if (typeof raw === 'string') {
      const trimmed = raw.trim();
      if (trimmed.length === 0) return Number.NaN;
      return Number(trimmed);
    }
    return Number.NaN;
  }

  /**
   * Thực thi gửi `POST /devices/{id}/commands` cho actuator đang chọn; nếu cung cấp `reuseIntent`
   * thì giữ nguyên `Idempotency-Key` và `payload` cũ để replay an toàn.
   */
  async function executeSubmitCommand(
    stream: StreamOutputDto,
    reuseIntent?: { idempotencyKey: string; payload: CommandRequestInput; bodyHash: string },
  ): Promise<void> {
    const expectedGen = contextGenRef.current;
    setCommandError(null);
    setCommandNotice(null);

    let payload: CommandRequestInput;
    let idempotencyKey: string;
    let bodyHash: string;
    try {
      payload = reuseIntent
        ? reuseIntent.payload
        : buildCommandRequestPayload(stream, readTypedDraftValue(stream));
      idempotencyKey = reuseIntent ? reuseIntent.idempotencyKey : createCommandIdempotencyKey();
      bodyHash = reuseIntent ? reuseIntent.bodyHash : await computeCanonicalBodyHash(payload);
    } catch (error) {
      setCommandError(formatCommandApiError(error));
      return;
    }

    setSubmitting(true);
    const submittedAt = new Date().toISOString();
    try {
      if (onPreflightCommandReadiness) {
        const preflight = await onPreflightCommandReadiness();
        if (contextGenRef.current !== expectedGen) return;
        if (!preflight.ok) {
          setCommandError(preflight.reason);
          return;
        }
      }

      if (accountId) {
        const descriptor: PendingCommandDescriptor = {
          accountId,
          workspaceId,
          deviceId: device.id,
          actuatorKey: stream.key,
          idempotencyKey,
          bodyHash,
          requestedValue: payload.params.value,
          submittedAt,
        };
        pendingStore.upsert(descriptor);
        setPendingDescriptors(
          pendingStore.list(accountId, workspaceId).filter((item) => item.deviceId === device.id),
        );
      }

      const accepted = await submitDeviceCommandApi(
        { workspaceId, session },
        device.id,
        payload,
        idempotencyKey,
      );
      if (contextGenRef.current !== expectedGen) return;

      if (accountId) {
        pendingStore.upsert({
          accountId,
          workspaceId,
          deviceId: device.id,
          actuatorKey: stream.key,
          idempotencyKey,
          bodyHash,
          requestedValue: payload.params.value,
          submittedAt,
          commandId: accepted.id,
        });
        setPendingDescriptors(
          pendingStore.list(accountId, workspaceId).filter((item) => item.deviceId === device.id),
        );
      }

      setUnconfirmedIntent(null);
      setCommandsById((prev) => ({
        ...prev,
        [accepted.id]: mergeCommandRevision(prev[accepted.id] ?? null, accepted),
      }));
      setCommandNotice(
        `Đã tiếp nhận lệnh ${accepted.id} (${accepted.state}/${accepted.outcome}) — đang chờ thiết bị thực thi.`,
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

      if (
        error instanceof WorkspaceApiError
        && (
          error.status === 403
          || error.status === 409
          || ['CLOCK_UNSYNCED', 'DEVICE_OFFLINE', 'DEVICE_MAINTENANCE', 'DEVICE_BUSY'].includes(error.code)
        )
      ) {
        // Quyết định 589: relock ngay khi server từ chối và resync snapshot mới; tuyệt đối không auto-retry.
        onCommandRejectedRelock?.(error);
      }

      const ambiguousNetwork =
        error instanceof WorkspaceApiError
        && (error.status === 0 || error.status >= 500 || error.code === 'NETWORK_ERROR');
      if (ambiguousNetwork) {
        setUnconfirmedIntent({
          idempotencyKey,
          payload,
          bodyHash,
          submittedAt,
          message:
            'Mất phản hồi từ server sau khi gửi lệnh. Bạn có thể bấm Đối soát GET /lookup (an toàn chỉ đọc) hoặc Thử lại cùng Idempotency-Key.',
        });
      }
      setCommandError(formatCommandApiError(error));
    } finally {
      if (contextGenRef.current === expectedGen) {
        setSubmitting(false);
      }
    }
  }

  /**
   * Đối soát chỉ đọc bằng `GET /devices/{id}/commands/lookup` theo đúng `Idempotency-Key` đã lưu.
   * 404 giữ trạng thái chưa kết luận (không tự gửi lại POST).
   */
  async function handleLookupDescriptor(
    descriptor: Pick<PendingCommandDescriptor, 'idempotencyKey'> & Partial<Pick<PendingCommandDescriptor, 'bodyHash'>>,
  ): Promise<void> {
    const expectedGen = contextGenRef.current;
    setReconcilingKey(descriptor.idempotencyKey);
    setCommandError(null);
    setCommandNotice(null);
    try {
      const found = await lookupDeviceCommandApi(
        { workspaceId, session },
        device.id,
        descriptor.idempotencyKey,
      );
      if (contextGenRef.current !== expectedGen) return;

      if (!found) {
        setCommandNotice(
          `GET /commands/lookup trả 404 (COMMAND_INTENT_NOT_FOUND) cho khóa ${descriptor.idempotencyKey}: server chưa ghi nhận ý định này (chưa kết luận).`,
        );
        return;
      }

      setCommandsById((prev) => ({
        ...prev,
        [found.id]: mergeCommandRevision(prev[found.id] ?? null, found),
      }));
      if (accountId) {
        const canonicalBodyHash =
          descriptor.bodyHash && /^[0-9a-f]{64}$/.test(descriptor.bodyHash)
            ? descriptor.bodyHash
            : await computeCanonicalBodyHash({
                type: 'SET_VALUE',
                params: { key: found.actuatorKey, value: found.requestedValue },
              });
        if (contextGenRef.current !== expectedGen) return;
        pendingStore.upsert({
          accountId,
          workspaceId,
          deviceId: device.id,
          actuatorKey: found.actuatorKey,
          idempotencyKey: descriptor.idempotencyKey,
          bodyHash: canonicalBodyHash,
          requestedValue: found.requestedValue,
          submittedAt: found.issuedAt,
          commandId: found.id,
        });
        setPendingDescriptors(
          pendingStore.list(accountId, workspaceId).filter((item) => item.deviceId === device.id),
        );
      }
      setUnconfirmedIntent(null);
      setCommandNotice(
        `Đã đối soát thấy lệnh ${found.id}: trạng thái hiện tại ${found.state}/${found.outcome} (rev ${found.revision}).`,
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

      if (
        error instanceof WorkspaceApiError
        && (
          error.status === 403
          || error.status === 409
          || ['CLOCK_UNSYNCED', 'DEVICE_OFFLINE', 'DEVICE_MAINTENANCE', 'DEVICE_BUSY'].includes(error.code)
        )
      ) {
        // Quyết định 589: relock ngay khi server từ chối và resync snapshot mới; tuyệt đối không auto-retry.
        onCommandRejectedRelock?.(error);
      }
      setCommandError(formatCommandApiError(error));
    } finally {
      if (contextGenRef.current === expectedGen) {
        setReconcilingKey(null);
      }
    }
  }

  /** Xác nhận thủ công tình trạng lệnh `TIMED_OUT / UNKNOWN` kèm lý do và quan sát tùy chọn. */
  async function handleAcknowledgeUnknown(command: CommandDto): Promise<void> {
    const expectedGen = contextGenRef.current;
    const actuator = actuators.find((item) => item.key === command.actuatorKey);
    const rawReason = ackReasons[command.id] ?? '';
    const rawObserved = ackObservedValues[command.id]?.trim() ?? '';

    let observedValue: WritableCommandValue | undefined;
    if (rawObserved.length > 0) {
      if (actuator?.type === 'BOOLEAN') {
        if (rawObserved === 'true') observedValue = true;
        else if (rawObserved === 'false') observedValue = false;
        else {
          setCommandError('Giá trị quan sát boolean chỉ nhận true hoặc false.');
          return;
        }
      } else if (actuator?.type === 'NUMBER') {
        observedValue = Number(rawObserved);
      } else {
        observedValue = rawObserved;
      }
    }

    let payload;
    try {
      payload = buildAcknowledgeUnknownPayload(rawReason, observedValue, actuator);
    } catch (error) {
      setCommandError(formatCommandApiError(error));
      return;
    }

    const ackSignature = `${command.revision}:${JSON.stringify(payload)}`;
    const existingAck = ackKeysRef.current.get(command.id);
    const ackKey =
      existingAck && existingAck.signature === ackSignature
        ? existingAck.idempotencyKey
        : createCommandIdempotencyKey();
    ackKeysRef.current.set(command.id, { idempotencyKey: ackKey, signature: ackSignature });

    setAckSubmittingId(command.id);
    setCommandError(null);
    setCommandNotice(null);
    try {
      const updated = await acknowledgeUnknownCommandApi(
        { workspaceId, session },
        command.id,
        command.revision,
        ackKey,
        payload,
      );
      if (contextGenRef.current !== expectedGen) return;
      ackKeysRef.current.delete(command.id);
      setCommandsById((prev) => ({
        ...prev,
        [updated.id]: mergeCommandRevision(prev[updated.id] ?? null, updated),
      }));
      setCommandNotice(
        `Đã xác nhận kiểm tra thủ công lệnh ${updated.id}; outcome vẫn giữ UNKNOWN để trung thực bằng chứng.`,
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

      if (
        error instanceof WorkspaceApiError
        && (
          error.status === 403
          || error.status === 409
          || ['CLOCK_UNSYNCED', 'DEVICE_OFFLINE', 'DEVICE_MAINTENANCE', 'DEVICE_BUSY'].includes(error.code)
        )
      ) {
        // Quyết định 589: relock ngay khi server từ chối và resync snapshot mới; tuyệt đối không auto-retry.
        onCommandRejectedRelock?.(error);
      }
      if (error instanceof WorkspaceApiError && error.status === 412 && error.code === 'VERSION_CONFLICT') {
        ackKeysRef.current.delete(command.id);
        void handleRefreshCommand(command.id);
      }
      setCommandError(formatCommandApiError(error));
    } finally {
      if (contextGenRef.current === expectedGen) {
        setAckSubmittingId(null);
      }
    }
  }

  /** Tải lại chi tiết mới nhất của một lệnh qua `GET /api/v1/commands/{id}`. */
  async function handleRefreshCommand(commandId: string): Promise<void> {
    const expectedGen = contextGenRef.current;
    try {
      const latest = await getCommandApi({ workspaceId, session }, commandId);
      if (contextGenRef.current !== expectedGen) return;
      setCommandsById((prev) => ({
        ...prev,
        [latest.id]: mergeCommandRevision(prev[latest.id] ?? null, latest),
      }));
    } catch (error) {
      if (contextGenRef.current !== expectedGen) return;
      setCommandError(formatCommandApiError(error));
    }
  }

  return (
    <section className="op-panel" aria-labelledby="command-control-heading">
      <div className="op-panel-header">
        <div>
          <h3 id="command-control-heading">Điều khiển Actuator &amp; Vòng đời Lệnh (016–019)</h3>
          <p className="op-subtitle">
            Tách biệt rạch ròi <strong>Requested</strong> (ý định gửi) và <strong>Reported</strong> (đọc lại từ thiết bị).
          </p>
        </div>
        <span className={`dev-badge ${controlAllowed ? 'dev-badge-ok' : 'dev-badge-warn'}`}>
          {controlAllowed
            ? 'Đủ điều kiện gửi lệnh'
            : !realtimeSyncReady
              ? 'Chờ đồng bộ WS hậu ACK'
              : 'Đang chặn gửi lệnh'}
        </span>
      </div>

      {!realtimeSyncReady && (
        <div className="dev-notice dev-notice-warning" role="status">
          <strong>Cổng đồng bộ realtime 042/043 đang khóa điều khiển:</strong> Chờ{' '}
          <code>subscribe.ack</code> và hoàn tất refetch GET hậu ACK trước khi gửi lệnh.
        </div>
      )}

      {!eligibility.eligible && (
        <div className="dev-notice dev-notice-warning" role="status">
          <strong>Điều kiện an toàn chưa đạt:</strong>
          <ul className="op-reason-list">
            {eligibility.reasons.map((reason) => (
              <li key={reason}>{reason}</li>
            ))}
          </ul>
        </div>
      )}

      {commandError && (
        <div className="dev-notice dev-notice-error" role="alert">
          {commandError}
        </div>
      )}
      {commandNotice && (
        <div className="dev-notice" role="status">
          {commandNotice}
        </div>
      )}

      {unconfirmedIntent && (
        <div className="dev-notice dev-notice-warning" role="status">
          <p>{unconfirmedIntent.message}</p>
          <p className="op-hint-line">
            <code>Idempotency-Key</code>: <code>{unconfirmedIntent.idempotencyKey}</code>
          </p>
          <div className="dev-actions-row">
            <button
              type="button"
              className="dev-btn"
              onClick={() => {
                void handleLookupDescriptor(unconfirmedIntent);
              }}
              disabled={reconcilingKey === unconfirmedIntent.idempotencyKey}
            >
              Đối soát GET /lookup
            </button>
            <button
              type="button"
              className="dev-btn dev-btn-primary"
              onClick={() => {
                const target = actuators.find((a) => a.key === unconfirmedIntent.payload.params.key);
                if (target) {
                  void executeSubmitCommand(target, unconfirmedIntent);
                }
              }}
              disabled={submitting || !eligibility.eligible}
            >
              Thử lại thủ công cùng Idempotency-Key
            </button>
          </div>
        </div>
      )}

      {actuators.length === 0 ? (
        <div className="dev-notice" role="status">
          Template đã pin không khai báo stream nào cho phép ghi (<code>WRITE</code> / <code>READ_WRITE</code> dạng BOOLEAN, NUMBER hoặc ENUM).
        </div>
      ) : (
        <div className="op-actuator-grid">
          {actuators.map((stream) => {
            const latestReported = latestValues.get(stream.key);
            const activeCmd = orderedCommands.find((cmd) => cmd.actuatorKey === stream.key);
            const isSelected = selectedKey === stream.key;
            return (
              <article
                key={stream.key}
                className={`op-actuator-card ${isSelected ? 'op-actuator-selected' : ''}`}
              >
                <div className="op-panel-header">
                  <div>
                    <strong>{stream.key}</strong>{' '}
                    <span className="dev-badge dev-badge-neutral">
                      {stream.type} · {stream.direction}
                    </span>
                  </div>
                  {stream.unit && <span className="dev-badge dev-badge-neutral">{stream.unit}</span>}
                </div>

                <div className="op-state-split">
                  <div>
                    <span className="op-state-label">Reported (Xác thực thiết bị)</span>
                    <strong data-reported-stream={stream.key}>
                      {activeCmd?.reported?.[stream.key] !== undefined
                        ? formatDisplayScalar(activeCmd.reported[stream.key])
                        : formatDisplayScalar(latestReported)}
                    </strong>
                  </div>
                  <div>
                    <span className="op-state-label">Requested (Ý định gần nhất)</span>
                    <strong data-requested-stream={stream.key}>
                      {activeCmd ? formatDisplayScalar(activeCmd.requestedValue) : 'Chưa gửi'}
                    </strong>
                  </div>
                </div>

                {stream.type === 'BOOLEAN' && (
                  <div className="dev-actions-row">
                    <label className="op-checkbox-pill">
                      <input
                        type="radio"
                        name={`bool-${stream.key}`}
                        checked={draftValues[stream.key] === true}
                        onChange={() => {
                          setSelectedKey(stream.key);
                          setDraftValues((prev) => ({ ...prev, [stream.key]: true }));
                        }}
                      />
                      <span>BẬT (true)</span>
                    </label>
                    <label className="op-checkbox-pill">
                      <input
                        type="radio"
                        name={`bool-${stream.key}`}
                        checked={draftValues[stream.key] !== true}
                        onChange={() => {
                          setSelectedKey(stream.key);
                          setDraftValues((prev) => ({ ...prev, [stream.key]: false }));
                        }}
                      />
                      <span>TẮT (false)</span>
                    </label>
                  </div>
                )}

                {stream.type === 'NUMBER' && (
                  <label className="op-field">
                    <span>
                      Giá trị gửi ({stream.min ?? '-∞'} .. {stream.max ?? '+∞'})
                    </span>
                    <input
                      type="number"
                      step="any"
                      min={stream.min}
                      max={stream.max}
                      value={String(draftValues[stream.key] ?? '')}
                      onChange={(e) => {
                        setSelectedKey(stream.key);
                        setDraftValues((prev) => ({ ...prev, [stream.key]: e.target.value }));
                      }}
                    />
                  </label>
                )}

                {stream.type === 'ENUM' && (
                  <label className="op-field">
                    <span>Chọn giá trị ENUM</span>
                    <select
                      value={String(draftValues[stream.key] ?? '')}
                      onChange={(e) => {
                        setSelectedKey(stream.key);
                        setDraftValues((prev) => ({ ...prev, [stream.key]: e.target.value }));
                      }}
                    >
                      {(stream.enumValues ?? []).map((enumOption) => (
                        <option key={String(enumOption)} value={String(enumOption)}>
                          {String(enumOption)}
                        </option>
                      ))}
                    </select>
                  </label>
                )}

                <div className="dev-actions-row">
                  <button
                    type="button"
                    className="dev-btn dev-btn-primary"
                    disabled={submitting || !controlAllowed}
                    onClick={() => {
                      setSelectedKey(stream.key);
                      void executeSubmitCommand(stream);
                    }}
                  >
                    {submitting && isSelected ? 'Đang gửi...' : `Gửi SET_VALUE (${stream.key})`}
                  </button>
                </div>
              </article>
            );
          })}
        </div>
      )}

      {pendingDescriptors.length > 0 && (
        <div className="op-subsection">
          <h4>Ý định idempotency còn hạn đối soát (24h — Scope hiện tại)</h4>
          <ul className="op-timeline-list">
            {pendingDescriptors.map((item) => (
              <li key={item.idempotencyKey} className="op-timeline-item">
                <div>
                  <strong>{item.actuatorKey}</strong> = <code>{String(item.requestedValue)}</code> ·{' '}
                  <code>{item.idempotencyKey}</code>
                  {item.commandId && (
                    <span> · commandId: <code>{item.commandId}</code></span>
                  )}
                </div>
                <div className="dev-actions-row">
                  <button
                    type="button"
                    className="dev-btn"
                    onClick={() => {
                      void handleLookupDescriptor(item);
                    }}
                    disabled={reconcilingKey === item.idempotencyKey}
                  >
                    {reconcilingKey === item.idempotencyKey ? 'Đang tra cứu...' : 'Đối soát /lookup'}
                  </button>
                  {accountId && (
                    <button
                      type="button"
                      className="dev-btn"
                      onClick={() => {
                        pendingStore.remove(accountId, workspaceId, item.idempotencyKey);
                        setPendingDescriptors(
                          pendingStore.list(accountId, workspaceId).filter((d) => d.deviceId === device.id),
                        );
                      }}
                    >
                      Bỏ ghim
                    </button>
                  )}
                </div>
              </li>
            ))}
          </ul>
        </div>
      )}

      {orderedCommands.length > 0 && (
        <div className="op-subsection">
          <h4>Nhật ký lệnh &amp; Xử lý trạng thái chưa xác định</h4>
          <div className="op-command-list">
            {orderedCommands.map((cmd) => (
              <article key={cmd.id} className="op-command-card">
                <div className="op-panel-header">
                  <div>
                    <strong>{cmd.actuatorKey}</strong> = <code>{String(cmd.requestedValue)}</code>{' '}
                    <span className={`dev-badge ${
                      cmd.outcome === 'SUCCEEDED'
                        ? 'dev-badge-ok'
                        : cmd.outcome === 'FAILED'
                          ? 'dev-badge-error'
                          : 'dev-badge-warn'
                    }`}>
                      {cmd.state} / {cmd.outcome} (rev {cmd.revision})
                    </span>
                  </div>
                  <button
                    type="button"
                    className="dev-btn"
                    onClick={() => {
                      void handleRefreshCommand(cmd.id);
                    }}
                  >
                    Làm mới
                  </button>
                </div>

                <p className="op-hint-line">{formatCommandStatusSummary(cmd)}</p>
                <p className="op-hint-line">
                  Phát hành: {formatUtcTimestampInTimezone(cmd.issuedAt, timeZone)}
                  {cmd.acceptedAt ? ` | Thiết bị nhận: ${formatUtcTimestampInTimezone(cmd.acceptedAt, timeZone)}` : ''}
                  {cmd.completedAt ? ` | Hoàn tất: ${formatUtcTimestampInTimezone(cmd.completedAt, timeZone)}` : ''}
                  {' | Hết hạn: '}
                  {formatUtcTimestampInTimezone(cmd.expiresAt, timeZone)}
                  {cmd.resultReceivedAt ? ` | Kết quả về: ${formatUtcTimestampInTimezone(cmd.resultReceivedAt, timeZone)}` : ''}
                  {cmd.observedAt ? ` | Quan sát: ${formatUtcTimestampInTimezone(cmd.observedAt, timeZone)}` : ''}
                </p>
                <p className="op-hint-line">
                  Nguồn chứng cứ: <code>{cmd.provenance ?? 'chưa có'}</code> | Mã kết quả:{' '}
                  <code>{cmd.resultCode ?? 'chưa có'}</code> | Đối soát:{' '}
                  <code>{cmd.resolutionStatus}</code>
                  {cmd.resolvedAt ? ` (lúc ${formatUtcTimestampInTimezone(cmd.resolvedAt, timeZone)})` : ''}
                </p>

                {cmd.reported && (
                  <p className="op-hint-line">
                    <strong>Reported từ DEVICE_RESULT:</strong>{' '}
                    <code>{JSON.stringify(cmd.reported)}</code>
                  </p>
                )}

                {cmd.manualObservation && (
                  <div className="dev-notice" role="status">
                    <strong>Quan sát thủ công ({cmd.manualObservation.source}):</strong>{' '}
                    <code>{String(cmd.manualObservation.value)}</code> — ghi lúc{' '}
                    {formatUtcTimestampInTimezone(cmd.manualObservation.recordedAt, timeZone)}. (Tách biệt khỏi{' '}
                    <code>reported</code> của thiết bị; không đổi <code>outcome</code>).
                  </div>
                )}

                {cmd.lateEvidence.length > 0 && (
                  <div className="dev-notice dev-notice-warning" role="status">
                    <strong>Bằng chứng phản hồi muộn ({cmd.lateEvidence.length}):</strong>
                    <ul className="op-reason-list">
                      {cmd.lateEvidence.map((ev) => (
                        <li key={ev.id}>
                          {ev.source}: {ev.state}/{ev.resultCode} lúc{' '}
                          {formatUtcTimestampInTimezone(ev.receivedAt, timeZone)}
                          {ev.reported ? ` — reported: ${JSON.stringify(ev.reported)}` : ''}
                        </li>
                      ))}
                    </ul>
                  </div>
                )}

                {cmd.outcome === 'UNKNOWN' && cmd.resolutionStatus === 'UNRESOLVED' && (() => {
                  const ackActuator = actuators.find((item) => item.key === cmd.actuatorKey);
                  return (
                  <div className="op-ack-box">
                    <h5>Xác nhận đã kiểm tra thực tế (Acknowledge Unknown)</h5>
                    <div className="op-filter-grid">
                      <label className="op-field">
                        <span>Lý do kiểm tra (1–1000 ký tự, bắt buộc)</span>
                        <input
                          type="text"
                          value={ackReasons[cmd.id] ?? ''}
                          onChange={(e) =>
                            setAckReasons((prev) => ({ ...prev, [cmd.id]: e.target.value }))
                          }
                          placeholder="Ví dụ: Đã kiểm tra rơ-le vật lý tại tủ điện..."
                        />
                      </label>
                      <label className="op-field">
                        <span>Giá trị quan sát thủ công (tùy chọn)</span>
                        {ackActuator?.type === 'BOOLEAN' ? (
                          <select
                            value={ackObservedValues[cmd.id] ?? ''}
                            onChange={(e) =>
                              setAckObservedValues((prev) => ({ ...prev, [cmd.id]: e.target.value }))
                            }
                          >
                            <option value="">(Không ghi nhận thêm)</option>
                            <option value="true">true</option>
                            <option value="false">false</option>
                          </select>
                        ) : ackActuator?.type === 'ENUM' && Array.isArray(ackActuator.enumValues) ? (
                          <select
                            value={ackObservedValues[cmd.id] ?? ''}
                            onChange={(e) =>
                              setAckObservedValues((prev) => ({ ...prev, [cmd.id]: e.target.value }))
                            }
                          >
                            <option value="">(Không ghi nhận thêm)</option>
                            {ackActuator.enumValues.map((val) => (
                              <option key={String(val)} value={String(val)}>
                                {String(val)}
                              </option>
                            ))}
                          </select>
                        ) : ackActuator?.type === 'NUMBER' ? (
                          <input
                            type="number"
                            step="any"
                            min={ackActuator.min ?? undefined}
                            max={ackActuator.max ?? undefined}
                            value={ackObservedValues[cmd.id] ?? ''}
                            onChange={(e) =>
                              setAckObservedValues((prev) => ({ ...prev, [cmd.id]: e.target.value }))
                            }
                            placeholder="Ví dụ: 25"
                          />
                        ) : (
                          <input
                            type="text"
                            value={ackObservedValues[cmd.id] ?? ''}
                            onChange={(e) =>
                              setAckObservedValues((prev) => ({ ...prev, [cmd.id]: e.target.value }))
                            }
                            placeholder="Ví dụ: true hoặc 25"
                          />
                        )}
                      </label>
                    </div>
                    <button
                      type="button"
                      className="dev-btn dev-btn-primary"
                      disabled={ackSubmittingId === cmd.id}
                      onClick={() => {
                        void handleAcknowledgeUnknown(cmd);
                      }}
                    >
                      {ackSubmittingId === cmd.id ? 'Đang ghi nhận...' : 'Gửi Acknowledge Unknown'}
                    </button>
                  </div>
                  );
                })()}
              </article>
            ))}
          </div>
        </div>
      )}
    </section>
  );
}
