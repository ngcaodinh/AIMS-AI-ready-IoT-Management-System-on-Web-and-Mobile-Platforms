import type { LiveTemplateContext } from './templateApi.ts';
import { getTemplateApi } from './templateApi.ts';
import { WorkspaceApiError } from '../workspace/workspaceApi.ts';
import {
  attachExactDefaultNumberToken,
  attachExactSafeValueNumberToken,
  canonicalDecimalIdentity,
  getCommandSafeValueDescriptor,
  getStreamDefaultDescriptor,
  getStreamEnumDescriptors,
  hasLegacyNumericEnum,
  type DatastreamType,
  type StreamInputDto,
  type TemplateCommandDto,
  type TemplateDto as LiveTemplateDto,
  type TemplatePatchInput,
} from './templateContract.ts';
import {
  type FieldErrorItem,
  type TemplateCommandDraft,
  type TemplateDraftForm,
  type TemplateDto as EditorTemplateDto,
  type TemplateStreamDraft,
} from './templateMockApi.ts';

/**
 * Trạng thái nhập liệu giá trị mặc định scalar của một datastream trong chế độ live.
 */
export interface StreamDefaultInputState {
  present: boolean;
  text: string;
}

/**
 * Phân loại xung đột cấp trường/ngữ nghĩa phát sinh khi hòa giải bản nháp 412 mà không được tự động ép kiểu hoặc giữ lệnh mồ côi.
 */
export type DraftRebaseConflictKind =
  | 'safe_value_type_mismatch'
  | 'safe_value_domain_mismatch'
  | 'stream_dropped'
  | 'stream_not_writable'
  | 'writable_stream_missing_command'
  | 'writable_stream_converted_readonly';

/**
 * Mô tả một xung đột cụ thể sau hòa giải 412 để giao diện hiển thị rõ ràng và chặn gửi PATCH không hợp lệ.
 */
export interface DraftRebaseConflict {
  id: string;
  kind: DraftRebaseConflictKind;
  streamKey: string;
  commandLocalId: string | null;
  streamLocalId?: string | null;
  sourceStreamType?: DatastreamType;
  conflictingSafeValueText?: string;
  mergedStreamType?: DatastreamType;
  serverSafeValueText?: string;
  serverStreamDraft?: TemplateStreamDraft;
  serverDefaultState?: StreamDefaultInputState;
  message: string;
}

// Lưu kèm danh sách xung đột hòa giải theo tham chiếu form để `buildLiveDraftPatchPayload`/`validateLiveDraftBeforeSubmit` chặn mọi PATCH chưa xử lý xung đột.
const REBASE_CONFLICTS_BY_FORM = new WeakMap<TemplateDraftForm, readonly DraftRebaseConflict[]>();

/**
 * Kết quả hòa giải bản nháp cục bộ lên revision mới nhất của máy chủ sau phản hồi 412 VERSION_CONFLICT.
 */
export interface RebasedDraftState {
  form: TemplateDraftForm;
  streamDefaults: Record<string, StreamDefaultInputState>;
  baselineKey: string;
  conflicts: DraftRebaseConflict[];
}

/**
 * Chuyển `TemplateDto` chuẩn G1 sang cấu trúc `EditorTemplateDto` của trình chỉnh sửa WB-03
 * mà giữ nguyên kiểu trường, trạng thái gốc (`DRAFT`/`PUBLISHED`/`ARCHIVED`), `channelKind`, `direction`, `safeValue` và revision.
 * Input
 * Param: dto — template nhận từ API thật theo hợp đồng G1.
 * Output: bản ghi tương thích với form state của `TemplateEditor`.
 */
export function liveTemplateToEditorDto(dto: LiveTemplateDto): EditorTemplateDto {
  return {
    id: dto.id,
    workspaceId: dto.workspaceId,
    name: dto.name,
    model: dto.model,
    status: dto.status,
    schemaVersion: 1,
    revision: dto.revision,
    publishedVersion: null,
    createdAt: dto.createdAt,
    updatedAt: dto.updatedAt,
    streams: dto.streams.map(
      /** Ánh xạ StreamOutput chuẩn G1 sang dạng hiển thị của editor WB-03. */
      (stream) => ({
        key: stream.key,
        type: stream.type,
        channelKind: stream.channelKind,
        direction: stream.direction,
        unit: stream.unit ?? null,
        min: stream.min ?? null,
        max: stream.max ?? null,
        enumValues: getStreamEnumDescriptors(stream).map((desc) => desc.display),
      }),
    ),
    commands: dto.commands.map(
      /** Giữ nguyên capability `SET_VALUE` và `safeValue`. */
      (cmd) => ({ ...cmd }),
    ),
  };
}

/**
 * Chuyển dữ liệu đang nhập trong `TemplateDraftForm` và bảng `streamDefaults` sang payload
 * `StreamInputDto[]` và `TemplateCommandDto[]` theo đúng hợp đồng G1 (`channelKind` và `direction` độc lập, `default`, `safeValue`),
 * bảo toàn cả `default: ""` / toàn khoảng trắng lẫn token số nguyên thủy của trường ghi được.
 * Input
 * Param: form — dữ liệu biểu mẫu người dùng đang sửa.
 * Param: streamDefaults — bảng trạng thái `{ present, text }` của giá trị mặc định theo `localId`.
 * Output: danh sách streams và commands sẵn sàng gửi POST/PATCH lên backend.
 */
