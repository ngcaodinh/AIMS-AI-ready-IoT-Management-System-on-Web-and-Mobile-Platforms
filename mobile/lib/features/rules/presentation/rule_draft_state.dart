import '../../auth/data/workspace_transport.dart';
import '../data/rule_draft_models.dart';
import '../data/rule_draft_validator.dart';

/// Snapshot của request PATCH đang bay dùng bảo toàn chỉnh sửa mới hơn (`RC-CAS-006`).
final class InFlightRuleSave {
  /// Lưu bản đã gửi, revision kỳ vọng và thế hệ chỉnh sửa tại thời điểm bấm Save.
  /// Input
  /// Param: submittedDraft — bản nháp đã gửi lên server.
  /// Param: submittedRevision — aggregate revision đã đưa vào `If-Match`.
  /// Param: submittedEditGeneration — thế hệ chỉnh sửa lúc bắt đầu gửi request.
  const InFlightRuleSave({
    required this.submittedDraft,
    required this.submittedRevision,
    required this.submittedEditGeneration,
  });

  final RuleDraftContent submittedDraft;
  final int submittedRevision;
  final int submittedEditGeneration;
}

/// Trạng thái đối chiếu xung đột 412 `VERSION_CONFLICT` (`FEAT-TN-022` §8.4).
final class RuleConflictState {
  /// Khởi tạo trạng thái conflict bất biến, giữ bản 412 và kết quả GET server mới nhất.
  /// Input
  /// Param: currentRevisionFrom412 — `details.currentRevision` trả về trong lỗi 412.
  /// Param: serverSnapshot — bản authoritative tải từ `GET /api/v1/rules/{id}/draft`.
  /// Param: loadingServer — true khi đang tải `serverSnapshot`.
  /// Param: fetchError — thông báo lỗi nếu việc tải `serverSnapshot` thất bại.
  const RuleConflictState({
    required this.currentRevisionFrom412,
    required this.serverSnapshot,
    required this.loadingServer,
    required this.fetchError,
  });

  final int? currentRevisionFrom412;
  final RuleDraft? serverSnapshot;
  final bool loadingServer;
  final String? fetchError;

  /// Tạo bản sao cập nhật một phần trạng thái conflict.
  /// Input
  /// Param: currentRevisionFrom412 — revision mới từ lỗi 412.
  /// Param: serverSnapshot — bản server mới nhất.
  /// Param: loadingServer — trạng thái đang tải server snapshot.
  /// Param: fetchError — lỗi tải server snapshot (dùng hàm bọc hoặc cờ xóa rõ ràng).
  /// Output: `RuleConflictState` mới.
  RuleConflictState copyWith({
    int? currentRevisionFrom412,
    RuleDraft? serverSnapshot,
    bool? loadingServer,
    String? fetchError,
    bool clearFetchError = false,
  }) => RuleConflictState(
    currentRevisionFrom412:
        currentRevisionFrom412 ?? this.currentRevisionFrom412,
    serverSnapshot: serverSnapshot ?? this.serverSnapshot,
    loadingServer: loadingServer ?? this.loadingServer,
    fetchError: clearFetchError ? null : (fetchError ?? this.fetchError),
  );
}

/// Trạng thái đối chiếu từng action giữa bản cục bộ và bản server theo UUID ổn định.
enum RuleActionDiffStatus {
  unchanged,
  modified,
  reordered,
  localOnly,
  serverOnly,
}

/// Một dòng diff của action trong bảng so sánh 412 (`FEAT-TN-022` §8.4).
final class RuleActionDiffEntry {
  /// Khởi tạo bản ghi so sánh cho một UUID action.
  /// Input
  /// Param: id — UUID ổn định của action.
  /// Param: status — loại khác biệt (`unchanged`, `modified`, `reordered`, `localOnly`, `serverOnly`).
  /// Param: localIndex — vị trí 0-based trong bản cục bộ nếu có.
  /// Param: serverIndex — vị trí 0-based trong bản server nếu có.
  /// Param: localAction — action ở bản cục bộ nếu có.
  /// Param: serverAction — action ở bản server nếu có.
  const RuleActionDiffEntry({
    required this.id,
    required this.status,
    required this.localIndex,
    required this.serverIndex,
    required this.localAction,
    required this.serverAction,
  });

