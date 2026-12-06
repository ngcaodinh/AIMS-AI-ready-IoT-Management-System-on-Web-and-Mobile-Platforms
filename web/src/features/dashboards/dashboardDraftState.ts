import type { DashboardDto, DashboardWidgetDto } from './dashboardContract.ts';

export interface DashboardDraftContent {
  name: string;
  widgets: DashboardWidgetDto[];
}

export type DashboardWidgetDiffStatus =
  | 'UNCHANGED'
  | 'MODIFIED'
  | 'REORDERED'
  | 'LOCAL_ONLY'
  | 'SERVER_ONLY';

export interface DashboardWidgetDiffItem {
  widgetId: string;
  status: DashboardWidgetDiffStatus;
  localWidget: DashboardWidgetDto | null;
  serverWidget: DashboardWidgetDto | null;
  localIndex: number | null;
  serverIndex: number | null;
}

export interface DashboardConflictState {
  baseRevision: number;
  currentRevisionFrom412: number | null;
  serverSnapshot: DashboardDto | null;
  loadingServer: boolean;
  fetchError: string | null;
}

export interface DashboardServerAheadState {
  revision: number;
  snapshot: DashboardDto | null;
}

export interface DashboardInFlightSave {
  sentGeneration: number;
  sentRevision: number;
}

export interface DashboardEditorState {
  base: DashboardDto | null;
  working: DashboardDraftContent;
  editGeneration: number;
  dirty: boolean;
  inFlightSave: DashboardInFlightSave | null;
  conflict: DashboardConflictState | null;
  serverAhead: DashboardServerAheadState | null;
  uncertainSave: boolean;
  lastCommitNotice: string | null;
}

export type DashboardLoadMode = 'replace' | 'conflict_refetch' | 'ws_refresh';

/**
 * Tạo bản sao sâu an toàn cho một widget dashboard để tránh chia sẻ tham chiếu object giữa `base` và `working`.
 * Input
 * Param: widget — widget nguồn từ DTO hoặc bản nháp.
 * Output: bản sao độc lập của `DashboardWidgetDto`.
 */
function cloneWidget(widget: DashboardWidgetDto): DashboardWidgetDto {
  return JSON.parse(JSON.stringify(widget)) as DashboardWidgetDto;
}

/**
 * Tạo trạng thái khởi tạo rỗng cho trình soạn thảo dashboard trước khi nạp dữ liệu từ server.
 * Output: `DashboardEditorState` sạch chưa gắn dashboard nào.
 */
export function createInitialDashboardEditorState(): DashboardEditorState {
  return {
    base: null,
    working: { name: '', widgets: [] },
    editGeneration: 0,
    dirty: false,
    inFlightSave: null,
    conflict: null,
    serverAhead: null,
    uncertainSave: false,
    lastCommitNotice: null,
  };
}

/**
 * Xóa sạch dữ liệu dashboard trong RAM khi đổi workspace, phiên hết hạn hoặc nhận WS `DELETED`.
 * Output: trạng thái rỗng an toàn không rò rỉ dữ liệu phiên trước.
 */
export function purgeDashboardEditorState(): DashboardEditorState {
  return createInitialDashboardEditorState();
}

/**
 * Trích xuất nội dung chỉnh sửa được (`name`, `widgets`) từ `DashboardDto`.
 * Input
 * Param: dto — snapshot dashboard tác giả từ server.
 * Output: bản sao độc lập dùng cho `working` hoặc đối chiếu diff.
 */
export function extractDashboardDraftContent(dto: DashboardDto): DashboardDraftContent {
  return {
    name: dto.name,
    widgets: dto.widgets.map(cloneWidget),
  };
}

/**
 * Kiểm tra cấu hình một widget (trừ vị trí mảng nếu chỉ thay đổi thứ tự) có giống hệt nhau hay không.
 * Input
 * Param: a — widget thứ nhất.
 * Param: b — widget thứ hai.
 * Output: true khi toàn bộ thuộc tính JSON canonical của hai widget trùng khớp.
 */
function widgetsEqual(a: DashboardWidgetDto, b: DashboardWidgetDto): boolean {
  return JSON.stringify(a) === JSON.stringify(b);
}

