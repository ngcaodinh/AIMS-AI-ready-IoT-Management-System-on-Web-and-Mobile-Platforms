import { useEffect, useMemo, useRef, useState } from 'react';
import type { SessionMetadata } from '../auth/api.ts';
import { getDeviceDetailApi, recoverDeviceBySerialApi } from '../devices/deviceApi.ts';
import { isContractUuid, WorkspaceApiError, type ApiFieldError } from '../workspace/workspaceApi.ts';
import { formatUtcLabel } from '../preferences/timezoneFormatter.ts';
import {
  collectDistinctDeviceIds,
  MAX_RULE_COOLDOWN_SECONDS,
  MAX_RULE_DEVICES,
  MIN_RULE_COOLDOWN_SECONDS,
  RULE_EXECUTION_DEADLINE_SECONDS,
  UnsupportedRuleSchemaError,
  validateRuleDraftCandidate,
  type PinnedRuleDeviceSource,
  type RuleDraftContentDto,
  type RuleOnFailure,
  type RulePriority,
  type RuleSummaryDto,
} from './ruleContract.ts';
import {
  createRuleDraftApi,
  getRuleDraftApi,
  listRulesApi,
  patchRuleDraftApi,
} from './ruleApi.ts';
import {
  applyConflictFieldResolution,
  applyLoadedRuleDraft,
  applyWorkingRuleEdit,
  beginRulePatchSave,
  cancelRuleConflictComparison,
  commitRuleSaveSuccess,
  createInitialRuleEditorState,
  discardWorkingToServerSnapshot,
  handleRuleSaveFailure,
  isRuleEditorReadOnly,
  markRuleConflictFetchFailed,
  markUnsupportedRuleSchema,
  purgeRuleEditorState,
  reapplyWorkingOntoServerSnapshot,
  type RuleEditorState,
} from './ruleDraftState.ts';
import {
  formatDeviceBindingLabel,
  formatRuleApiError,
  getRuleStatusDisplay,
  type DeviceCatalogEntry,
} from './ruleUiHelpers.ts';
import { RuleActionEditor } from './RuleActionEditor.tsx';
import { RuleConditionEditor } from './RuleConditionEditor.tsx';
import { RuleConflictPanel } from './RuleConflictPanel.tsx';
import { RuleTriggerEditor } from './RuleTriggerEditor.tsx';
import './rules.css';