export function editorFormToWirePayload(
  form: TemplateDraftForm,
  streamDefaults: Readonly<Record<string, StreamDefaultInputState>>,
): {
  name: string;
  model: string;
  streams: StreamInputDto[];
  commands: TemplateCommandDto[];
} {
  const streams: StreamInputDto[] = form.streams.map(
    /** Chuyển từng stream draft sang `StreamInputDto` chuẩn G1 kèm `default` nếu có. */
    (stream) => {
      const next: StreamInputDto = {
        key: stream.key.trim(),
        type: stream.type,
        channelKind: stream.channelKind,
        direction: stream.direction,
      };
      if (stream.type === 'NUMBER') {
        const trimmedUnit = stream.unit.trim();
        next.unit = trimmedUnit.length > 0 ? trimmedUnit : null;
        if (stream.minText.trim() !== '') next.min = Number(stream.minText.trim());
        if (stream.maxText.trim() !== '') next.max = Number(stream.maxText.trim());
      }
      if (stream.type === 'ENUM') {
        next.enumValues = [...stream.enumValues];
      }
      const defaultState = streamDefaults[stream.localId] ?? { present: false, text: '' };
      if (defaultState.present) {
        if (stream.type === 'STRING') {
          next.default = defaultState.text;
        } else if (stream.type === 'ENUM') {
          if (defaultState.text !== '') next.default = defaultState.text;
        } else if (stream.type === 'NUMBER') {
          const trimmedDefault = defaultState.text.trim();
          if (trimmedDefault !== '') {
            const parsed = Number(trimmedDefault);
            if (canonicalDecimalIdentity(trimmedDefault) !== null && Number.isFinite(parsed)) {
              next.default = Object.is(parsed, -0) ? 0 : parsed;
              attachExactDefaultNumberToken(next, trimmedDefault);
            } else {
              next.default = trimmedDefault;
            }
          }
        } else if (stream.type === 'BOOLEAN') {
          const trimmedBool = defaultState.text.trim();
          if (trimmedBool !== '') {
            if (trimmedBool === 'true') next.default = true;
            else if (trimmedBool === 'false') next.default = false;
            else next.default = trimmedBool;
          }
        }
      }
      return next;
    },
  );
  const streamTypeByKey = new Map(
    streams.map(
      /** Ghi nhận kiểu dữ liệu theo khóa kênh để tuần tự hóa `safeValue` đúng kiểu JSON. */
      (stream) => [stream.key, stream.type] as const,
    ),
  );
  const commands: TemplateCommandDto[] = form.commands.map(
    /** Chuyển `safeValueText` thành kiểu scalar JSON khớp kênh đích và giữ nguyên token số chính xác. */
    (cmd) => {
      const targetKey = cmd.stream.trim();
      const targetType = streamTypeByKey.get(targetKey);
      let safeValue: number | boolean | string = cmd.safeValueText;
      let exactNumToken: string | null = null;
      if (targetType === 'NUMBER' && cmd.safeValueText.trim() !== '') {
        const trimmedSafe = cmd.safeValueText.trim();
        const parsed = Number(trimmedSafe);
        if (canonicalDecimalIdentity(trimmedSafe) !== null && Number.isFinite(parsed)) {
          safeValue = Object.is(parsed, -0) ? 0 : parsed;
          exactNumToken = trimmedSafe;
        }
      } else if (targetType === 'BOOLEAN') {
        if (cmd.safeValueText === 'true') safeValue = true;
        else if (cmd.safeValueText === 'false') safeValue = false;
      }
      const nextCmd: TemplateCommandDto = {
        type: 'SET_VALUE',
        stream: targetKey,
        safeValue,
      };
      if (exactNumToken !== null) {
        attachExactSafeValueNumberToken(nextCmd, exactNumToken);
      }
      return nextCmd;
    },
  );
  return {
    name: form.name.normalize('NFC').trim(),
    model: form.model.trim(),
    streams,
    commands,
  };
}

/**
 * Chuyển `LiveTemplateDto` thành `TemplateDraftForm` để đưa vào `TemplateEditor`.
 * Input
 * Param: dto — bản ghi template G1 từ API thật.
 * Output: dữ liệu form khớp state của trình chỉnh sửa WB-03 (giữ nguyên chuỗi số decimal lớn từ token).
 */
export function liveDtoToForm(dto: LiveTemplateDto): TemplateDraftForm {
  return {
    id: dto.id,
    name: dto.name,
    model: dto.model,
    status: dto.status,
    schemaVersion: 1,
    revision: dto.revision,
    publishedVersion: null,
    updatedAt: dto.updatedAt,
    streams: dto.streams.map(
      /** Giữ `localId` ổn định và lấy chuỗi hiển thị không làm tròn cho các thành viên enum. */
      (stream, index) => ({
        localId: `live-stream-${index}-${stream.key}`,
        key: stream.key,
        type: stream.type,
        channelKind: stream.channelKind,
        direction: stream.direction,
        unit: stream.unit ?? '',
        minText: stream.min === undefined ? '' : String(stream.min),
        maxText: stream.max === undefined ? '' : String(stream.max),
        enumValues: getStreamEnumDescriptors(stream).map((desc) => desc.display),
      }),
    ),
    commands: dto.commands.map(
      /** Chuyển capability `SET_VALUE` sang chuỗi điều khiển bảo toàn token số nguyên thủy. */
      (cmd, index) => ({
        localId: `live-cmd-${index}-${cmd.stream}`,
        type: 'SET_VALUE',
        stream: cmd.stream,
        safeValueText: getCommandSafeValueDescriptor(cmd).display,
      }),
    ),
  };
}

/**
 * Trích trạng thái `{ present, text }` của `default` theo `localId`,
 * phân biệt rõ trường vắng mặt (`present: false`) với chuỗi rỗng tường minh `""` (`present: true`).
 * Input
 * Param: dto — bản ghi template G1 từ API thật.
 * Output: bảng `StreamDefaultInputState` theo `localId`.
 */
export function extractStreamDefaults(dto: LiveTemplateDto): Record<string, StreamDefaultInputState> {
  const next: Record<string, StreamDefaultInputState> = {};
  dto.streams.forEach(
    /** Ghi nhận cả trường hợp `default: ""` lẫn giá trị số lớn chính xác. */
    (stream, index) => {
      const desc = getStreamDefaultDescriptor(stream);
      if (desc !== undefined) {
        next[`live-stream-${index}-${stream.key}`] = {
          present: true,
          text: desc.display,
        };
      }
    },
  );
  return next;
}

/**
 * Tuần tự hóa trạng thái các kênh và giá trị `default` thô (kể cả cờ `present`) để phát hiện thay đổi phần `streams` khi lưu PATCH.
 * Input
 * Param: streams — mảng datastream trên form.
 * Param: defaults — bảng trạng thái `{ present, text }` theo `localId`.
 * Output: chuỗi chuẩn phản ánh nguyên trạng các kênh hiện có.
 */
/**
 * Tuần tự hóa một datastream kèm trạng thái `default` theo chuẩn canonical wire để so sánh thay đổi từng kênh.
 * Input
 * Param: stream — dữ liệu kênh trên form.
 * Param: entry — trạng thái `{ present, text }` của giá trị mặc định scalar nếu có.
 * Output: chuỗi chuẩn đại diện một dòng stream (giữ nguyên chuỗi `STRING`/`ENUM`).
 */
function serializeSingleStreamState(
  stream: TemplateStreamDraft,
  entry: StreamDefaultInputState | undefined,
): string {
  const isNumeric = stream.type === 'NUMBER';
  const trimScalarDefault = stream.type === 'NUMBER' || stream.type === 'BOOLEAN';
  return JSON.stringify({
    key: stream.key.trim(),
    type: stream.type,
    channelKind: stream.channelKind,
    direction: stream.direction,
    unit: isNumeric ? stream.unit.trim() : stream.unit,
    minText: isNumeric ? stream.minText.trim() : stream.minText,
    maxText: isNumeric ? stream.maxText.trim() : stream.maxText,
    enumValues: stream.enumValues,
    defaultPresent: entry?.present ?? false,
    defaultText: trimScalarDefault ? (entry?.text ?? '').trim() : (entry?.text ?? ''),
  });
}

/**
 * Tuần tự hóa trạng thái các kênh và giá trị `default` thô (kể cả cờ `present`) để phát hiện thay đổi phần `streams` khi lưu PATCH.
 * Input
 * Param: streams — mảng datastream trên form.
 * Param: defaults — bảng trạng thái `{ present, text }` theo `localId`.
 * Output: chuỗi chuẩn phản ánh nguyên trạng các kênh hiện có.
 */
export function serializeStreamsState(
  streams: readonly TemplateStreamDraft[],
  defaults: Readonly<Record<string, StreamDefaultInputState>>,
): string {
  return JSON.stringify(
    streams.map(
      /** Gom từng kênh đã chuẩn hóa khoảng trắng biên theo wire contract; giữ nguyên `STRING`/`ENUM`. */
      (stream) => serializeSingleStreamState(stream, defaults[stream.localId]),
    ),
  );
}