  final String id;
  final RuleActionDiffStatus status;
  final int? localIndex;
  final int? serverIndex;
  final RuleAction? localAction;
  final RuleAction? serverAction;
}

/// Báo cáo khác biệt đầy đủ giữa `working` và `serverSnapshot` sau 412.
final class RuleConflictDiffReport {
  /// Khởi tạo báo cáo diff bất biến theo 5 top-level field và danh sách action UUID.
  /// Input
  /// Param: changedFields — danh sách field khác nhau theo thứ tự quy chuẩn.
  /// Param: nameChanged — true nếu `name` khác nhau.
  /// Param: triggerChanged — true nếu `trigger` khác nhau.
  /// Param: conditionsChanged — true nếu `conditions` khác nhau.
  /// Param: actionsChanged — true nếu `actions` khác nhau.
  /// Param: policyChanged — true nếu `policy` khác nhau.
  /// Param: actionEntries — đối chiếu từng action theo UUID ổn định và vị trí.
  RuleConflictDiffReport({
    required List<RuleDiffField> changedFields,
    required this.nameChanged,
    required this.triggerChanged,
    required this.conditionsChanged,
    required this.actionsChanged,
    required this.policyChanged,
    required List<RuleActionDiffEntry> actionEntries,
  }) : changedFields = List.unmodifiable(changedFields),
       actionEntries = List.unmodifiable(actionEntries);

  final List<RuleDiffField> changedFields;
  final bool nameChanged;
  final bool triggerChanged;
  final bool conditionsChanged;
  final bool actionsChanged;
  final bool policyChanged;
  final List<RuleActionDiffEntry> actionEntries;
}

/// Trạng thái bất biến của trình soạn thảo RuleDraft tách biệt `base`, `working`, `submitted` và `server`.
final class RuleEditorState {
  /// Khởi tạo snapshot trạng thái editor.
  /// Input
  /// Param: base — bản server đang làm chuẩn (`null` khi tạo Rule mới).
  /// Param: working — bản nháp người dùng đang chỉnh sửa trong RAM.
  /// Param: editGeneration — bộ đếm đơn điệu mỗi lần người dùng thay đổi `working`.
  /// Param: dirty — true khi `working` khác `base` hoặc đang tạo mới.
  /// Param: inFlightSave — snapshot PATCH đang gửi để chống mất input nhập trong lúc lưu.
  /// Param: conflict — trạng thái so sánh xung đột 412 đang mở.
  /// Param: unsupportedSchemaVersion — giá trị `schemaVersion` lạ nếu backend vượt v1.
  /// Param: lastCommitNotice — thông báo sau khi lưu/reapply thành công.
  /// Param: uncertainSave — true khi gặp 428, mất kết nối hoặc 503 chưa rõ kết quả commit.
  /// Param: stateConflictMessage — thông báo khi server trả 409 (`RULE_STATE_CONFLICT` / `REVISION_LIMIT_REACHED`).
  const RuleEditorState({
    required this.base,
    required this.working,
    required this.editGeneration,
    required this.dirty,
    required this.inFlightSave,
    required this.conflict,
    required this.unsupportedSchemaVersion,
    required this.lastCommitNotice,
    required this.uncertainSave,
    this.stateConflictMessage,
  });

  final RuleDraft? base;
  final RuleDraftContent working;
  final int editGeneration;
  final bool dirty;
  final InFlightRuleSave? inFlightSave;
  final RuleConflictState? conflict;
  final Object? unsupportedSchemaVersion;
  final String? lastCommitNotice;
  final bool uncertainSave;
  final String? stateConflictMessage;

