import { WorkspaceApiError } from '../workspace/workspaceApi.ts';
import {
  canonicalRuleJsonEqual,
  computeChangedRuleFields,
  createDefaultRuleDraftContent,
  type RuleActionDto,
  type RuleDiffField,
  type RuleDraftContentDto,
  type RuleDraftDto,
} from './ruleContract.ts';

export interface InFlightRuleSave {
  submittedDraft: RuleDraftContentDto;
  submittedRevision: number;
  submittedEditGeneration: number;
}

export interface RuleConflictState {
  currentRevisionFrom412: number | null;
  serverSnapshot: RuleDraftDto | null;
  loadingServer: boolean;
  fetchError: string | null;
}

export interface RuleServerAheadState {
  revision: number;
  draftRevision: number;
  snapshot: RuleDraftDto;
}

export interface RuleEditorState {
  base: RuleDraftDto | null;
  working: RuleDraftContentDto;
  editGeneration: number;
  dirty: boolean;
  inFlightSave: InFlightRuleSave | null;
  conflict: RuleConflictState | null;
  serverAhead: RuleServerAheadState | null;
  unsupportedSchemaVersion: unknown | null;
  lastCommitNotice: string | null;
  uncertainSave: boolean;
}

export interface RuleActionDiffEntry {
  id: string;
  status: 'UNCHANGED' | 'MODIFIED' | 'REORDERED' | 'LOCAL_ONLY' | 'SERVER_ONLY';
  localIndex: number | null;
  serverIndex: number | null;
  localAction: RuleActionDto | null;
  serverAction: RuleActionDto | null;
}

export interface RuleConflictDiffReport {
  changedFields: RuleDiffField[];
  nameChanged: boolean;
  triggerChanged: boolean;
  conditionsChanged: boolean;
  actionsChanged: boolean;
  policyChanged: boolean;
  actionEntries: RuleActionDiffEntry[];
}

/**
 * Sao chép sâu thuần túy cấu trúc JSON của `RuleDraftContentDto` để cô lập `base`, `working` và `submittedDraft`.
 * Input
 * Param: content — nội dung draft cần nhân bản.
 * Output: bản sao độc lập không chia sẻ tham chiếu object/array.
 */
export function cloneRuleDraftContent(content: RuleDraftContentDto): RuleDraftContentDto {
  return JSON.parse(JSON.stringify(content)) as RuleDraftContentDto;
}

/**
 * Tách 6 trường nội dung `RuleDraftContentDto` từ một `RuleDraftDto` phẳng của backend.
 * Input
 * Param: dto — bản ghi RuleDraftDTO đầy đủ metadata từ API.
 * Output: `RuleDraftContentDto` chỉ gồm `name`, `schemaVersion`, `trigger`, `conditions`, `actions`, `policy`.
 */
export function extractRuleDraftContent(dto: RuleDraftDto): RuleDraftContentDto {
  return cloneRuleDraftContent({
    name: dto.name,
    schemaVersion: dto.schemaVersion,
    trigger: dto.trigger,
    conditions: dto.conditions,
    actions: dto.actions,
    policy: dto.policy,
  });
}

/**
 * Khởi tạo state trình soạn thảo cho rule mới chưa lưu (`base: null`).
 * Input
 * Param: defaultName — tên mặc định ban đầu.
 * Output: `RuleEditorState` sạch ở thế hệ chỉnh sửa 0.
 */
export function createInitialRuleEditorState(defaultName = 'Rule mới'): RuleEditorState {
  return {
    base: null,
    working: createDefaultRuleDraftContent(defaultName),
    editGeneration: 0,
    dirty: false,
    inFlightSave: null,
    conflict: null,
    serverAhead: null,
    unsupportedSchemaVersion: null,
    lastCommitNotice: null,
    uncertainSave: false,
  };
}

/**
 * Xóa sạch toàn bộ dữ liệu rule nhạy cảm trong RAM khi chuyển workspace, đổi phiên hoặc mất quyền (404/403).
 * Output: `RuleEditorState` trống hoàn toàn theo chính sách bảo mật FEAT-TN-022/023.
 */
export function purgeRuleEditorState(): RuleEditorState {
  return createInitialRuleEditorState();
}

