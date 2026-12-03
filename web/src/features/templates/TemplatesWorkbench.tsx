import { useEffect, useMemo, useRef, useState, type MouseEvent } from 'react';
import type { SessionMetadata } from '../auth/api.ts';
import { WorkspaceApiError } from '../workspace/workspaceApi.ts';
import {
  TemplateEditor,
  type StreamDefaultInputState,
  type UnknownCandidatePaginationState,
} from './TemplateEditor.tsx';
import { TemplatePublishPanel, type PublishOutcomeState } from './TemplatePublishPanel.tsx';
import {
  createTemplateDraftApi,
  getTemplateApi,
  getTemplateVersionApi,
  listTemplatesApi,
  listTemplateVersionsApi,
  patchTemplateDraftApi,
  recoverPublishBySourceRevisionApi,
  cloneTemplateDraftApi,
} from './templateApi.ts';
import {
  hasLegacyNumericEnum,
  type TemplateDto as LiveTemplateDto,
  type TemplateVersionDto,
} from './templateContract.ts';
import {
  buildLiveDraftPatchPayload,
  editorFormToWirePayload,
  extractStreamDefaults,
  fetchVerifiedFreshTemplateRoot,
  liveDtoToForm,
  liveTemplateToEditorDto,
  rebaseLocalDraftOntoServerRoot,
  serializeCommandsState,
  serializeDraftStateKey,
  serializeStreamsState,
  validateLiveDraftBeforeSubmit,
  validateSafeValueForStreamDraft,
  type DraftRebaseConflict,
} from './templateDraftState.ts';
import {
  createEmptyTemplateForm,
  type FieldErrorItem,
  type TemplateDraftForm,
  type TemplateDto as EditorTemplateDto,
  type TemplateSaveOutcome,
} from './templateMockApi.ts';
import './templates.css';

interface TemplatesWorkbenchProps {
  workspaceId: string;
  workspaceName: string;
  workspaceRole: 'ADMIN' | 'USER';
  session: SessionMetadata;
  onAuthError: (code: string) => void;
}

interface SaveOwnerToken {
  id: number;
  generation: number;
  workspaceId: string;
  controller: AbortController;
}

interface MainListScope {
  generation: number;
  workspaceId: string;
  contextId: string;
  workspaceRole: 'ADMIN' | 'USER';
  queryStatus: undefined;
  queryLimit: undefined;
  epoch: number;
}

interface MainListOwner {
  id: number;
  mode: 'replace' | 'append';
  scope: MainListScope;
  cursor: string | null;
  controller: AbortController;
}

interface MainListDataset {
  scopeKey: string;
  items: LiveTemplateDto[];
  nextCursor: string | null;
  consumedCursors: string[];
  hasLoaded: boolean;
}

interface RootOpenOwner {
  id: number;
  generation: number;
  workspaceId: string;
  templateId: string;
  controller: AbortController;
}

interface VersionScope {
  id: number;
  generation: number;
  workspaceId: string;
  templateId: string | null;
  controller: AbortController;
}

interface VersionListOwner {
  id: number;
  mode: 'initial' | 'more';
  scope: VersionScope;
  controller: AbortController;
}

interface VersionDetailOwner {
  id: number;
  scope: VersionScope;
  requestedVersionId: string;
  controller: AbortController;
}

interface CreateRecoveryState {
  active: boolean;
  candidates: LiveTemplateDto[];
  nextCursor: string | null;
  failedCursor: string | null | undefined;
  consumedCursors: string[];
  isLoading: boolean;
  hasLoadedAtLeastOnce: boolean;
  isIncomplete: boolean;
  errorMessage: string;
  statusMessage: string;
}

const EMPTY_CREATE_RECOVERY_STATE: CreateRecoveryState = {
  active: false,
  candidates: [],
  nextCursor: null,
  failedCursor: undefined,
  consumedCursors: [],
  isLoading: false,
  hasLoadedAtLeastOnce: false,
  isIncomplete: false,
  errorMessage: '',
  statusMessage: '',
};

/**
 * Ánh xạ lỗi field từ `ErrorEnvelope` sang mô tả an toàn trên UI theo JSON Pointer.
 * Input
 * Param: error — lỗi `WorkspaceApiError` trả về từ API thật.
 * Output: mảng `FieldErrorItem[]` dùng cho `FieldErrorSummary` và field errors.
 */
function toFieldErrors(error: WorkspaceApiError): FieldErrorItem[] {
  return error.fieldErrors.map(
    /** Giữ nguyên JSON Pointer `path` và mã `code` đã kiểm duyệt, không in payload thô. */
    (item) => {
      const displayPath = item.path === '' ? '/' : item.path;
      return {
        path: item.path,
        code: item.code,
        message: `Lỗi hợp lệ (${item.code}) tại ${displayPath}`,
      };
    },
  );
}

/**
 * Gộp danh sách template theo thứ tự giữ nguyên bản ghi đã có và loại trùng UUID khi nối trang cursor.
 * Input
 * Param: existing — các template đã được chấp nhận trong dataset hiện tại.
 * Param: incoming — trang template mới nhận từ API.
 * Output: mảng `LiveTemplateDto[]` đã khử trùng theo `id` mà không hạ cấp bản ghi cũ.
 */
function mergeUniqueTemplates(
  existing: readonly LiveTemplateDto[],
  incoming: readonly LiveTemplateDto[],
): LiveTemplateDto[] {
  const seenIds = new Set(existing.map(
    /** Thu thập UUID đã có để giữ nguyên thứ tự và chống trùng qua ranh giới phân trang. */
    (item) => item.id,
  ));
  const merged = [...existing];
  for (const item of incoming) {
    if (!seenIds.has(item.id)) {
      seenIds.add(item.id);
      merged.push(item);
    }
  }
  return merged;
}

/**
 * Chuyển đổi workspace Workbench cho FEAT-TN-005 T4 (WB-03 draft editor) và FEAT-TN-006 V4 (publish/diff/clone/recovery),
 * nối trực tiếp các endpoint G1 thật và cô lập hoàn toàn dữ liệu khi đổi `workspaceId`.
 * Input
 * Param: props — workspace đang chọn, vai trò hiện hành và metadata phiên xác thực trong RAM.
 * Output: giao diện quản trị Template WB-03 + V4 có cô lập ngữ cảnh và khôi phục an toàn.
 */