  /// True khi rule đã `ARCHIVED` hoặc dùng `schemaVersion` mới hơn client hỗ trợ.
  bool get isReadOnly =>
      base?.status == RuleStatus.archived || unsupportedSchemaVersion != null;

  /// Khởi tạo state cho Rule mới chưa lưu (`base == null`).
  /// Input
  /// Param: defaultName — tên mặc định ban đầu.
  /// Param: editGeneration — thế hệ bắt đầu (giữ tăng dần khi purge/reset).
  /// Output: `RuleEditorState` mới sạch.
  factory RuleEditorState.initial({
    String defaultName = 'Rule mới',
    int editGeneration = 0,
  }) => RuleEditorState(
    base: null,
    working: RuleDraftContent.initial(defaultName: defaultName),
    editGeneration: editGeneration,
    dirty: false,
    inFlightSave: null,
    conflict: null,
    unsupportedSchemaVersion: null,
    lastCommitNotice: null,
    uncertainSave: false,
    stateConflictMessage: null,
  );
}

/// Xóa sạch toàn bộ dữ liệu draft trong RAM khi đổi workspace, đổi phiên hoặc mất quyền (404/403).
/// Input
/// Param: previousGeneration — thế hệ chỉnh sửa trước đó để không quay ngược bộ đếm.
/// Output: `RuleEditorState` trống hoàn toàn.
RuleEditorState purgeRuleEditorState([int previousGeneration = 0]) =>
    RuleEditorState.initial(editGeneration: previousGeneration + 1);

/// Nạp kết quả `GET /api/v1/rules/{id}/draft` vào editor; giữ `working` nếu đang so sánh 412.
/// Input
/// Param: state — trạng thái hiện tại.
/// Param: dto — `RuleDraft` vừa tải từ server.
/// Param: preserveWorking — true khi tải `serverSnapshot` để đối chiếu 412.
/// Output: `RuleEditorState` đã cập nhật.
RuleEditorState applyLoadedRuleDraft(
  RuleEditorState state,
  RuleDraft dto, {
  bool preserveWorking = false,
}) {
  if (!preserveWorking) {
    return RuleEditorState(
      base: dto,
      working: dto.content,
      editGeneration: state.editGeneration + 1,
      dirty: false,
      inFlightSave: null,
      conflict: null,
      unsupportedSchemaVersion: null,
      lastCommitNotice: null,
      uncertainSave: false,
      stateConflictMessage: null,
    );
  }
  final nextConflict = state.conflict?.copyWith(
    serverSnapshot: dto,
    loadingServer: false,
    clearFetchError: true,
  );
  final base = state.base;
  final dirty =
      base == null ||
      computeChangedRuleFields(base.content, state.working).isNotEmpty;
  return RuleEditorState(
    base: state.base,
    working: state.working,
    editGeneration: state.editGeneration,
    dirty: dirty,
    inFlightSave: state.inFlightSave,
    conflict: nextConflict,
    unsupportedSchemaVersion: null,
    lastCommitNotice: state.lastCommitNotice,
    uncertainSave: false,
    stateConflictMessage: null,
  );
}

/// Đánh dấu bản đọc dùng `schemaVersion != 1` để khóa nút lưu và không làm mất field mới.
/// Input
/// Param: state — trạng thái hiện tại.
/// Param: observedVersion — giá trị `schemaVersion` server trả về.
/// Output: `RuleEditorState` chỉ đọc an toàn.
RuleEditorState markUnsupportedRuleSchema(
  RuleEditorState state,
  Object? observedVersion,
) {
  return RuleEditorState(
    base: null,
    working: RuleDraftContent.initial(),
    editGeneration: state.editGeneration + 1,
    dirty: false,
    inFlightSave: null,
    conflict: null,
    unsupportedSchemaVersion: observedVersion,
    lastCommitNotice: null,
    uncertainSave: false,
    stateConflictMessage: null,
  );
}