/**
 * Kiểm tra xem rule đang mở có đang ở trạng thái chỉ đọc bắt buộc (`ARCHIVED` hoặc `schemaVersion` mới hơn) hay không.
 * Input
 * Param: state — trạng thái editor hiện hành.
 * Output: true nếu không được phép chỉnh sửa/lưu.
 */
export function isRuleEditorReadOnly(state: RuleEditorState): boolean {
  return state.base?.status === 'ARCHIVED' || state.unsupportedSchemaVersion !== null;
}

/**
 * Nạp kết quả `GET /api/v1/rules/{id}/draft` vào editor; giữ nguyên `working` nếu đang so sánh hoặc có thay đổi chưa lưu.
 * Input
 * Param: state — trạng thái editor hiện tại.
 * Param: dto — `RuleDraftDto` mới nhận từ server.
 * Param: options — `preserveWorking` (true khi chỉ muốn nạp `serverSnapshot` để so sánh xung đột).
 * Output: `RuleEditorState` đã cập nhật.
 */
export function applyLoadedRuleDraft(
  state: RuleEditorState,
  dto: RuleDraftDto,
  options: { preserveWorking?: boolean } = {},
): RuleEditorState {
  const preserve = Boolean(options.preserveWorking);
  const serverContent = extractRuleDraftContent(dto);
  if (preserve && state.base && dto.revision < state.base.revision) {
    return state;
  }
  if (!preserve || (!state.dirty && !state.conflict)) {
    return {
      base: dto,
      working: serverContent,
      editGeneration: state.editGeneration + 1,
      dirty: false,
      inFlightSave: null,
      conflict: null,
      serverAhead: null,
      unsupportedSchemaVersion: null,
      lastCommitNotice: preserve
        ? `Đã đồng bộ bản Rule mới nhất từ server (revision ${dto.revision}).`
        : null,
      uncertainSave: false,
    };
  }

  // Khi đang xử lý xung đột 412 hoặc người dùng vừa chỉnh sửa, giữ nguyên working draft và gắn serverSnapshot mới nhất.
  const nextConflict: RuleConflictState | null = state.conflict
    ? {
        ...state.conflict,
        serverSnapshot: dto,
        loadingServer: false,
        fetchError: null,
      }
    : null;
  const nextServerAhead: RuleServerAheadState | null =
    !nextConflict && state.base && dto.revision > state.base.revision
      ? {
          revision: dto.revision,
          draftRevision: dto.draftRevision,
          snapshot: dto,
        }
      : state.serverAhead;
  const dirty = state.base
    ? computeChangedRuleFields(extractRuleDraftContent(state.base), state.working).length > 0
    : true;
  return {
    ...state,
    conflict: nextConflict,
    serverAhead: nextServerAhead,
    unsupportedSchemaVersion: null,
    uncertainSave: false,
    dirty,
  };
}

/**
 * Đánh dấu rule vừa nạp dùng `schemaVersion` chưa được Web hỗ trợ để khóa Save và hiển thị cảnh báo nâng cấp.
 * Input
 * Param: state — trạng thái hiện tại.
 * Param: observedVersion — giá trị `schemaVersion` quan sát được.
 * Output: state ở chế độ chỉ đọc an toàn.
 */
export function markUnsupportedRuleSchema(
  state: RuleEditorState,
  observedVersion: unknown,
): RuleEditorState {
  return {
    ...purgeRuleEditorState(),
    editGeneration: state.editGeneration + 1,
    unsupportedSchemaVersion: observedVersion,
  };
}

/**
 * Áp dụng chỉnh sửa cục bộ của người dùng lên `working` và tăng `editGeneration`
 * để phân biệt thay đổi mới phát sinh trong lúc request PATCH đang chạy (`FEAT-TN-022` §8.4).
 * Input
 * Param: state — trạng thái editor hiện tại.
 * Param: updater — hàm thuần chuyển đổi `RuleDraftContentDto`.
 * Output: state mới với `working` cập nhật và `dirty` chuẩn xác.
 */
export function applyWorkingRuleEdit(
  state: RuleEditorState,
  updater: (current: RuleDraftContentDto) => RuleDraftContentDto,
): RuleEditorState {
  if (isRuleEditorReadOnly(state)) {
    return state;
  }
  const nextWorking = updater(state.working);
  const nextDirty = state.base
    ? computeChangedRuleFields(extractRuleDraftContent(state.base), nextWorking).length > 0
    : true;
  return {
    ...state,
    working: nextWorking,
    editGeneration: state.editGeneration + 1,
    dirty: nextDirty,
    lastCommitNotice: null,
  };
}

