import type { SessionMetadata } from '../auth/api.ts';
import {
  isContractUuid, isJsonRecord, isPositiveInt, workspaceRequest, WorkspaceApiError,
} from '../workspace/workspaceApi.ts';

export const EXECUTION_STATUSES = [
  'EVALUATING', 'RUNNING', 'WAITING', 'NO_MATCH', 'SKIPPED', 'SUCCEEDED', 'PARTIAL', 'FAILED',
  'NEEDS_ATTENTION', 'CANCELLED',
] as const;
type ExecutionStatus = typeof EXECUTION_STATUSES[number];
const ACTION_TYPES = ['SET_VALUE', 'WAIT', 'NOTIFY'];
const ACTION_STATUSES = [
  'BLOCKED', 'READY', 'WAITING', 'DISPATCHING', 'AWAITING_RESULT', 'SUCCEEDED', 'FAILED', 'CANCELLED', 'NEEDS_ATTENTION',
];
const ACTION_RESULTS = ['SUCCEEDED', 'FAILED_KNOWN', 'CANCELLED_GUARD', 'CANCELLED_DEADLINE', 'UNKNOWN'];

interface ExecutionSummary {
  executionId: string;
  ruleVersionId: string;
  triggerId: string;
  createdAt: string;
  startedAt: string | null;
  completedAt: string | null;
  status: ExecutionStatus;
  terminalReason: string | null;
  terminalActionIndex: number | null;
  revision: number;
  updatedAt: string;
}

interface ExecutionAction {
  index: number;
  type: string;
  status: string;
  startedAt: string | null;
  completedAt: string | null;
  dueAt: string | null;
  commandId: string | null;
  resultCode: string | null;
  reason: string | null;
  lateEvidence: { evidenceId: string; receivedAt: string }[];
}

export interface ExecutionDetail extends ExecutionSummary {
  deadline: string | null;
  ruleVersion: Record<string, unknown>;
  trigger: Record<string, unknown>;
  inputSnapshot: Record<string, unknown>;
  conditionTrace: Record<string, unknown>;
  actionTimeline: ExecutionAction[];
}

export interface ExecutionPage {
  items: ExecutionSummary[];
  nextCursor: string | null;
}

interface HistoryScope {
  workspaceId: string;
  session: SessionMetadata;
  signal: AbortSignal;
}

export interface ExecutionFilters {
  from: string;
  to: string;
  status: string;
}

const EXECUTION_TIME_PATTERN = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/;

/** Chấp nhận cả UTC Z và offset RFC 3339 do projection JSONB PostgreSQL trả về. */
export function isExecutionTimestamp(value: unknown): value is string {
  return typeof value === 'string' && EXECUTION_TIME_PATTERN.test(value) && Number.isFinite(Date.parse(value));
}

/** Kiểm tra timestamp UTC có thể chưa tồn tại khi lần chạy đang chờ. */
function isNullableTime(value: unknown): value is string | null {
  return value === null || isExecutionTimestamp(value);
}

/** Kiểm tra vị trí của một trong tối đa 5 bước đã phát hành. */
function isActionIndex(value: unknown): value is number {
  return typeof value === 'number' && Number.isInteger(value) && value >= 0 && value < 5;
}

/** Parse các trường chung mà trang và chi tiết lấy từ cùng projection. */
function parseExecutionSummary(raw: unknown): ExecutionSummary {
  if (!isJsonRecord(raw) || raw.schemaVersion !== 1 || !isContractUuid(raw.executionId)
    || !isContractUuid(raw.ruleVersionId) || typeof raw.triggerId !== 'string' || !raw.triggerId
    || !isExecutionTimestamp(raw.createdAt) || !isNullableTime(raw.startedAt) || !isNullableTime(raw.completedAt)
    || !EXECUTION_STATUSES.includes(raw.status as ExecutionStatus)
    || !(raw.terminalReason === null || typeof raw.terminalReason === 'string')
    || !isPositiveInt(raw.revision) || !isExecutionTimestamp(raw.updatedAt) || !isJsonRecord(raw.summary)
    || !(raw.summary.terminalActionIndex === null || isActionIndex(raw.summary.terminalActionIndex))) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  if ((raw.status === 'NO_MATCH' || raw.status === 'SKIPPED') && raw.startedAt !== null) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    executionId: raw.executionId, ruleVersionId: raw.ruleVersionId, triggerId: raw.triggerId,
    createdAt: raw.createdAt, startedAt: raw.startedAt, completedAt: raw.completedAt,
    status: raw.status as ExecutionStatus, terminalReason: raw.terminalReason,
    terminalActionIndex: raw.summary.terminalActionIndex, revision: raw.revision, updatedAt: raw.updatedAt,
  };
}