/// Áp dụng chỉnh sửa mới vào `working` và tăng `editGeneration` (`FEAT-TN-022` §8.4).
/// Input
/// Param: state — trạng thái hiện tại.
/// Param: updater — hàm thuần tạo `RuleDraftContent` mới.
/// Output: state mới với `dirty` tính chính xác theo `base`.
RuleEditorState applyWorkingRuleEdit(
  RuleEditorState state,
  RuleDraftContent Function(RuleDraftContent current) updater,
) {
  if (state.isReadOnly) return state;
  final nextWorking = updater(state.working);
  final base = state.base;
  final nextDirty =
      base == null ||
      computeChangedRuleFields(base.content, nextWorking).isNotEmpty;
  return RuleEditorState(
    base: state.base,
    working: nextWorking,
    editGeneration: state.editGeneration + 1,
    dirty: nextDirty,
    inFlightSave: state.inFlightSave,
    conflict: state.conflict,
    unsupportedSchemaVersion: state.unsupportedSchemaVersion,
    lastCommitNotice: null,
    uncertainSave: state.uncertainSave,
    stateConflictMessage: null,
  );
}

/// Ghi nhận bắt đầu gửi `PATCH /api/v1/rules/{id}/draft` cùng `submittedEditGeneration`.
/// Input
/// Param: state — trạng thái hiện tại trước khi gửi PATCH.
/// Output: state có `inFlightSave` hoặc giữ nguyên nếu chưa có `base`.
RuleEditorState beginRulePatchSave(RuleEditorState state) {
  final base = state.base;
  if (base == null) return state;
  return RuleEditorState(
    base: base,
    working: state.working,
    editGeneration: state.editGeneration,
    dirty: state.dirty,
    inFlightSave: InFlightRuleSave(
      submittedDraft: state.working,
      submittedRevision: base.revision,
      submittedEditGeneration: state.editGeneration,
    ),
    conflict: state.conflict,
    unsupportedSchemaVersion: state.unsupportedSchemaVersion,
    lastCommitNotice: null,
    uncertainSave: false,
    stateConflictMessage: null,
  );
}

/// Xử lý kết quả 200/201 thành công: cập nhật `base`, nhưng giữ nguyên chỉnh sửa mới phát sinh khi đang lưu (`RC-CAS-006`).
/// Input
/// Param: state — trạng thái editor hiện tại.
/// Param: savedDto — `RuleDraft` mới nhất từ backend.
/// Output: `RuleEditorState` đã cập nhật `base` và bảo toàn phần người dùng vừa gõ thêm.
RuleEditorState commitRuleSaveSuccess(
  RuleEditorState state,
  RuleDraft savedDto,
) {
  final currentBase = state.base;
  if (currentBase != null && savedDto.revision < currentBase.revision) {
    return RuleEditorState(
      base: state.base,
      working: state.working,
      editGeneration: state.editGeneration,
      dirty: state.dirty,
      inFlightSave: null,
      conflict: state.conflict,
      unsupportedSchemaVersion: state.unsupportedSchemaVersion,
      lastCommitNotice: state.lastCommitNotice,
      uncertainSave: state.uncertainSave,
      stateConflictMessage: state.stateConflictMessage,
    );
  }
  final submitted = state.inFlightSave;
  final editedDuringFlight =
      submitted != null &&
      state.editGeneration != submitted.submittedEditGeneration;
  if (!editedDuringFlight) {
    return RuleEditorState(
      base: savedDto,
      working: savedDto.content,
      editGeneration: state.editGeneration,
      dirty: false,
      inFlightSave: null,
      conflict: null,
      unsupportedSchemaVersion: null,
      lastCommitNotice: null,
      uncertainSave: false,
      stateConflictMessage: null,
    );
  }
  final stillDirty =
      computeChangedRuleFields(savedDto.content, state.working).isNotEmpty;
  return RuleEditorState(
    base: savedDto,
    working: state.working,
    editGeneration: state.editGeneration,
    dirty: stillDirty,
    inFlightSave: null,
    conflict: null,
    unsupportedSchemaVersion: null,
    lastCommitNotice: stillDirty
        ? 'Đã lưu phiên bản gửi trước tại revision ${savedDto.revision}; các thay đổi bạn vừa nhập tiếp vẫn được giữ là bản nháp chưa lưu.'
        : null,
    uncertainSave: false,
    stateConflictMessage: null,
  );
}