/**
 * Liệt kê tên trường cấp cao bị thay đổi giữa bản gốc `base` và bản nháp `working`.
 * Input
 * Param: baseContent — nội dung chuẩn từ `base`.
 * Param: working — nội dung nháp người dùng đang sửa.
 * Output: danh sách trường khác nhau (`name`, `widgets`).
 */
export function computeDashboardChangedFields(
  baseContent: DashboardDraftContent,
  working: DashboardDraftContent,
): ('name' | 'widgets')[] {
  const changed: ('name' | 'widgets')[] = [];
  if (baseContent.name !== working.name) {
    changed.push('name');
  }
  if (JSON.stringify(baseContent.widgets) !== JSON.stringify(working.widgets)) {
    changed.push('widgets');
  }
  return changed;
}

/**
 * Đối chiếu danh sách widget giữa bản nháp cục bộ và bản server theo định danh ổn định `widget.id`.
 * Hỗ trợ phân biệt rõ thêm mới cục bộ, chỉ có trên server, sửa cấu hình/bố cục hay đổi vị trí thứ tự.
 * Input
 * Param: localWidgets — mảng widget đang có trong bản nháp cục bộ.
 * Param: serverWidgets — mảng widget mới nhất trên server.
 * Output: danh sách diff theo từng `widget.id` phục vụ UI đối chiếu xung đột 412.
 */
export function diffDashboardWidgetsById(
  localWidgets: readonly DashboardWidgetDto[],
  serverWidgets: readonly DashboardWidgetDto[],
): DashboardWidgetDiffItem[] {
  const localMap = new Map<string, { widget: DashboardWidgetDto; index: number }>();
  localWidgets.forEach((widget, index) => {
    localMap.set(widget.id, { widget, index });
  });

  const serverMap = new Map<string, { widget: DashboardWidgetDto; index: number }>();
  serverWidgets.forEach((widget, index) => {
    serverMap.set(widget.id, { widget, index });
  });

  const orderedIds: string[] = [];
  for (const w of localWidgets) {
    orderedIds.push(w.id);
  }
  for (const w of serverWidgets) {
    if (!localMap.has(w.id)) {
      orderedIds.push(w.id);
    }
  }

  return orderedIds.map((widgetId) => {
    const localEntry = localMap.get(widgetId) ?? null;
    const serverEntry = serverMap.get(widgetId) ?? null;
    if (localEntry && !serverEntry) {
      return {
        widgetId,
        status: 'LOCAL_ONLY',
        localWidget: localEntry.widget,
        serverWidget: null,
        localIndex: localEntry.index,
        serverIndex: null,
      };
    }
    if (!localEntry && serverEntry) {
      return {
        widgetId,
        status: 'SERVER_ONLY',
        localWidget: null,
        serverWidget: serverEntry.widget,
        localIndex: null,
        serverIndex: serverEntry.index,
      };
    }
    const localWidget = localEntry!.widget;
    const serverWidget = serverEntry!.widget;
    let status: DashboardWidgetDiffStatus = 'UNCHANGED';
    if (!widgetsEqual(localWidget, serverWidget)) {
      status = 'MODIFIED';
    } else if (localEntry!.index !== serverEntry!.index) {
      status = 'REORDERED';
    }
    return {
      widgetId,
      status,
      localWidget,
      serverWidget,
      localIndex: localEntry!.index,
      serverIndex: serverEntry!.index,
    };
  });
}

/**
 * Nạp `DashboardDto` từ GET vào `DashboardEditorState` theo đúng ngữ cảnh sạch, refetch 412 hoặc WS `config.updated`.
 * Input
 * Param: state — trạng thái soạn thảo hiện tại.
 * Param: dto — DTO dashboard mới nhất vừa đọc từ API.
 * Param: options — chế độ nạp (`replace` ghi đè sạch, `conflict_refetch` cập nhật `serverSnapshot`, `ws_refresh` giữ nháp khi dirty).
 * Output: trạng thái mới không làm mất dữ liệu người dùng đang sửa.
 */