/**
 * Tạo khóa danh tính có kiểu dữ liệu cho `safeValueText` dựa trên kiểu của kênh đích
 * để phân biệt boolean `true` (`b:true`) với chuỗi ENUM `"true"` (`s:true`) và số canonical (`n:...`).
 * Input
 * Param: safeValueText — chuỗi `safeValue` đang giữ trên form capability.
 * Param: targetType — kiểu dữ liệu của kênh đích trong danh sách stream tương ứng.
 * Output: chuỗi danh tính có tiền tố kiểu (`b:` / `n:` / `s:` / `raw:` / `u:`).
 */
function getTypedCommandSafeValueKey(
  safeValueText: string,
  targetType: DatastreamType | undefined,
): string {
  if (targetType === 'BOOLEAN') {
    if (safeValueText === 'true') return 'b:true';
    if (safeValueText === 'false') return 'b:false';
    return `raw:${safeValueText}`;
  }
  if (targetType === 'NUMBER') {
    const trimmed = safeValueText.trim();
    if (trimmed !== '') {
      const parsed = Number(trimmed);
      const canonical = canonicalDecimalIdentity(trimmed);
      if (canonical !== null && Number.isFinite(parsed)) {
        return `n:${canonical}`;
      }
    }
    return `raw:${safeValueText}`;
  }
  if (targetType === 'ENUM' || targetType === 'STRING') {
    return `s:${safeValueText}`;
  }
  return `u:${safeValueText}`;
}

/**
 * Tuần tự hóa một capability `SET_VALUE` kèm khóa danh tính có kiểu theo schema stream đích.
 * Input
 * Param: cmd — dữ liệu capability `SET_VALUE` trên form.
 * Param: targetType — kiểu dữ liệu của kênh đích nếu đã biết để phân biệt kiểu `safeValue`.
 * Output: chuỗi chuẩn đại diện một dòng capability cùng kiểu giá trị an toàn.
 */
function serializeSingleCommandState(
  cmd: TemplateCommandDraft,
  targetType: DatastreamType | undefined,
): string {
  const targetStream = cmd.stream.trim();
  return JSON.stringify({
    type: cmd.type,
    stream: targetStream,
    safeValueText: cmd.safeValueText,
    safeValueTypedKey: getTypedCommandSafeValueKey(cmd.safeValueText, targetType),
  });
}

/**
 * Tuần tự hóa danh sách capability `SET_VALUE` để phát hiện thay đổi phần `commands` (kể cả đổi kiểu `safeValue`) khi lưu PATCH.
 * Input
 * Param: commands — mảng lệnh an toàn trên form.
 * Param: streams — danh sách stream tương ứng để giải mã kiểu dữ liệu của `safeValue`.
 * Output: chuỗi phản ánh cấu hình `commands[]`.
 */
export function serializeCommandsState(
  commands: readonly TemplateCommandDraft[],
  streams?: readonly TemplateStreamDraft[],
): string {
  const streamTypeByKey = streams
    ? new Map(streams.map((stream) => [stream.key.trim(), stream.type] as const))
    : undefined;
  return JSON.stringify(
    commands.map(
      /** Giữ nguyên khóa kênh đích đã trim và danh tính có kiểu của `safeValueText` để so sánh thay đổi. */
      (cmd) => serializeSingleCommandState(cmd, streamTypeByKey?.get(cmd.stream.trim())),
    ),
  );
}

/**
 * Tạo payload PATCH tối thiểu cho bản nháp đã tồn tại trên máy chủ:
 * chỉ gửi các phần (`name`, `model`, `streams`, `commands`) thực sự thay đổi so với `currentRoot`,
 * và luôn chỉ gửi `{ name }` đối với draft chứa ENUM số lịch sử.
 * Input
 * Param: currentRoot — bản ghi template gốc đã tải từ server.
 * Param: form — dữ liệu biểu mẫu đang sửa.
 * Param: streamDefaults — bảng trạng thái `{ present, text }` theo `localId`.
 * Output: `TemplatePatchInput` tối thiểu và an toàn dữ liệu.
 */
export function buildLiveDraftPatchPayload(
  currentRoot: LiveTemplateDto,
  form: TemplateDraftForm,
  streamDefaults: Readonly<Record<string, StreamDefaultInputState>>,
): TemplatePatchInput {
  const full = editorFormToWirePayload(form, streamDefaults);
  if (hasLegacyNumericEnum(currentRoot)) {
    return { name: full.name };
  }
  const baselineForm = liveDtoToForm(currentRoot);
  const baselineDefaults = extractStreamDefaults(currentRoot);

  // Chặn tạo payload PATCH nếu còn xung đột hòa giải 412, command mồ côi/lệch kiểu hoặc kênh ghi được mới phục hồi chưa có capability SET_VALUE.
  const trackedConflicts = REBASE_CONFLICTS_BY_FORM.get(form) ?? [];
  const draftValidationErrors = validateLiveDraftBeforeSubmit(form, trackedConflicts);
  if (draftValidationErrors.length > 0) {
    throw new WorkspaceApiError('STREAM_INVALID', 422, draftValidationErrors);
  }
  const currentRootWritableKeys = new Set(
    currentRoot.streams
      .filter((stream) => stream.type !== 'STRING' && stream.direction !== 'READ')
      .map((stream) => stream.key),
  );
  const commandTargetKeys = new Set(form.commands.map((cmd) => cmd.stream.trim()).filter(Boolean));
  for (const stream of form.streams) {
    const key = stream.key.trim();
    if (
      key
      && stream.type !== 'STRING'
      && stream.direction !== 'READ'
      && !currentRootWritableKeys.has(key)
      && !commandTargetKeys.has(key)
    ) {
      throw new WorkspaceApiError('STREAM_INVALID', 422, [
        {
          path: '/commands',
          code: 'COMMAND_REQUIRED',
        },
      ]);
    }
  }

  const patch: TemplatePatchInput = {};
  if (full.name !== currentRoot.name.normalize('NFC').trim()) {
    patch.name = full.name;
  }
  if (full.model !== currentRoot.model.trim()) {
    patch.model = full.model;
  }
  if (
    serializeStreamsState(form.streams, streamDefaults)
    !== serializeStreamsState(baselineForm.streams, baselineDefaults)
  ) {
    patch.streams = full.streams;
  }
  if (
    serializeCommandsState(form.commands, form.streams)
    !== serializeCommandsState(baselineForm.commands, baselineForm.streams)
  ) {
    patch.commands = full.commands;
  }
  if (Object.keys(patch).length === 0) {
    patch.name = full.name;
  }
  return patch;
}

/**
 * Tạo khóa tuần tự hóa gồm `TemplateDraftForm` và `streamDefaults` để phát hiện `isDirty` chính xác.
 * Input
 * Param: form — dữ liệu form chính.
 * Param: streamDefaults — bảng trạng thái `{ present, text }` theo `localId`.
 * Output: chuỗi đại diện trạng thái hiện tại của biểu mẫu live.
 */
export function serializeDraftStateKey(
  form: TemplateDraftForm,
  streamDefaults: Readonly<Record<string, StreamDefaultInputState>>,
): string {
  return JSON.stringify({
    name: form.name.normalize('NFC').trim(),
    model: form.model.trim(),
    streamsKey: serializeStreamsState(form.streams, streamDefaults),
    commandsKey: serializeCommandsState(form.commands, form.streams),
  });
}