/// Xử lý thất bại khi lưu draft: giữ nguyên `working`, mở conflict 412, gắn `uncertainSave` khi 428/503/mạng, hoặc báo 409.
/// Input
/// Param: state — trạng thái editor hiện tại.
/// Param: error — ngoại lệ từ repository hoặc transport.
/// Output: `RuleEditorState` bảo toàn toàn bộ thay đổi cục bộ.
RuleEditorState handleRuleSaveFailure(RuleEditorState state, Object error) {
  if (error is WorkspaceFailure) {
    if (error.status == 412 && error.code == 'VERSION_CONFLICT') {
      return RuleEditorState(
        base: state.base,
        working: state.working,
        editGeneration: state.editGeneration,
        dirty: state.dirty,
        inFlightSave: null,
        conflict: RuleConflictState(
          currentRevisionFrom412: error.currentRevision,
          serverSnapshot: state.conflict?.serverSnapshot,
          loadingServer: true,
          fetchError: null,
        ),
        unsupportedSchemaVersion: state.unsupportedSchemaVersion,
        lastCommitNotice: state.lastCommitNotice,
        uncertainSave: false,
        stateConflictMessage: null,
      );
    }
    if (error.status == 428 ||
        error.status == 503 ||
        error.code == 'NETWORK_UNAVAILABLE' ||
        error.code == 'SERVICE_UNAVAILABLE' ||
        error.code == 'AUDIT_UNAVAILABLE') {
      return RuleEditorState(
        base: state.base,
        working: state.working,
        editGeneration: state.editGeneration,
        dirty: state.dirty,
        inFlightSave: null,
        conflict: state.conflict,
        unsupportedSchemaVersion: state.unsupportedSchemaVersion,
        lastCommitNotice: null,
        uncertainSave: true,
        stateConflictMessage: null,
      );
    }
    if (error.status == 409 &&
        (error.code == 'RULE_STATE_CONFLICT' ||
            error.code == 'REVISION_LIMIT_REACHED')) {
      final message = error.code == 'REVISION_LIMIT_REACHED'
          ? 'Rule đã chạm giới hạn revision tối đa của hệ thống (409 REVISION_LIMIT_REACHED); không thể lưu thêm.'
          : 'Rule đang ở trạng thái ARCHIVED trên server (409 RULE_STATE_CONFLICT); hãy tải lại bản mới nhất.';
      return RuleEditorState(
        base: state.base,
        working: state.working,
        editGeneration: state.editGeneration,
        dirty: state.dirty,
        inFlightSave: null,
        conflict: state.conflict,
        unsupportedSchemaVersion: state.unsupportedSchemaVersion,
        lastCommitNotice: null,
        uncertainSave: false,
        stateConflictMessage: message,
      );
    }
  }
  return RuleEditorState(
    base: state.base,
    working: state.working,
    editGeneration: state.editGeneration,
    dirty: state.dirty,
    inFlightSave: null,
    conflict: state.conflict,
    unsupportedSchemaVersion: state.unsupportedSchemaVersion,
    lastCommitNotice: state.lastCommitNotice,
    uncertainSave: error is! WorkspaceFailure,
    stateConflictMessage: null,
  );
}

