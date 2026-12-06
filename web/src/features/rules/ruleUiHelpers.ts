import type { StreamOutputDto } from '../templates/templateContract.ts';
import { WorkspaceApiError } from '../workspace/workspaceApi.ts';
import {
  UnsupportedRuleSchemaError,
  type PinnedRuleDeviceSource,
  type RuleActionDto,
  type RuleConditionGroupDto,
  type RuleConditionNodeDto,
  type RuleOperator,
  type RuleScalarValue,
  type RuleStatus,
  type RuleTriggerDto,
} from './ruleContract.ts';

export const WEEKDAY_OPTIONS: readonly { value: number; shortLabel: string; fullLabel: string }[] = [
  { value: 0, shortLabel: 'CN', fullLabel: 'Chủ nhật' },
  { value: 1, shortLabel: 'T2', fullLabel: 'Thứ hai' },
  { value: 2, shortLabel: 'T3', fullLabel: 'Thứ ba' },
  { value: 3, shortLabel: 'T4', fullLabel: 'Thứ tư' },
  { value: 4, shortLabel: 'T5', fullLabel: 'Thứ năm' },
  { value: 5, shortLabel: 'T6', fullLabel: 'Thứ sáu' },
  { value: 6, shortLabel: 'T7', fullLabel: 'Thứ bảy' },
];

export const OPERATOR_LABELS: Record<RuleOperator, string> = {
  EQ: '= (Bằng)',
  NE: '!= (Khác)',
  GT: '> (Lớn hơn)',
  GTE: '>= (Lớn hơn hoặc bằng)',
  LT: '< (Nhỏ hơn)',
  LTE: '<= (Nhỏ hơn hoặc bằng)',
};

export interface DeviceCatalogEntry {
  status: 'loading' | 'loaded' | 'unavailable';
  source?: PinnedRuleDeviceSource;
  errorCode?: string;
}

/**
 * Diễn giải nhãn tiếng Việt và tone semantic cho trạng thái Rule (`DRAFT`, `DISABLED`, `ENABLED`, `ERROR_DISABLED`, `ARCHIVED`).
 * Input
 * Param: status — trạng thái Rule hiện hành từ server.
 * Output: nhãn hiển thị cùng tone màu (`neutral` | `teal` | `amber` | `coral`).
 */
export function getRuleStatusDisplay(status: RuleStatus): {
  label: string;
  tone: 'neutral' | 'teal' | 'amber' | 'coral';
} {
  switch (status) {
    case 'DRAFT':
      return { label: 'Bản nháp (DRAFT)', tone: 'neutral' };
    case 'DISABLED':
      return { label: 'Đang tắt (DISABLED)', tone: 'amber' };
    case 'ENABLED':
      return { label: 'Đang bật (ENABLED)', tone: 'teal' };
    case 'ERROR_DISABLED':
      return { label: 'Tạm khóa do lỗi (ERROR_DISABLED)', tone: 'coral' };
    case 'ARCHIVED':
      return { label: 'Đã lưu trữ (ARCHIVED)', tone: 'coral' };
  }
}

/**
 * Trả về các datastream hợp lệ để đọc trong `THRESHOLD` hoặc lá `VALUE` (không `WRITE`-only và không `STRING`).
 * Input
 * Param: source — thông tin thiết bị và template snapshot đã tải.
 * Output: danh sách `StreamOutputDto` đọc được trong rule v1.
 */
export function getReadableRuleStreams(source: PinnedRuleDeviceSource | undefined): StreamOutputDto[] {
  if (!source) return [];
  return source.streams.filter((stream) => stream.type !== 'STRING' && stream.direction !== 'WRITE');
}

/**
 * Trả về các datastream điều khiển hợp lệ cho action `SET_VALUE` (không `READ`-only, không `STRING`, có capability `SET_VALUE`).
 * Input
 * Param: source — thông tin thiết bị và capabilities đã tải.
 * Output: danh sách `StreamOutputDto` có quyền ghi qua `SET_VALUE`.
 */
export function getWritableRuleStreams(source: PinnedRuleDeviceSource | undefined): StreamOutputDto[] {
  if (!source) return [];
  return source.streams.filter(
    (stream) =>
      stream.type !== 'STRING'
      && stream.direction !== 'READ'
      && source.commands.some((cmd) => cmd.type === 'SET_VALUE' && cmd.stream === stream.key),
  );
}

/**
 * Danh sách toán tử được phép cho kiểu stream tương ứng (`NUMBER` đủ 6 toán tử; `BOOLEAN`/`ENUM` chỉ `EQ`/`NE`).
 * Input
 * Param: kind — kiểu dữ liệu của stream (hoặc `undefined` nếu chưa hydrate).
 * Output: mảng `RuleOperator` hợp lệ.
 */
