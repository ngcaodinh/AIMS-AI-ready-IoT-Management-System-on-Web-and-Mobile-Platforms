import { useEffect, useState, type FormEvent } from 'react';
import type { SessionMetadata } from '../auth/api.ts';
import { formatUtcLabel } from '../preferences/timezoneFormatter.ts';
import { useCommittedRealtime } from '../workspace/useCommittedRealtime.ts';
import { isContractUuid, isJsonRecord, WorkspaceApiError } from '../workspace/workspaceApi.ts';
import {
  EXECUTION_STATUSES, getRuleExecution, isExecutionTimestamp, listRuleExecutions,
  type ExecutionDetail, type ExecutionFilters, type ExecutionPage,
} from './ruleHistoryApi.ts';

interface HistoryProps {
  workspaceId: string;
  ruleId: string;
  session: SessionMetadata;
  displayTimezone: string;
  offline: boolean;
  onSessionExpired?: () => void;
}

const NO_FILTERS = { from: '', to: '', status: '' };
const EXECUTION_REASONS: Record<string, string> = {
  SKIPPED_BUSY: 'Rule đang có lần chạy khác. Trigger này đã được bỏ qua.',
  SKIPPED_WORKSPACE_CAP: 'Workspace đã đạt giới hạn chạy đồng thời. Trigger này đã được bỏ qua.',
  CANCELLED_MANUAL_OVERRIDE: 'Điều khiển thủ công đã thay thế bước tự động còn chờ.',
  RULE_RATE_LIMITED: 'Rule đã chạm giới hạn tần suất. Các bước chưa gửi bị chặn.',
  UNKNOWN: 'Cần kiểm tra kết quả vật lý trước khi thao tác tiếp.',
};

/** Hiển thị nguyên mã quyết định của máy chủ và giải thích những mã vận hành thường gặp. */
function ExecutionReason({ reason }: { reason: string }) {
  return <span><code>{reason}</code>{EXECUTION_REASONS[reason] ? ` · ${EXECUTION_REASONS[reason]}` : ''}</span>;
}

/** Định dạng trường thời gian từ JSON snapshot theo múi giờ hồ sơ. */
function snapshotTime(value: unknown, timezone: string): string {
  return formatUtcLabel(isExecutionTimestamp(value) ? new Date(value).toISOString() : null, timezone, '—');
}

/**
 * Trình bày kết quả từ phiên bản đóng băng, bao gồm trace, chất lượng đầu vào và bằng chứng đến muộn.
 * Input
 * Param: detail — ảnh chụp của đúng lần chạy đã chọn.
 * Param: timezone — múi giờ dùng cho các mốc UTC.
 */