interface MergeRowAdapter<T> {
  getLocalId: (row: T) => string;
  getKey: (row: T) => string;
  isEqual: (a: T, b: T) => boolean;
}

/**
 * Hòa giải mảng phần tử theo từng dòng/ý định ổn định giữa `prevRows` (revision cơ sở), `serverRows` (revision mới nhất)
 * và `localRows` (chỉnh sửa cục bộ): dòng không bị người dùng chạm tới luôn lấy từ `serverRows`,
 * dòng bị sửa/thêm cục bộ được giữ nguyên, và dòng bị xóa cục bộ không bị khôi phục lại từ `serverRows`.
 * Input
 * Param: prevRows — danh sách dòng ở revision cơ sở trước khi nhấn lưu.
 * Param: serverRows — danh sách dòng mới nhất từ máy chủ sau 412.
 * Param: localRows — danh sách dòng đang có trên form cục bộ.
 * Param: adapter — bộ đọc `localId`, khóa nghiệp vụ và hàm so sánh bằng nhau giữa hai dòng.
 * Output: danh sách dòng đã hòa giải theo thứ tự `serverRows` kèm các dòng thêm/sửa ngoài `serverRows`.
 */
function mergeKeyedDraftRows<T>(
  prevRows: readonly T[],
  serverRows: readonly T[],
  localRows: readonly T[],
  adapter: MergeRowAdapter<T>,
): T[] {
  const prevById = new Map<string, number>();
  prevRows.forEach(
    /** Lập chỉ mục dòng gốc theo `localId` để bám đúng dòng ngay cả khi người dùng đổi khóa kênh đích. */
    (row, idx) => {
      prevById.set(adapter.getLocalId(row), idx);
    },
  );

  const matchedLocalByPrev = new Array<number | null>(prevRows.length).fill(null);
  const localMatchedToPrev = new Array<boolean>(localRows.length).fill(false);

  // Khớp ưu tiên theo `localId` ổn định; nếu không có `localId` trùng mới fallback theo khóa nghiệp vụ chưa dùng.
  localRows.forEach(
    /** Gắn từng dòng cục bộ với dòng gốc tương ứng nếu có cùng `localId`. */
    (localRow, localIdx) => {
      const prevIdx = prevById.get(adapter.getLocalId(localRow));
      if (prevIdx !== undefined && matchedLocalByPrev[prevIdx] === null) {
        matchedLocalByPrev[prevIdx] = localIdx;
        localMatchedToPrev[localIdx] = true;
      }
    },
  );

  localRows.forEach(
    /** Fallback khớp theo khóa nghiệp vụ cho trường hợp object không giữ `localId` gốc. */
    (localRow, localIdx) => {
      if (localMatchedToPrev[localIdx]) return;
      const localKey = adapter.getKey(localRow);
      const fallbackPrevIdx = prevRows.findIndex(
        (prevRow, prevIdx) =>
          matchedLocalByPrev[prevIdx] === null && adapter.getKey(prevRow) === localKey,
      );
      if (fallbackPrevIdx !== -1) {
        matchedLocalByPrev[fallbackPrevIdx] = localIdx;
        localMatchedToPrev[localIdx] = true;
      }
    },
  );

  const isModifiedPrev = prevRows.map(
    /** Xác định dòng gốc nào thực sự bị người dùng sửa đổi so với baseline trước 412. */
    (prevRow, prevIdx) => {
      const localIdx = matchedLocalByPrev[prevIdx];
      return localIdx !== null && !adapter.isEqual(localRows[localIdx], prevRow);
    },
  );

  // Gom các dòng mới thêm cục bộ hoặc dòng sửa đổi khóa đích để ưu tiên khi server cũng thêm trùng khóa.
  const localIntentByKey = new Map<string, number[]>();
  const recordLocalIntent = (key: string, localIdx: number): void => {
    if (!key) return;
    const queue = localIntentByKey.get(key);
    if (queue) queue.push(localIdx);
    else localIntentByKey.set(key, [localIdx]);
  };

  prevRows.forEach(
    /** Ghi nhận dòng bị đổi sang khóa mới để không tạo thêm bản sao khi hòa giải với server. */
    (prevRow, prevIdx) => {
      const localIdx = matchedLocalByPrev[prevIdx];
      if (localIdx !== null && isModifiedPrev[prevIdx]) {
        const nextKey = adapter.getKey(localRows[localIdx]);
        if (nextKey !== adapter.getKey(prevRow)) {
          recordLocalIntent(nextKey, localIdx);
        }
      }
    },
  );
  localRows.forEach(
    /** Ghi nhận mọi dòng mới thêm cục bộ theo khóa đích. */
    (localRow, localIdx) => {
      if (!localMatchedToPrev[localIdx]) {
        recordLocalIntent(adapter.getKey(localRow), localIdx);
      }
    },
  );

  const visitedPrev = new Array<boolean>(prevRows.length).fill(false);
  const emittedLocal = new Array<boolean>(localRows.length).fill(false);
  const merged: T[] = [];

  for (const serverRow of serverRows) {
    const serverKey = adapter.getKey(serverRow);
    const prevIdx = prevRows.findIndex(
      (prevRow, idx) => !visitedPrev[idx] && adapter.getKey(prevRow) === serverKey,
    );

    if (prevIdx !== -1) {
      visitedPrev[prevIdx] = true;
      const localIdx = matchedLocalByPrev[prevIdx];
      if (localIdx === null) {
        // Người dùng đã chủ động xóa dòng này ở cục bộ nên không khôi phục lại từ `serverRows`.
        continue;
      }
      if (isModifiedPrev[prevIdx]) {
        if (!emittedLocal[localIdx]) {
          merged.push(localRows[localIdx]);
          emittedLocal[localIdx] = true;
        }
      } else {
        // Dòng không bị người dùng chỉnh sửa: giữ nguyên định nghĩa/giá trị mới nhất từ máy chủ.
        merged.push(serverRow);
      }
      continue;
    }

    const intentQueue = localIntentByKey.get(serverKey);
    if (intentQueue !== undefined) {
      const conflictingLocalIdx = intentQueue.find((idx) => !emittedLocal[idx]);
      if (conflictingLocalIdx !== undefined) {
        merged.push(localRows[conflictingLocalIdx]);
        emittedLocal[conflictingLocalIdx] = true;
      }
      // Bất kể thứ tự duyệt `serverRows`, nếu khóa `serverKey` đã có intent cục bộ chiếm chỗ thì không thêm bản sao từ server.
      continue;
    }
    merged.push(serverRow);
  }

  // Bảo toàn theo thứ tự cục bộ các dòng đã sửa (khi server vừa xóa dòng đó) hoặc dòng mới thêm cục bộ.
  localRows.forEach(
    /** Đưa các chỉnh sửa/bổ sung cục bộ còn lại vào cuối danh sách mà không ghi đè dòng untouched từ server. */
    (localRow, localIdx) => {
      if (emittedLocal[localIdx]) return;
      if (!localMatchedToPrev[localIdx]) {
        merged.push(localRow);
        emittedLocal[localIdx] = true;
        return;
      }
      const prevIdx = matchedLocalByPrev.findIndex((idx) => idx === localIdx);
      if (prevIdx !== -1 && isModifiedPrev[prevIdx]) {
        merged.push(localRow);
        emittedLocal[localIdx] = true;
      }
    },
  );

  return merged;
}