/**
 * Đánh dấu bắt đầu gửi `PATCH /api/v1/rules/{id}/draft` kèm snapshot `submittedDraft` và `editGeneration` tại thời điểm gửi.
 * Input
 * Param: state — trạng thái hiện tại trước khi gửi PATCH.
 * Output: state có `inFlightSave` hoặc giữ nguyên nếu chưa có `base`.
 */
export function beginRulePatchSave(state: RuleEditorState): RuleEditorState {
  if (!state.base) return state;
  return {
    ...state,
    inFlightSave: {
      submittedDraft: cloneRuleDraftContent(state.working),
      submittedRevision: state.base.revision,
      submittedEditGeneration: state.editGeneration,
    },
    uncertainSave: false,
    lastCommitNotice: null,
  };
}

/**
 * Xử lý phản hồi 200 từ `PATCH` hoặc 201 từ `POST`:
 * chỉ đồng bộ `working` với server nếu người dùng không sửa thêm trong lúc request đang chạy;
 * ngược lại cập nhật `base` mới nhất nhưng giữ nguyên chỉnh sửa mới của người dùng (`RC-CAS-006`).
 * Input
 * Param: state — trạng thái editor khi response về.
 * Param: savedDto — `RuleDraftDto` canonical trả về từ backend.
 * Output: `RuleEditorState` đã cập nhật `base` và giữ trọn input mới (nếu có).
 */
export function commitRuleSaveSuccess(
  state: RuleEditorState,
  savedDto: RuleDraftDto,
): RuleEditorState {
  // Bảo vệ chống phản hồi đến muộn mang revision cũ hơn revision đã gửi/đã biết.
  if (state.base && savedDto.revision < state.base.revision) {
    return { ...state, inFlightSave: null };
  }
  const submitted = state.inFlightSave;
  const editedDuringFlight = submitted !== null && state.editGeneration !== submitted.submittedEditGeneration;
  const savedContent = extractRuleDraftContent(savedDto);

  if (!editedDuringFlight) {
    return {
      base: savedDto,
      working: savedContent,
      editGeneration: state.editGeneration,
      dirty: false,
      inFlightSave: null,
      conflict: null,
      serverAhead: null,
      unsupportedSchemaVersion: null,
      lastCommitNotice: null,
      uncertainSave: false,
    };
  }

  const stillDirty = computeChangedRuleFields(savedContent, state.working).length > 0;
  return {
    ...state,
    base: savedDto,
    dirty: stillDirty,
    inFlightSave: null,
    conflict: null,
    serverAhead: null,
    uncertainSave: false,
    lastCommitNotice: stillDirty
      ? `Đã lưu phiên bản gửi trước tại revision ${savedDto.revision}; các thay đổi bạn vừa nhập tiếp vẫn được giữ là bản nháp chưa lưu.`
      : null,
  };
}

/**
 * Xử lý lỗi khi gửi `POST` hoặc `PATCH` lưu draft: giữ nguyên `working`, mở so sánh nếu `412`,
 * gắn cờ `uncertainSave` khi `428`/mất kết nối/`503`, hoặc khóa read-only nếu `409 RULE_STATE_CONFLICT`.
 * Input
 * Param: state — trạng thái hiện tại.
 * Param: error — lỗi từ `ruleApi`.
 * Output: `RuleEditorState` mới bảo toàn công sức người dùng.
 */
export function handleRuleSaveFailure(
  state: RuleEditorState,
  error: unknown,
): RuleEditorState {
  const clearedFlight: RuleEditorState = { ...state, inFlightSave: null };
  if (!(error instanceof WorkspaceApiError)) {
    return { ...clearedFlight, uncertainSave: true };
  }
  if (error.status === 412 && error.code === 'VERSION_CONFLICT') {
    return {
      ...clearedFlight,
      conflict: {
        currentRevisionFrom412: error.currentRevision ?? null,
        serverSnapshot: state.conflict?.serverSnapshot ?? null,
        loadingServer: true,
        fetchError: null,
      },
    };
  }
  if (error.status === 428 || error.status === 503 || error.code === 'NETWORK_ERROR' || error.code === 'SERVICE_UNAVAILABLE') {
    return { ...clearedFlight, uncertainSave: true };
  }
  return clearedFlight;
}