export function getAllowedOperatorsForKind(kind: StreamOutputDto['type'] | undefined): RuleOperator[] {
  if (kind === 'BOOLEAN' || kind === 'ENUM') {
    return ['EQ', 'NE'];
  }
  return ['EQ', 'NE', 'GT', 'GTE', 'LT', 'LTE'];
}

/**
 * Tạo giá trị scalar khởi tạo hợp lệ cho stream đã chọn khi chuyển stream/loại dữ liệu.
 * Input
 * Param: stream — định nghĩa stream (hoặc `undefined` nếu chưa chọn).
 * Output: giá trị scalar khởi đầu phù hợp kiểu dữ liệu.
 */
export function getDefaultScalarForStream(stream: StreamOutputDto | undefined): RuleScalarValue {
  if (!stream) return 0;
  if (stream.type === 'BOOLEAN') {
    return typeof stream.default === 'boolean' ? stream.default : true;
  }
  if (stream.type === 'ENUM') {
    const firstMember = stream.enumValues?.[0];
    return firstMember !== undefined ? firstMember : '';
  }
  if (typeof stream.default === 'number' && Number.isFinite(stream.default)) {
    return stream.default;
  }
  if (typeof stream.min === 'number' && Number.isFinite(stream.min)) {
    return stream.min;
  }
  return 0;
}

/**
 * Chuyển đổi giá trị nhập từ control HTML sang scalar chuẩn (`number` / `boolean` / `string`) dựa trên kiểu stream.
 * Input
 * Param: rawInput — chuỗi nhập từ `<input>` hoặc `<select>`.
 * Param: stream — stream hiện hành (nếu đã hydrate).
 * Param: currentValue — giá trị trước đó dùng suy đoán kiểu khi chưa hydrate stream.
 * Output: giá trị scalar đã parse (giữ nguyên chuỗi nếu chưa parse được số hợp lệ).
 */
export function parseRuleScalarInput(
  rawInput: string,
  stream: StreamOutputDto | undefined,
  currentValue?: RuleScalarValue,
): RuleScalarValue {
  if (stream?.type === 'BOOLEAN' || (!stream && typeof currentValue === 'boolean')) {
    return rawInput === 'true';
  }
  if (stream?.type === 'ENUM') {
    const match = stream.enumValues?.find((member) => String(member) === rawInput);
    return match !== undefined ? match : rawInput;
  }
  if (stream?.type === 'NUMBER' || (!stream && typeof currentValue === 'number')) {
    const trimmed = rawInput.trim();
    if (trimmed === '') return Number.NaN;
    const parsed = Number(trimmed);
    return Number.isFinite(parsed) ? parsed : Number.NaN;
  }
  return rawInput;
}

/**
 * Tạo nhãn hiển thị thiết bị an toàn trong picker và badge binding, không làm lộ metadata khi thiết bị bị thu hồi.
 * Input
 * Param: deviceId — UUID thiết bị cần hiển thị.
 * Param: catalog — map thiết bị đã nạp trong workspace hiện hành.
 * Output: chuỗi mô tả thân thiện cùng trạng thái khả dụng.
 */
export function formatDeviceBindingLabel(
  deviceId: string,
  catalog: Readonly<Record<string, DeviceCatalogEntry>>,
): { label: string; unavailable: boolean; archived: boolean } {
  const key = deviceId.toLowerCase();
  const entry = catalog[key] ?? catalog[deviceId];
  if (!entry) {
    return { label: `Thiết bị ${deviceId.slice(0, 8)}… (chưa nạp)`, unavailable: false, archived: false };
  }
  if (entry.status === 'loading') {
    return { label: `Đang tải thiết bị ${deviceId.slice(0, 8)}…`, unavailable: false, archived: false };
  }
  if (entry.status === 'unavailable' || !entry.source) {
    return {
      label: `Thiết bị ${deviceId.slice(0, 8)}… (không khả dụng — cần thay thế binding)`,
      unavailable: true,
      archived: false,
    };
  }
  const { name, serial, lifecycle, connectivity } = entry.source.device;
  const archived = lifecycle === 'ARCHIVED';
  return {
    label: `${name} (${serial} · ${lifecycle}/${connectivity})`,
    unavailable: archived,
    archived,
  };
}

/**
 * Tóm tắt ngắn gọn một cấu trúc `trigger` để hiển thị trong bảng so sánh 412.
 * Input
 * Param: trigger — cấu trúc `RuleTriggerDto`.
 * Output: chuỗi mô tả dễ đọc.
 */