function ExecutionTimeline({ detail, timezone }: { detail: ExecutionDetail; timezone: string }) {
  const policy = isJsonRecord(detail.ruleVersion.policy) ? detail.ruleVersion.policy : {};
  const inputs = isJsonRecord(detail.inputSnapshot.inputs) ? detail.inputSnapshot.inputs : {};
  const streams = Array.isArray(inputs.streams) ? inputs.streams.filter(isJsonRecord) : [];
  const trace = detail.conditionTrace;
  const nodes = Array.isArray(trace.nodes) ? trace.nodes.filter(isJsonRecord) : [];
  return (
    <section className="rule-section-card rule-history-detail" aria-label="Chi tiết thực thi">
      <h4>Chi tiết thực thi · {detail.status}</h4>
      <p>Phiên bản đã chạy <code>{detail.ruleVersionId}</code> · Trigger <code>{detail.triggerId}</code></p>
      {detail.terminalReason && <p><ExecutionReason reason={detail.terminalReason} /></p>}
      <p>Bắt đầu {snapshotTime(detail.startedAt, timezone)} · Kết thúc {snapshotTime(detail.completedAt, timezone)} · Hạn {snapshotTime(detail.deadline, timezone)}</p>
      {(policy.onFailure === 'STOP' || policy.onFailure === 'CONTINUE') && (
        <p>Chính sách <strong>{policy.onFailure}</strong> · Ưu tiên <strong>{String(policy.priority ?? '—')}</strong>.{' '}
          {policy.onFailure === 'STOP' ? 'Dừng chuỗi khi bước thất bại.' : 'Có thể tiếp tục sau lỗi đã xác định khi điều kiện thực thi còn hợp lệ.'}
        </p>
      )}
      {detail.status === 'NEEDS_ATTENTION' && <p role="status">Cần kiểm tra kết quả thực tế. Lần chạy đã dừng và không tự chạy lại.</p>}
      {detail.terminalActionIndex !== null && <p>Bước cuối ghi nhận kết quả {detail.terminalActionIndex + 1}</p>}
      <h4>Điều kiện và dữ liệu tại thời điểm chạy</h4>
      {typeof trace.rootTruth === 'string' && <p>Kết quả điều kiện <strong>{trace.rootTruth}</strong> · {snapshotTime(trace.evaluationAt, timezone)}</p>}
      {nodes.length > 0 && <ul>
        {nodes.map(
          /** Hiển thị đường dẫn nhánh để giữ vị trí nút trong cây AND/OR. */
          (node, index) => <li key={index}><code>{String(node.path ?? '/')}</code> · {String(node.kind ?? node.type ?? '')} · {String(node.truth ?? '')} · {String(node.reasonCode ?? '')}</li>,
        )}
      </ul>}
      {streams.length > 0 && <ul>
        {streams.map(
          /** Giữ chất lượng, nguồn thời gian và giá trị gốc của từng stream. */
          (sample, index) => (
            <li key={index}><code>{String(sample.stream ?? '—')}</code> · {String(sample.quality ?? '—')} · {String(sample.timeBasis ?? '—')}
              {' · '}Giá trị {JSON.stringify(sample.value ?? null)} · Ghi nhận {snapshotTime(sample.observedAt, timezone)} · Nhận {snapshotTime(sample.receivedAt, timezone)}
            </li>
          ),
        )}
      </ul>}
      <details>
        <summary>Ảnh chụp trigger, cây điều kiện và đầu vào</summary>
        <pre>{JSON.stringify({ trigger: detail.trigger, conditions: detail.ruleVersion.conditions, input: detail.inputSnapshot, trace }, null, 2)}</pre>
      </details>
      <h4>Các bước thực thi</h4>
      {detail.actionTimeline.length === 0 && <p>Không có bước hành động được tạo.</p>}
      <ol>
        {detail.actionTimeline.map(
          /** Mỗi bước lấy trạng thái và kết quả trực tiếp từ timeline đã commit. */
          (action) => (
            <li key={action.index} value={action.index + 1}>
              <strong>{action.type} · {action.status}</strong>
              {action.resultCode && <> · <ExecutionReason reason={action.resultCode} /></>}
              {action.reason && action.reason !== action.resultCode && <> · <ExecutionReason reason={action.reason} /></>}
              <p>Bắt đầu {snapshotTime(action.startedAt, timezone)} · Kết thúc {snapshotTime(action.completedAt, timezone)}</p>
              {action.dueAt && <p>Đến hạn WAIT {snapshotTime(action.dueAt, timezone)}</p>}
              {action.commandId && <p>Mã lệnh <code>{action.commandId}</code> · Theo dõi kết quả lệnh ở màn hình điều khiển thiết bị.</p>}
              {action.type === 'NOTIFY' && action.status === 'SUCCEEDED' && <p>Sự kiện đã được ghi vào hộp thư. Việc gửi push được theo dõi riêng.</p>}
              {action.lateEvidence.length > 0 && <ul aria-label="Bằng chứng đến muộn">
                {action.lateEvidence.map(
                  /** Chiếu mốc nhận bằng chứng mà không suy diễn việc tiếp tục chuỗi. */
                  (evidence) => <li key={evidence.evidenceId}>Bằng chứng đến muộn · {snapshotTime(evidence.receivedAt, timezone)} · <code>{evidence.evidenceId}</code></li>,
                )}
              </ul>}
            </li>
          ),
        )}
      </ol>
    </section>
  );
}