/**
 * Ghi nhận lỗi khi tải `serverSnapshot` trong lúc xử lý xung đột 412 mà vẫn giữ nguyên `working`.
 * Input
 * Param: state — trạng thái hiện tại đang mở conflict.
 * Param: message — thông điệp lỗi tải snapshot.
 * Output: `RuleEditorState` cập nhật lỗi fetch trong `conflict`.
 */
export function markRuleConflictFetchFailed(
  state: RuleEditorState,
  message: string,
): RuleEditorState {
  if (!state.conflict) return state;
  return {
    ...state,
    conflict: {
      ...state.conflict,
      loadingServer: false,
      fetchError: message,
    },
  };
}

/**
 * Chọn nguồn cho một section (`name`, `trigger`, `conditions`, `actions`, `policy`) khi đối chiếu 412.
 * Không tự động merge từng action hay binding; áp dụng đúng lựa chọn tường minh của người dùng.
 * Input
 * Param: state — trạng thái đang có `conflict.serverSnapshot`.
 * Param: field — tên trường cấp 1 cần lấy từ bản server hoặc giữ từ bản working.
 * Param: choice — `'server'` để chép từ `serverSnapshot`, `'working'` để giữ nguyên hiện tại.
 * Output: `RuleEditorState` mới.
 */
export function applyConflictFieldResolution(
  state: RuleEditorState,
  field: RuleDiffField,
  choice: 'server' | 'working',
): RuleEditorState {
  const server = state.conflict?.serverSnapshot;
  if (!server || choice === 'working') {
    return state;
  }
  const serverContent = extractRuleDraftContent(server);
  const nextWorking: RuleDraftContentDto = {
    ...state.working,
    [field]: serverContent[field],
  };
  const compareBase = state.base ? extractRuleDraftContent(state.base) : serverContent;
  return {
    ...state,
    working: nextWorking,
    editGeneration: state.editGeneration + 1,
    dirty: computeChangedRuleFields(compareBase, nextWorking).length > 0,
  };
}

/**
 * Đưa `base` lên `serverSnapshot` sau khi người dùng đã xem xét/đối chiếu xong 412 và chọn áp dụng lại
 * bản nháp hiện tại lên revision mới nhất của server để chuẩn bị `PATCH` tiếp theo.
 * Input
 * Param: state — trạng thái đang có `conflict.serverSnapshot`.
 * Output: state với `base = serverSnapshot`, giữ nguyên `working` và đóng bảng đối chiếu.
 */
export function reapplyWorkingOntoServerSnapshot(state: RuleEditorState): RuleEditorState {
  const server = state.conflict?.serverSnapshot;
  if (!server) return state;
  const serverContent = extractRuleDraftContent(server);
  return {
    ...state,
    base: server,
    dirty: computeChangedRuleFields(serverContent, state.working).length > 0,
    conflict: null,
    serverAhead: null,
    lastCommitNotice: `Đã chuyển nền đối chiếu sang revision ${server.revision}; kiểm tra lại nội dung và bấm "Lưu nháp" nếu muốn ghi đè có chủ đích.`,
  };
}

/**
 * Mở panel đối chiếu xung đột từ thông báo `serverAhead` (WS `config.updated` khi đang có nháp chưa lưu).
 * Input
 * Param: state — trạng thái đang có `serverAhead`.
 * Output: state với `conflict` mở sẵn `serverSnapshot` để người dùng đối chiếu.
 */
export function openRuleConflictFromServerAhead(state: RuleEditorState): RuleEditorState {
  if (!state.serverAhead) return state;
  return {
    ...state,
    conflict: {
      currentRevisionFrom412: state.serverAhead.revision,
      serverSnapshot: state.serverAhead.snapshot,
      loadingServer: false,
      fetchError: null,
    },
  };
}

/**
 * Ẩn thông báo `serverAhead` mà vẫn giữ nguyên `working` và cờ `dirty`.
 * Input
 * Param: state — trạng thái hiện tại.
 * Output: state không còn `serverAhead`.
 */