export function formatTriggerSummary(trigger: RuleTriggerDto): string {
  switch (trigger.type) {
    case 'MANUAL':
      return 'MANUAL (kích hoạt thủ công)';
    case 'CONNECTIVITY':
      return `CONNECTIVITY · device ${trigger.deviceId.slice(0, 8)}… · ${trigger.transition}`;
    case 'THRESHOLD':
      return `THRESHOLD · ${trigger.deviceId.slice(0, 8)}…/${trigger.stream} ${trigger.operator} ${String(trigger.value)} (clear ${trigger.clearOperator} ${String(trigger.clearValue)}, hold ${trigger.holdSeconds}s)`;
    case 'SCHEDULE':
      if (trigger.mode === 'ONCE') {
        return `SCHEDULE ONCE · ${trigger.date} ${trigger.localTime} (${trigger.timezone})`;
      }
      if (trigger.mode === 'WEEKLY') {
        return `SCHEDULE WEEKLY · thứ [${trigger.weekdays.join(',')}] ${trigger.localTime} (${trigger.timezone})`;
      }
      return `SCHEDULE DAILY · ${trigger.localTime} (${trigger.timezone})`;
  }
}

/**
 * Tóm tắt một nhánh điều kiện thành chuỗi dễ đọc cho bảng so sánh xung đột 412.
 * Input
 * Param: node — nhóm hoặc lá điều kiện.
 * Output: chuỗi mô tả cấu trúc cây điều kiện.
 */
export function formatConditionSummary(node: RuleConditionNodeDto): string {
  if ('op' in node) {
    if (node.children.length === 0) {
      return `${node.op} [] (TRUE)`;
    }
    return `${node.op}(${node.children.map(formatConditionSummary).join(', ')})`;
  }
  if (node.type === 'VALUE') {
    return `VALUE(${node.deviceId.slice(0, 8)}…/${node.stream} ${node.operator} ${String(node.value)})`;
  }
  if (node.type === 'DEVICE_STATE') {
    return `DEVICE_STATE(${node.deviceId.slice(0, 8)}… ${node.operator} ${node.value})`;
  }
  return `TIME_WINDOW(${node.start}–${node.end} ${node.timezone} [${node.weekdays.join(',')}])`;
}

/**
 * Tóm tắt toàn bộ nhóm điều kiện gốc thành văn bản ngắn.
 * Input
 * Param: group — nhóm gốc `RuleConditionGroupDto`.
 * Output: chuỗi mô tả cấu trúc AST.
 */
export function formatConditionsSummary(group: RuleConditionGroupDto): string {
  return formatConditionSummary(group);
}

/**
 * Tóm tắt một hành động (`SET_VALUE` / `WAIT` / `NOTIFY`) thành văn bản ngắn.
 * Input
 * Param: action — hành động cần tóm tắt.
 * Output: chuỗi mô tả rõ loại và tham số hành động.
 */
export function formatActionSummary(action: RuleActionDto): string {
  switch (action.type) {
    case 'SET_VALUE':
      return `SET_VALUE · ${action.deviceId.slice(0, 8)}…/${action.stream} = ${String(action.value)}`;
    case 'WAIT':
      return `WAIT · ${action.seconds}s`;
    case 'NOTIFY':
      return `NOTIFY · "${action.message}"`;
  }
}

/**
 * Diễn giải lỗi API RuleDraft theo đúng mã lỗi và trạng thái HTTP của hợp đồng 022/023/f2efa1a8.
 * Input
 * Param: error — ngoại lệ từ HTTP client hoặc validator.
 * Output: thông báo tiếng Việt rõ ràng không lộ thông tin nhạy cảm hay cấu hình thiết bị ngoại lai.
 */