/// Ghi nhận lỗi khi tải `serverSnapshot` sau 412 để người dùng có thể bấm Thử lại mà không mất draft.
/// Input
/// Param: state — trạng thái đang mở `conflict`.
/// Param: message — thông điệp lỗi an toàn.
/// Output: `RuleEditorState` giữ nguyên `working` và tắt spinner `loadingServer`.
RuleEditorState markRuleConflictFetchFailed(
  RuleEditorState state,
  String message,
) {
  final conflict = state.conflict;
  if (conflict == null) return state;
  return RuleEditorState(
    base: state.base,
    working: state.working,
    editGeneration: state.editGeneration,
    dirty: state.dirty,
    inFlightSave: state.inFlightSave,
    conflict: conflict.copyWith(loadingServer: false, fetchError: message),
    unsupportedSchemaVersion: state.unsupportedSchemaVersion,
    lastCommitNotice: state.lastCommitNotice,
    uncertainSave: state.uncertainSave,
    stateConflictMessage: state.stateConflictMessage,
  );
}

/// Áp dụng lựa chọn từng trường (`server` hoặc `working`) từ bảng đối chiếu 412 vào `working`.
/// Input
/// Param: state — trạng thái đang có `conflict.serverSnapshot`.
/// Param: field — trường cần cập nhật (`name`, `trigger`, `conditions`, `actions`, `policy`).
/// Param: useServer — true để lấy giá trị từ `serverSnapshot`, false để giữ nguyên `working`.
/// Output: `RuleEditorState` đã cập nhật `working` và `dirty`.
RuleEditorState applyConflictFieldResolution(
  RuleEditorState state,
  RuleDiffField field, {
  required bool useServer,
}) {
  final server = state.conflict?.serverSnapshot;
  if (!useServer || server == null) return state;
  final nextWorking = switch (field) {
    RuleDiffField.name => state.working.copyWith(name: server.content.name),
    RuleDiffField.trigger =>
      state.working.copyWith(trigger: server.content.trigger),
    RuleDiffField.conditions =>
      state.working.copyWith(conditions: server.content.conditions),
    RuleDiffField.actions =>
      state.working.copyWith(actions: server.content.actions),
    RuleDiffField.policy =>
      state.working.copyWith(policy: server.content.policy),
  };
  final base = state.base;
  final dirty =
      base == null ||
      computeChangedRuleFields(base.content, nextWorking).isNotEmpty;
  return RuleEditorState(
    base: state.base,
    working: nextWorking,
    editGeneration: state.editGeneration + 1,
    dirty: dirty,
    inFlightSave: state.inFlightSave,
    conflict: state.conflict,
    unsupportedSchemaVersion: state.unsupportedSchemaVersion,
    lastCommitNotice: null,
    uncertainSave: state.uncertainSave,
    stateConflictMessage: state.stateConflictMessage,
  );
}

/// Chuyển `base` sang `serverSnapshot` sau khi người dùng đã đối chiếu 412, giữ `working` để bấm Lưu tường minh.
/// Input
/// Param: state — trạng thái đang có `conflict.serverSnapshot`.
/// Output: state có `base = serverSnapshot`, đóng bảng conflict, giữ nguyên `working`.
RuleEditorState reapplyWorkingOntoServerSnapshot(RuleEditorState state) {
  final server = state.conflict?.serverSnapshot;
  if (server == null) return state;
  final dirty =
      computeChangedRuleFields(server.content, state.working).isNotEmpty;
  return RuleEditorState(
    base: server,
    working: state.working,
    editGeneration: state.editGeneration,
    dirty: dirty,
    inFlightSave: null,
    conflict: null,
    unsupportedSchemaVersion: null,
    lastCommitNotice:
        'Đã chuyển nền đối chiếu sang revision ${server.revision}; kiểm tra lại và bấm "Lưu nháp" để ghi có chủ đích.',
    uncertainSave: false,
    stateConflictMessage: null,
  );
}

/// Hủy bỏ toàn bộ thay đổi cục bộ sau xác nhận hai bước và đồng bộ sạch với bản server mới nhất.
/// Input
/// Param: state — trạng thái hiện tại.
/// Output: state đồng bộ sạch với `serverSnapshot` hoặc `base`.
RuleEditorState discardWorkingToServerSnapshot(RuleEditorState state) {
  final target = state.conflict?.serverSnapshot ?? state.base;
  if (target == null) return purgeRuleEditorState(state.editGeneration);
  return applyLoadedRuleDraft(state, target, preserveWorking: false);
}