/**
 * Hòa giải từng dòng `streams[]` cùng bảng `streamDefaults` theo khóa kênh/ý định ổn định.
 * Input
 * Param: prevStreams — danh sách stream ở revision cơ sở.
 * Param: prevDefaults — bảng `default` ở revision cơ sở.
 * Param: serverStreams — danh sách stream ở revision mới nhất trên máy chủ.
 * Param: serverDefaults — bảng `default` ở revision mới nhất trên máy chủ.
 * Param: localStreams — danh sách stream cục bộ.
 * Param: localDefaults — bảng `default` cục bộ.
 * Output: cặp `{ streams, streamDefaults }` đã hòa giải và không trùng `localId`.
 */
function mergeStreamsForRebase(
  prevStreams: readonly TemplateStreamDraft[],
  prevDefaults: Readonly<Record<string, StreamDefaultInputState>>,
  serverStreams: readonly TemplateStreamDraft[],
  serverDefaults: Readonly<Record<string, StreamDefaultInputState>>,
  localStreams: readonly TemplateStreamDraft[],
  localDefaults: Readonly<Record<string, StreamDefaultInputState>>,
): {
  streams: TemplateStreamDraft[];
  streamDefaults: Record<string, StreamDefaultInputState>;
} {
  type StreamPair = { stream: TemplateStreamDraft; defaultEntry: StreamDefaultInputState };
  /** Ghép mỗi stream với trạng thái `default` tương ứng để so sánh và giữ nguyên đồng bộ khi merge. */
  const toPairs = (
    streams: readonly TemplateStreamDraft[],
    defaults: Readonly<Record<string, StreamDefaultInputState>>,
  ): StreamPair[] => streams.map((stream) => ({
    stream,
    defaultEntry: defaults[stream.localId] ?? { present: false, text: '' },
  }));

  const mergedPairs = mergeKeyedDraftRows(
    toPairs(prevStreams, prevDefaults),
    toPairs(serverStreams, serverDefaults),
    toPairs(localStreams, localDefaults),
    {
      getLocalId: (pair) => pair.stream.localId,
      getKey: (pair) => pair.stream.key.trim(),
      isEqual: (a, b) =>
        serializeSingleStreamState(a.stream, a.defaultEntry)
        === serializeSingleStreamState(b.stream, b.defaultEntry),
    },
  );

  const usedIds = new Set<string>();
  const nextStreams: TemplateStreamDraft[] = [];
  const nextDefaults: Record<string, StreamDefaultInputState> = {};
  mergedPairs.forEach(
    /** Bảo đảm `localId` duy nhất cho React key và ánh xạ `streamDefaults` sau khi ghép từ hai nguồn. */
    (pair, idx) => {
      let localId = pair.stream.localId;
      if (usedIds.has(localId)) {
        localId = `live-stream-rebased-${idx}-${pair.stream.key.trim() || 'stream'}`;
      }
      usedIds.add(localId);
      nextStreams.push(localId === pair.stream.localId ? pair.stream : { ...pair.stream, localId });
      if (pair.defaultEntry.present) {
        nextDefaults[localId] = pair.defaultEntry;
      }
    },
  );

  return { streams: nextStreams, streamDefaults: nextDefaults };
}

/**
 * Kiểm tra tính hợp lệ của chuỗi `safeValueText` đối chiếu trực tiếp với schema kênh đích (`type`, `enumValues`, `[min, max]`)
 * và quyền ghi (`WRITE` / `READ_WRITE`, khác `STRING`).
 * Input
 * Param: safeValueText — chuỗi `safeValue` trên form capability.
 * Param: stream — định nghĩa datastream đích sau hòa giải hoặc trên form hiện hành.
 * Output: `{ valid: true }` hoặc `{ valid: false, message }` mô tả rõ nguyên nhân từ chối.
 */
export function validateSafeValueForStreamDraft(
  safeValueText: string,
  stream: TemplateStreamDraft,
): { valid: true } | { valid: false; message: string } {
  if (stream.type === 'STRING' || stream.direction === 'READ') {
    return {
      valid: false,
      message: `Kênh "${stream.key.trim()}" ở trạng thái chỉ đọc (${stream.type} · ${stream.direction}), không thể gắn capability SET_VALUE.`,
    };
  }
  if (stream.type === 'BOOLEAN') {
    if (safeValueText === 'true' || safeValueText === 'false') {
      return { valid: true };
    }
    return {
      valid: false,
      message: 'Chọn rõ giá trị boolean true hoặc false cho safeValue.',
    };
  }
  if (stream.type === 'ENUM') {
    if (safeValueText !== '' && stream.enumValues.includes(safeValueText)) {
      return { valid: true };
    }
    return {
      valid: false,
      message: 'safeValue của kênh ENUM phải thuộc tập giá trị enumValues của kênh.',
    };
  }

  const trimmed = safeValueText.trim();
  const parsed = Number(trimmed);
  if (trimmed === '' || canonicalDecimalIdentity(trimmed) === null || !Number.isFinite(parsed)) {
    return {
      valid: false,
      message: 'safeValue của kênh NUMBER phải là số hữu hạn hợp lệ và không được để trống.',
    };
  }
  const minText = stream.minText.trim();
  if (minText !== '') {
    const minVal = Number(minText);
    if (Number.isFinite(minVal) && parsed < minVal) {
      return {
        valid: false,
        message: `safeValue phải lớn hơn hoặc bằng min (${minText}) của kênh.`,
      };
    }
  }
  const maxText = stream.maxText.trim();
  if (maxText !== '') {
    const maxVal = Number(maxText);
    if (Number.isFinite(maxVal) && parsed > maxVal) {
      return {
        valid: false,
        message: `safeValue phải nhỏ hơn hoặc bằng max (${maxText}) của kênh.`,
      };
    }
  }
  return { valid: true };
}

/**
 * Kiểm tra liên kết `commands[]` <-> `streams[]`, kiểu dữ liệu `safeValue` và các xung đột hòa giải 412 chưa xử lý
 * trước khi gửi POST/PATCH lên máy chủ để chặn tuyệt đối mọi payload mồ côi hoặc sai kiểu.
 * Input
 * Param: form — trạng thái biểu mẫu đang chuẩn bị lưu.
 * Param: conflicts — danh sách xung đột hòa giải 412 còn tồn đọng nếu có.
 * Output: danh sách lỗi `FieldErrorItem[]` (rỗng nếu an toàn để gửi lên API).
 */