/**
 * Hiển thị WB-10 với phạm vi Rule đã lưu; component cha gắn key theo phiên/workspace/Rule.
 * Input
 * Param: props — scope HTTP, múi giờ, kết nối và callback khi phiên hết hiệu lực.
 */
export function RuleExecutionHistory({ workspaceId, ruleId, session, displayTimezone, offline, onSessionExpired }: HistoryProps) {
  const [draftFilters, setDraftFilters] = useState(NO_FILTERS);
  const [filters, setFilters] = useState<ExecutionFilters>(NO_FILTERS);
  const [version, setVersion] = useState('');
  const [cursors, setCursors] = useState<readonly (string | null)[]>([null]);
  const [page, setPage] = useState<ExecutionPage | null>(null);
  const [selected, setSelected] = useState<string | null>(null);
  const [detail, setDetail] = useState<ExecutionDetail | null>(null);
  const [pageError, setPageError] = useState('');
  const [detailError, setDetailError] = useState('');
  const [filterError, setFilterError] = useState('');
  const [refreshVersion, setRefreshVersion] = useState(0);
  const cursor = cursors[cursors.length - 1];

  /** Đọc trang theo bộ lọc đã áp dụng, hủy snapshot cũ khi đổi trang hoặc nhận invalidation. */
  useEffect(() => {
    if (offline) return;
    const controller = new AbortController();
    void listRuleExecutions({ workspaceId, session, signal: controller.signal }, ruleId, filters, cursor).then(
      /** Chỉ commit trang mới khi request vẫn thuộc phạm vi hiện tại. */
      (next) => {
        if (controller.signal.aborted) return;
        setPage(next);
        setPageError('');
      },
      /** Xóa lịch sử khi mất quyền; trả thông tin hữu ích nếu cursor hết hạn hoặc route chưa phục vụ. */
      (error: unknown) => {
        if (controller.signal.aborted) return;
        const apiError = error instanceof WorkspaceApiError ? error : null;
        setPage(null);
        if (apiError?.status === 401 || apiError?.code === 'AUTH_CONTEXT_MISMATCH') onSessionExpired?.();
        if (apiError && [401, 403, 404, 409].includes(apiError.status)) {
          setSelected(null);
          setDetail(null);
        }
        setPageError(apiError?.status === 404
          ? 'Không tìm thấy lịch sử hoặc bạn không có quyền truy cập.'
          : `Không thể tải lịch sử (${apiError?.code ?? 'NETWORK_ERROR'}).`);
      },
    );
    /** Hủy đọc khi đổi bộ lọc, cursor hoặc phạm vi. */
    return () => controller.abort();
  }, [workspaceId, session, ruleId, filters, cursor, refreshVersion, offline, onSessionExpired]);

  /** Đọc lại chi tiết đã chọn sau reconnect/ACK; không giữ kết quả cũ khi server từ chối. */
  useEffect(() => {
    if (!selected || offline) return;
    const controller = new AbortController();
    void getRuleExecution({ workspaceId, session, signal: controller.signal }, selected).then(
      /** Đồng bộ đúng phiên bản dữ liệu đã commit của lần chạy đang xem. */
      (next) => {
        if (controller.signal.aborted) return;
        setDetail(next);
        setDetailError('');
      },
      /** Hiển thị chung cho ID hết hạn, thiếu hoặc ngoài phạm vi. */
      (error: unknown) => {
        if (controller.signal.aborted) return;
        const apiError = error instanceof WorkspaceApiError ? error : null;
        if (apiError?.status === 401 || apiError?.code === 'AUTH_CONTEXT_MISMATCH') onSessionExpired?.();
        setDetail(null);
        setDetailError(apiError?.status === 404
          ? 'Không tìm thấy lần chạy hoặc bạn không có quyền truy cập.'
          : `Không thể tải chi tiết (${apiError?.code ?? 'NETWORK_ERROR'}).`);
      },
    );
    /** Ngăn request của ID cũ cập nhật màn hình sau khi đổi lựa chọn. */
    return () => controller.abort();
  }, [selected, offline, workspaceId, session, refreshVersion, onSessionExpired]);

  /** Lên lịch đọc lại bằng tín hiệu chung cho trang và chi tiết. */
  function refresh(): void {
    setRefreshVersion(
      /** Công dồn các invalidation và thao tác refresh liên tiếp. */
      (current) => current + 1,
    );
  }

  useCommittedRealtime({
    workspaceId,
    session,
    offline,
    resources: [
      ...(selected ? [{ resourceType: 'EXECUTION' as const, resourceId: selected }] : []),
      ...(page?.items ?? []).map(
        /** Theo dõi các UUID có sẵn trong snapshot trang. */
        (item) => ({ resourceType: 'EXECUTION' as const, resourceId: item.executionId }),
      ),
    ],
    refresh,
    /** Tạm ẩn dữ liệu khi socket từ chối phạm vi trước khi đọc lại qua HTTP. */
    recheck: () => {
      setPage(null);
      setDetail(null);
      refresh();
    },
    /** Bỏ qua frame trùng hoặc cũ hơn revision đã tải của từng lần chạy. */
    onEvent: (invalidation) => {
      if (invalidation.kind !== 'batch2b' || invalidation.event.ruleId !== ruleId.toLowerCase()) return;
      const { resourceId, revision } = invalidation.event;
      const row = page?.items.find(
        /** So khớp ID của hàng trong bộ lọc hiện tại. */
        (item) => item.executionId === resourceId,
      );
      if ((row && row.revision < revision) || (selected === resourceId && (detail?.revision ?? 0) < revision)) refresh();
    },
  });

  /** Áp dụng bộ lọc thời gian UTC và đặt lại cursor đã ký của truy vấn cũ. */
  function applyFilters(event: FormEvent<HTMLFormElement>): void {
    event.preventDefault();
    const fromMs = draftFilters.from ? Date.parse(`${draftFilters.from}Z`) : null;
    const toMs = draftFilters.to ? Date.parse(`${draftFilters.to}Z`) : null;
    const versionId = String(new FormData(event.currentTarget).get('version') ?? '').trim().toLowerCase();
    // Khoảng lịch sử tối đa 30 ngày theo contract, với mốc kết thúc loại trừ.
    const maxRangeMs = 30 * 24 * 60 * 60 * 1000;
    if ((versionId && !isContractUuid(versionId)) || Number.isNaN(fromMs) || Number.isNaN(toMs)
      || (fromMs !== null && toMs !== null && (toMs <= fromMs || toMs - fromMs > maxRangeMs))) {
      setFilterError('Kiểm tra UUID phiên bản và khoảng UTC tối đa 30 ngày.');
      return;
    }
    const from = fromMs === null ? '' : new Date(fromMs).toISOString();
    const to = toMs === null ? '' : new Date(toMs).toISOString();
    setFilterError('');
    if (cursor !== null || from !== filters.from || to !== filters.to || draftFilters.status !== filters.status) {
      setPage(null);
      setFilters({ from, to, status: draftFilters.status });
      setCursors([null]);
    }
    setVersion(versionId);
    setSelected(null);
    setDetail(null);
    setDetailError('');
  }

  /** Chuyển trang hoặc quay lại bằng cursor từ cùng bộ lọc server. */
  function changePage(next: readonly (string | null)[]): void {
    setPage(null);
    setPageError('');
    setCursors(next);
  }

  const rows = page?.items.filter(
    /** Provider v1 không nhận version query; lọc UUID chính xác trong từng trang đã tải. */
    (item) => !version || item.ruleVersionId === version,
  );
  return (
    <section className="rule-section-card rule-history" aria-label="Lịch sử thực thi">
      <h3>Lịch sử thực thi</h3>
      <p>Lần chạy thật trong 30 ngày gần nhất.</p>
      <form className="rule-history-filters" onSubmit={applyFilters}>
        <label>Từ (UTC)<input type="datetime-local" value={draftFilters.from} onChange={
          /** Lưu thời điểm đầu trước khi người dùng áp dụng. */
          (event) => setDraftFilters({ ...draftFilters, from: event.currentTarget.value })
        } /></label>
        <label>Đến (UTC)<input type="datetime-local" value={draftFilters.to} onChange={
          /** Lưu thời điểm cuối trước khi người dùng áp dụng. */
          (event) => setDraftFilters({ ...draftFilters, to: event.currentTarget.value })
        } /></label>
        <label>Trạng thái<select value={draftFilters.status} onChange={
          /** Lưu trạng thái để gửi bằng query của provider. */
          (event) => setDraftFilters({ ...draftFilters, status: event.currentTarget.value })
        }><option value="">Tất cả</option>{EXECUTION_STATUSES.map(
          /** Cung cấp toàn bộ trạng thái hợp lệ của lịch sử v1. */
          (status) => <option key={status}>{status}</option>,
        )}</select></label>
        <label>UUID phiên bản trong từng trang<input name="version" /></label>
        <button type="submit" className="dev-btn dev-btn-primary" disabled={offline}>Áp dụng bộ lọc</button>
        <button type="button" className="dev-btn dev-btn-ghost" disabled={offline} onClick={refresh}>Tải lại</button>
      </form>
      {filterError && <p role="alert">{filterError}</p>}
      {offline && <p role="status">Đang ngoại tuyến. Dữ liệu đã tải có thể đã thay đổi.</p>}
      {pageError && <p role="alert">{pageError}</p>}
      {!offline && !page && !pageError && <p role="status">Đang tải lịch sử…</p>}
      {rows?.length === 0 && <p>Trang này không có lần chạy phù hợp.</p>}
      {rows && rows.length > 0 && <ul className="rule-history-list">
        {rows.map(
          /** Chọn một lần chạy bằng ID được cung cấp trong trang đã kiểm quyền. */
          (row) => <li key={row.executionId}>
            <button type="button" className="dev-btn dev-btn-ghost" aria-pressed={selected === row.executionId}
              disabled={offline}
              onClick={
                /** Chỉ tải chi tiết mới khi đổi ID; tránh xóa snapshot đang mở. */
                () => {
                  if (selected === row.executionId) return;
                  setDetail(null);
                  setDetailError('');
                  setSelected(row.executionId);
                }
              }>{row.status} · {snapshotTime(row.createdAt, displayTimezone)}</button>
            <p>Phiên bản <code>{row.ruleVersionId}</code>{row.terminalReason && <> · <ExecutionReason reason={row.terminalReason} /></>}</p>
          </li>,
        )}
      </ul>}
      <div className="rule-inline-actions">
        {cursors.length > 1 && <button type="button" className="dev-btn dev-btn-ghost" disabled={offline} onClick={
          /** Dùng lại cursor của trang trước trong cùng bộ lọc. */
          () => changePage(cursors.slice(0, -1))
        }>Trang trước</button>}
        {page?.nextCursor && <button type="button" className="dev-btn dev-btn-ghost" disabled={offline} onClick={
          /** Chuyển đến trang sau bằng cursor server. */
          () => changePage([...cursors, page.nextCursor])
        }>Trang tiếp</button>}
      </div>
      {detailError && <p role="alert">{detailError}</p>}
      {!offline && selected && !detail && !detailError && <p role="status">Đang tải chi tiết…</p>}
      {detail && <ExecutionTimeline detail={detail} timezone={displayTimezone} />}
    </section>
  );
}