export function applyLoadedDashboard(
  state: DashboardEditorState,
  dto: DashboardDto,
  options: { mode?: DashboardLoadMode } = {},
): DashboardEditorState {
  const mode = options.mode ?? 'replace';

  if (mode === 'replace') {
    return {
      base: dto,
      working: extractDashboardDraftContent(dto),
      editGeneration: state.editGeneration + 1,
      dirty: false,
      inFlightSave: null,
      conflict: null,
      serverAhead: null,
      uncertainSave: false,
      lastCommitNotice: null,
    };
  }

  // Bỏ qua snapshot cũ hơn revision hiện có để không kéo lùi UI trước event mạng đến chậm.
  if (state.base && dto.revision < state.base.revision && mode === 'ws_refresh') {
    return state;
  }

  if (mode === 'ws_refresh' && !state.dirty && !state.conflict) {
    return {
      base: dto,
      working: extractDashboardDraftContent(dto),
      editGeneration: state.editGeneration + 1,
      dirty: false,
      inFlightSave: null,
      conflict: null,
      serverAhead: null,
      uncertainSave: false,
      lastCommitNotice: `Đã đồng bộ tự động bản dashboard mới từ server (revision ${dto.revision}).`,
    };
  }

  // Khi đang có chỉnh sửa chưa lưu hoặc đang mở so sánh 412, tuyệt đối không ghi đè `working`.
  const nextConflict: DashboardConflictState | null = state.conflict
    ? {
        ...state.conflict,
        serverSnapshot: dto,
        loadingServer: false,
        fetchError: null,
      }
    : null;

  const nextServerAhead: DashboardServerAheadState | null =
    !nextConflict && state.base && dto.revision > state.base.revision
      ? { revision: dto.revision, snapshot: dto }
      : state.serverAhead && state.base && dto.revision > state.base.revision
        ? { revision: dto.revision, snapshot: dto }
        : null;

  const dirty = state.base
    ? computeDashboardChangedFields(extractDashboardDraftContent(state.base), state.working).length > 0
    : true;

  return {
    ...state,
    conflict: nextConflict,
    serverAhead: nextServerAhead,
    uncertainSave: false,
    dirty,
  };
}

/**
 * Cập nhật một phần bản nháp dashboard trong Builder và tăng `editGeneration` để hàng rào chống ghi đè khi PATCH đang bay.
 * Input
 * Param: state — trạng thái trước khi sửa.
 * Param: updater — hàm thuần biến đổi `DashboardDraftContent`.
 * Output: trạng thái mới với cờ `dirty` được tính lại.
 */
export function updateDashboardWorkingContent(
  state: DashboardEditorState,
  updater: (prev: DashboardDraftContent) => DashboardDraftContent,
): DashboardEditorState {
  const nextWorking = updater(state.working);
  const dirty = state.base
    ? computeDashboardChangedFields(extractDashboardDraftContent(state.base), nextWorking).length > 0
    : true;
  return {
    ...state,
    working: nextWorking,
    editGeneration: state.editGeneration + 1,
    dirty,
    uncertainSave: false,
    lastCommitNotice: null,
  };
}

/**
 * Đánh dấu bắt đầu gửi `PATCH /dashboards/{id}` ở thế hệ chỉnh sửa hiện tại.
 * Input
 * Param: state — trạng thái ngay trước khi gọi API.
 * Output: trạng thái gắn `inFlightSave` hoặc giữ nguyên nếu chưa có `base`.
 */
export function beginDashboardSave(state: DashboardEditorState): DashboardEditorState {
  if (!state.base) return state;
  return {
    ...state,
    inFlightSave: {
      sentGeneration: state.editGeneration,
      sentRevision: state.base.revision,
    },
    uncertainSave: false,
    lastCommitNotice: null,
  };
}

/**
 * Áp dụng kết quả `200 OK` sau `PATCH /dashboards/{id}`:
 * nếu người dùng tiếp tục gõ khi PATCH đang bay (`editGeneration` tăng), chỉ nâng `base` lên DTO mới và giữ phần gõ thêm.
 * Input
 * Param: state — trạng thái hiện tại lúc response về.
 * Param: savedDto — DTO trả về từ backend sau PATCH thành công.
 * Param: sentGeneration — `editGeneration` lúc yêu cầu PATCH được phát đi.
 * Output: trạng thái sau khi hoàn tất lưu CAS.
 */