export function TemplatesWorkbench({
  workspaceId,
  workspaceName,
  workspaceRole,
  session,
  onAuthError,
}: TemplatesWorkbenchProps) {
  const currentScopeKey = `${workspaceId}:${session.contextId}:${workspaceRole}`;

  const [view, setView] = useState<'list' | 'editor'>('list');
  const [listDataset, setListDataset] = useState<{
    scopeKey: string;
    items: LiveTemplateDto[];
    nextCursor: string | null;
  }>(() => ({
    scopeKey: currentScopeKey,
    items: [],
    nextCursor: null,
  }));
  const [isLoadingList, setIsLoadingList] = useState<boolean>(true);
  const [isLoadingMoreList, setIsLoadingMoreList] = useState<boolean>(false);
  const [isOpeningTemplate, setIsOpeningTemplate] = useState<boolean>(false);
  const [listError, setListError] = useState<string>('');
  const [listMoreError, setListMoreError] = useState<string>('');
  const [reloadNonce, setReloadNonce] = useState<number>(0);

  const [currentRoot, setCurrentRoot] = useState<LiveTemplateDto | null>(null);
  const [editorForm, setEditorForm] = useState<TemplateDraftForm>(createEmptyTemplateForm);
  const [streamDefaults, setStreamDefaults] = useState<Record<string, StreamDefaultInputState>>({});
  const [baselineKey, setBaselineKey] = useState<string>(
    () => serializeDraftStateKey(createEmptyTemplateForm(), {}),
  );
  const [saveOutcome, setSaveOutcome] = useState<TemplateSaveOutcome | null>(null);
  const [rebaseConflicts, setRebaseConflicts] = useState<DraftRebaseConflict[]>([]);
  const [createRecovery, setCreateRecovery] = useState<CreateRecoveryState>(EMPTY_CREATE_RECOVERY_STATE);
  const [isSubmitting, setIsSubmitting] = useState<boolean>(false);
  const [errorFocusNonce, setErrorFocusNonce] = useState<number>(0);

  const [versions, setVersions] = useState<TemplateVersionDto[]>([]);
  const [versionsNextCursor, setVersionsNextCursor] = useState<string | null>(null);
  const [requestedVersionId, setRequestedVersionId] = useState<string | null>(null);
  const [selectedVersion, setSelectedVersion] = useState<TemplateVersionDto | null>(null);
  const [isLoadingVersionList, setIsLoadingVersionList] = useState<boolean>(false);
  const [isLoadingVersionDetail, setIsLoadingVersionDetail] = useState<boolean>(false);
  const [versionListError, setVersionListError] = useState<string>('');
  const [versionDetailError, setVersionDetailError] = useState<string>('');
  const [publishOutcome, setPublishOutcome] = useState<PublishOutcomeState>(null);

  const headingRef = useRef<HTMLHeadingElement | null>(null);
  const isMountedRef = useRef<boolean>(true);
  const generationRef = useRef<number>(0);
  const abortRef = useRef<AbortController | null>(null);
  const saveOwnerRef = useRef<SaveOwnerToken | null>(null);
  const nextSaveOwnerIdRef = useRef<number>(0);
  const recoveryOwnerRef = useRef<number>(0);
  const recoveryInFlightRef = useRef<AbortController | null>(null);
  const recoveryStateRef = useRef<CreateRecoveryState>(EMPTY_CREATE_RECOVERY_STATE);
  // Owner riêng cho main template list (replace/append) và mở chi tiết template, tách khỏi `abortRef` dùng cho save lock.
  const activeScopeKeyRef = useRef<string>(currentScopeKey);
  activeScopeKeyRef.current = currentScopeKey;
  const mainListEpochRef = useRef<number>(0);
  const nextMainListOwnerIdRef = useRef<number>(0);
  const mainListOwnerRef = useRef<MainListOwner | null>(null);
  const isReplacingListRef = useRef<boolean>(false);
  const mainListDatasetRef = useRef<MainListDataset>({
    scopeKey: currentScopeKey,
    items: [],
    nextCursor: null,
    consumedCursors: [],
    hasLoaded: false,
  });
  const nextRootOpenOwnerIdRef = useRef<number>(0);
  const rootOpenOwnerRef = useRef<RootOpenOwner | null>(null);
  // Scope cục bộ cho danh sách/chi tiết version và recovery/clone theo cặp (generation, templateId, epoch), tách khỏi save lock toàn cục.
  const nextVersionScopeIdRef = useRef<number>(0);
  const versionScopeRef = useRef<VersionScope>({
    id: 0,
    generation: 0,
    workspaceId: '',
    templateId: null,
    controller: new AbortController(),
  });
  const nextVersionListOwnerIdRef = useRef<number>(0);
  const versionListOwnerRef = useRef<VersionListOwner | null>(null);
  const nextVersionDetailOwnerIdRef = useRef<number>(0);
  const versionDetailOwnerRef = useRef<VersionDetailOwner | null>(null);
  const detailIntentSeqRef = useRef<number>(0);
  const rootActionAbortRef = useRef<AbortController | null>(null);
  const conflictServerRootRef = useRef<LiveTemplateDto | null>(null);
  const ctx = useMemo(
    /** Gói cặp `workspaceId` và `session` hiện hành để truyền cho API client. */
    () => ({ workspaceId, session }),
    [workspaceId, session],
  );
  const isLegacyNumericEnumDraft = useMemo(
    /** Khóa sửa schema/capability trên draft có ENUM số lịch sử để không mất hoặc ép kiểu dữ liệu. */
    () => Boolean(currentRoot && currentRoot.status === 'DRAFT' && hasLegacyNumericEnum(currentRoot)),
    [currentRoot],
  );
  const isDirty = useMemo(
    /** Xác định form editor đang có chỉnh sửa cục bộ chưa lưu so với mốc đã tải. */
    () => view === 'editor' && serializeDraftStateKey(editorForm, streamDefaults) !== baselineKey,
    [view, editorForm, streamDefaults, baselineKey],
  );
  const editorPendingCandidates = useMemo(
    /** Chuyển danh sách ứng viên khôi phục `LiveTemplateDto[]` sang `EditorTemplateDto[]` tại ranh giới truyền props cho `TemplateEditor`. */
    () => createRecovery.candidates.map(liveTemplateToEditorDto),
    [createRecovery.candidates],
  );

  /**
   * Đồng bộ ref và state cho trạng thái khôi phục create UNKNOWN để khóa thao tác lặp ngay trước lần re-render kế tiếp.
   * Input
   * Param: updater — hàm biến đổi dựa trên snapshot `CreateRecoveryState` mới nhất.
   */
  function updateCreateRecovery(updater: (prev: CreateRecoveryState) => CreateRecoveryState): void {
    const next = updater(recoveryStateRef.current);
    recoveryStateRef.current = next;
    setCreateRecovery(next);
  }

  /** Hủy mọi GET đối chiếu ứng viên đang bay và đưa trạng thái khôi phục create UNKNOWN về sạch. */
  function resetCreateRecovery(): void {
    recoveryOwnerRef.current += 1;
    recoveryInFlightRef.current?.abort();
    recoveryInFlightRef.current = null;
    recoveryStateRef.current = EMPTY_CREATE_RECOVERY_STATE;
    setCreateRecovery(EMPTY_CREATE_RECOVERY_STATE);
  }

  /**
   * Kiểm tra `VersionScope` có còn khớp workspace, generation và root template đang mở hay không.
   * Input
   * Param: scope — scope phiên bản đã tạo khi mở/reload/clone template root.
   * Output: true khi scope còn hiệu lực và chưa bị hủy.
   */
  function isActiveVersionScope(scope: VersionScope): boolean {
    return (
      versionScopeRef.current === scope
      && generationRef.current === scope.generation
      && scope.workspaceId === workspaceId
      && !scope.controller.signal.aborted
    );
  }

  /**
   * Hủy mọi request version list/detail/recovery đang bay và mở một `VersionScope` sạch cho `templateId` mới (hoặc `null` khi thoát editor).
   * Input
   * Param: templateId — UUID root template đang mở, hoặc `null` khi quay về danh sách / tạo nháp mới.
   * Output: `VersionScope` mới gắn với epoch hiện hành.
   */
  function resetVersionScope(templateId: string | null): VersionScope {
    versionListOwnerRef.current?.controller.abort();
    versionListOwnerRef.current = null;
    versionDetailOwnerRef.current?.controller.abort();
    versionDetailOwnerRef.current = null;
    versionScopeRef.current.controller.abort();

    nextVersionScopeIdRef.current += 1;
    const nextScope: VersionScope = {
      id: nextVersionScopeIdRef.current,
      generation: generationRef.current,
      workspaceId,
      templateId,
      controller: new AbortController(),
    };
    versionScopeRef.current = nextScope;

    setVersions([]);
    setVersionsNextCursor(null);
    setRequestedVersionId(null);
    setSelectedVersion(null);
    setIsLoadingVersionList(false);
    setIsLoadingVersionDetail(false);
    setVersionListError('');
    setVersionDetailError('');
    return nextScope;
  }

  /**
   * Xác thực danh tính `workspaceId` / `templateId` trước khi ghi snapshot `TemplateVersion` đã xác nhận vào UI,
   * đảm bảo mọi đường cập nhật (detail read hoặc publish recovery) dùng chung một ranh giới an toàn.
   * Input
   * Param: scope — scope root template đang hiệu lực.
   * Param: detail — snapshot `TemplateVersionDto` đã parse từ API.
   * Output: true nếu snapshot hợp lệ và đã được áp dụng vào state.
   */
  function commitVerifiedVersionDetail(scope: VersionScope, detail: TemplateVersionDto): boolean {
    if (
      !isActiveVersionScope(scope)
      || !scope.templateId
      || detail.workspaceId !== scope.workspaceId
      || detail.templateId !== scope.templateId
    ) {
      return false;
    }
    setRequestedVersionId(detail.id);
    setSelectedVersion(detail);
    setVersionDetailError('');
    setIsLoadingVersionDetail(false);
    return true;
  }

  /** Kiểm tra lỗi xác thực hoặc context mismatch để trả quyền điều phối lại cho `AuthCoordinator`. */
  function forwardAuthBoundary(error: unknown): boolean {
    if (error instanceof WorkspaceApiError && [401, 409].includes(error.status)
      && ['SESSION_EXPIRED', 'SESSION_REVOKED', 'AUTH_CONTEXT_MISMATCH', 'CSRF_INVALID'].includes(error.code)) {
      onAuthError(error.code);
      return true;
    }
    return false;
  }

  /** Theo dõi trạng thái mount để tránh cập nhật state sau unmount trong callback bất đồng bộ. */
  useEffect(() => {
    isMountedRef.current = true;
    return () => {
      isMountedRef.current = false;
    };
  }, []);

  /**
   * Kiểm tra `MainListOwner` vẫn là chủ sở hữu hợp lệ của danh sách template chính theo generation, epoch, scope và signal.
   * Input
   * Param: owner — token sở hữu request `replace` hoặc `append`.
   * Output: true khi owner còn hiệu lực và chưa bị supersede hoặc abort.
   */
  function isCurrentMainListOwner(owner: MainListOwner): boolean {
    const ownerScopeKey = `${owner.scope.workspaceId}:${owner.scope.contextId}:${owner.scope.workspaceRole}`;
    return (
      isMountedRef.current
      && mainListOwnerRef.current === owner
      && generationRef.current === owner.scope.generation
      && mainListEpochRef.current === owner.scope.epoch
      && activeScopeKeyRef.current === ownerScopeKey
      && !owner.controller.signal.aborted
    );
  }

  /**
   * Kiểm tra `RootOpenOwner` có còn khớp generation, workspace và signal trước khi áp dụng chi tiết root hoặc báo lỗi.
   * Input
   * Param: owner — token sở hữu thao tác mở chi tiết một template từ danh sách chính.
   * Output: true khi thao tác mở chưa bị hủy bởi refresh, đổi workspace hoặc lượt mở mới hơn.
   */
  function isCurrentRootOpenOwner(owner: RootOpenOwner): boolean {
    return (
      isMountedRef.current
      && rootOpenOwnerRef.current === owner
      && generationRef.current === owner.generation
      && activeScopeKeyRef.current.startsWith(`${owner.workspaceId}:`)
      && !owner.controller.signal.aborted
    );
  }

  /**
   * Hủy đồng bộ mọi request `replace`/`append` đang bay trên main list (không xóa rows đang giữ nếu chỉ chuyển sang tạo/mở template).
   */
  function retireMainListOwnerOnly(): void {
    mainListEpochRef.current += 1;
    mainListOwnerRef.current?.controller.abort();
    mainListOwnerRef.current = null;
    isReplacingListRef.current = false;
    setIsLoadingList(false);
    setIsLoadingMoreList(false);
  }

  /**
   * Hủy đồng bộ owner của main list/open và đặt lại dataset rỗng trước khi kích hoạt refresh hoặc đổi scope.
   * Input
   * Param: loadingReplace — true khi chuẩn bị bắt đầu lượt nạp trang đầu mới (hiển thị skeleton).
   */
  function resetMainListDataset(loadingReplace: boolean): void {
    mainListEpochRef.current += 1;
    mainListOwnerRef.current?.controller.abort();
    mainListOwnerRef.current = null;
    rootOpenOwnerRef.current?.controller.abort();
    rootOpenOwnerRef.current = null;
    mainListDatasetRef.current = {
      scopeKey: currentScopeKey,
      items: [],
      nextCursor: null,
      consumedCursors: [],
      hasLoaded: false,
    };
    setListDataset({
      scopeKey: currentScopeKey,
      items: [],
      nextCursor: null,
    });
    setIsOpeningTemplate(false);
    setIsLoadingList(loadingReplace);
    setIsLoadingMoreList(false);
    setListError('');
    setListMoreError('');
  }

  /**
   * Thực thi nạp trang đầu (`replace`) cho main template list dưới `mainListOwnerRef` riêng biệt.
   * Mọi kết quả đến trễ khi epoch/scope/owner đã đổi đều bị chặn ở `success`, `catch` và `finally`.
   */
  async function loadMainTemplateListReplace(): Promise<void> {
    if (workspaceRole !== 'ADMIN' || !isMountedRef.current) return;

    mainListEpochRef.current += 1;
    mainListOwnerRef.current?.controller.abort();
    nextMainListOwnerIdRef.current += 1;
    const controller = new AbortController();
    const scope: MainListScope = {
      generation: generationRef.current,
      workspaceId,
      contextId: session.contextId,
      workspaceRole,
      queryStatus: undefined,
      queryLimit: undefined,
      epoch: mainListEpochRef.current,
    };
    const owner: MainListOwner = {
      id: nextMainListOwnerIdRef.current,
      mode: 'replace',
      scope,
      cursor: null,
      controller,
    };
    mainListOwnerRef.current = owner;
    isReplacingListRef.current = true;
    mainListDatasetRef.current = {
      scopeKey: currentScopeKey,
      items: [],
      nextCursor: null,
      consumedCursors: [],
      hasLoaded: false,
    };
    setListDataset({
      scopeKey: currentScopeKey,
      items: [],
      nextCursor: null,
    });
    setIsLoadingList(true);
    setIsLoadingMoreList(false);
    setListError('');
    setListMoreError('');

    try {
      const page = await listTemplatesApi(ctx, { signal: controller.signal });
      if (!isCurrentMainListOwner(owner)) return;
      const hasWorkspaceMismatch = page.items.some(
        /** Từ chối fail-closed nếu danh sách chính nhận bản ghi thuộc workspace khác. */
        (item) => item.workspaceId !== owner.scope.workspaceId,
      );
      if (hasWorkspaceMismatch) {
        throw new WorkspaceApiError('PROTOCOL_ERROR', 200);
      }
      const dedupedItems = mergeUniqueTemplates([], page.items);
      mainListDatasetRef.current = {
        scopeKey: currentScopeKey,
        items: dedupedItems,
        nextCursor: page.nextCursor,
        consumedCursors: [],
        hasLoaded: true,
      };
      setListDataset({
        scopeKey: currentScopeKey,
        items: dedupedItems,
        nextCursor: page.nextCursor,
      });
      setListError('');
      setListMoreError('');
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') return;
      if (!isCurrentMainListOwner(owner)) return;
      if (forwardAuthBoundary(error)) return;
      setListError(
        error instanceof WorkspaceApiError
          ? `Không thể tải danh sách template (${error.code}).`
          : 'Không thể kết nối API template.',
      );
    } finally {
      if (mainListOwnerRef.current === owner) {
        mainListOwnerRef.current = null;
        isReplacingListRef.current = false;
        if (
          isMountedRef.current
          && generationRef.current === owner.scope.generation
          && mainListEpochRef.current === owner.scope.epoch
          && !owner.controller.signal.aborted
        ) {
          setIsLoadingList(false);
        }
      }
    }
  }

  /** Hủy mọi yêu cầu đang chờ và xóa toàn bộ dữ liệu workspace cũ ngay khi `workspaceId` hoặc ngữ cảnh thay đổi. */
  useEffect(() => {
    generationRef.current += 1;
    abortRef.current?.abort();
    abortRef.current = null;
    saveOwnerRef.current?.controller.abort();
    saveOwnerRef.current = null;
    rootActionAbortRef.current?.abort();
    rootActionAbortRef.current = null;
    conflictServerRootRef.current = null;
    setIsSubmitting(false);
    resetCreateRecovery();
    resetVersionScope(null);

    setView('list');
    setCurrentRoot(null);
    const empty = createEmptyTemplateForm();
    setEditorForm(empty);
    setStreamDefaults({});
    setBaselineKey(serializeDraftStateKey(empty, {}));
    setRebaseConflicts([]);
    setSaveOutcome(null);
    setPublishOutcome(null);

    if (workspaceRole !== 'ADMIN') {
      isReplacingListRef.current = false;
      resetMainListDataset(false);
      setListError('Tài khoản vai trò USER không có quyền quản trị template (WB-03).');
      return () => {
        mainListEpochRef.current += 1;
        mainListOwnerRef.current?.controller.abort();
        mainListOwnerRef.current = null;
        isReplacingListRef.current = false;
        rootOpenOwnerRef.current?.controller.abort();
        rootOpenOwnerRef.current = null;
      };
    }

    resetMainListDataset(true);
    void loadMainTemplateListReplace();
    return () => {
      mainListEpochRef.current += 1;
      mainListOwnerRef.current?.controller.abort();
      mainListOwnerRef.current = null;
      isReplacingListRef.current = false;
      rootOpenOwnerRef.current?.controller.abort();
      rootOpenOwnerRef.current = null;
      abortRef.current?.abort();
      saveOwnerRef.current?.controller.abort();
      saveOwnerRef.current = null;
      rootActionAbortRef.current?.abort();
      rootActionAbortRef.current = null;
      recoveryInFlightRef.current?.abort();
      versionListOwnerRef.current?.controller.abort();
      versionListOwnerRef.current = null;
      versionDetailOwnerRef.current?.controller.abort();
      versionDetailOwnerRef.current = null;
      versionScopeRef.current.controller.abort();
    };
  }, [ctx, workspaceRole, reloadNonce]);

  /**
   * Kiểm tra owner danh sách version có còn là chủ sở hữu hợp lệ trong scope hiện tại hay không.
   * Input
   * Param: listOwner — token sở hữu request list/pagination.
   * Output: true nếu listOwner vẫn là chủ sở hữu mới nhất và chưa bị abort.
   */
  function isCurrentVersionListOwner(listOwner: VersionListOwner): boolean {
    return (
      versionListOwnerRef.current === listOwner
      && isActiveVersionScope(listOwner.scope)
      && !listOwner.controller.signal.aborted
    );
  }

  /**
   * Đọc chính xác chi tiết một `TemplateVersion` theo UUID dưới cơ chế latest-intent single-owner:
   * hủy request chi tiết cũ, chỉ áp dụng khi response khớp đúng `(workspaceId, templateId, requestedVersionId)` và không cho stale finally tắt spinner mới.
   * Input
   * Param: scope — scope root template đang hiệu lực.
   * Param: templateId — UUID family template đích.
   * Param: versionId — UUID snapshot bất biến cần đọc.
   */
  async function loadVersionDetail(
    scope: VersionScope,
    templateId: string,
    versionId: string,
  ): Promise<void> {
    if (!isActiveVersionScope(scope) || scope.templateId !== templateId) return;

    detailIntentSeqRef.current += 1;
    versionDetailOwnerRef.current?.controller.abort();
    nextVersionDetailOwnerIdRef.current += 1;
    const controller = new AbortController();
    const owner: VersionDetailOwner = {
      id: nextVersionDetailOwnerIdRef.current,
      scope,
      requestedVersionId: versionId,
      controller,
    };
    versionDetailOwnerRef.current = owner;

    // Cập nhật ngay requestedVersionId và xóa snapshot cũ đang hiển thị để tránh lệch selection với diff/clone.
    setRequestedVersionId(versionId);
    setSelectedVersion(null);
    setVersionDetailError('');
    setIsLoadingVersionDetail(true);

    /** Xác nhận callback sau await vẫn thuộc đúng latest detail intent và scope root hiện tại. */
    function isCurrentDetailOwner(): boolean {
      return (
        versionDetailOwnerRef.current === owner
        && isActiveVersionScope(owner.scope)
        && owner.scope.templateId === templateId
        && !owner.controller.signal.aborted
      );
    }

    try {
      const detail = await getTemplateVersionApi(ctx, templateId, versionId, controller.signal);
      if (!isCurrentDetailOwner()) return;
      if (
        detail.workspaceId !== owner.scope.workspaceId
        || detail.templateId !== templateId
        || detail.id !== owner.requestedVersionId
      ) {
        throw new WorkspaceApiError('PROTOCOL_ERROR', 200);
      }
      commitVerifiedVersionDetail(owner.scope, detail);
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') return;
      if (!isCurrentDetailOwner()) return;
      if (forwardAuthBoundary(error)) return;
      setSelectedVersion(null);
      setVersionDetailError(
        error instanceof WorkspaceApiError && error.code === 'PROTOCOL_ERROR'
          ? 'Phản hồi chi tiết phiên bản không khớp đúng template hoặc phiên bản đã chọn.'
          : 'Không thể tải chi tiết phiên bản đã công bố.',
      );
    } finally {
      if (versionDetailOwnerRef.current === owner) {
        versionDetailOwnerRef.current = null;
        if (isActiveVersionScope(owner.scope) && !owner.controller.signal.aborted) {
          setIsLoadingVersionDetail(false);
        }
      }
    }
  }

  /**
   * Nạp danh sách phiên bản bất biến cho template root đang mở và tự nạp chi tiết bản mặc định
   * khi chưa có lựa chọn thủ công mới phát sinh trong lúc tải danh sách.
   * Input
   * Param: scope — scope root template vừa kích hoạt.
   * Param: templateId — UUID root template.
   * Param: preferredVersionId — UUID `latestPublishedVersionId` ưu tiên chọn mặc định nếu có.
   */
  async function loadVersionsForTemplate(
    scope: VersionScope,
    templateId: string,
    preferredVersionId?: string | null,
  ): Promise<void> {
    if (!isActiveVersionScope(scope) || scope.templateId !== templateId) return;

    versionListOwnerRef.current?.controller.abort();
    nextVersionListOwnerIdRef.current += 1;
    const controller = new AbortController();
    const listOwner: VersionListOwner = {
      id: nextVersionListOwnerIdRef.current,
      mode: 'initial',
      scope,
      controller,
    };
    versionListOwnerRef.current = listOwner;
    const initialDetailIntentSeq = detailIntentSeqRef.current;

    setIsLoadingVersionList(true);
    setVersionListError('');
    try {
      const page = await listTemplateVersionsApi(ctx, templateId, { signal: controller.signal });
      if (!isCurrentVersionListOwner(listOwner)) return;
      const hasIdentityMismatch = page.items.some(
        /** Từ chối fail-closed nếu danh sách phiên bản có phần tử thuộc workspace hoặc family khác. */
        (item) => item.workspaceId !== listOwner.scope.workspaceId || item.templateId !== templateId,
      );
      if (hasIdentityMismatch) {
        throw new WorkspaceApiError('PROTOCOL_ERROR', 200);
      }
      setVersions(page.items);
      setVersionsNextCursor(page.nextCursor);
      setVersionListError('');

      if (detailIntentSeqRef.current !== initialDetailIntentSeq) {
        return;
      }
      const pickId = preferredVersionId ?? page.items[0]?.id ?? null;
      if (pickId) {
        void loadVersionDetail(listOwner.scope, templateId, pickId);
      } else {
        setRequestedVersionId(null);
        setSelectedVersion(null);
        setVersionDetailError('');
      }
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') return;
      if (!isCurrentVersionListOwner(listOwner)) return;
      if (forwardAuthBoundary(error)) return;
      setVersionListError(
        error instanceof WorkspaceApiError && error.code === 'PROTOCOL_ERROR'
          ? 'Danh sách phiên bản trả về không khớp workspace hoặc template hiện tại.'
          : 'Không thể tải danh sách phiên bản đã công bố.',
      );
    } finally {
      if (versionListOwnerRef.current === listOwner) {
        versionListOwnerRef.current = null;
        if (isActiveVersionScope(listOwner.scope) && !listOwner.controller.signal.aborted) {
          setIsLoadingVersionList(false);
        }
      }
    }
  }

  /**
   * Đồng bộ snapshot `LiveTemplateDto` đã xác nhận từ máy chủ vào toàn bộ state editor và tải lại danh sách phiên bản.
   * Input
   * Param: dto — bản ghi template mới nhất từ API.
   * Param: nextSaveOutcome — thông báo lưu cần giữ lại trên banner hoặc `null` để xóa.
   */
  function commitLiveRootToEditor(dto: LiveTemplateDto, nextSaveOutcome: TemplateSaveOutcome | null): void {
    resetCreateRecovery();
    conflictServerRootRef.current = null;
    const nextScope = resetVersionScope(dto.id);
    const nextForm = liveDtoToForm(dto);
    const nextDefaults = extractStreamDefaults(dto);
    setCurrentRoot(dto);
    setEditorForm(nextForm);
    setStreamDefaults(nextDefaults);
    setBaselineKey(serializeDraftStateKey(nextForm, nextDefaults));
    setRebaseConflicts([]);
    setSaveOutcome(nextSaveOutcome);
    setView('editor');
    void loadVersionsForTemplate(nextScope, dto.id, dto.latestPublishedVersionId);
  }

  /** Đưa bản ghi `LiveTemplateDto` vào state editor và làm mới scope phiên bản kèm snapshot mặc định. */
  function applyLiveRootToEditor(dto: LiveTemplateDto): void {
    commitLiveRootToEditor(dto, null);
  }

  /** Mở trình soạn thảo bản nháp mới khi actor là ADMIN và không có lưu/mở root đang bay. */
  function handleCreateNew(): void {
    if (
      workspaceRole !== 'ADMIN'
      || saveOwnerRef.current !== null
      || isSubmitting
      || rootOpenOwnerRef.current !== null
    ) {
      return;
    }
    retireMainListOwnerOnly();
    resetCreateRecovery();
    resetVersionScope(null);
    conflictServerRootRef.current = null;
    const empty = createEmptyTemplateForm();
    setCurrentRoot(null);
    setEditorForm(empty);
    setStreamDefaults({});
    setBaselineKey(serializeDraftStateKey(empty, {}));
    setRebaseConflicts([]);
    setSaveOutcome(null);
    setPublishOutcome(null);
    setView('editor');
  }

  /**
   * Làm mới danh sách template chính từ trang đầu: hủy đồng bộ owner `append`/`open` và cursor cũ trước khi tăng `reloadNonce`,
   * ngăn click `Tải thêm` trong cùng tick hoặc response cũ xen vào dataset mới.
   */
  function handleRefreshMainList(): void {
    if (
      workspaceRole !== 'ADMIN'
      || isReplacingListRef.current
      || saveOwnerRef.current !== null
      || isSubmitting
    ) {
      return;
    }
    isReplacingListRef.current = true;
    resetMainListDataset(true);
    setReloadNonce((n) => n + 1);
  }

  /**
   * Tải thêm một trang của danh sách template chính theo `nextCursor` đã cam kết dưới khóa single-flight `mainListOwnerRef`.
   * Giữ nguyên rows đã tải khi đang tải hoặc khi lỗi phân trang; phát hiện con trỏ lặp và sai workspace để fail closed.
   */
  async function handleLoadMoreTemplates(): Promise<void> {
    if (
      workspaceRole !== 'ADMIN'
      || view !== 'list'
      || mainListOwnerRef.current !== null
      || isReplacingListRef.current
      || rootOpenOwnerRef.current !== null
      || saveOwnerRef.current !== null
      || isSubmitting
    ) {
      return;
    }
    const dataset = mainListDatasetRef.current;
    if (!dataset.hasLoaded || dataset.scopeKey !== currentScopeKey || !dataset.nextCursor) {
      return;
    }
    const cursorToFetch = dataset.nextCursor;
    if (dataset.consumedCursors.includes(cursorToFetch)) {
      mainListDatasetRef.current = { ...dataset, nextCursor: null };
      setListDataset((prev) => (prev.scopeKey === currentScopeKey ? { ...prev, nextCursor: null } : prev));
      setListMoreError('Danh sách phân trang trả về con trỏ lặp; đã dừng tải thêm để tránh vòng lặp.');
      return;
    }

    nextMainListOwnerIdRef.current += 1;
    const controller = new AbortController();
    const scope: MainListScope = {
      generation: generationRef.current,
      workspaceId,
      contextId: session.contextId,
      workspaceRole,
      queryStatus: undefined,
      queryLimit: undefined,
      epoch: mainListEpochRef.current,
    };
    const owner: MainListOwner = {
      id: nextMainListOwnerIdRef.current,
      mode: 'append',
      scope,
      cursor: cursorToFetch,
      controller,
    };
    // Khóa đồng bộ trước await để chặn hai click/Enter cùng tick gửi hai GET trùng cursor.
    mainListOwnerRef.current = owner;
    setIsLoadingMoreList(true);
    setListMoreError('');

    try {
      const page = await listTemplatesApi(ctx, { cursor: cursorToFetch, signal: controller.signal });
      if (!isCurrentMainListOwner(owner)) return;
      const hasWorkspaceMismatch = page.items.some(
        /** Từ chối fail-closed nếu trang tiếp theo chứa template thuộc workspace khác. */
        (item) => item.workspaceId !== owner.scope.workspaceId,
      );
      if (hasWorkspaceMismatch) {
        throw new WorkspaceApiError('PROTOCOL_ERROR', 200);
      }

      const latestDataset = mainListDatasetRef.current;
      const nextConsumed = latestDataset.consumedCursors.includes(cursorToFetch)
        ? latestDataset.consumedCursors
        : [...latestDataset.consumedCursors, cursorToFetch];
      const mergedItems = mergeUniqueTemplates(latestDataset.items, page.items);
      const hasCycle =
        page.nextCursor !== null
        && (page.nextCursor === cursorToFetch || nextConsumed.includes(page.nextCursor));
      const nextCursorValue = hasCycle ? null : page.nextCursor;

      mainListDatasetRef.current = {
        scopeKey: latestDataset.scopeKey,
        items: mergedItems,
        nextCursor: nextCursorValue,
        consumedCursors: nextConsumed,
        hasLoaded: true,
      };
      setListDataset({
        scopeKey: latestDataset.scopeKey,
        items: mergedItems,
        nextCursor: nextCursorValue,
      });
      setListMoreError(
        hasCycle ? 'Danh sách phân trang trả về con trỏ lặp; đã dừng tải thêm để tránh vòng lặp.' : '',
      );
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') return;
      if (!isCurrentMainListOwner(owner)) return;
      if (forwardAuthBoundary(error)) return;
      setListMoreError(
        error instanceof WorkspaceApiError
          ? `Không thể tải thêm template (${error.code}). Bạn có thể thử tải lại trang này.`
          : 'Không thể tải thêm template. Bạn có thể thử lại.',
      );
    } finally {
      if (mainListOwnerRef.current === owner) {
        mainListOwnerRef.current = null;
        if (
          isMountedRef.current
          && generationRef.current === owner.scope.generation
          && mainListEpochRef.current === owner.scope.epoch
          && !owner.controller.signal.aborted
        ) {
          setIsLoadingMoreList(false);
        }
      }
    }
  }

  /** Mở chi tiết template theo ID từ danh sách scope hiện hành dưới owner mở root riêng biệt. */
  async function handleOpenTemplate(event: MouseEvent<HTMLButtonElement>): Promise<void> {
    if (workspaceRole !== 'ADMIN' || saveOwnerRef.current !== null || isSubmitting) return;
    const templateId = event.currentTarget.dataset.templateId;
    if (!templateId) return;

    retireMainListOwnerOnly();
    resetCreateRecovery();
    rootOpenOwnerRef.current?.controller.abort();
    nextRootOpenOwnerIdRef.current += 1;
    const controller = new AbortController();
    const openOwner: RootOpenOwner = {
      id: nextRootOpenOwnerIdRef.current,
      generation: generationRef.current,
      workspaceId,
      templateId,
      controller,
    };
    rootOpenOwnerRef.current = openOwner;
    setListError('');
    setListMoreError('');
    setIsOpeningTemplate(true);

    try {
      const detail = await getTemplateApi(ctx, templateId, controller.signal);
      if (!isCurrentRootOpenOwner(openOwner)) return;
      if (detail.workspaceId !== openOwner.workspaceId || detail.id !== openOwner.templateId) {
        throw new WorkspaceApiError('PROTOCOL_ERROR', 200);
      }
      setPublishOutcome(null);
      applyLiveRootToEditor(detail);
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') return;
      if (!isCurrentRootOpenOwner(openOwner)) return;
      if (!forwardAuthBoundary(error)) {
        setListError(
          error instanceof WorkspaceApiError
            ? `Không thể mở chi tiết template (${error.code}).`
            : 'Không thể kết nối API template.',
        );
      }
    } finally {
      if (rootOpenOwnerRef.current === openOwner) {
        rootOpenOwnerRef.current = null;
        if (
          isMountedRef.current
          && generationRef.current === openOwner.generation
          && !openOwner.controller.signal.aborted
        ) {
          setIsOpeningTemplate(false);
        }
      }
    }
  }

  /**
   * Tải một trang danh sách bản nháp `DRAFT` thuộc scope workspace hiện hành để phục vụ đối chiếu sau tạo mới UNKNOWN.
   * Chỉ chạy một request GET tại một thời điểm, chống vòng lặp cursor, giữ trang đã tải khi lỗi và không bao giờ tự gửi lại POST.
   * Input
   * Param: fetchMode — `'initial'` cho trang đầu sau UNKNOWN, `'more'` cho trang kế tiếp theo cursor, hoặc `'retry'` cho cursor vừa lỗi.
   */
  async function loadCreateRecoveryPage(fetchMode: 'initial' | 'more' | 'retry'): Promise<void> {
    if (recoveryInFlightRef.current !== null || workspaceRole !== 'ADMIN') return;
    const current = recoveryStateRef.current;
    let cursorToFetch: string | null = null;
    if (fetchMode === 'more') {
      if (!current.nextCursor || current.isIncomplete) return;
      cursorToFetch = current.nextCursor;
    } else if (fetchMode === 'retry') {
      if (current.failedCursor === undefined || current.isIncomplete) return;
      cursorToFetch = current.failedCursor;
    }

    if (cursorToFetch !== null && current.consumedCursors.includes(cursorToFetch)) {
      updateCreateRecovery((prev) => ({
        ...prev,
        nextCursor: null,
        failedCursor: undefined,
        isLoading: false,
        isIncomplete: true,
        errorMessage: 'Danh sách phân trang trả về con trỏ lặp; đã dừng tải thêm để tránh vòng lặp. Kết quả kiểm tra có thể chưa đầy đủ.',
        statusMessage: '',
      }));
      return;
    }

    const ownerId = recoveryOwnerRef.current;
    const generation = generationRef.current;
    const ownerWorkspaceId = workspaceId;
    const controller = new AbortController();
    recoveryInFlightRef.current = controller;

    updateCreateRecovery((prev) => ({
      ...prev,
      active: true,
      isLoading: true,
      errorMessage: '',
      statusMessage: '',
    }));

    try {
      const listPage = await listTemplatesApi(ctx, {
        status: 'DRAFT',
        ...(cursorToFetch !== null ? { cursor: cursorToFetch } : {}),
        signal: controller.signal,
      });
      if (
        recoveryOwnerRef.current !== ownerId
        || generationRef.current !== generation
        || controller.signal.aborted
      ) {
        return;
      }

      updateCreateRecovery((prev) => {
        const nextConsumed =
          cursorToFetch !== null && !prev.consumedCursors.includes(cursorToFetch)
            ? [...prev.consumedCursors, cursorToFetch]
            : prev.consumedCursors;
        const seenIds = new Set(prev.candidates.map(
          /** Thu thập UUID đã có để chống trùng bản ghi qua ranh giới phân trang. */
          (item) => item.id,
        ));
        const appended: LiveTemplateDto[] = [];
        for (const item of listPage.items) {
          if (item.status === 'DRAFT' && item.workspaceId === ownerWorkspaceId && !seenIds.has(item.id)) {
            seenIds.add(item.id);
            appended.push(item);
          }
        }
        const merged = [...prev.candidates, ...appended];
        const returnedCursor = listPage.nextCursor;
        const hasCycle =
          returnedCursor !== null
          && (returnedCursor === cursorToFetch || nextConsumed.includes(returnedCursor));
        const nextCursorValue = hasCycle ? null : returnedCursor;

        let nextStatus = '';
        if (fetchMode !== 'initial' && !hasCycle) {
          if (appended.length > 0) {
            nextStatus = `Đã tải thêm ${appended.length} bản nháp (tổng ${merged.length} ứng viên đã tải).`;
          } else if (nextCursorValue === null) {
            nextStatus = 'Đã tải hết các trang bản nháp hiện có; nếu chưa thấy bản nháp vừa gửi, kết quả tạo vẫn chưa xác định.';
          } else {
            nextStatus = `Không có thêm bản nháp mới ở trang vừa tải (tổng ${merged.length} ứng viên đã tải).`;
          }
        }

        return {
          active: true,
          candidates: merged,
          nextCursor: nextCursorValue,
          failedCursor: undefined,
          consumedCursors: nextConsumed,
          isLoading: false,
          hasLoadedAtLeastOnce: true,
          isIncomplete: hasCycle,
          errorMessage: hasCycle
            ? 'Danh sách phân trang trả về con trỏ lặp; đã dừng tải thêm để tránh vòng lặp. Kết quả kiểm tra có thể chưa đầy đủ.'
            : '',
          statusMessage: nextStatus,
        };
      });
    } catch (listError) {
      if (listError instanceof DOMException && listError.name === 'AbortError') return;
      if (
        recoveryOwnerRef.current !== ownerId
        || generationRef.current !== generation
        || controller.signal.aborted
      ) {
        return;
      }
      if (forwardAuthBoundary(listError)) return;
      updateCreateRecovery((prev) => ({
        ...prev,
        active: true,
        isLoading: false,
        failedCursor: cursorToFetch,
        errorMessage: 'Không thể tải thêm bản nháp để đối chiếu. Bạn có thể thử tải lại danh sách (chỉ GET, không gửi lại POST).',
        statusMessage: '',
      }));
    } finally {
      if (recoveryInFlightRef.current === controller) {
        recoveryInFlightRef.current = null;
      }
      if (
        recoveryOwnerRef.current === ownerId
        && generationRef.current === generation
        && !controller.signal.aborted
        && recoveryStateRef.current.isLoading
      ) {
        updateCreateRecovery((prev) => ({ ...prev, isLoading: false }));
      }
    }
  }

  /**
   * Thực thi lưu POST/PATCH bản nháp dưới khóa sở hữu đơn luồng đồng bộ (`saveOwnerRef`),
   * đảm bảo không cho mutate form hoặc gửi request song song trong lúc chờ server ACK.
   * Input
   * Param: intent — `'save'` cho lưu thông thường hoặc `'explicit_create_after_unknown'` khi người dùng bấm CTA tạo mới rõ ràng.
   */
  async function executeDraftSave(intent: 'save' | 'explicit_create_after_unknown'): Promise<void> {
    if (saveOwnerRef.current !== null || isSubmitting) return;
    if (
      intent === 'save'
      && !editorForm.id
      && saveOutcome
      && !saveOutcome.ok
      && saveOutcome.kind === 'unknown_outcome'
    ) {
      // Chặn mọi submit thường (kể cả phím Enter) khi tạo mới đang ở trạng thái UNKNOWN chưa đối chiếu.
      return;
    }

    if (isLegacyNumericEnumDraft && currentRoot) {
      const baselineForm = liveDtoToForm(currentRoot);
      const baselineDefaults = extractStreamDefaults(currentRoot);
      const structuralChanged =
        editorForm.model.trim() !== currentRoot.model.trim()
        || serializeStreamsState(editorForm.streams, streamDefaults)
          !== serializeStreamsState(baselineForm.streams, baselineDefaults)
        || serializeCommandsState(editorForm.commands) !== serializeCommandsState(baselineForm.commands);
      if (structuralChanged) {
        // Ngăn tuyệt đối gửi PATCH mang mảng khi draft chứa ENUM số lịch sử.
        setSaveOutcome({
          ok: false,
          kind: 'validation',
          status: 422,
          code: 'LEGACY_NUMERIC_ENUM_READONLY',
          message: 'Bản nháp chứa ENUM số lịch sử chỉ cho phép đổi tên; thay đổi schema/capability bị chặn để tránh mất kiểu dữ liệu.',
          fieldErrors: [],
        });
        return;
      }
    }

    if (!isLegacyNumericEnumDraft || rebaseConflicts.length > 0) {
      // Chặn mọi thao tác gửi POST/PATCH khi còn xung đột hòa giải 412 hoặc capability trỏ kênh thiếu/lệch kiểu.
      const integrityErrors = validateLiveDraftBeforeSubmit(editorForm, rebaseConflicts);
      if (integrityErrors.length > 0) {
        setSaveOutcome({
          ok: false,
          kind: 'validation',
          status: 422,
          code: rebaseConflicts.length > 0 ? 'REBASE_CONFLICT_UNRESOLVED' : 'STREAM_INVALID',
          message:
            rebaseConflicts.length > 0
              ? 'Còn xung đột hòa giải 412 chưa xử lý. Hãy giải quyết hoặc gỡ capability xung đột trước khi lưu.'
              : 'Liên kết capability SET_VALUE hoặc giá trị safeValue chưa hợp lệ. Bản nháp chưa được gửi lên máy chủ.',
          fieldErrors: integrityErrors,
        });
        setErrorFocusNonce((prev) => prev + 1);
        return;
      }
    }

    if (intent === 'explicit_create_after_unknown') {
      resetCreateRecovery();
    }

    nextSaveOwnerIdRef.current += 1;
    const generation = generationRef.current;
    abortRef.current?.abort();
    const controller = new AbortController();
    abortRef.current = controller;
    const owner: SaveOwnerToken = {
      id: nextSaveOwnerIdRef.current,
      generation,
      workspaceId,
      controller,
    };
    saveOwnerRef.current = owner;
    setIsSubmitting(true);
    setPublishOutcome(null);

    /** Xác nhận callback sau await vẫn thuộc đúng thao tác lưu và workspace còn hiệu lực. */
    function isCurrentSaveOwner(): boolean {
      return (
        saveOwnerRef.current === owner
        && generationRef.current === owner.generation
        && !owner.controller.signal.aborted
      );
    }

    try {
      const saved = editorForm.id && editorForm.revision !== null
        ? await patchTemplateDraftApi(
          ctx,
          editorForm.id,
          editorForm.revision,
          currentRoot
            ? buildLiveDraftPatchPayload(currentRoot, editorForm, streamDefaults)
            : editorFormToWirePayload(editorForm, streamDefaults),
          controller.signal,
        )
        : await createTemplateDraftApi(ctx, editorFormToWirePayload(editorForm, streamDefaults), controller.signal);
      if (!isCurrentSaveOwner()) return;
      resetCreateRecovery();
      conflictServerRootRef.current = null;
      if (!currentRoot || currentRoot.id !== saved.id) {
        resetVersionScope(saved.id);
      }
      const syncedForm = liveDtoToForm(saved);
      const syncedDefaults = extractStreamDefaults(saved);
      setCurrentRoot(saved);
      setEditorForm(syncedForm);
      setStreamDefaults(syncedDefaults);
      setBaselineKey(serializeDraftStateKey(syncedForm, syncedDefaults));
      setSaveOutcome({
        ok: true,
        template: liveTemplateToEditorDto(saved),
        unresolvedWireNotes: [],
      });
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') return;
      if (!isCurrentSaveOwner()) return;
      if (forwardAuthBoundary(error)) return;
      if (error instanceof WorkspaceApiError) {
        if (error.status === 422 || error.status === 413) {
          setSaveOutcome({
            ok: false,
            kind: 'validation',
            status: error.status === 413 ? 413 : 422,
            code: error.code,
            message: 'Dữ liệu schema chưa hợp lệ. Hãy kiểm tra các trường được đánh dấu.',
            fieldErrors: toFieldErrors(error),
          });
          setErrorFocusNonce((prev) => prev + 1);
          return;
        }
        if (error.status === 412 && editorForm.id) {
          try {
            const latest = await fetchVerifiedFreshTemplateRoot(
              ctx,
              editorForm.id,
              owner.workspaceId,
              currentRoot?.revision ?? 1,
              controller.signal,
            );
            if (!isCurrentSaveOwner()) return;
            conflictServerRootRef.current = latest;
            setSaveOutcome({
              ok: false,
              kind: 'conflict_412',
              status: 412,
              code: 'VERSION_CONFLICT',
              message:
                latest.status === 'DRAFT'
                  ? `Xung đột phiên bản (412 VERSION_CONFLICT): máy chủ đang ở revision #${latest.revision}.`
                  : `Xung đột phiên bản (412 VERSION_CONFLICT): template trên máy chủ đã chuyển sang trạng thái ${latest.status} (revision #${latest.revision}).`,
              serverTemplate: liveTemplateToEditorDto(latest),
            });
            return;
          } catch (latestError) {
            if (latestError instanceof DOMException && latestError.name === 'AbortError') return;
            if (!isCurrentSaveOwner()) return;
            if (forwardAuthBoundary(latestError)) return;
            // Tiếp tục rơi xuống thông báo lỗi chung nếu không tải được bản mới nhất.
          }
        }
        if (error.status === 409 && error.code === 'IMMUTABLE_SCHEMA' && currentRoot) {
          if (editorForm.id) {
            try {
              const latest = await getTemplateApi(ctx, editorForm.id, controller.signal);
              if (!isCurrentSaveOwner()) return;
              if (latest.status !== 'DRAFT') {
                commitLiveRootToEditor(latest, {
                  ok: false,
                  kind: 'immutable_409',
                  status: 409,
                  code: 'IMMUTABLE_SCHEMA',
                  message: `Phiên bản đã công bố (revision #${latest.revision}) là bất biến (409 IMMUTABLE_SCHEMA). Biểu mẫu đã chuyển sang chế độ chỉ đọc; hãy mở bản nháp mới nếu cần chỉnh sửa.`,
                  serverTemplate: liveTemplateToEditorDto(latest),
                });
                return;
              }
            } catch (latestError) {
              if (latestError instanceof DOMException && latestError.name === 'AbortError') return;
              if (!isCurrentSaveOwner()) return;
              if (forwardAuthBoundary(latestError)) return;
              // Rơi xuống banner 409 kèm nút tải lại nếu không đọc được snapshot mới nhất.
            }
          }
          setSaveOutcome({
            ok: false,
            kind: 'immutable_409',
            status: 409,
            code: 'IMMUTABLE_SCHEMA',
            message: 'Phiên bản đã công bố là bất biến (409 IMMUTABLE_SCHEMA). Hãy mở bản nháp mới từ phiên bản đã công bố.',
            serverTemplate: liveTemplateToEditorDto(currentRoot),
          });
          return;
        }
        if (!editorForm.id && (error.status === 0 || error.status >= 500)) {
          // Không tự POST lại khi response create bị mất; mở recovery state và tải trang đầu DRAFT theo scope workspace.
          resetCreateRecovery();
          updateCreateRecovery((prev) => ({ ...prev, active: true }));
          setSaveOutcome({
            ok: false,
            kind: 'unknown_outcome',
            status: 0,
            code: 'CREATE_OUTCOME_UNKNOWN',
            message: 'Chưa nhận được xác nhận sau khi tạo template. Không tự gửi lại POST; chọn bản nháp phù hợp hoặc chủ động tạo mới.',
          });
          void loadCreateRecoveryPage('initial');
          return;
        }
        if (error.status === 404) {
          setSaveOutcome({
            ok: false,
            kind: 'not_found',
            status: 404,
            code: error.code,
            message: `Không tìm thấy template (${error.code}).`,
          });
        } else if (error.status === 403) {
          setSaveOutcome({
            ok: false,
            kind: 'permission',
            status: 403,
            code: error.code,
            message: `Bạn không có quyền chỉnh sửa template (${error.code}).`,
          });
        } else {
          setSaveOutcome({
            ok: false,
            kind: 'network',
            status: 0,
            code: 'NETWORK_ERROR',
            message: `Không thể lưu bản nháp (${error.code}).`,
          });
        }
      } else {
        setSaveOutcome({
          ok: false,
          kind: 'network',
          status: 0,
          code: 'NETWORK_ERROR',
          message: 'Không thể lưu bản nháp do lỗi ngoài dự kiến.',
        });
      }
    } finally {
      if (saveOwnerRef.current === owner) {
        saveOwnerRef.current = null;
      }
      if (generationRef.current === owner.generation && !owner.controller.signal.aborted) {
        setIsSubmitting(false);
      }
    }
  }

  /** Gửi lưu bản nháp theo thao tác submit/retry thông thường. */
  async function handleSubmitDraft(): Promise<void> {
    await executeDraftSave('save');
  }

  /** Chỉ cho phép tạo mới bản nháp khác sau khi người dùng bấm CTA rõ ràng ở notice UNKNOWN. */
  async function handleCreateNewAfterUnknown(): Promise<void> {
    await executeDraftSave('explicit_create_after_unknown');
  }

  /** Đối soát kết quả công bố bằng `sourceRevision` khi HTTP 200 bị mất (WEB-PUBLISH-005), giữ latest detail intent nếu có chọn mới xen giữa. */
  async function handleRecoverUnknownPublish(submittedRevision: number): Promise<void> {
    if (!currentRoot) return;
    const scope = versionScopeRef.current;
    const templateId = currentRoot.id;
    if (!isActiveVersionScope(scope) || scope.templateId !== templateId) return;
    const startDetailIntentSeq = detailIntentSeqRef.current;
    const hadInFlightDetail = versionDetailOwnerRef.current !== null;
    try {
      const recovery = await recoverPublishBySourceRevisionApi(
        ctx,
        templateId,
        submittedRevision,
        scope.controller.signal,
      );
      if (!isActiveVersionScope(scope) || scope.templateId !== templateId) return;
      if (
        recovery.rootTemplate.workspaceId !== scope.workspaceId
        || recovery.rootTemplate.id !== templateId
      ) {
        throw new WorkspaceApiError('PROTOCOL_ERROR', 200);
      }
      const verifiedMatchedVersion =
        recovery.matchedVersion
        && recovery.matchedVersion.workspaceId === scope.workspaceId
        && recovery.matchedVersion.templateId === templateId
        && recovery.matchedVersion.sourceRevision === submittedRevision
          ? recovery.matchedVersion
          : null;
      const syncedForm = liveDtoToForm(recovery.rootTemplate);
      const syncedDefaults = extractStreamDefaults(recovery.rootTemplate);
      setCurrentRoot(recovery.rootTemplate);
      setEditorForm(syncedForm);
      setStreamDefaults(syncedDefaults);
      setBaselineKey(serializeDraftStateKey(syncedForm, syncedDefaults));
      // Chỉ seed detail khi không có GET detail đang chạy hoặc ý định chọn phiên bản mới xen giữa lúc đối soát.
      if (
        verifiedMatchedVersion
        && !hadInFlightDetail
        && detailIntentSeqRef.current === startDetailIntentSeq
        && versionDetailOwnerRef.current === null
      ) {
        commitVerifiedVersionDetail(scope, verifiedMatchedVersion);
      }
      setPublishOutcome({
        kind: 'unknown_publish',
        submittedRevision,
        matchedVersion: verifiedMatchedVersion,
        rootTemplate: recovery.rootTemplate,
        message: 'Chưa xác nhận phản hồi công bố. Đã đối soát theo sourceRevision trên máy chủ.',
      });
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') return;
      if (!isActiveVersionScope(scope) || scope.templateId !== templateId) return;
      if (forwardAuthBoundary(error)) return;
      setPublishOutcome({
        kind: 'unknown_publish',
        submittedRevision,
        matchedVersion: null,
        rootTemplate: null,
        message: 'Chưa thể đối soát theo sourceRevision. Không tự gửi lại công bố; hãy kiểm tra lại khi mạng ổn định.',
      });
    }
  }

  /** Nạp tươi snapshot gốc từ máy chủ cho template hiện hành, kiểm tra quyền ADMIN, identity và không tụt revision. */
  async function handleReloadRoot(): Promise<void> {
    if (workspaceRole !== 'ADMIN' || !currentRoot || saveOwnerRef.current !== null || isSubmitting) return;
    const scope = versionScopeRef.current;
    const templateId = currentRoot.id;
    if (!isActiveVersionScope(scope) || scope.templateId !== templateId) return;
    const cachedConflict = conflictServerRootRef.current;
    const minKnownRevision = cachedConflict && cachedConflict.id === templateId
      ? Math.max(currentRoot.revision, cachedConflict.revision)
      : currentRoot.revision;

    rootActionAbortRef.current?.abort();
    const controller = new AbortController();
    rootActionAbortRef.current = controller;
    setIsSubmitting(true);
    try {
      const fresh = await fetchVerifiedFreshTemplateRoot(
        ctx,
        templateId,
        scope.workspaceId,
        minKnownRevision,
        controller.signal,
      );
      if (!isActiveVersionScope(scope) || scope.templateId !== templateId || controller.signal.aborted) return;
      setPublishOutcome(null);
      applyLiveRootToEditor(fresh);
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') return;
      if (!isActiveVersionScope(scope) || scope.templateId !== templateId || controller.signal.aborted) return;
      if (forwardAuthBoundary(error)) return;
      // Giữ nguyên bản nháp cục bộ (không ghi thay người dùng) nhưng surface đúng lỗi 403/404 ở banner trên cùng.
      if (error instanceof WorkspaceApiError && error.status === 403) {
        conflictServerRootRef.current = null;
        setPublishOutcome(null);
        setSaveOutcome({
          ok: false,
          kind: 'permission',
          status: 403,
          code: error.code,
          message: `Bạn không có quyền truy cập template (${error.code}).`,
        });
        return;
      }
      if (error instanceof WorkspaceApiError && error.status === 404) {
        conflictServerRootRef.current = null;
        setPublishOutcome(null);
        setSaveOutcome({
          ok: false,
          kind: 'not_found',
          status: 404,
          code: error.code,
          message: `Không tìm thấy template (${error.code}).`,
        });
        return;
      }
      setPublishOutcome({
        kind: 'error',
        message:
          error instanceof WorkspaceApiError && error.code === 'PROTOCOL_ERROR'
            ? 'Phản hồi tải lại template không hợp lệ với workspace hoặc phiên bản hiện tại.'
            : 'Không thể tải lại template từ máy chủ.',
      });
    } finally {
      if (rootActionAbortRef.current === controller) {
        rootActionAbortRef.current = null;
      }
      if (generationRef.current === scope.generation && !controller.signal.aborted) {
        setIsSubmitting(false);
      }
    }
  }

  /** Tải chính xác một snapshot `TemplateVersion` theo UUID khi người dùng chọn trong lịch sử. */
  async function handleSelectVersion(versionId: string): Promise<void> {
    if (!currentRoot || !versionId) return;
    const scope = versionScopeRef.current;
    if (!isActiveVersionScope(scope) || scope.templateId !== currentRoot.id) return;
    await loadVersionDetail(scope, currentRoot.id, versionId);
  }

  /** Tải thêm các phiên bản đã công bố cũ hơn theo cursor mà không làm gián đoạn detail intent hiện tại. */
  async function handleLoadMoreVersions(): Promise<void> {
    if (!currentRoot || !versionsNextCursor || versionListOwnerRef.current !== null || isLoadingVersionList) return;
    const scope = versionScopeRef.current;
    const templateId = currentRoot.id;
    if (!isActiveVersionScope(scope) || scope.templateId !== templateId) return;

    nextVersionListOwnerIdRef.current += 1;
    const controller = new AbortController();
    const listOwner: VersionListOwner = {
      id: nextVersionListOwnerIdRef.current,
      mode: 'more',
      scope,
      controller,
    };
    versionListOwnerRef.current = listOwner;
    setIsLoadingVersionList(true);
    setVersionListError('');
    try {
      const page = await listTemplateVersionsApi(ctx, templateId, {
        cursor: versionsNextCursor,
        signal: controller.signal,
      });
      if (!isCurrentVersionListOwner(listOwner)) return;
      const hasIdentityMismatch = page.items.some(
        /** Chặn fail-closed nếu trang tiếp theo chứa phiên bản thuộc workspace hoặc template family khác. */
        (item) => item.workspaceId !== listOwner.scope.workspaceId || item.templateId !== templateId,
      );
      if (hasIdentityMismatch) {
        throw new WorkspaceApiError('PROTOCOL_ERROR', 200);
      }
      setVersions((prev) => {
        const seenIds = new Set(prev.map(
          /** Thu thập UUID đã có để chống trùng qua ranh giới phân trang phiên bản. */
          (item) => item.id,
        ));
        return [...prev, ...page.items.filter((item) => !seenIds.has(item.id))];
      });
      setVersionsNextCursor(page.nextCursor);
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') return;
      if (!isCurrentVersionListOwner(listOwner)) return;
      if (forwardAuthBoundary(error)) return;
      setVersionListError(
        error instanceof WorkspaceApiError && error.code === 'PROTOCOL_ERROR'
          ? 'Trang phiên bản tiếp theo không khớp workspace hoặc template hiện tại.'
          : 'Không thể tải thêm phiên bản cũ hơn.',
      );
    } finally {
      if (versionListOwnerRef.current === listOwner) {
        versionListOwnerRef.current = null;
        if (isActiveVersionScope(listOwner.scope) && !listOwner.controller.signal.aborted) {
          setIsLoadingVersionList(false);
        }
      }
    }
  }

  /** Mở bản nháp mới từ snapshot đã xác nhận khớp intent hiện tại thông qua `POST /templates/{id}/draft` với `If-Match`. */
  async function handleCloneFromVersion(sourceVersionId: string): Promise<void> {
    if (
      !currentRoot
      || currentRoot.status !== 'PUBLISHED'
      || saveOwnerRef.current !== null
      || isSubmitting
      || isLoadingVersionDetail
      || versionDetailOwnerRef.current !== null
      || requestedVersionId !== sourceVersionId
      || !selectedVersion
      || selectedVersion.id !== sourceVersionId
      || selectedVersion.templateId !== currentRoot.id
      || selectedVersion.workspaceId !== workspaceId
    ) {
      return;
    }
    const scope = versionScopeRef.current;
    const templateId = currentRoot.id;
    if (!isActiveVersionScope(scope) || scope.templateId !== templateId) return;

    rootActionAbortRef.current?.abort();
    const controller = new AbortController();
    rootActionAbortRef.current = controller;
    setIsSubmitting(true);
    setPublishOutcome(null);
    try {
      const cloned = await cloneTemplateDraftApi(
        ctx,
        templateId,
        currentRoot.revision,
        sourceVersionId,
        controller.signal,
      );
      if (!isActiveVersionScope(scope) || scope.templateId !== templateId || controller.signal.aborted) return;
      if (cloned.workspaceId !== scope.workspaceId || cloned.id !== templateId) {
        throw new WorkspaceApiError('PROTOCOL_ERROR', 200);
      }
      applyLiveRootToEditor(cloned);
    } catch (error) {
      if (error instanceof DOMException && error.name === 'AbortError') return;
      if (!isActiveVersionScope(scope) || scope.templateId !== templateId || controller.signal.aborted) return;
      if (forwardAuthBoundary(error)) return;
      if (error instanceof WorkspaceApiError) {
        if (error.status === 409 && error.code === 'DRAFT_EXISTS') {
          setPublishOutcome({
            kind: 'draft_exists_409',
            message: 'Template này đã có bản nháp hiện hành (409 DRAFT_EXISTS). Hãy tải lại để tiếp tục chỉnh sửa.',
          });
          return;
        }
        if (error.status === 412) {
          setPublishOutcome({
            kind: 'conflict_412',
            currentRevision: error.currentRevision,
            message: 'Revision thay đổi trước khi nhân bản nháp (412 VERSION_CONFLICT).',
          });
          return;
        }
        setPublishOutcome({ kind: 'error', message: `Không thể mở bản nháp mới (${error.code}).` });
      }
    } finally {
      if (rootActionAbortRef.current === controller) {
        rootActionAbortRef.current = null;
      }
      if (generationRef.current === scope.generation && !controller.signal.aborted) {
        setIsSubmitting(false);
      }
    }
  }

  /** Áp dụng hòa giải 412 khi sửa bản nháp, giữ phần người dùng đã sửa và cập nhật phần chưa sửa theo revision mới nhất. */
  function handleApplyServerRevision(serverTemplate: EditorTemplateDto, keepLocalChanges: boolean): void {
    if (saveOwnerRef.current !== null || isSubmitting) return;
    const conflictRoot = conflictServerRootRef.current;
    const hasMatchingConflictRoot = Boolean(
      conflictRoot
      && conflictRoot.id === serverTemplate.id
      && conflictRoot.revision === serverTemplate.revision,
    );

    if (!keepLocalChanges || serverTemplate.status !== 'DRAFT') {
      // Luôn tải tươi từ máy chủ thay vì dùng snapshot 412 đã cache để phát hiện bản vừa bị publish hoặc mất quyền.
      void handleReloadRoot();
      return;
    }

    if (hasMatchingConflictRoot && conflictRoot) {
      const rebased = rebaseLocalDraftOntoServerRoot(
        currentRoot,
        conflictRoot,
        editorForm,
        streamDefaults,
      );
      conflictServerRootRef.current = null;
      setCurrentRoot(conflictRoot);
      setBaselineKey(rebased.baselineKey);
      setEditorForm(rebased.form);
      setStreamDefaults(rebased.streamDefaults);
      setRebaseConflicts(rebased.conflicts);
      setSaveOutcome(null);
      return;
    }

    conflictServerRootRef.current = null;
    setEditorForm({
      ...editorForm,
      revision: serverTemplate.revision,
      updatedAt: serverTemplate.updatedAt,
    });
    setRebaseConflicts([]);
    setSaveOutcome(null);
  }

  /**
   * Đối chiếu lại danh sách xung đột hòa giải 412 sau khi người dùng sửa/gỡ/rebind stream hoặc command trên biểu mẫu,
   * tự động xóa các xung đột đã có lựa chọn đích ghi được và `safeValue` hợp lệ.
   * Input
   * Param: conflicts — danh sách xung đột hiện tại.
   * Param: nextForm — dữ liệu biểu mẫu sau thay đổi của người dùng.
   * Output: các xung đột còn chưa được giải quyết.
   */
  function reconcilePendingRebaseConflicts(
    conflicts: readonly DraftRebaseConflict[],
    nextForm: TemplateDraftForm,
  ): DraftRebaseConflict[] {
    if (conflicts.length === 0) return [];
    const streamByKey = new Map(
      nextForm.streams
        .filter((stream) => stream.key.trim() !== '')
        .map((stream) => [stream.key.trim(), stream] as const),
    );
    const commandById = new Map(
      nextForm.commands.map((cmd) => [cmd.localId, cmd] as const),
    );
    return conflicts.filter(
      /** Giữ lại xung đột nếu dòng command/stream gắn kèm vẫn chưa đạt trạng thái hợp lệ sau chỉnh sửa. */
      (conflict) => {
        if (
          conflict.kind === 'writable_stream_missing_command'
          || conflict.kind === 'writable_stream_converted_readonly'
        ) {
          const restoredStream = streamByKey.get(conflict.streamKey);
          if (!restoredStream || restoredStream.type === 'STRING' || restoredStream.direction === 'READ') {
            return false;
          }
          const matchedCmd = nextForm.commands.find((cmd) => cmd.stream.trim() === conflict.streamKey);
          return !(matchedCmd && validateSafeValueForStreamDraft(matchedCmd.safeValueText, restoredStream).valid);
        }
        if (!conflict.commandLocalId) return true;
        const cmd = commandById.get(conflict.commandLocalId);
        if (!cmd) return false;
        const nextStreamKey = cmd.stream.trim();
        const targetStream = nextStreamKey ? streamByKey.get(nextStreamKey) : undefined;
        if (!targetStream) return true;
        if (
          (conflict.kind === 'stream_dropped' || conflict.kind === 'stream_not_writable')
          && nextStreamKey !== conflict.streamKey
          && targetStream.type !== 'STRING'
          && targetStream.direction !== 'READ'
        ) {
          // Người dùng đã chủ động trỏ sang kênh đích mới hợp lệ; phần kiểm tra `safeValue` tiếp theo vẫn do form/validation đảm nhiệm.
          return false;
        }
        return !validateSafeValueForStreamDraft(cmd.safeValueText, targetStream).valid;
      },
    );
  }

  /**
   * Xử lý hành động giải quyết xung đột hòa giải 412 từ banner
   * (`use_server`, `remove_command`, `restore_command`, `accept_stream_deletion`, `accept_server_readonly_stream` hoặc `acknowledge`).
   * Input
   * Param: conflictId — mã xung đột cần xử lý.
   * Param: action — lựa chọn xử lý tường minh của người dùng.
   */
  function handleResolveRebaseConflict(
    conflictId: string,
    action:
      | 'use_server'
      | 'remove_command'
      | 'restore_command'
      | 'accept_stream_deletion'
      | 'accept_server_readonly_stream'
      | 'acknowledge',
  ): void {
    if (saveOwnerRef.current !== null || isSubmitting) return;
    const targetConflict = rebaseConflicts.find((item) => item.id === conflictId);
    if (!targetConflict) return;

    let nextForm = editorForm;
    if (
      action === 'use_server'
      && targetConflict.commandLocalId
      && targetConflict.serverSafeValueText !== undefined
    ) {
      const serverSafeText = targetConflict.serverSafeValueText;
      nextForm = {
        ...editorForm,
        commands: editorForm.commands.map(
          /** Áp dụng đúng giá trị `safeValue` đã xác nhận từ máy chủ cho dòng đang xung đột. */
          (cmd) => (cmd.localId === targetConflict.commandLocalId ? { ...cmd, safeValueText: serverSafeText } : cmd),
        ),
      };
      setEditorForm(nextForm);
    } else if (action === 'remove_command' && targetConflict.commandLocalId) {
      nextForm = {
        ...editorForm,
        commands: editorForm.commands.filter(
          /** Gỡ dòng capability bị mất kênh đích hoặc không thể ghi theo yêu cầu người dùng. */
          (cmd) => cmd.localId !== targetConflict.commandLocalId,
        ),
      };
      setEditorForm(nextForm);
    } else if (
      action === 'restore_command'
      && (targetConflict.kind === 'writable_stream_missing_command' || targetConflict.kind === 'writable_stream_converted_readonly')
    ) {
      const restoredStream = editorForm.streams.find(
        /** Tìm kênh ghi được vừa giữ lại khớp theo khóa đích của xung đột. */
        (stream) => stream.key.trim() === targetConflict.streamKey,
      );
      const rawSafeText = targetConflict.conflictingSafeValueText ?? '';
      const safeText =
        restoredStream && validateSafeValueForStreamDraft(rawSafeText, restoredStream).valid
          ? rawSafeText
          : '';
      const hasExistingCmd = editorForm.commands.some(
        /** Tránh tạo trùng capability nếu biểu mẫu đã có lệnh trỏ tới cùng kênh. */
        (cmd) => cmd.stream.trim() === targetConflict.streamKey,
      );
      if (!hasExistingCmd) {
        nextForm = {
          ...editorForm,
          commands: [
            ...editorForm.commands,
            {
              localId: `live-cmd-restored-${Date.now()}-${targetConflict.streamKey}`,
              type: 'SET_VALUE',
              stream: targetConflict.streamKey,
              safeValueText: safeText,
            },
          ],
        };
        setEditorForm(nextForm);
      }
    } else if (action === 'accept_stream_deletion' && targetConflict.kind === 'writable_stream_missing_command') {
      const removedStreamIds = new Set(
        editorForm.streams
          .filter(
            /** Thu thập `localId` của kênh được chấp nhận xóa theo quyết định phía máy chủ. */
            (stream) =>
              stream.key.trim() === targetConflict.streamKey
              || (targetConflict.streamLocalId ? stream.localId === targetConflict.streamLocalId : false),
          )
          .map((stream) => stream.localId),
      );
      nextForm = {
        ...editorForm,
        streams: editorForm.streams.filter(
          /** Loại bỏ kênh đã chấp nhận xóa khỏi danh sách datastream hòa giải. */
          (stream) => !removedStreamIds.has(stream.localId),
        ),
        commands: editorForm.commands.filter(
          /** Bảo đảm không còn capability mồ côi gắn với kênh vừa chấp nhận xóa. */
          (cmd) => cmd.stream.trim() !== targetConflict.streamKey,
        ),
      };
      setEditorForm(nextForm);
      setStreamDefaults((prev) => {
        const next: Record<string, StreamDefaultInputState> = {};
        for (const [id, entry] of Object.entries(prev)) {
          if (!removedStreamIds.has(id)) next[id] = entry;
        }
        return next;
      });
    } else if (
      action === 'accept_server_readonly_stream'
      && targetConflict.kind === 'writable_stream_converted_readonly'
      && targetConflict.serverStreamDraft
    ) {
      const authoritativeStream = targetConflict.serverStreamDraft;
      const authoritativeDefault = targetConflict.serverDefaultState ?? { present: false, text: '' };
      const replacedStreamIds = new Set<string>();
      nextForm = {
        ...editorForm,
        streams: editorForm.streams.map(
          /** Giữ `localId` trên form nhưng thay toàn bộ định nghĩa kênh sang bản chỉ đọc chuẩn từ máy chủ. */
          (stream) => {
            const isTarget =
              stream.key.trim() === targetConflict.streamKey
              || (targetConflict.streamLocalId ? stream.localId === targetConflict.streamLocalId : false);
            if (!isTarget) return stream;
            replacedStreamIds.add(stream.localId);
            return { ...authoritativeStream, localId: stream.localId };
          },
        ),
        commands: editorForm.commands.filter(
          /** Loại bỏ capability không còn hợp lệ đối với kênh chỉ đọc trên máy chủ. */
          (cmd) => cmd.stream.trim() !== targetConflict.streamKey,
        ),
      };
      setEditorForm(nextForm);
      setStreamDefaults((prev) => {
        const next = { ...prev };
        for (const localId of replacedStreamIds) {
          if (authoritativeDefault.present) next[localId] = authoritativeDefault;
          else delete next[localId];
        }
        return next;
      });
    }

    const remainingConflicts = action === 'acknowledge'
      ? rebaseConflicts.filter((item) => item.id !== conflictId)
      : reconcilePendingRebaseConflicts(
        rebaseConflicts.filter((item) => item.id !== conflictId),
        nextForm,
      );
    setRebaseConflicts(remainingConflicts);
    if (
      remainingConflicts.length === 0
      && saveOutcome
      && !saveOutcome.ok
      && saveOutcome.code === 'REBASE_CONFLICT_UNRESOLVED'
    ) {
      setSaveOutcome(null);
    }
  }

  /**
   * Mở lại đúng bản nháp ứng viên từ trạng thái khôi phục hiện hành sau sự cố POST unknown.
   * Input
   * Param: candidate — bản ghi ứng viên được chọn theo UUID từ danh sách đối chiếu.
   */
  function handleSelectCandidate(candidate: EditorTemplateDto): void {
    if (saveOwnerRef.current !== null || isSubmitting || workspaceRole !== 'ADMIN') return;
    const match = createRecovery.candidates.find(
      /** Tìm chính xác UUID trong danh sách đối chiếu hiện hành và xác minh DRAFT thuộc đúng workspace. */
      (item) =>
        item.id === candidate.id
        && item.status === 'DRAFT'
        && item.workspaceId === workspaceId,
    );
    if (!match) return;
    setPublishOutcome(null);
    applyLiveRootToEditor(match);
  }

  /**
   * Cập nhật form editor và dọn giá trị `default` mồ côi khi một datastream bị xóa khỏi form;
   * chặn mọi thay đổi khi thao tác lưu đang chạy và khóa sửa ngoài `name` nếu bản nháp mang ENUM số lịch sử.
   * Input
   * Param: nextForm — trạng thái biểu mẫu mới từ `TemplateEditor`.
   */
  function handleChangeEditorForm(nextForm: TemplateDraftForm): void {
    if (saveOwnerRef.current !== null || isSubmitting) return;
    if (isLegacyNumericEnumDraft) {
      setEditorForm((prev) => ({ ...prev, name: nextForm.name }));
      return;
    }
    setEditorForm(nextForm);
    if (rebaseConflicts.length > 0) {
      const nextConflicts = reconcilePendingRebaseConflicts(rebaseConflicts, nextForm);
      setRebaseConflicts(nextConflicts);
      if (
        nextConflicts.length === 0
        && saveOutcome
        && !saveOutcome.ok
        && saveOutcome.code === 'REBASE_CONFLICT_UNRESOLVED'
      ) {
        setSaveOutcome(null);
      }
    }
    const activeIds = new Set(nextForm.streams.map(
      /** Thu thập `localId` còn tồn tại trên form. */
      (item) => item.localId,
    ));
    setStreamDefaults((prev) => {
      let removed = false;
      const next: Record<string, StreamDefaultInputState> = {};
      for (const [id, value] of Object.entries(prev)) {
        if (activeIds.has(id)) next[id] = value;
        else removed = true;
      }
      return removed ? next : prev;
    });
  }

  /**
   * Cập nhật trạng thái giá trị mặc định scalar (`default`) của một datastream theo `localId`.
   * Input
   * Param: localId — mã định danh cục bộ của kênh.
   * Param: nextState — trạng thái `{ present, text }` cho `default`.
   */
  function handleChangeStreamDefault(localId: string, nextState: StreamDefaultInputState): void {
    if (saveOwnerRef.current !== null || isSubmitting || isLegacyNumericEnumDraft) return;
    setStreamDefaults((prev) => ({ ...prev, [localId]: nextState }));
  }

  /** Đóng gói trạng thái phân trang khôi phục `DRAFT` cho notice UNKNOWN của `TemplateEditor`. */
  const candidatePagination: UnknownCandidatePaginationState | undefined = createRecovery.active
    ? {
      hasMore: createRecovery.nextCursor !== null,
      isLoading: createRecovery.isLoading,
      hasLoadedAtLeastOnce: createRecovery.hasLoadedAtLeastOnce,
      isIncomplete: createRecovery.isIncomplete,
      errorMessage: createRecovery.errorMessage,
      statusMessage: createRecovery.statusMessage,
      onLoadMore:
        /** Tải thêm trang `DRAFT` kế tiếp bằng cursor hiện hành (chỉ GET). */
        () => {
          void loadCreateRecoveryPage('more');
        },
      onRetryLoad:
        /** Thử tải lại trang `DRAFT` vừa lỗi bằng GET với đúng cursor chưa tiêu thụ. */
        () => {
          void loadCreateRecoveryPage('retry');
        },
    }
    : undefined;

  const isScopeAligned = listDataset.scopeKey === currentScopeKey;
  const visibleTemplates = isScopeAligned ? listDataset.items : [];
  const visibleNextCursor = isScopeAligned ? listDataset.nextCursor : null;
  const visibleIsLoadingList = isScopeAligned ? isLoadingList : workspaceRole === 'ADMIN';
  const visibleIsLoadingMoreList = isScopeAligned ? isLoadingMoreList : false;
  const visibleIsOpeningTemplate = isScopeAligned ? isOpeningTemplate : false;
  const visibleListError = isScopeAligned
    ? listError
    : (workspaceRole !== 'ADMIN' ? 'Tài khoản vai trò USER không có quyền quản trị template (WB-03).' : '');
  const visibleListMoreError = isScopeAligned ? listMoreError : '';

  return (
    <div className="tpl-workbench">
      {view === 'list' ? (
        <section className="tpl-card" aria-labelledby="tpl-live-heading">
          <div className="tpl-page-head">
            <div>
              <h2 id="tpl-live-heading" ref={headingRef} tabIndex={-1}>
                Templates (WB-03 · FEAT-TN-005 / 006)
              </h2>
              <p className="tpl-lead">
                Workspace: <strong>{workspaceName}</strong> · Vai trò <strong>{workspaceRole}</strong>
              </p>
            </div>
            <div className="tpl-actions-row">
              <button
                type="button"
                className="tpl-btn"
                disabled={visibleIsLoadingList || visibleIsOpeningTemplate}
                onClick={handleRefreshMainList}
              >
                Tải lại danh sách
              </button>
              {workspaceRole === 'ADMIN' ? (
                <button
                  type="button"
                  className="tpl-btn tpl-btn-primary"
                  disabled={visibleIsLoadingList || visibleIsOpeningTemplate}
                  onClick={handleCreateNew}
                >
                  Tạo template
                </button>
              ) : null}
            </div>
          </div>

          {visibleIsOpeningTemplate ? (
            <p className="tpl-hint" role="status" aria-live="polite">
              Đang mở chi tiết template…
            </p>
          ) : null}

          {visibleIsLoadingList ? (
            <div className="tpl-skeleton-list" aria-busy="true" aria-label="Đang tải danh sách template">
              <div className="tpl-skeleton-row" aria-hidden="true" />
              <p className="tpl-hint" role="status">Đang tải danh sách template từ API…</p>
            </div>
          ) : visibleListError ? (
            <div className="tpl-notice tpl-notice-error" role="alert">
              <div className="tpl-notice-body">
                <p><strong>{visibleListError}</strong></p>
              </div>
            </div>
          ) : visibleTemplates.length === 0 ? (
            <div className="tpl-state-box" role="status">
              <h3>Workspace này chưa có template nào</h3>
              <p>Tạo bản nháp template để khai báo datastream chuẩn G1 và công bố snapshot bất biến.</p>
            </div>
          ) : (
            <ul className="tpl-list-grid">
              {visibleTemplates.map(
                /** Hiển thị từng dòng template với trạng thái root, model và revision hiện hành. */
                (item) => (
                  <li key={item.id} className="tpl-list-item">
                    <div className="tpl-list-item-main">
                      <div className="tpl-list-item-title">
                        <h3>{item.name}</h3>
                        <span className={`tpl-badge ${item.status !== 'DRAFT' ? 'tpl-badge-published' : 'tpl-badge-draft'}`}>
                          {item.status}
                        </span>
                      </div>
                      <div className="tpl-meta-line">
                        <span>Model: <span className="tpl-mono">{item.model}</span></span>
                        <span>{item.streams.length} datastream</span>
                        <span>Revision #{item.revision}</span>
                        {item.latestPublishedVersionId ? (
                          <span>PIN: <span className="tpl-mono">{item.latestPublishedVersionId}</span></span>
                        ) : null}
                      </div>
                    </div>
                    <button
                      type="button"
                      className="tpl-btn"
                      data-template-id={item.id}
                      disabled={visibleIsOpeningTemplate}
                      onClick={handleOpenTemplate}
                    >
                      {item.status === 'PUBLISHED'
                        ? 'Xem & Công bố / Tạo draft'
                        : item.status === 'ARCHIVED'
                          ? 'Xem chỉ đọc'
                          : 'Mở bản nháp'}
                    </button>
                  </li>
                ),
              )}
            </ul>
          )}

          {visibleListMoreError ? (
            <div className="tpl-notice tpl-notice-error" role="alert">
              <div className="tpl-notice-body">
                <p><strong>{visibleListMoreError}</strong></p>
              </div>
            </div>
          ) : null}

          {visibleNextCursor ? (
            <div className="tpl-actions-row">
              <button
                type="button"
                className="tpl-btn"
                disabled={visibleIsLoadingList || visibleIsLoadingMoreList || visibleIsOpeningTemplate}
                onClick={handleLoadMoreTemplates}
              >
                {visibleIsLoadingMoreList ? 'Đang tải thêm template…' : 'Tải thêm template'}
              </button>
              {visibleIsLoadingMoreList ? (
                <span className="tpl-hint" role="status" aria-live="polite">
                  Đang tải thêm danh sách template…
                </span>
              ) : null}
            </div>
          ) : null}
        </section>
      ) : (
        <TemplateEditor
          workspaceId={workspaceId}
          workspaceName={workspaceName}
          form={editorForm}
          lastServerTemplate={currentRoot ? liveTemplateToEditorDto(currentRoot) : null}
          saveOutcome={saveOutcome}
          pendingCandidates={editorPendingCandidates}
          isDirty={isDirty}
          isSubmitting={isSubmitting}
          errorFocusNonce={errorFocusNonce}
          headingRef={headingRef}
          mode="live"
          isSchemaLocked={isLegacyNumericEnumDraft}
          streamDefaults={streamDefaults}
          onChangeStreamDefault={handleChangeStreamDefault}
          onChangeForm={handleChangeEditorForm}
          onSubmit={handleSubmitDraft}
          onBackToList={
            /** Quay lại danh sách template, hủy recovery/scope phiên bản/main list cũ rồi tải lại trang đầu mới nhất. */
            () => {
              if (saveOwnerRef.current !== null || isSubmitting) return;
              rootActionAbortRef.current?.abort();
              rootActionAbortRef.current = null;
              resetCreateRecovery();
              resetVersionScope(null);
              isReplacingListRef.current = true;
              resetMainListDataset(true);
              setCurrentRoot(null);
              setRebaseConflicts([]);
              setPublishOutcome(null);
              setView('list');
              setReloadNonce((n) => n + 1);
            }
          }
          onApplyServerRevision={handleApplyServerRevision}
          onSelectCandidate={handleSelectCandidate}
          onCreateNewAfterUnknown={handleCreateNewAfterUnknown}
          onReloadFromServer={handleReloadRoot}
          candidatePagination={candidatePagination}
          rebaseConflicts={rebaseConflicts}
          onResolveRebaseConflict={handleResolveRebaseConflict}
          publishPanel={currentRoot ? (
            <TemplatePublishPanel
              template={currentRoot}
              isBusy={isSubmitting}
              versions={versions}
              versionsNextCursor={versionsNextCursor}
              requestedVersionId={requestedVersionId}
              selectedVersion={selectedVersion}
              isLoadingVersionList={isLoadingVersionList}
              isLoadingVersionDetail={isLoadingVersionDetail}
              versionListError={versionListError}
              versionDetailError={versionDetailError}
              publishOutcome={publishOutcome}
              onReloadRoot={handleReloadRoot}
              onSelectVersion={handleSelectVersion}
              onLoadMoreVersions={handleLoadMoreVersions}
              onCloneFromVersion={handleCloneFromVersion}
              onRecoverUnknownPublish={handleRecoverUnknownPublish}
            />
          ) : null}
        />
      )}
    </div>
  );
}