/// Đóng bảng đối chiếu 412 nhưng giữ nguyên `base` và `working` để tiếp tục chỉnh tay.
/// Input
/// Param: state — trạng thái editor hiện tại.
/// Output: state không còn `conflict` mở.
RuleEditorState cancelRuleConflictComparison(RuleEditorState state) =>
    RuleEditorState(
      base: state.base,
      working: state.working,
      editGeneration: state.editGeneration,
      dirty: state.dirty,
      inFlightSave: state.inFlightSave,
      conflict: null,
      unsupportedSchemaVersion: state.unsupportedSchemaVersion,
      lastCommitNotice: state.lastCommitNotice,
      uncertainSave: state.uncertainSave,
      stateConflictMessage: state.stateConflictMessage,
    );

/// Tính báo cáo khác biệt giữa `working` và `server`, đối chiếu `actions` theo UUID ổn định và vị trí.
/// Input
/// Param: working — bản nháp hiện tại của người dùng.
/// Param: server — bản authoritative vừa tải từ server.
/// Output: `RuleConflictDiffReport` chi tiết theo từng mục và từng action UUID.
RuleConflictDiffReport computeRuleConflictDiff(
  RuleDraftContent working,
  RuleDraftContent server,
) {
  final changedFields = computeChangedRuleFields(server, working);
  final changedSet = changedFields.toSet();
  final serverById = <String, ({int index, RuleAction action})>{};
  for (var i = 0; i < server.actions.length; i++) {
    final action = server.actions[i];
    serverById[action.id.toLowerCase()] = (index: i, action: action);
  }
  final seenServerIds = <String>{};
  final actionEntries = <RuleActionDiffEntry>[];

  for (var i = 0; i < working.actions.length; i++) {
    final localAction = working.actions[i];
    final key = localAction.id.toLowerCase();
    final matched = serverById[key];
    if (matched == null) {
      actionEntries.add(
        RuleActionDiffEntry(
          id: localAction.id,
          status: RuleActionDiffStatus.localOnly,
          localIndex: i,
          serverIndex: null,
          localAction: localAction,
          serverAction: null,
        ),
      );
      continue;
    }
    seenServerIds.add(key);
    final sameContent = canonicalRuleJsonEqual(
      localAction.toJson(),
      matched.action.toJson(),
    );
    final sameOrder = i == matched.index;
    final status = !sameContent
        ? RuleActionDiffStatus.modified
        : !sameOrder
        ? RuleActionDiffStatus.reordered
        : RuleActionDiffStatus.unchanged;
    actionEntries.add(
      RuleActionDiffEntry(
        id: localAction.id,
        status: status,
        localIndex: i,
        serverIndex: matched.index,
        localAction: localAction,
        serverAction: matched.action,
      ),
    );
  }

  for (var i = 0; i < server.actions.length; i++) {
    final serverAction = server.actions[i];
    final key = serverAction.id.toLowerCase();
    if (!seenServerIds.contains(key)) {
      actionEntries.add(
        RuleActionDiffEntry(
          id: serverAction.id,
          status: RuleActionDiffStatus.serverOnly,
          localIndex: null,
          serverIndex: i,
          localAction: null,
          serverAction: serverAction,
        ),
      );
    }
  }

  return RuleConflictDiffReport(
    changedFields: changedFields,
    nameChanged: changedSet.contains(RuleDiffField.name),
    triggerChanged: changedSet.contains(RuleDiffField.trigger),
    conditionsChanged: changedSet.contains(RuleDiffField.conditions),
    actionsChanged: changedSet.contains(RuleDiffField.actions),
    policyChanged: changedSet.contains(RuleDiffField.policy),
    actionEntries: actionEntries,
  );
}