export function completeDashboardSaveSuccess(
  state: DashboardEditorState,
  savedDto: DashboardDto,
  sentGeneration: number,
): DashboardEditorState {
  const hasNewerLocalEdits = state.editGeneration !== sentGeneration;
  if (hasNewerLocalEdits) {
    const dirty = computeDashboardChangedFields(extractDashboardDraftContent(savedDto), state.working).length > 0;
    return {
      ...state,
      base: savedDto,
      dirty,
      inFlightSave: null,
      conflict: null,
      serverAhead: null,
      uncertainSave: false,
      lastCommitNotice:
        `Đã lưu revision ${savedDto.revision}. Các thao tác bạn vừa chỉnh thêm trong lúc gửi vẫn được giữ nguyên để lưu tiếp.`,
    };
  }

  return {
    base: savedDto,
    working: extractDashboardDraftContent(savedDto),
    editGeneration: state.editGeneration + 1,
    dirty: false,
    inFlightSave: null,
    conflict: null,
    serverAhead: null,
    uncertainSave: false,
    lastCommitNotice: `Đã lưu dashboard "${savedDto.name}" (revision ${savedDto.revision}).`,
  };
}

/**
 * Chuyển sang trạng thái xung đột `412 VERSION_CONFLICT` trong lúc giữ nguyên bản nháp cục bộ
 * và chờ nạp snapshot mới nhất từ server để đối chiếu.
 * Input
 * Param: state — trạng thái hiện tại.
 * Param: currentRevisionFrom412 — `currentRevision` trích từ ErrorEnvelope 412 (nếu có).
 * Output: trạng thái xung đột với `loadingServer = true`.
 */
export function failDashboardSaveConflict(
  state: DashboardEditorState,
  currentRevisionFrom412: number | null,
): DashboardEditorState {
  return {
    ...state,
    inFlightSave: null,
    uncertainSave: false,
    conflict: {
      baseRevision: state.base?.revision ?? 0,
      currentRevisionFrom412,
      serverSnapshot: state.conflict?.serverSnapshot ?? state.serverAhead?.snapshot ?? null,
      loadingServer: true,
      fetchError: null,
    },
    lastCommitNotice: null,
  };
}

/**
 * Ghi nhận lỗi khi tự động refetch bản server sau lỗi 412 so sánh.
 * Input
 * Param: state — trạng thái đang có `conflict`.
 * Param: errorMessage — thông báo lỗi đọc GET.
 * Output: trạng thái cập nhật `fetchError` để người dùng bấm thử lại.
 */
export function failDashboardSaveConflictFetch(
  state: DashboardEditorState,
  errorMessage: string,
): DashboardEditorState {
  if (!state.conflict) return state;
  return {
    ...state,
    conflict: {
      ...state.conflict,
      loadingServer: false,
      fetchError: errorMessage,
    },
  };
}

/**
 * Đánh dấu kết quả lưu không chắc chắn (mất phản hồi 200, timeout, 428 hoặc 503) để UI khóa ghi đè mù
 * và nhắc người dùng đối soát bằng GET trước khi gửi lại PATCH.
 * Input
 * Param: state — trạng thái hiện tại.
 * Output: trạng thái bật `uncertainSave = true` và giữ nguyên bản nháp.
 */
export function failDashboardSaveUncertain(state: DashboardEditorState): DashboardEditorState {
  return {
    ...state,
    inFlightSave: null,
    uncertainSave: true,
  };
}

/**
 * Mở panel đối chiếu thủ công khi có thông báo WS `serverAhead` trên bản nháp đang chỉnh.
 * Input
 * Param: state — trạng thái đang có `serverAhead`.
 * Output: trạng thái chuyển `serverAhead` sang `conflict` để người dùng xem diff chi tiết.
 */
export function openDashboardConflictFromServerAhead(state: DashboardEditorState): DashboardEditorState {
  if (!state.serverAhead) return state;
  return {
    ...state,
    conflict: {
      baseRevision: state.base?.revision ?? 0,
      currentRevisionFrom412: state.serverAhead.revision,
      serverSnapshot: state.serverAhead.snapshot,
      loadingServer: state.serverAhead.snapshot === null,
      fetchError: null,
    },
  };
}

/**
 * Sao chép riêng phần `name` hoặc `widgets` từ bản server mới nhất vào bản nháp cục bộ.
 * Input
 * Param: state — trạng thái đang có snapshot server trong `conflict` hoặc `serverAhead`.
 * Param: field — trường cần chép từ server (`name` hoặc `widgets`).
 * Output: trạng thái với `working[field]` cập nhật theo server.
 */