/** Parse một bước thực thi, giữ bằng chứng đến muộn độc lập kết quả đã chốt. */
function parseExecutionAction(raw: unknown): ExecutionAction {
  if (!isJsonRecord(raw) || !isActionIndex(raw.index) || typeof raw.type !== 'string' || !ACTION_TYPES.includes(raw.type)
    || typeof raw.status !== 'string' || !ACTION_STATUSES.includes(raw.status)
    || !isNullableTime(raw.startedAt) || !isNullableTime(raw.completedAt) || !isNullableTime(raw.dueAt)
    || !(raw.commandId === null || isContractUuid(raw.commandId))
    || !(raw.resultCode === null || (typeof raw.resultCode === 'string' && ACTION_RESULTS.includes(raw.resultCode)))
    || !(raw.reason === null || typeof raw.reason === 'string') || !Array.isArray(raw.lateEvidence)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const lateEvidence = raw.lateEvidence.map(
    /** Kiểm tra ID và thời gian nhận của từng bằng chứng đã lưu. */
    (evidence: unknown) => {
      if (!isJsonRecord(evidence) || !isContractUuid(evidence.evidenceId) || !isExecutionTimestamp(evidence.receivedAt)) {
        throw new WorkspaceApiError('PROTOCOL_ERROR');
      }
      return { evidenceId: evidence.evidenceId, receivedAt: evidence.receivedAt };
    },
  );
  return {
    index: raw.index, type: raw.type, status: raw.status, startedAt: raw.startedAt,
    completedAt: raw.completedAt, dueAt: raw.dueAt, commandId: raw.commandId,
    resultCode: raw.resultCode, reason: raw.reason, lateEvidence,
  };
}

/** Parse một trang cùng cursor opaque do server ký cho bộ lọc hiện hành. */
export function parseExecutionPage(raw: unknown): ExecutionPage {
  if (!isJsonRecord(raw) || !Array.isArray(raw.items) || raw.items.length > 100
    || !(raw.nextCursor === null || (typeof raw.nextCursor === 'string' && raw.nextCursor.length > 0))) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return { items: raw.items.map(parseExecutionSummary), nextCursor: raw.nextCursor };
}

/** Kiểm tra chi tiết bất biến của đúng ID đã yêu cầu trước khi hiển thị lịch sử. */
export function parseExecutionDetail(raw: unknown, executionId: string): ExecutionDetail {
  const summary = parseExecutionSummary(raw);
  if (!isJsonRecord(raw) || summary.executionId !== executionId || !isJsonRecord(raw.ruleVersion)
    || (raw.ruleVersion.ruleVersionId !== undefined && raw.ruleVersion.ruleVersionId !== summary.ruleVersionId)
    || !isJsonRecord(raw.trigger) || !isJsonRecord(raw.inputSnapshot) || !isJsonRecord(raw.conditionTrace)
    || !isNullableTime(raw.deadline) || !Array.isArray(raw.actionTimeline) || raw.actionTimeline.length > 5) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  const actionTimeline = raw.actionTimeline.map(parseExecutionAction).sort(
    /** Khôi phục thứ tự bước theo index bất biến do Rule version cấp. */
    (left, right) => left.index - right.index,
  );
  if ((summary.status === 'NO_MATCH' || summary.status === 'SKIPPED') && (actionTimeline.length || raw.deadline !== null)) {
    throw new WorkspaceApiError('PROTOCOL_ERROR');
  }
  return {
    ...summary, ruleVersion: raw.ruleVersion, trigger: raw.trigger, inputSnapshot: raw.inputSnapshot,
    conditionTrace: raw.conditionTrace, deadline: raw.deadline, actionTimeline,
  };
}

/** Đọc lịch sử thật của Rule hiện hành bằng bộ lọc UTC và cursor đã ký. */
export async function listRuleExecutions(
  scope: HistoryScope, ruleId: string, filters: ExecutionFilters, cursor: string | null,
): Promise<ExecutionPage> {
  if (!isContractUuid(ruleId)) throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  const params = new URLSearchParams();
  if (filters.from) params.set('from', filters.from);
  if (filters.to) params.set('to', filters.to);
  if (filters.status) params.set('status', filters.status);
  if (cursor) params.set('cursor', cursor);
  const { body } = await workspaceRequest(`/rules/${ruleId}/executions?${params}`, { ...scope, method: 'GET' });
  return parseExecutionPage(body);
}

/** Đọc chi tiết đã commit theo ID; server kiểm tra lại quyền riêng ở mỗi request. */
export async function getRuleExecution(scope: HistoryScope, executionId: string): Promise<ExecutionDetail> {
  if (!isContractUuid(executionId)) throw new WorkspaceApiError('RESOURCE_NOT_FOUND', 404);
  const { body } = await workspaceRequest(`/executions/${executionId}`, { ...scope, method: 'GET' });
  return parseExecutionDetail(body, executionId);
}
