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
  type StreamInputDto,
  type TemplateCommandDto,
  type TemplateDto as LiveTemplateDto,
  type TemplatePatchInput,
} from './templateContract.ts';
import {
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
 * Kết quả hòa giải bản nháp cục bộ lên revision mới nhất của máy chủ sau phản hồi 412 VERSION_CONFLICT.
 */
export interface RebasedDraftState {
  form: TemplateDraftForm;
  streamDefaults: Record<string, StreamDefaultInputState>;
  baselineKey: string;
}

/**
 * Chuyển `TemplateDto` chuẩn G1 sang cấu trúc `EditorTemplateDto` của trình chỉnh sửa WB-03
 * mà giữ nguyên kiểu trường, `channelKind`, `direction`, `safeValue` và revision.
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
    status: dto.status === 'ARCHIVED' ? 'PUBLISHED' : dto.status,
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
    status: dto.status === 'ARCHIVED' ? 'PUBLISHED' : dto.status,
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
export function serializeStreamsState(
  streams: readonly TemplateStreamDraft[],
  defaults: Readonly<Record<string, StreamDefaultInputState>>,
): string {
  return JSON.stringify(
    streams.map(
      /** Gom toàn bộ thuộc tính cấu hình kênh đã chuẩn hóa khoảng trắng biên theo wire contract; giữ nguyên `STRING`/`ENUM`. */
      (stream) => {
        const entry = defaults[stream.localId];
        const isNumeric = stream.type === 'NUMBER';
        const trimScalarDefault = stream.type === 'NUMBER' || stream.type === 'BOOLEAN';
        return {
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
        };
      },
    ),
  );
}

/**
 * Tuần tự hóa danh sách capability `SET_VALUE` để phát hiện thay đổi phần `commands` khi lưu PATCH.
 * Input
 * Param: commands — mảng lệnh an toàn trên form.
 * Output: chuỗi phản ánh cấu hình `commands[]`.
 */
export function serializeCommandsState(commands: readonly TemplateCommandDraft[]): string {
  return JSON.stringify(
    commands.map(
      /** Giữ nguyên khóa kênh đích đã trim và giá trị `safeValueText` để so sánh thay đổi. */
      (cmd) => ({
        type: cmd.type,
        stream: cmd.stream.trim(),
        safeValueText: cmd.safeValueText,
      }),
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
  if (serializeCommandsState(form.commands) !== serializeCommandsState(baselineForm.commands)) {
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
    commandsKey: serializeCommandsState(form.commands),
  });
}

/**
 * Hòa giải thay đổi cục bộ của người dùng lên bản nháp `conflictRoot` mới nhất sau 412 VERSION_CONFLICT:
 * giữ từng phần (`name`, `model`, `streams` kèm `streamDefaults`, `commands`) thực sự bị người dùng sửa so với `prevRoot`
 * sau chuẩn hóa canonical, và cập nhật các phần không sửa theo `conflictRoot` để không ghi đè thay đổi hợp lệ của tab khác.
 * Input
 * Param: prevRoot — bản ghi template tại revision cơ sở trước khi nhấn lưu.
 * Param: conflictRoot — bản ghi `DRAFT` mới nhất vừa tải lại từ máy chủ sau lỗi 412.
 * Param: localForm — trạng thái biểu mẫu cục bộ người dùng đang giữ.
 * Param: localDefaults — bảng `{ present, text }` của `default` cục bộ theo `localId`.
 * Output: `RebasedDraftState` với `form`, `streamDefaults` và `baselineKey` đã đồng bộ lên revision mới.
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
    };
  }

  const prevForm = liveDtoToForm(prevRoot);
  const prevDefaults = extractStreamDefaults(prevRoot);

  // So sánh theo giá trị canonical sau NFC/trim để thao tác chỉ thêm khoảng trắng không ghi đè rename/model từ tab khác.
  const nameChanged =
    localForm.name.normalize('NFC').trim() !== prevRoot.name.normalize('NFC').trim();
  const modelChanged = localForm.model.trim() !== prevRoot.model.trim();
  const streamsChanged =
    serializeStreamsState(localForm.streams, localDefaults)
    !== serializeStreamsState(prevForm.streams, prevDefaults);
  const commandsChanged =
    serializeCommandsState(localForm.commands)
    !== serializeCommandsState(prevForm.commands);

  return {
    form: {
      ...serverForm,
      name: nameChanged ? localForm.name : serverForm.name,
      model: modelChanged ? localForm.model : serverForm.model,
      streams: streamsChanged ? localForm.streams : serverForm.streams,
      commands: commandsChanged ? localForm.commands : serverForm.commands,
    },
    streamDefaults: streamsChanged ? { ...localDefaults } : serverDefaults,
    baselineKey,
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