export function applyServerFieldToDashboardDraft(
  state: DashboardEditorState,
  field: 'name' | 'widgets',
): DashboardEditorState {
  const snapshot = state.conflict?.serverSnapshot ?? state.serverAhead?.snapshot;
  if (!snapshot) return state;

  const nextWorking: DashboardDraftContent = {
    name: field === 'name' ? snapshot.name : state.working.name,
    widgets: field === 'widgets' ? snapshot.widgets.map(cloneWidget) : state.working.widgets,
  };
  const dirty = state.base
    ? computeDashboardChangedFields(extractDashboardDraftContent(state.base), nextWorking).length > 0
    : true;

  return {
    ...state,
    working: nextWorking,
    editGeneration: state.editGeneration + 1,
    dirty,
    lastCommitNotice:
      field === 'name'
        ? `Đã chép Tên Dashboard từ bản Server (revision ${snapshot.revision}) vào nháp.`
        : `Đã chép danh sách Widget từ bản Server (revision ${snapshot.revision}) vào nháp.`,
  };
}

/**
 * Đưa `base` lên revision server mới nhất nhưng vẫn giữ nguyên `working` để người dùng rà soát lại trước khi tự bấm Lưu CAS.
 * Không tự động gửi `PATCH` để tránh ghi đè ngoài ý muốn (`FEAT-TN-022` §8.4).
 * Input
 * Param: state — trạng thái đang có `conflict.serverSnapshot` hoặc `serverAhead.snapshot`.
 * Output: trạng thái sẵn sàng gửi `If-Match` theo revision server mới.
 */
export function advanceDashboardBaseToServer(state: DashboardEditorState): DashboardEditorState {
  const snapshot = state.conflict?.serverSnapshot ?? state.serverAhead?.snapshot;
  if (!snapshot) return state;

  const dirty = computeDashboardChangedFields(extractDashboardDraftContent(snapshot), state.working).length > 0;
  return {
    ...state,
    base: snapshot,
    dirty,
    conflict: null,
    serverAhead: null,
    uncertainSave: false,
    lastCommitNotice:
      `Đã chuyển đích If-Match lên revision ${snapshot.revision}. Hãy kiểm tra bản nháp và bấm "Lưu Dashboard" để xác nhận ghi đè.`,
  };
}

/**
 * Hủy toàn bộ thay đổi cục bộ và khôi phục bản nháp khớp hoàn toàn bản Server mới nhất.
 * Input
 * Param: state — trạng thái hiện tại.
 * Output: trạng thái sạch khớp `serverSnapshot` (hoặc `state.base`).
 */
export function discardDashboardDraftToServer(state: DashboardEditorState): DashboardEditorState {
  const target = state.conflict?.serverSnapshot ?? state.serverAhead?.snapshot ?? state.base;
  if (!target) return state;
  return {
    base: target,
    working: extractDashboardDraftContent(target),
    editGeneration: state.editGeneration + 1,
    dirty: false,
    inFlightSave: null,
    conflict: null,
    serverAhead: null,
    uncertainSave: false,
    lastCommitNotice: `Đã bỏ nháp cục bộ và nạp bản Server (revision ${target.revision}).`,
  };
}

/**
 * Đóng panel đối chiếu nhưng giữ bản nháp và yêu cầu đối chiếu để tránh lưu lại trên revision cũ.
 * Input
 * Param: state — trạng thái đang mở `conflict`.
 * Output: trạng thái đóng `conflict` mà không mất dữ liệu đang soạn.
 */
export function dismissDashboardConflictComparison(state: DashboardEditorState): DashboardEditorState {
  const conflict = state.conflict;
  if (!conflict) return state;
  return {
    ...state,
    conflict: null,
    serverAhead: {
      revision: conflict.serverSnapshot?.revision ?? conflict.currentRevisionFrom412 ?? conflict.baseRevision,
      snapshot: conflict.serverSnapshot,
    },
    lastCommitNotice: 'Đã đóng bảng so sánh xung đột; bản nháp cục bộ vẫn được giữ nguyên.',
  };
}