export function dismissRuleServerAhead(state: RuleEditorState): RuleEditorState {
  return {
    ...state,
    serverAhead: null,
  };
}

/**
 * Hủy bỏ hoàn toàn thay đổi cục bộ (chỉ gọi sau khi người dùng xác nhận rõ ràng) và nạp bản server mới nhất.
 * Input
 * Param: state — trạng thái đang có `conflict.serverSnapshot` hoặc `base`.
 * Output: state đồng bộ sạch với server.
 */
export function discardWorkingToServerSnapshot(state: RuleEditorState): RuleEditorState {
  const target = state.conflict?.serverSnapshot ?? state.base;
  if (!target) {
    return purgeRuleEditorState();
  }
  return applyLoadedRuleDraft(state, target, { preserveWorking: false });
}

/**
 * Đóng bảng so sánh 412 nhưng giữ nguyên `base` và `working` để người dùng tự chỉnh tiếp.
 * Input
 * Param: state — trạng thái editor hiện tại.
 * Output: state không còn `conflict` mở, giữ nguyên `working` và `dirty`.
 */
export function cancelRuleConflictComparison(state: RuleEditorState): RuleEditorState {
  return {
    ...state,
    conflict: null,
  };
}

/**
 * Tính báo cáo khác biệt giữa `working` (của tab hiện tại) và `server` (`serverSnapshot`),
 * bảo đảm hiển thị rõ thay đổi thứ tự/thêm/xóa của `actions` theo UUID ổn định (`FEAT-TN-022` §8.4).
 * Input
 * Param: working — bản nháp hiện tại trên client.
 * Param: server — bản server mới nhất tải sau 412.
 * Output: `RuleConflictDiffReport` chi tiết theo từng mục và từng action UUID.
 */
export function computeRuleConflictDiff(
  working: RuleDraftContentDto,
  server: RuleDraftContentDto,
): RuleConflictDiffReport {
  const changedFields = computeChangedRuleFields(server, working);
  const changedSet = new Set<RuleDiffField>(changedFields);

  const serverById = new Map<string, { index: number; action: RuleActionDto }>();
  server.actions.forEach(
    /** Lập chỉ mục các action trên server theo UUID chữ thường. */
    (action, index) => {
      serverById.set(action.id.toLowerCase(), { index, action });
    },
  );

  const seenServerIds = new Set<string>();
  const actionEntries: RuleActionDiffEntry[] = [];

  working.actions.forEach(
    /** Đối chiếu từng action trong bản working với vị trí và nội dung tương ứng trên server. */
    (localAction, localIndex) => {
      const key = localAction.id.toLowerCase();
      const matched = serverById.get(key);
      if (!matched) {
        actionEntries.push({
          id: localAction.id,
          status: 'LOCAL_ONLY',
          localIndex,
          serverIndex: null,
          localAction,
          serverAction: null,
        });
        return;
      }
      seenServerIds.add(key);
      const sameContent = canonicalRuleJsonEqual(localAction, matched.action);
      const sameOrder = localIndex === matched.index;
      const status: RuleActionDiffEntry['status'] = !sameContent
        ? 'MODIFIED'
        : !sameOrder
          ? 'REORDERED'
          : 'UNCHANGED';
      actionEntries.push({
        id: localAction.id,
        status,
        localIndex,
        serverIndex: matched.index,
        localAction,
        serverAction: matched.action,
      });
    },
  );

  server.actions.forEach(
    /** Ghi nhận các action chỉ có trên server (đã bị xóa trong bản nháp cục bộ hoặc mới được tab khác thêm). */
    (serverAction, serverIndex) => {
      const key = serverAction.id.toLowerCase();
      if (!seenServerIds.has(key)) {
        actionEntries.push({
          id: serverAction.id,
          status: 'SERVER_ONLY',
          localIndex: null,
          serverIndex,
          localAction: null,
          serverAction,
        });
      }
    },
  );

  return {
    changedFields,
    nameChanged: changedSet.has('name'),
    triggerChanged: changedSet.has('trigger'),
    conditionsChanged: changedSet.has('conditions'),
    actionsChanged: changedSet.has('actions'),
    policyChanged: changedSet.has('policy'),
    actionEntries,
  };
}