export function validateLiveDraftBeforeSubmit(
  form: TemplateDraftForm,
  conflicts?: readonly DraftRebaseConflict[],
): FieldErrorItem[] {
  const activeConflicts = conflicts ?? REBASE_CONFLICTS_BY_FORM.get(form) ?? [];
  const errors: FieldErrorItem[] = [];
  const streamByKey = new Map<string, TemplateStreamDraft>();
  for (const stream of form.streams) {
    const key = stream.key.trim();
    if (key && !streamByKey.has(key)) {
      streamByKey.set(key, stream);
    }
  }

  const conflictByCommandId = new Map<string, DraftRebaseConflict>();
  const globalConflicts: DraftRebaseConflict[] = [];
  for (const conflict of activeConflicts) {
    if (conflict.commandLocalId) {
      conflictByCommandId.set(conflict.commandLocalId, conflict);
    } else {
      globalConflicts.push(conflict);
    }
  }

  const seenCommandTargets = new Set<string>();
  const reportedConflictIds = new Set<string>();

  form.commands.forEach(
    /** Đối chiếu từng capability `SET_VALUE` với kênh đích và xung đột hòa giải gắn theo `localId`. */
    (cmd, index) => {
      const cmdPrefix = `/commands/${index}`;
      const targetKey = cmd.stream.trim();
      if (!targetKey) {
        errors.push({
          path: `${cmdPrefix}/stream`,
          code: 'COMMAND_STREAM_REQUIRED',
          message: 'Chọn datastream đích cho capability SET_VALUE.',
        });
        return;
      }

      const targetStream = streamByKey.get(targetKey);
      if (!targetStream) {
        errors.push({
          path: `${cmdPrefix}/stream`,
          code: 'COMMAND_DANGLING_STREAM',
          message: `Kênh "${targetKey}" không tồn tại trong danh sách datastream hiện hành.`,
        });
        return;
      }
      if (targetStream.type === 'STRING') {
        errors.push({
          path: `${cmdPrefix}/stream`,
          code: 'COMMAND_STRING_FORBIDDEN',
          message: 'Kênh STRING chỉ hiển thị, không thể gắn capability điều khiển SET_VALUE.',
        });
        return;
      }
      if (targetStream.direction === 'READ') {
        errors.push({
          path: `${cmdPrefix}/stream`,
          code: 'COMMAND_READ_ONLY_FORBIDDEN',
          message: 'Kênh hướng READ không được gắn capability SET_VALUE.',
        });
        return;
      }
      if (seenCommandTargets.has(targetKey)) {
        errors.push({
          path: `${cmdPrefix}/stream`,
          code: 'COMMAND_DUPLICATE_STREAM',
          message: `Mỗi kênh ghi được chỉ có tối đa một capability SET_VALUE ("${targetKey}").`,
        });
        return;
      }
      seenCommandTargets.add(targetKey);

      const pendingConflict = conflictByCommandId.get(cmd.localId);
      if (pendingConflict) {
        reportedConflictIds.add(pendingConflict.id);
        errors.push({
          path: `${cmdPrefix}/safeValue`,
          code: 'REBASE_CONFLICT_UNRESOLVED',
          message: pendingConflict.message,
        });
        return;
      }

      const safeCheck = validateSafeValueForStreamDraft(cmd.safeValueText, targetStream);
      if (!safeCheck.valid) {
        errors.push({
          path: `${cmdPrefix}/safeValue`,
          code: 'SAFE_VALUE_INVALID',
          message: safeCheck.message,
        });
      }
    },
  );

  for (const conflict of [...conflictByCommandId.values(), ...globalConflicts]) {
    if (!reportedConflictIds.has(conflict.id)) {
      errors.push({
        path: '/commands',
        code: 'REBASE_CONFLICT_UNRESOLVED',
        message: conflict.message,
      });
    }
  }

  return errors;
}

/**
 * Hòa giải từng dòng `commands[]` theo khóa kênh đích/ý định ổn định có xét kiểu kênh nguồn
 * và đối chiếu lại với danh sách `mergedStreams`: loại bỏ mọi lệnh trỏ tới kênh đã bị gỡ hoặc chỉ đọc,
 * đồng thời đánh dấu xung đột tường minh khi kiểu nguồn hoặc miền giá trị của `safeValue` không khớp kênh sau hòa giải.
 * Input
 * Param: prevStreams — danh sách stream ở revision cơ sở.
 * Param: serverStreams — danh sách stream ở revision mới nhất trên máy chủ.
 * Param: localStreams — danh sách stream cục bộ.
 * Param: mergedStreams — danh sách stream cuối cùng sau bước hòa giải `streams`.
 * Param: prevCommands — danh sách capability ở revision cơ sở.
 * Param: serverCommands — danh sách capability ở revision mới nhất trên máy chủ.
 * Param: localCommands — danh sách capability cục bộ.
 * Output: danh sách `commands` nhất quán với `mergedStreams` cùng mảng `conflicts` cần người dùng xác nhận nếu có.
 */