interface RuleWorkbenchProps {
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
 * Màn hình soạn thảo và quản lý bản nháp Rule (`FEAT-TN-023` 023-B..F + `FEAT-TN-022` CAS)
 * sử dụng hoàn toàn scoped HTTP (`GET/POST /api/v1/rules`, `GET/PATCH /api/v1/rules/{id}/draft`),
 * không mở WebSocket `RULE` cho tới khi có phê duyệt/chứng minh tách biệt và chỉ hiển thị các nút đã có API hậu thuẫn.
 * Input
 * Param: props — ngữ cảnh workspace hiện hành, vai trò, metadata phiên trong RAM và callback hết phiên.
 * Output: giao diện danh sách Rule thuộc owner, danh mục thiết bị nạp theo UUID/Serial và trình soạn thảo CAS đầy đủ.
 */
export function RuleWorkbench({
  workspaceId,
  workspaceRole,
  session,
  displayTimezone = 'UTC',
  onSessionExpired,
}: RuleWorkbenchProps) {
  const [items, setItems] = useState<RuleSummaryDto[]>([]);
  const [nextCursor, setNextCursor] = useState<string | null>(null);
  const [loadingList, setLoadingList] = useState<boolean>(true);
  const [listError, setListError] = useState<string | null>(null);

  const [selectedRuleId, setSelectedRuleId] = useState<string | null>(null);
  const [loadingDetail, setLoadingDetail] = useState<boolean>(false);
  const [detailError, setDetailError] = useState<string | null>(null);
  const [serverFieldErrors, setServerFieldErrors] = useState<ApiFieldError[]>([]);
  const [actionStatus, setActionStatus] = useState<string | null>(null);
  const [saving, setSaving] = useState<boolean>(false);

  const [editor, setEditor] = useState<RuleEditorState>(() => createInitialRuleEditorState());
  const [deviceCatalog, setDeviceCatalog] = useState<Record<string, DeviceCatalogEntry>>({});
  const [deviceUuidInput, setDeviceUuidInput] = useState<string>('');
  const [serialLookupInput, setSerialLookupInput] = useState<string>('');
  const [catalogNotice, setCatalogNotice] = useState<string | null>(null);

  const contextGenRef = useRef<number>(0);
  const listAbortRef = useRef<AbortController | null>(null);
  const detailAbortRef = useRef<AbortController | null>(null);
  const deviceCatalogRef = useRef<Record<string, DeviceCatalogEntry>>({});
  deviceCatalogRef.current = deviceCatalog;

  const activeContextId = session.contextId;
  const activeCsrfToken = session.csrfToken;

  /**
   * Kiểm tra lỗi xác thực/CSRF để xóa ngay bản nháp trong RAM và chuyển quyền xử lý về `AuthCoordinator`.
   * Input
   * Param: error — lỗi bắt được từ request API.
   * Output: true nếu là lỗi phiên cần khóa UI.
   */
  function handleAuthBoundary(error: unknown): boolean {
    if (
      error instanceof WorkspaceApiError
      && [401, 409].includes(error.status)
      && SESSION_INVALID_CODES.has(error.code)
    ) {
      setEditor(purgeRuleEditorState());
      setItems([]);
      setDeviceCatalog({});
      onSessionExpired?.();
      return true;
    }
    return false;
  }

  /**
   * Nạp chi tiết một thiết bị theo UUID (`GET /api/v1/devices/{id}`) để lấy `templateSnapshot` bất biến.
   * Khi thiết bị bị thu hồi hoặc không thuộc phạm vi (404/403), ghi nhận `unavailable` mà không làm lộ metadata.
   * Input
   * Param: deviceId — UUID thiết bị cần nạp.
   * Param: expectedGen — thế hệ context chống ghi chéo workspace sau await.
   */
  async function loadDeviceIntoCatalog(deviceId: string, expectedGen: number): Promise<void> {
    if (!isContractUuid(deviceId)) return;
    const key = deviceId.toLowerCase();
    const existing = deviceCatalogRef.current[key];
    if (existing?.status === 'loading' || existing?.status === 'loaded') {
      return;
    }
    setDeviceCatalog((prev) => ({
      ...prev,
      [key]: { status: 'loading' },
    }));
    try {
      const detail = await getDeviceDetailApi({ workspaceId, session }, deviceId);
      if (contextGenRef.current !== expectedGen) return;
      setDeviceCatalog((prev) => ({
        ...prev,
        [key]: {
          status: 'loaded',
          source: {
            device: {
              id: detail.id,
              workspaceId: detail.workspaceId,
              lifecycle: detail.lifecycle,
              connectivity: detail.connectivity,
              name: detail.name,
              serial: detail.serial,
            },
            streams: detail.templateSnapshot.streams,
            commands: detail.templateSnapshot.commands,
          },
        },
      }));
    } catch (error) {
      if (contextGenRef.current !== expectedGen) return;
      if (handleAuthBoundary(error)) return;
      const code = error instanceof WorkspaceApiError ? error.code : 'BINDING_UNAVAILABLE';
      setDeviceCatalog((prev) => ({
        ...prev,
        [key]: { status: 'unavailable', errorCode: code },
      }));
    }
  }

  /**
   * Tải trang đầu danh sách Rule thuộc quyền sở hữu của người dùng hiện tại (`GET /api/v1/rules`).
   * Input
   * Param: expectedGen — thế hệ context hiện tại.
   */
  async function fetchInitialRuleList(expectedGen: number): Promise<void> {
    listAbortRef.current?.abort();
    const controller = new AbortController();
    listAbortRef.current = controller;
    setLoadingList(true);
    setListError(null);
    try {
      const page = await listRulesApi(
        { workspaceId, session },
        { limit: 20, signal: controller.signal },
      );
      if (contextGenRef.current !== expectedGen || controller.signal.aborted) return;
      setItems(page.items);
      setNextCursor(page.nextCursor);
    } catch (error) {
      if (contextGenRef.current !== expectedGen || controller.signal.aborted) return;
      if (handleAuthBoundary(error)) return;
      setListError(formatRuleApiError(error));
    } finally {
      if (contextGenRef.current === expectedGen && !controller.signal.aborted) {
        setLoadingList(false);
      }
    }
  }

  // Xóa sạch toàn bộ state bảo vệ khi đổi workspace, vai trò hoặc phiên đăng nhập, rồi nạp lại danh sách mới.
  useEffect(() => {
    contextGenRef.current += 1;
    const expectedGen = contextGenRef.current;
    listAbortRef.current?.abort();
    detailAbortRef.current?.abort();

    setItems([]);
    setNextCursor(null);
    setSelectedRuleId(null);
    setDetailError(null);
    setServerFieldErrors([]);
    setActionStatus(null);
    setSaving(false);
    setEditor(purgeRuleEditorState());
    setDeviceCatalog({});
    setCatalogNotice(null);

    void fetchInitialRuleList(expectedGen);

    /** Hủy mọi request đang chạy và xóa sạch draft nhạy cảm khi rời workspace hoặc unmount. */
    return () => {
      contextGenRef.current += 1;
      listAbortRef.current?.abort();
      detailAbortRef.current?.abort();
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [workspaceId, workspaceRole, activeContextId, activeCsrfToken]);

  /**
   * Nạp chi tiết bản nháp Rule từ `GET /api/v1/rules/{id}/draft` và tự động nạp metadata các thiết bị liên kết.
   * Input
   * Param: ruleId — UUID rule cần tải.
   * Param: preserveWorking — true khi chỉ tải bản server mới nhất để đối chiếu xung đột 412.
   */
  async function loadRuleDetail(ruleId: string, preserveWorking: boolean): Promise<void> {
    const expectedGen = contextGenRef.current;
    detailAbortRef.current?.abort();
    const controller = new AbortController();
    detailAbortRef.current = controller;

    if (!preserveWorking) {
      setLoadingDetail(true);
      setDetailError(null);
      setServerFieldErrors([]);
      setActionStatus(null);
    }
    try {
      const dto = await getRuleDraftApi({ workspaceId, session }, ruleId, controller.signal);
      if (contextGenRef.current !== expectedGen || controller.signal.aborted) return;

      setEditor((prev) => applyLoadedRuleDraft(prev, dto, { preserveWorking }));
      setItems((prev) =>
        prev.map((item) =>
          item.id === dto.id
            ? {
                id: dto.id,
                workspaceId: dto.workspaceId,
                ownerId: dto.ownerId,
                name: dto.name,
                status: dto.status,
                publishedVersionId: dto.publishedVersionId,
                activeVersionId: dto.activeVersionId,
                nextRunAt: dto.nextRunAt,
                revision: dto.revision,
                draftRevision: dto.draftRevision,
                createdAt: dto.createdAt,
                updatedAt: dto.updatedAt,
              }
            : item,
        ),
      );
      const referencedDevices = collectDistinctDeviceIds(dto);
      for (const devId of referencedDevices) {
        void loadDeviceIntoCatalog(devId, expectedGen);
      }
    } catch (error) {
      if (contextGenRef.current !== expectedGen || controller.signal.aborted) return;
      if (handleAuthBoundary(error)) return;
      if (error instanceof WorkspaceApiError && (error.status === 404 || error.status === 403)) {
        // Khi không còn quyền đọc hoặc rule bị xóa, xóa sạch draft khỏi RAM và cập nhật lại danh sách owner.
        setEditor(purgeRuleEditorState());
        setSelectedRuleId(null);
        setItems((prev) => prev.filter((item) => item.id !== ruleId));
        setDetailError(formatRuleApiError(error));
        return;
      }
      if (error instanceof UnsupportedRuleSchemaError) {
        setEditor((prev) => markUnsupportedRuleSchema(prev, error.observedSchemaVersion));
        setDetailError(formatRuleApiError(error));
        return;
      }
      const message = formatRuleApiError(error);
      if (preserveWorking) {
        setEditor((prev) => markRuleConflictFetchFailed(prev, message));
      } else {
        setDetailError(message);
      }
    } finally {
      if (contextGenRef.current === expectedGen && !controller.signal.aborted) {
        setLoadingDetail(false);
      }
    }
  }

  /** Tải thêm trang danh sách Rule kế tiếp theo opaque `nextCursor`. */
  async function handleLoadMoreRules(): Promise<void> {
    if (!nextCursor) return;
    const expectedGen = contextGenRef.current;
    setLoadingList(true);
    try {
      const page = await listRulesApi({ workspaceId, session }, { limit: 20, cursor: nextCursor });
      if (contextGenRef.current !== expectedGen) return;
      setItems(
        /** Nối thêm trang Rule kế tiếp và loại trùng theo ID. */
        (prev) => {
        const seen = new Set(prev.map((item) => item.id));
        const appended = page.items.filter((item) => !seen.has(item.id));
        return [...prev, ...appended];
      });
      setNextCursor(page.nextCursor);
    } catch (error) {
      if (contextGenRef.current !== expectedGen) return;
      if (handleAuthBoundary(error)) return;
      setListError(formatRuleApiError(error));
    } finally {
      if (contextGenRef.current === expectedGen) {
        setLoadingList(false);
      }
    }
  }

  /** Chuyển editor sang chế độ tạo Rule mới chưa lưu (`base: null`) với cấu trúc `MANUAL` + `NOTIFY` mặc định. */
  function handleStartNewRule(): void {
    detailAbortRef.current?.abort();
    setSelectedRuleId(null);
    setDetailError(null);
    setServerFieldErrors([]);
    setActionStatus(null);
    setEditor(createInitialRuleEditorState(`Rule mới ${items.length + 1}`));
  }

  /** Chọn một Rule từ danh sách owner để tải toàn bộ bản nháp từ server. */
  function handleSelectRule(ruleId: string): void {
    setSelectedRuleId(ruleId);
    void loadRuleDetail(ruleId, false);
  }

  /** Nạp thiết bị theo UUID nhập tay (khả dụng cho cả USER và ADMIN). */
  async function handleAddDeviceByUuid(): Promise<void> {
    const trimmed = deviceUuidInput.trim();
    if (!isContractUuid(trimmed)) {
      setCatalogNotice('UUID thiết bị chưa đúng định dạng UUID chuẩn.');
      return;
    }
    setCatalogNotice(null);
    setDeviceUuidInput('');
    await loadDeviceIntoCatalog(trimmed, contextGenRef.current);
  }

  /** Tra cứu thiết bị theo exact `serial` (chỉ dành cho ADMIN) rồi nạp chi tiết `DeviceDetailDTO`. */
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
      setSerialLookupInput('');
      await loadDeviceIntoCatalog(page.items[0].id, expectedGen);
    } catch (error) {
      if (contextGenRef.current !== expectedGen) return;
      if (handleAuthBoundary(error)) return;
      setCatalogNotice(formatRuleApiError(error));
    }
  }

  const loadedDeviceSources = useMemo(
    /** Tạo map capability thiết bị đã tải để kiểm tra trước toàn bộ binding của candidate. */
    () => {
      const map = new Map<string, PinnedRuleDeviceSource>();
      for (const [key, entry] of Object.entries(deviceCatalog)) {
        if (entry.status === 'loaded' && entry.source) {
          map.set(key, entry.source);
        }
      }
      return map;
    },
    [deviceCatalog],
  );

  const loadedDeviceIds = useMemo(
    /** Danh sách UUID thiết bị đã tải thành công vào danh mục workspace hiện hành. */
    () => Array.from(loadedDeviceSources.values()).map((source) => source.device.id),
    [loadedDeviceSources],
  );

  const clientFieldErrors = useMemo(
    /** Kiểm tra toàn bộ cấu trúc, giới hạn 8/2/5/5 và capability binding trên bản nháp đang sửa. */
    () => validateRuleDraftCandidate(editor.working, loadedDeviceSources),
    [editor.working, loadedDeviceSources],
  );

  const combinedFieldErrors = useMemo(
    /** Gộp lỗi kiểm tra cục bộ và lỗi JSON Pointer trả về từ backend để hiển thị gần đúng section. */
    () => {
      const merged: ApiFieldError[] = [...clientFieldErrors];
      for (const err of serverFieldErrors) {
        if (!merged.some((item) => item.path === err.path && item.code === err.code)) {
          merged.push(err);
        }
      }
      return merged;
    },
    [clientFieldErrors, serverFieldErrors],
  );

  const distinctDeviceIds = useMemo(
    /** Tính danh sách distinct deviceId hợp nhất trên toàn trigger/conditions/actions. */
    () => collectDistinctDeviceIds(editor.working),
    [editor.working],
  );

  const readOnly = isRuleEditorReadOnly(editor);

  /**
   * Thực hiện `POST /api/v1/rules` tạo mới Rule `DRAFT` (khi chưa có `base`) hoặc `PATCH /api/v1/rules/{id}/draft`
   * kèm `If-Match: "<revision>"` (kể cả lưu no-op hợp lệ khi nội dung không đổi).
   */
  async function handleSaveRule(): Promise<void> {
    if (readOnly || saving) return;
    const expectedGen = contextGenRef.current;
    setDetailError(null);
    setServerFieldErrors([]);
    setActionStatus(null);

    if (clientFieldErrors.length > 0) {
      setDetailError(
        `Bản nháp còn ${clientFieldErrors.length} lỗi hợp lệ cần sửa trước khi gửi (ví dụ ${clientFieldErrors[0].path}: ${clientFieldErrors[0].code}).`,
      );
      return;
    }

    setSaving(true);
    if (!editor.base) {
      try {
        const created = await createRuleDraftApi(
          { workspaceId, session },
          editor.working,
          loadedDeviceSources,
        );
        if (contextGenRef.current !== expectedGen) return;
        setEditor((prev) => commitRuleSaveSuccess(prev, created));
        setSelectedRuleId(created.id);
        setItems((prev) => [
          {
            id: created.id,
            workspaceId: created.workspaceId,
            ownerId: created.ownerId,
            name: created.name,
            status: created.status,
            publishedVersionId: created.publishedVersionId,
            activeVersionId: created.activeVersionId,
            nextRunAt: created.nextRunAt,
            revision: created.revision,
            draftRevision: created.draftRevision,
            createdAt: created.createdAt,
            updatedAt: created.updatedAt,
          },
          ...prev.filter((item) => item.id !== created.id),
        ]);
        setActionStatus(
          `Đã tạo mới Rule "${created.name}" ở trạng thái ${created.status} (revision ${created.revision}, draftRevision ${created.draftRevision}).`,
        );
      } catch (error) {
        if (contextGenRef.current !== expectedGen) return;
        if (handleAuthBoundary(error)) return;
        if (error instanceof WorkspaceApiError && error.fieldErrors.length > 0) {
          setServerFieldErrors(error.fieldErrors);
        }
        setEditor((prev) => handleRuleSaveFailure(prev, error));
        setDetailError(
          `${formatRuleApiError(error)} Nếu vừa tạo mới và bị rớt mạng, hãy bấm "Tải lại danh sách" để đối soát (không tự gửi lại POST).`,
        );
      } finally {
        if (contextGenRef.current === expectedGen) {
          setSaving(false);
        }
      }
      return;
    }

    const targetRuleId = editor.base.id;
    const expectedRevision = editor.base.revision;
    const baseSnapshot = editor.base;
    setEditor((prev) => beginRulePatchSave(prev));
    try {
      const updated = await patchRuleDraftApi(
        { workspaceId, session },
        targetRuleId,
        expectedRevision,
        baseSnapshot,
        editor.working,
        loadedDeviceSources,
        { allowNoOp: true },
      );
      if (contextGenRef.current !== expectedGen) return;
      setEditor((prev) => commitRuleSaveSuccess(prev, updated));
      setItems((prev) =>
        prev.map((item) =>
          item.id === updated.id
            ? {
                id: updated.id,
                workspaceId: updated.workspaceId,
                ownerId: updated.ownerId,
                name: updated.name,
                status: updated.status,
                publishedVersionId: updated.publishedVersionId,
                activeVersionId: updated.activeVersionId,
                nextRunAt: updated.nextRunAt,
                revision: updated.revision,
                draftRevision: updated.draftRevision,
                createdAt: updated.createdAt,
                updatedAt: updated.updatedAt,
              }
            : item,
        ),
      );
      setActionStatus(
        `Đã lưu nháp "${updated.name}" (revision ${updated.revision}, draftRevision ${updated.draftRevision}; activeVersionId & lịch chạy giữ nguyên).`,
      );
    } catch (error) {
      if (contextGenRef.current !== expectedGen) return;
      if (handleAuthBoundary(error)) return;
      if (error instanceof WorkspaceApiError) {
        if (error.fieldErrors.length > 0) {
          setServerFieldErrors(error.fieldErrors);
        }
        if (error.status === 404 || error.status === 403) {
          setEditor(purgeRuleEditorState());
          setSelectedRuleId(null);
          setItems((prev) => prev.filter((item) => item.id !== targetRuleId));
          setDetailError(formatRuleApiError(error));
          return;
        }
        setEditor((prev) => handleRuleSaveFailure(prev, error));
        setDetailError(formatRuleApiError(error));
        if (error.status === 412 && error.code === 'VERSION_CONFLICT') {
          void loadRuleDetail(targetRuleId, true);
        } else if (error.status === 409 && error.code === 'RULE_STATE_CONFLICT') {
          // Rule vừa chuyển sang ARCHIVED ở phiên khác; tải bản mới nhất nhưng giữ lại working nếu có.
          void loadRuleDetail(targetRuleId, false);
        }
      } else {
        setEditor((prev) => handleRuleSaveFailure(prev, error));
        setDetailError(formatRuleApiError(error));
      }
    } finally {
      if (contextGenRef.current === expectedGen) {
        setSaving(false);
      }
    }
  }

  /** Cập nhật trường `working` bất kỳ thông qua hàm chuyển trạng thái giữ `editGeneration`. */
  function updateWorking(updater: (current: RuleDraftContentDto) => RuleDraftContentDto): void {
    setServerFieldErrors([]);
    setEditor((prev) => applyWorkingRuleEdit(prev, updater));
  }

  const unavailableBindings = distinctDeviceIds.filter(
    /** Lọc các thiết bị liên kết không còn khả dụng hoặc đã ARCHIVED để nhắc sửa binding. */
    (id) => {
    const entry = deviceCatalog[id.toLowerCase()];
    return entry?.status === 'unavailable' || entry?.source?.device.lifecycle === 'ARCHIVED';
  });

  const statusMeta = editor.base ? getRuleStatusDisplay(editor.base.status) : null;

  return (
    <div className="rule-shell" aria-label="Quản lý bản nháp Rule tự động">
      <div className="op-panel">
        <div className="op-panel-header">
          <div>
            <h3>Luật tự động — Bản nháp RuleDraft v1 (023)</h3>
            <p className="op-subtitle">
              Đồng bộ theo phạm vi chủ sở hữu qua HTTP + <code>If-Match</code> CAS. Lưu nháp không kích hoạt thiết bị hay làm thay đổi phiên bản đang chạy.
            </p>
          </div>
          <div className="rule-inline-actions">
            <button
              type="button"
              className="dev-btn dev-btn-primary"
              onClick={handleStartNewRule}
            >
              + Tạo Rule mới
            </button>
            <button
              type="button"
              className="dev-btn dev-btn-ghost"
              disabled={loadingList}
              onClick={
                /** Tải lại danh sách owner Rule từ trang đầu để đối chiếu thủ công. */
                () => void fetchInitialRuleList(contextGenRef.current)
              }
            >
              Tải lại danh sách
            </button>
          </div>
        </div>

        <div className="rule-layout-grid">
          <aside className="rule-sidebar" aria-label="Danh sách Rule của bạn">
            <div className="rule-sidebar-head">
              <h4>Rule thuộc quyền sở hữu ({items.length})</h4>
            </div>

            {loadingList && items.length === 0 ? (
              <p className="auth-progress" role="status">
                <span className="auth-spinner" aria-hidden="true" />
                Đang tải danh sách Rule…
              </p>
            ) : null}

            {listError ? (
              <div className="rule-inline-error" role="alert">
                <span>{listError}</span>
              </div>
            ) : null}

            {!loadingList && !listError && items.length === 0 ? (
              <div className="rule-empty-state" role="status">
                <p>Chưa có Rule nào thuộc quyền sở hữu của bạn trong workspace này.</p>
                <button
                  type="button"
                  className="dev-btn dev-btn-ghost"
                  onClick={handleStartNewRule}
                >
                  Soạn bản nháp đầu tiên
                </button>
              </div>
            ) : null}

            {items.length > 0 ? (
              <ul className="rule-list" role="list">
                {items.map(
                  /** Hiển thị từng mục tóm tắt Rule thuộc quyền sở hữu người dùng trong danh sách. */
                  (item) => {
                  const badge = getRuleStatusDisplay(item.status);
                  const active = item.id === selectedRuleId;
                  return (
                    <li key={item.id}>
                      <button
                        type="button"
                        className={`rule-list-item ${active ? 'rule-list-item-active' : ''}`}
                        aria-current={active ? 'true' : undefined}
                        onClick={
                          /** Chọn mở chi tiết bản nháp Rule tương ứng từ server. */
                          () => handleSelectRule(item.id)
                        }
                      >
                        <div className="rule-list-item-top">
                          <strong>{item.name}</strong>
                          <span className={`dev-badge dev-badge-${badge.tone}`}>{item.status}</span>
                        </div>
                        <span className="op-hint-line">
                          rev {item.revision} · draftRev {item.draftRevision}
                          {item.activeVersionId ? ` · active ${item.activeVersionId.slice(0, 8)}…` : ''}
                        </span>
                      </button>
                    </li>
                  );
                })}
              </ul>
            ) : null}

            {nextCursor ? (
              <button
                type="button"
                className="dev-btn dev-btn-ghost"
                disabled={loadingList}
                onClick={
                  /** Tải thêm trang danh sách Rule kế tiếp theo cursor. */
                  () => void handleLoadMoreRules()
                }
              >
                Tải thêm Rule…
              </button>
            ) : null}

            <div className="rule-catalog-box">
              <h4>Kho thiết bị cho Rule ({distinctDeviceIds.length} / {MAX_RULE_DEVICES})</h4>
              <p className="op-hint-line">
                Nạp thiết bị thuộc quyền bạn để chọn stream/capability chuẩn kiểu. Thiết bị offline hoặc SUSPENDED vẫn cấu hình được nháp.
              </p>
              <div className="rule-stack">
                <div className="rule-lookup-row">
                  <input
                    type="text"
                    aria-label="UUID thiết bị cần nạp"
                    value={deviceUuidInput}
                    placeholder="Dán UUID thiết bị…"
                    onChange={
                      /** Nhập UUID thiết bị để nạp thông số capability. */
                      (e) => setDeviceUuidInput(e.target.value)
                    }
                  />
                  <button
                    type="button"
                    className="dev-btn dev-btn-ghost"
                    onClick={
                      /** Nạp chi tiết thiết bị theo UUID vừa nhập. */
                      () => void handleAddDeviceByUuid()
                    }
                  >
                    Nạp UUID
                  </button>
                </div>

                {workspaceRole === 'ADMIN' ? (
                  <div className="rule-lookup-row">
                    <input
                      type="text"
                      aria-label="Serial thiết bị cần tìm"
                      value={serialLookupInput}
                      placeholder="Hoặc tra cứu Serial (Admin)…"
                      onChange={
                        /** Nhập serial thiết bị cho bước tra cứu của Admin. */
                        (e) => setSerialLookupInput(e.target.value)
                      }
                    />
                    <button
                      type="button"
                      className="dev-btn dev-btn-ghost"
                      onClick={
                        /** Tra cứu thiết bị theo serial và nạp vào catalog. */
                        () => void handleLookupDeviceBySerial()
                      }
                    >
                      Tìm Serial
                    </button>
                  </div>
                ) : null}
              </div>

              {catalogNotice ? (
                <p className="rule-inline-warn" role="status">{catalogNotice}</p>
              ) : null}

              {Object.keys(deviceCatalog).length > 0 ? (
                <ul className="rule-catalog-list">
                  {Object.keys(deviceCatalog).map(
                    /** Hiển thị trạng thái khả dụng an toàn của từng thiết bị trong catalog đã nạp. */
                    (devKey) => {
                    const info = formatDeviceBindingLabel(devKey, deviceCatalog);
                    return (
                      <li key={devKey} className={info.unavailable ? 'rule-binding-bad' : ''}>
                        {info.label}
                      </li>
                    );
                  })}
                </ul>
              ) : null}
            </div>
          </aside>

          <div className="rule-editor-main">
            {loadingDetail ? (
              <p className="auth-progress" role="status">
                <span className="auth-spinner" aria-hidden="true" />
                Đang tải chi tiết bản nháp Rule…
              </p>
            ) : null}

            {editor.base ? (
              <div className="rule-metadata-strip">
                <div className="rule-metadata-badges">
                  {statusMeta ? (
                    <span className={`dev-badge dev-badge-${statusMeta.tone}`}>{statusMeta.label}</span>
                  ) : null}
                  <span className="dev-badge">ETag/If-Match rev: {editor.base.revision}</span>
                  <span className="dev-badge">draftRevision: {editor.base.draftRevision}</span>
                  <span className="dev-badge">
                    {editor.dirty ? 'Có thay đổi chưa lưu' : 'Khớp bản server (có thể lưu no-op)'}
                  </span>
                </div>
                <dl className="rule-version-pointers">
                  <div>
                    <dt>Rule ID</dt>
                    <dd><code>{editor.base.id}</code></dd>
                  </div>
                  <div>
                    <dt>publishedVersionId</dt>
                    <dd><code>{editor.base.publishedVersionId ?? 'null (chưa publish)'}</code></dd>
                  </div>
                  <div>
                    <dt>activeVersionId</dt>
                    <dd><code>{editor.base.activeVersionId ?? 'null (chưa kích hoạt)'}</code></dd>
                  </div>
                  <div>
                    <dt>nextRunAt (lịch đang chạy · {displayTimezone})</dt>
                    <dd>
                      {editor.base.nextRunAt ? (
                        <>
                          <div>{formatUtcLabel(editor.base.nextRunAt, displayTimezone)}</div>
                          <code>{editor.base.nextRunAt}</code>
                        </>
                      ) : (
                        <code>null</code>
                      )}
                    </dd>
                  </div>
                  {editor.base.trigger.type === 'SCHEDULE' ? (
                    <div>
                      <dt>Múi giờ lịch cố định (RuleVersion)</dt>
                      <dd>
                        <code>{editor.base.trigger.timezone}</code>
                      </dd>
                    </div>
                  ) : null}
                </dl>
                {editor.base.status === 'ENABLED' ? (
                  <p className="op-hint-line">
                    Rule đang <strong>ENABLED</strong>: việc lưu bản nháp chỉ tăng <code>revision</code>/<code>draftRevision</code>, giữ nguyên <code>activeVersionId</code>, <code>publishedVersionId</code> và <code>nextRunAt</code>.
                  </p>
                ) : null}
                {editor.base.status === 'ARCHIVED' ? (
                  <p className="rule-inline-error" role="status">
                    Rule đã <strong>ARCHIVED</strong>: trình soạn thảo đang ở chế độ chỉ đọc (PATCH hợp lệ với revision hiện tại sẽ trả 409 RULE_STATE_CONFLICT).
                  </p>
                ) : null}
              </div>
            ) : (
              <div className="rule-metadata-strip">
                <div className="rule-metadata-badges">
                  <span className="dev-badge">Bản nháp mới (chưa tạo trên server)</span>
                  <span className="dev-badge">schemaVersion: 1</span>
                </div>
                <p className="op-hint-line">
                  Bấm &ldquo;Tạo Rule mới (POST)&rdquo; để lưu bản nháp đầu tiên ở trạng thái <code>DRAFT</code> (revision 1, draftRevision 1).
                </p>
              </div>
            )}

            {editor.unsupportedSchemaVersion !== null ? (
              <div className="rule-inline-error" role="alert">
                Rule sử dụng <code>schemaVersion={String(editor.unsupportedSchemaVersion)}</code> chưa được phiên bản Web này hỗ trợ. Trình soạn thảo đã khóa lưu để tránh mất field mới.
              </div>
            ) : null}

            {unavailableBindings.length > 0 ? (
              <div className="rule-inline-warn" role="alert">
                Phát hiện {unavailableBindings.length} thiết bị liên kết không còn khả dụng hoặc đã ARCHIVED. Bạn vẫn có thể xem bản nháp này để thay thế binding hợp lệ trước khi lưu.
              </div>
            ) : null}

            {editor.lastCommitNotice ? (
              <div className="rule-inline-warn" role="status">
                {editor.lastCommitNotice}
              </div>
            ) : null}

            {editor.uncertainSave ? (
              <div className="rule-inline-warn" role="alert">
                <span>
                  Chưa xác nhận được kết quả lưu từ server (428 / mất kết nối / 503). Bản nháp cục bộ vẫn được giữ nguyên.
                </span>
                {editor.base ? (
                  <button
                    type="button"
                    className="dev-btn dev-btn-ghost"
                    onClick={
                      /** Đối soát lại trạng thái mới nhất từ server bằng GET trước khi quyết định lưu lại. */
                      () => void loadRuleDetail(editor.base!.id, false)
                    }
                  >
                    Tải lại bản Server để đối soát (GET)
                  </button>
                ) : null}
              </div>
            ) : null}

            {editor.conflict ? (
              <RuleConflictPanel
                conflict={editor.conflict}
                working={editor.working}
                baseRevision={editor.base?.revision ?? null}
                onRetryFetchServer={
                  /** Thử nạp lại snapshot mới nhất từ server khi xem so sánh 412. */
                  () => {
                    if (editor.base) void loadRuleDetail(editor.base.id, true);
                  }
                }
                onSelectFieldSource={
                  /** Chép từng section từ bản server vào bản nháp cục bộ theo lựa chọn người dùng. */
                  (field, choice) => setEditor((prev) => applyConflictFieldResolution(prev, field, choice))
                }
                onReapplyOntoServer={
                  /** Chuyển mốc base lên revision mới nhất của server để người dùng lưu lại có chủ đích. */
                  () => {
                    setDetailError(null);
                    setEditor((prev) => reapplyWorkingOntoServerSnapshot(prev));
                  }
                }
                onDiscardWorking={
                  /** Xác nhận hủy bản nháp cục bộ và nạp sạch bản server. */
                  () => {
                    setDetailError(null);
                    setServerFieldErrors([]);
                    setEditor((prev) => discardWorkingToServerSnapshot(prev));
                  }
                }
                onCancelComparison={
                  /** Đóng bảng so sánh 412 mà giữ nguyên working draft. */
                  () => setEditor((prev) => cancelRuleConflictComparison(prev))
                }
              />
            ) : null}

            {detailError ? (
              <div className="rule-inline-error" role="alert">
                {detailError}
              </div>
            ) : null}

            {actionStatus ? (
              <div className="rule-inline-success" role="status">
                {actionStatus}
              </div>
            ) : null}

            <section className="rule-section-card" aria-label="Thông tin chung Rule">
              <div className="op-filter-grid">
                <label className="op-field">
                  <span>Tên Rule (1–100 ký tự)</span>
                  <input
                    type="text"
                    aria-label="Tên Rule"
                    value={editor.working.name}
                    disabled={readOnly}
                    onChange={
                      /** Cập nhật tên Rule trong bản nháp cục bộ. */
                      (e) => updateWorking((curr) => ({ ...curr, name: e.target.value }))
                    }
                  />
                </label>
                <div className="op-field">
                  <span>Tổng thiết bị đang dùng</span>
                  <p className="rule-metric-value">
                    <strong>{distinctDeviceIds.length} / {MAX_RULE_DEVICES}</strong> thiết bị
                  </p>
                </div>
              </div>
            </section>

            <RuleTriggerEditor
              trigger={editor.working.trigger}
              readOnly={readOnly}
              deviceCatalog={deviceCatalog}
              loadedDeviceIds={loadedDeviceIds}
              fieldErrors={combinedFieldErrors}
              onChange={
                /** Cập nhật cấu trúc trigger mới vào working draft. */
                (nextTrigger) => updateWorking((curr) => ({ ...curr, trigger: nextTrigger }))
              }
            />

            <RuleConditionEditor
              conditions={editor.working.conditions}
              readOnly={readOnly}
              deviceCatalog={deviceCatalog}
              loadedDeviceIds={loadedDeviceIds}
              fieldErrors={combinedFieldErrors}
              onChange={
                /** Cập nhật cây điều kiện AND/OR mới vào working draft. */
                (nextConditions) => updateWorking((curr) => ({ ...curr, conditions: nextConditions }))
              }
            />

            <RuleActionEditor
              actions={editor.working.actions}
              readOnly={readOnly}
              deviceCatalog={deviceCatalog}
              loadedDeviceIds={loadedDeviceIds}
              fieldErrors={combinedFieldErrors}
              onChange={
                /** Cập nhật danh sách hành động mới vào working draft. */
                (nextActions) => updateWorking((curr) => ({ ...curr, actions: nextActions }))
              }
            />

            <section className="rule-section-card" aria-label="Chính sách thực thi (Policy)">
              <h4>4. Chính sách thực thi (Policy)</h4>
              <div className="op-filter-grid">
                <label className="op-field">
                  <span>Độ ưu tiên (priority)</span>
                  <select
                    aria-label="Độ ưu tiên policy"
                    value={editor.working.policy.priority}
                    disabled={readOnly}
                    onChange={
                      /** Chọn mức ưu tiên HIGH / NORMAL / LOW cho rule. */
                      (e) => updateWorking((curr) => ({
                        ...curr,
                        policy: { ...curr.policy, priority: e.target.value as RulePriority },
                      }))
                    }
                  >
                    <option value="HIGH">HIGH</option>
                    <option value="NORMAL">NORMAL</option>
                    <option value="LOW">LOW</option>
                  </select>
                </label>
                <label className="op-field">
                  <span>Thời gian nghỉ (cooldownSeconds, {MIN_RULE_COOLDOWN_SECONDS}–{MAX_RULE_COOLDOWN_SECONDS}s)</span>
                  <input
                    type="number"
                    min={MIN_RULE_COOLDOWN_SECONDS}
                    max={MAX_RULE_COOLDOWN_SECONDS}
                    step={1}
                    aria-label="Cooldown policy"
                    value={Number.isFinite(editor.working.policy.cooldownSeconds) ? editor.working.policy.cooldownSeconds : 60}
                    disabled={readOnly}
                    onChange={
                      /** Cập nhật thời gian nghỉ giữa các lần kích hoạt (10–3600s). */
                      (e) => updateWorking((curr) => ({
                        ...curr,
                        policy: {
                          ...curr.policy,
                          cooldownSeconds: Number.parseInt(e.target.value || '0', 10),
                        },
                      }))
                    }
                  />
                </label>
                <label className="op-field">
                  <span>Khi có bước lỗi (onFailure)</span>
                  <select
                    aria-label="Hành vi khi lỗi policy"
                    value={editor.working.policy.onFailure}
                    disabled={readOnly}
                    onChange={
                      /** Chọn STOP hoặc CONTINUE khi một action trong chuỗi thất bại. */
                      (e) => updateWorking((curr) => ({
                        ...curr,
                        policy: { ...curr.policy, onFailure: e.target.value as RuleOnFailure },
                      }))
                    }
                  >
                    <option value="STOP">STOP (Dừng chuỗi còn lại)</option>
                    <option value="CONTINUE">CONTINUE (Chạy bước tiếp theo)</option>
                  </select>
                </label>
                <label className="op-field">
                  <span>Giới hạn thực thi (executionDeadlineSeconds)</span>
                  <input
                    type="number"
                    aria-label="Execution deadline seconds"
                    value={RULE_EXECUTION_DEADLINE_SECONDS}
                    readOnly
                    disabled
                  />
                </label>
              </div>
            </section>

            <div className="rule-save-bar">
              <div className="rule-inline-actions">
                <button
                  type="button"
                  className="dev-btn dev-btn-primary"
                  disabled={readOnly || saving || editor.unsupportedSchemaVersion !== null}
                  onClick={
                    /** Lưu mới (POST) hoặc cập nhật bản nháp hiện hành kèm If-Match (PATCH). */
                    () => void handleSaveRule()
                  }
                >
                  {saving
                    ? 'Đang lưu bản nháp…'
                    : editor.base
                      ? `Lưu nháp (PATCH If-Match "${editor.base.revision}")`
                      : 'Tạo Rule mới (POST)'}
                </button>
                {editor.base ? (
                  <button
                    type="button"
                    className="dev-btn dev-btn-ghost"
                    disabled={loadingDetail || saving}
                    onClick={
                      /** Tải lại bản nháp mới nhất từ server (bỏ qua thay đổi chưa lưu hiện tại nếu có). */
                      () => void loadRuleDetail(editor.base!.id, false)
                    }
                  >
                    Tải lại từ server
                  </button>
                ) : null}
              </div>
              <span className="op-hint-line">
                {combinedFieldErrors.length > 0
                  ? `${combinedFieldErrors.length} mục cần kiểm tra trước khi lưu`
                  : 'Cấu trúc bản nháp hợp lệ schema v1'}
              </span>
            </div>
          </div>
        </div>
      </div>
    </div>
  );
}