export function formatRuleApiError(error: unknown): string {
  if (error instanceof UnsupportedRuleSchemaError) {
    return `Rule sử dụng schemaVersion=${String(error.observedSchemaVersion)} mới hơn phiên bản Web hiện tại (chỉ xem an toàn, không cho phép lưu đè).`;
  }
  if (!(error instanceof WorkspaceApiError)) {
    return error instanceof Error ? error.message : 'Lỗi không xác định khi thao tác với Rule.';
  }
  const firstPath = error.fieldErrors[0]?.path ? ` tại ${error.fieldErrors[0].path}` : '';
  switch (error.code) {
    case 'PRECONDITION_REQUIRED':
      return '428 PRECONDITION_REQUIRED: Thiếu header If-Match revision. Vui lòng tải lại bản nháp mới nhất từ server trước khi lưu.';
    case 'VERSION_CONFLICT':
      return `412 VERSION_CONFLICT: Rule vừa được cập nhật ở phiên/tab khác${error.currentRevision ? ` (revision hiện tại: ${error.currentRevision})` : ''}. Bản nháp của bạn vẫn được giữ nguyên để so sánh.`;
    case 'RULE_STATE_CONFLICT':
      return '409 RULE_STATE_CONFLICT: Rule đã ở trạng thái ARCHIVED nên không thể sửa đổi. Hãy tải lại để chuyển sang chế độ chỉ xem.';
    case 'REVISION_LIMIT_REACHED':
      return '409 REVISION_LIMIT_REACHED: Rule đã đạt giới hạn revision tối đa và không thể ghi thêm.';
    case 'RULE_NOT_FOUND':
    case 'RESOURCE_NOT_FOUND':
      return '404 RULE_NOT_FOUND: Không tìm thấy Rule trong phạm vi chủ sở hữu và workspace hiện hành.';
    case 'RULE_BINDING_INVALID':
      return `422 RULE_BINDING_INVALID: Liên kết thiết bị hoặc datastream không khả dụng/đã mất quyền${firstPath}. Hãy chọn lại thiết bị hợp lệ.`;
    case 'RULE_LIMIT_EXCEEDED':
      return `422 RULE_LIMIT_EXCEEDED: Vượt giới hạn rule (tối đa 8 điều kiện, sâu 2 tầng nhóm, tối đa 5 thiết bị)${firstPath}.`;
    case 'ACTION_INVALID':
      return `422 ACTION_INVALID: Danh sách hành động không hợp lệ (1–5 bước, WAIT 5–600s, tối đa 1 NOTIFY)${firstPath}.`;
    case 'MESSAGE_INVALID':
      return `422 MESSAGE_INVALID: Nội dung NOTIFY không hợp lệ (1–500 ký tự, chỉ dùng {{rule.name}} hoặc {{execution.id}})${firstPath}.`;
    case 'RULE_POLICY_INVALID':
      return '422 RULE_POLICY_INVALID: Chính sách thực thi không hợp lệ (cooldown 10–3600s, deadline 900s).';
    case 'SCHEDULE_INVALID':
      return `422 SCHEDULE_INVALID: Cấu hình lịch hoặc múi giờ IANA không hợp lệ (ONCE phải là thời điểm tương lai)${firstPath}.`;
    case 'VALIDATION_ERROR':
      return `422 VALIDATION_ERROR: Dữ liệu bản nháp chưa hợp lệ${firstPath}.`;
    case 'SCOPE_REQUIRED':
      return '403 SCOPE_REQUIRED: Thao tác quản lý Rule chỉ chấp nhận phiên đăng nhập Web hợp lệ.';
    case 'AUDIT_UNAVAILABLE':
      return '503 AUDIT_UNAVAILABLE: Hệ thống kiểm toán tạm gián đoạn; giao dịch đã được rollback an toàn.';
    case 'SIMULATION_INPUT_INVALID':
      return `422 SIMULATION_INPUT_INVALID: Dữ liệu mẫu mô phỏng không hợp lệ (kiểu giá trị, thứ tự thời gian hoặc vượt 1000 mẫu)${firstPath}.`;
    case 'RULE_NOT_PUBLISHED':
      return '409 RULE_NOT_PUBLISHED: Rule chưa có phiên bản đã publish để bật (enable).';
    case 'RULE_DISABLED':
      return '409 RULE_DISABLED: Rule chưa được bật (ENABLED), không thể chạy RunNow.';
    case 'RULE_VERSION_CONFLICT':
      return '409 RULE_VERSION_CONFLICT: Phiên bản đang kích hoạt trên server vừa thay đổi. Hãy tải lại Rule trước khi gửi RunNow.';
    case 'IDEMPOTENCY_CONFLICT':
      return '409 IDEMPOTENCY_CONFLICT: Idempotency-Key vừa dùng cho một tham số khác. Hãy tạo ý định RunNow mới.';
    case 'NETWORK_ERROR':
    case 'SERVICE_UNAVAILABLE':
      if (error.detailsReason === 'SIMULATION_BUDGET_EXCEEDED') {
        return '503 SIMULATION_BUDGET_EXCEEDED: Kịch bản mô phỏng vượt ngân sách xử lý giới hạn; không tạo tác dụng phụ.';
      }
      return `${error.code}: Dịch vụ chưa sẵn sàng hoặc mất phản hồi (nếu vừa publish/RunNow, hãy tải lại trạng thái Rule để đối soát trước khi thử lại).`;
    case 'ENDPOINT_NOT_READY':
      return 'ENDPOINT_NOT_READY: Endpoint tương ứng chưa được mở trên backend hiện tại (capability gate).';
    default:
      return `${error.code} (HTTP ${error.status || 0})`;
  }
}