function mergeCommandsForRebase(
  prevStreams: readonly TemplateStreamDraft[],
  serverStreams: readonly TemplateStreamDraft[],
  localStreams: readonly TemplateStreamDraft[],
  mergedStreams: readonly TemplateStreamDraft[],
  serverDefaults: Readonly<Record<string, StreamDefaultInputState>>,
  prevCommands: readonly TemplateCommandDraft[],
  serverCommands: readonly TemplateCommandDraft[],
  localCommands: readonly TemplateCommandDraft[],
): { commands: TemplateCommandDraft[]; conflicts: DraftRebaseConflict[] } {
  type CommandOrigin = 'prev' | 'server' | 'local';
  type TypedCommandRow = {
    cmd: TemplateCommandDraft;
    targetType: DatastreamType | undefined;
    origin: CommandOrigin;
  };
  /** Gắn kiểu dữ liệu kênh đích và nguồn gốc snapshot cho từng dòng capability để kiểm tra tương thích sau merge. */
  const toTypedRows = (
    commands: readonly TemplateCommandDraft[],
    streams: readonly TemplateStreamDraft[],
    origin: CommandOrigin,
  ): TypedCommandRow[] => {
    const typeByKey = new Map(
      streams
        .filter((stream) => stream.key.trim() !== '')
        .map((stream) => [stream.key.trim(), stream.type] as const),
    );
    return commands.map((cmd) => ({
      cmd,
      targetType: typeByKey.get(cmd.stream.trim()),
      origin,
    }));
  };

  const merged = mergeKeyedDraftRows(
    toTypedRows(prevCommands, prevStreams, 'prev'),
    toTypedRows(serverCommands, serverStreams, 'server'),
    toTypedRows(localCommands, localStreams, 'local'),
    {
      getLocalId: (row) => row.cmd.localId,
      getKey: (row) => row.cmd.stream.trim(),
      isEqual: (a, b) =>
        serializeSingleCommandState(a.cmd, a.targetType)
        === serializeSingleCommandState(b.cmd, b.targetType),
    },
  );

  const mergedStreamByKey = new Map(
    mergedStreams
      .filter((stream) => stream.key.trim() !== '')
      .map((stream) => [stream.key.trim(), stream] as const),
  );
  const serverStreamByKey = new Map(
    serverStreams
      .filter((stream) => stream.key.trim() !== '')
      .map((stream) => [stream.key.trim(), stream] as const),
  );
  const serverCmdByKey = new Map(
    serverCommands
      .filter((cmd) => cmd.stream.trim() !== '')
      .map((cmd) => [cmd.stream.trim(), cmd] as const),
  );
  const localStreamByKey = new Map(
    localStreams
      .filter((stream) => stream.key.trim() !== '')
      .map((stream) => [stream.key.trim(), stream] as const),
  );
  const localCmdByKey = new Map(
    localCommands
      .filter((cmd) => cmd.stream.trim() !== '')
      .map((cmd) => [cmd.stream.trim(), cmd] as const),
  );

  const usedIds = new Set<string>();
  const seenTargetKeys = new Set<string>();
  const commands: TemplateCommandDraft[] = [];
  const conflicts: DraftRebaseConflict[] = [];

  merged.forEach(
    /** Kiểm chứng liên kết command <-> stream và kiểu/miền `safeValue` trên từng dòng sau merge. */
    (row, idx) => {
      const streamKey = row.cmd.stream.trim();
      const mergedStream = streamKey ? mergedStreamByKey.get(streamKey) : undefined;

      if (streamKey && seenTargetKeys.has(streamKey)) {
        return;
      }
      if (streamKey) {
        seenTargetKeys.add(streamKey);
      }

      let localId = row.cmd.localId;
      if (usedIds.has(localId)) {
        localId = `live-cmd-rebased-${idx}-${streamKey || 'cmd'}`;
      }
      usedIds.add(localId);

      const keptRow = localId === row.cmd.localId ? row.cmd : { ...row.cmd, localId };

      if (!mergedStream) {
        // Giữ dòng capability trên biểu mẫu như một mục xung đột chờ người dùng chủ động gỡ hoặc trỏ lại sang kênh khác; mọi PATCH đều bị chặn cho tới khi xử lý xong.
        conflicts.push({
          id: `cmd-conflict-dropped-${streamKey || localId}`,
          kind: 'stream_dropped',
          streamKey,
          commandLocalId: localId,
          sourceStreamType: row.targetType,
          conflictingSafeValueText: row.cmd.safeValueText,
          message: streamKey
            ? `Capability SET_VALUE (${row.origin === 'server' ? 'từ máy chủ' : 'cục bộ'}) đang trỏ tới kênh "${streamKey}" (safeValue: ${row.cmd.safeValueText || '(trống)'}), nhưng kênh này không còn trong danh sách datastream sau hòa giải. Hãy xóa capability hoặc chọn lại kênh đích hợp lệ trước khi lưu.`
            : 'Capability SET_VALUE chưa gắn kênh đích hợp lệ; hãy xóa hoặc chọn lại kênh ghi được trước khi lưu.',
        });
        commands.push(keptRow);
        return;
      }

      if (mergedStream.direction === 'READ' || mergedStream.type === 'STRING') {
        // Giữ dòng để người dùng tự gỡ, đổi kênh đích hoặc bật lại quyền ghi thay vì âm thầm xóa ý định chỉnh sửa.
        conflicts.push({
          id: `cmd-conflict-readonly-${streamKey}`,
          kind: 'stream_not_writable',
          streamKey,
          commandLocalId: localId,
          sourceStreamType: row.targetType,
          conflictingSafeValueText: row.cmd.safeValueText,
          mergedStreamType: mergedStream.type,
          message: `Capability SET_VALUE cho kênh "${streamKey}" (safeValue: ${row.cmd.safeValueText || '(trống)'}) xung đột vì kênh đích sau hòa giải ở trạng thái chỉ đọc (${mergedStream.type} · ${mergedStream.direction}). Hãy xóa capability, đổi kênh đích hoặc chuyển kênh sang hướng ghi được trước khi lưu.`,
        });
        commands.push(keptRow);
        return;
      }

      const serverCmd = serverCmdByKey.get(streamKey);
      const serverSourceStream = serverStreamByKey.get(streamKey);
      const validServerSafeValue =
        serverCmd
        && serverSourceStream?.type === mergedStream.type
        && validateSafeValueForStreamDraft(serverCmd.safeValueText, mergedStream).valid
          ? serverCmd.safeValueText
          : undefined;

      const sourceTypeMismatch =
        row.targetType !== undefined && row.targetType !== mergedStream.type;
      const domainCheck = validateSafeValueForStreamDraft(row.cmd.safeValueText, mergedStream);

      if (sourceTypeMismatch) {
        // Tuyệt đối không ép kiểu ngầm giá trị cục bộ/máy chủ từ kiểu nguồn cũ (ví dụ ENUM "true" -> BOOLEAN true).
        conflicts.push({
          id: `cmd-conflict-type-${streamKey}`,
          kind: 'safe_value_type_mismatch',
          streamKey,
          commandLocalId: localId,
          sourceStreamType: row.targetType,
          conflictingSafeValueText: row.cmd.safeValueText,
          mergedStreamType: mergedStream.type,
          serverSafeValueText: validServerSafeValue,
          message:
            `Kênh "${streamKey}" có xung đột kiểu safeValue sau hòa giải: giá trị ${row.origin === 'server' ? 'máy chủ' : 'cục bộ'} `
            + `"${row.cmd.safeValueText || '(trống)'}" thuộc kiểu ${row.targetType}, không khớp kiểu mới ${mergedStream.type}`
            + `${validServerSafeValue !== undefined ? ` (máy chủ đang đặt ${validServerSafeValue})` : ''}. Hãy chọn lại safeValue trước khi lưu.`,
        });
        commands.push({ ...row.cmd, localId, safeValueText: '' });
        return;
      }

      if (!domainCheck.valid && row.cmd.safeValueText !== '') {
        // Kiểu dữ liệu trùng nhau nhưng tập ENUM hoặc miền [min, max] đã đổi khiến giá trị hiện giữ không còn hợp lệ.
        conflicts.push({
          id: `cmd-conflict-domain-${streamKey}`,
          kind: 'safe_value_domain_mismatch',
          streamKey,
          commandLocalId: localId,
          sourceStreamType: row.targetType,
          conflictingSafeValueText: row.cmd.safeValueText,
          mergedStreamType: mergedStream.type,
          serverSafeValueText: validServerSafeValue,
          message:
            `Giá trị safeValue "${row.cmd.safeValueText}" của kênh "${streamKey}" không còn hợp lệ với schema ${mergedStream.type} sau hòa giải`
            + `${validServerSafeValue !== undefined ? ` (máy chủ đang đặt ${validServerSafeValue})` : ''}. Hãy chọn lại safeValue trước khi lưu.`,
        });
        commands.push({ ...row.cmd, localId, safeValueText: '' });
        return;
      }

      commands.push(keptRow);
    },
  );

  // Bảo đảm mọi kênh ghi được còn lại sau hòa giải (như kênh vừa được giữ từ sửa default cục bộ) không bị mất capability SET_VALUE trước khi gửi PATCH.
  for (const mergedStream of mergedStreams) {
    const streamKey = mergedStream.key.trim();
    if (
      !streamKey
      || mergedStream.type === 'STRING'
      || mergedStream.direction === 'READ'
      || seenTargetKeys.has(streamKey)
    ) {
      continue;
    }
    const localCmd = localCmdByKey.get(streamKey);
    if (!localCmd) {
      continue;
    }
    const localSourceType = localStreamByKey.get(streamKey)?.type;
    const serverStream = serverStreamByKey.get(streamKey);
    if (serverStream && (serverStream.direction === 'READ' || serverStream.type === 'STRING')) {
      // Máy chủ vẫn giữ kênh nhưng đã chuyển sang chỉ đọc và bỏ capability; tách riêng để không đánh đồng với xóa kênh.
      conflicts.push({
        id: `cmd-conflict-server-readonly-${streamKey}`,
        kind: 'writable_stream_converted_readonly',
        streamKey,
        commandLocalId: null,
        streamLocalId: mergedStream.localId,
        sourceStreamType: localSourceType,
        conflictingSafeValueText: localCmd.safeValueText,
        mergedStreamType: mergedStream.type,
        serverStreamDraft: serverStream,
        serverDefaultState: serverDefaults[serverStream.localId] ?? { present: false, text: '' },
        message:
          `Kênh "${streamKey}" vẫn được giữ ở chế độ ghi được (${mergedStream.type} · ${mergedStream.direction}) theo chỉnh sửa cục bộ, `
          + `nhưng trên máy chủ kênh này đã chuyển sang chỉ đọc (${serverStream.type} · ${serverStream.direction}) và gỡ capability SET_VALUE `
          + `(safeValue cũ: ${localCmd.safeValueText || '(trống)'}). `
          + `Hãy khôi phục capability SET_VALUE cho "${streamKey}" hoặc áp dụng định nghĩa chỉ đọc của máy chủ trước khi lưu.`,
      });
      continue;
    }

    conflicts.push({
      id: `cmd-conflict-missing-${streamKey}`,
      kind: 'writable_stream_missing_command',
      streamKey,
      commandLocalId: null,
      streamLocalId: mergedStream.localId,
      sourceStreamType: localSourceType,
      conflictingSafeValueText: localCmd.safeValueText,
      mergedStreamType: mergedStream.type,
      message:
        serverStream
          ? `Kênh ghi được "${streamKey}" được giữ lại theo chỉnh sửa cục bộ, nhưng capability SET_VALUE `
            + `(safeValue cũ: ${localCmd.safeValueText || '(trống)'}) hiện không còn trên máy chủ. `
            + `Hãy khôi phục capability SET_VALUE hoặc chấp nhận xóa kênh "${streamKey}" trước khi lưu.`
          : `Kênh ghi được "${streamKey}" được giữ lại theo chỉnh sửa cục bộ, nhưng capability SET_VALUE `
            + `(safeValue cũ: ${localCmd.safeValueText || '(trống)'}) đã bị máy chủ xóa cùng kênh này. `
            + `Hãy khôi phục capability SET_VALUE hoặc chấp nhận xóa kênh "${streamKey}" trước khi lưu.`,
    });
  }

  return { commands, conflicts };
}

/**
 * Hòa giải thay đổi cục bộ của người dùng lên bản nháp `conflictRoot` mới nhất sau 412 VERSION_CONFLICT:
 * giữ từng phần (`name`, `model`, và từng dòng trong `streams`/`streamDefaults`, `commands`) thực sự bị người dùng sửa
 * so với `prevRoot` sau chuẩn hóa canonical, giữ nguyên phần/dòng không sửa từ `conflictRoot`,
 * và phát hiện xung đột liên kết command/stream hoặc lệch kiểu `safeValue` để chặn lưu mù.
 * Input
 * Param: prevRoot — bản ghi template tại revision cơ sở trước khi nhấn lưu.
 * Param: conflictRoot — bản ghi `DRAFT` mới nhất vừa tải lại từ máy chủ sau lỗi 412.
 * Param: localForm — trạng thái biểu mẫu cục bộ người dùng đang giữ.
 * Param: localDefaults — bảng `{ present, text }` của `default` cục bộ theo `localId`.
 * Output: `RebasedDraftState` với `form`, `streamDefaults`, `baselineKey` và danh sách `conflicts` nếu cần xử lý.
 */
export function rebaseLocalDraftOntoServerRoot(
  prevRoot: LiveTemplateDto | null,
  conflictRoot: LiveTemplateDto,
  localForm: TemplateDraftForm,
  localDefaults: Readonly<Record<string, StreamDefaultInputState>>,
): RebasedDraftState {
  const serverForm = liveDtoToForm(conflictRoot);
  const serverDefaults = extractStreamDefaults(conflictRoot);
  const baselineKey = serializeDraftStateKey(serverForm, serverDefaults);

  if (!prevRoot || prevRoot.id !== conflictRoot.id) {
    return {
      form: {
        ...localForm,
        revision: conflictRoot.revision,
        updatedAt: conflictRoot.updatedAt,
      },
      streamDefaults: { ...localDefaults },
      baselineKey,
      conflicts: [],
    };
  }

  const prevForm = liveDtoToForm(prevRoot);
  const prevDefaults = extractStreamDefaults(prevRoot);

  // So sánh theo giá trị canonical sau NFC/trim để thao tác chỉ thêm khoảng trắng không ghi đè rename/model từ tab khác.
  const nameChanged =
    localForm.name.normalize('NFC').trim() !== prevRoot.name.normalize('NFC').trim();
  const modelChanged = localForm.model.trim() !== prevRoot.model.trim();
  const mergedStreams = mergeStreamsForRebase(
    prevForm.streams,
    prevDefaults,
    serverForm.streams,
    serverDefaults,
    localForm.streams,
    localDefaults,
  );
  const mergedCommands = mergeCommandsForRebase(
    prevForm.streams,
    serverForm.streams,
    localForm.streams,
    mergedStreams.streams,
    serverDefaults,
    prevForm.commands,
    serverForm.commands,
    localForm.commands,
  );

  const rebasedForm: TemplateDraftForm = {
    ...serverForm,
    name: nameChanged ? localForm.name : serverForm.name,
    model: modelChanged ? localForm.model : serverForm.model,
    streams: mergedStreams.streams,
    commands: mergedCommands.commands,
  };
  if (mergedCommands.conflicts.length > 0) {
    REBASE_CONFLICTS_BY_FORM.set(rebasedForm, mergedCommands.conflicts);
  }

  return {
    form: rebasedForm,
    streamDefaults: mergedStreams.streamDefaults,
    baselineKey,
    conflicts: mergedCommands.conflicts,
  };
}

/**
 * Đọc tươi `GET /api/v1/templates/{id}` theo đúng phạm vi workspace và kiểm tra identity, trạng thái,
 * và mốc `revision` tối thiểu đã biết để không nạp lại snapshot cũ hoặc khác scope khi reload/discard.
 * Input
 * Param: ctx — ngữ cảnh workspace và metadata phiên hiện hành.
 * Param: templateId — UUID template cần nạp lại từ máy chủ.
 * Param: expectedWorkspaceId — UUID workspace đang hiệu lực để đối chiếu fail-closed.
 * Param: minRevision — revision tối thiểu đã quan sát trước đó (không cho phép tụt revision).
 * Param: signal — tín hiệu hủy request khi đổi scope hoặc thao tác mới hơn.
 * Output: `LiveTemplateDto` tươi hợp lệ (`DRAFT`, `PUBLISHED` hoặc `ARCHIVED`).
 * Errors: ném `WorkspaceApiError('PROTOCOL_ERROR', 200)` nếu sai identity hoặc tụt revision; giữ nguyên lỗi API/mạng.
 */
export async function fetchVerifiedFreshTemplateRoot(
  ctx: LiveTemplateContext,
  templateId: string,
  expectedWorkspaceId: string,
  minRevision: number,
  signal?: AbortSignal,
): Promise<LiveTemplateDto> {
  const fresh = await getTemplateApi(ctx, templateId, signal);
  if (
    fresh.workspaceId !== expectedWorkspaceId
    || fresh.id !== templateId
    || fresh.revision < minRevision
  ) {
    throw new WorkspaceApiError('PROTOCOL_ERROR', 200);
  }
  return fresh;
}
