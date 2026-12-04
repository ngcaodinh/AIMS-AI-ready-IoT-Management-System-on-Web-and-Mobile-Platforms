import { useState } from 'react';
import type { RuleDiffField, RuleDraftContentDto } from './ruleContract.ts';
import {
  computeRuleConflictDiff,
  extractRuleDraftContent,
  type RuleConflictState,
} from './ruleDraftState.ts';
import {
  formatActionSummary,
  formatConditionsSummary,
  formatTriggerSummary,
} from './ruleUiHelpers.ts';

interface RuleConflictPanelProps {
  conflict: RuleConflictState;
  working: RuleDraftContentDto;
  baseRevision: number | null;
  onRetryFetchServer: () => void;
  onSelectFieldSource: (field: RuleDiffField, choice: 'server' | 'working') => void;
  onReapplyOntoServer: () => void;
  onDiscardWorking: () => void;
  onCancelComparison: () => void;
}

/**
 * Bảng đối chiếu xung đột 412 `VERSION_CONFLICT` (`FEAT-TN-022` §8.4):
 * hiển thị song song bản nháp cục bộ (`working`) và bản authoritative từ server (`serverSnapshot`),
 * phân biệt rõ action đổi vị trí/thêm/xóa theo UUID ổn định và không bao giờ tự merge hoặc force-overwrite.
 * Input
 * Param: props — trạng thái conflict, bản nháp cục bộ, revision gốc và các callback xử lý tường minh.
 * Output: khung so sánh có xác nhận hai bước khi hủy bỏ nháp cục bộ.
 */
export function RuleConflictPanel({
  conflict,
  working,
  baseRevision,
  onRetryFetchServer,
  onSelectFieldSource,
  onReapplyOntoServer,
  onDiscardWorking,
  onCancelComparison,
}: RuleConflictPanelProps) {
  const [confirmDiscard, setConfirmDiscard] = useState(false);
  const serverSnapshot = conflict.serverSnapshot;
  const serverContent = serverSnapshot ? extractRuleDraftContent(serverSnapshot) : null;
  const diffReport = serverContent ? computeRuleConflictDiff(working, serverContent) : null;

  return (
    <section className="rule-conflict-panel" role="region" aria-label="Đối chiếu xung đột revision 412">
      <div className="rule-section-head">
        <div>
          <h4>Xung đột chỉnh sửa đồng thời (412 VERSION_CONFLICT)</h4>
          <p className="op-hint-line">
            Bản nháp của bạn dựa trên revision <strong>{baseRevision ?? '?'}</strong>
            {conflict.currentRevisionFrom412
              ? ` · Server báo lỗi tại revision ${conflict.currentRevisionFrom412}`
              : ''}
            {serverSnapshot ? ` · Bản mới nhất vừa tải: revision ${serverSnapshot.revision}` : ''}.
            Bản nháp chưa lưu của bạn vẫn được giữ nguyên.
          </p>
        </div>
        <button
          type="button"
          className="dev-btn dev-btn-ghost"
          onClick={onCancelComparison}
        >
          Đóng so sánh (giữ nháp)
        </button>
      </div>

      {conflict.loadingServer ? (
        <p className="auth-progress" role="status">
          <span className="auth-spinner" aria-hidden="true" />
          Đang tải bản Rule mới nhất từ server để đối chiếu…
        </p>
      ) : null}

      {conflict.fetchError ? (
        <div className="rule-inline-error" role="alert">
          <span>{conflict.fetchError}</span>
          <button type="button" className="dev-btn dev-btn-ghost" onClick={onRetryFetchServer}>
            Thử tải lại bản Server
          </button>
        </div>
      ) : null}

      {serverSnapshot && serverContent && diffReport ? (
        <div className="rule-stack">
          <div className="rule-conflict-grid">
            <div className="rule-conflict-row">
              <div>
                <strong>Tên rule</strong>{' '}
                {diffReport.nameChanged ? (
                  <span className="dev-badge dev-badge-amber">Khác nhau</span>
                ) : (
                  <span className="dev-badge dev-badge-teal">Giống nhau</span>
                )}
                <p className="op-hint-line">Nháp của bạn: {working.name}</p>
                <p className="op-hint-line">Server (rev {serverSnapshot.revision}): {serverContent.name}</p>
              </div>
              {diffReport.nameChanged ? (
                <button
                  type="button"
                  className="dev-btn dev-btn-ghost"
                  onClick={
                    /** Lấy tên rule từ bản server vào working draft. */
                    () => onSelectFieldSource('name', 'server')
                  }
                >
                  Lấy tên từ Server
                </button>
              ) : null}
            </div>

            <div className="rule-conflict-row">
              <div>
                <strong>Trigger</strong>{' '}
                {diffReport.triggerChanged ? (
                  <span className="dev-badge dev-badge-amber">Khác nhau</span>
                ) : (
                  <span className="dev-badge dev-badge-teal">Giống nhau</span>
                )}
                <p className="op-hint-line">Nháp của bạn: {formatTriggerSummary(working.trigger)}</p>
                <p className="op-hint-line">Server: {formatTriggerSummary(serverContent.trigger)}</p>
              </div>
              {diffReport.triggerChanged ? (
                <button
                  type="button"
                  className="dev-btn dev-btn-ghost"
                  onClick={
                    /** Lấy trigger từ bản server vào working draft. */
                    () => onSelectFieldSource('trigger', 'server')
                  }
                >
                  Lấy Trigger từ Server
                </button>
              ) : null}
            </div>

            <div className="rule-conflict-row">
              <div>
                <strong>Điều kiện (IF / AST)</strong>{' '}
                {diffReport.conditionsChanged ? (
                  <span className="dev-badge dev-badge-amber">Khác nhau</span>
                ) : (
                  <span className="dev-badge dev-badge-teal">Giống nhau</span>
                )}
                <p className="op-hint-line">Nháp của bạn: {formatConditionsSummary(working.conditions)}</p>
                <p className="op-hint-line">Server: {formatConditionsSummary(serverContent.conditions)}</p>
              </div>
              {diffReport.conditionsChanged ? (
                <button
                  type="button"
                  className="dev-btn dev-btn-ghost"
                  onClick={
                    /** Lấy cây điều kiện từ bản server vào working draft. */
                    () => onSelectFieldSource('conditions', 'server')
                  }
                >
                  Lấy Conditions từ Server
                </button>
              ) : null}
            </div>

            <div className="rule-conflict-row">
              <div>
                <strong>Hành động (Actions theo ID &amp; thứ tự)</strong>{' '}
                {diffReport.actionsChanged ? (
                  <span className="dev-badge dev-badge-amber">Khác nhau</span>
                ) : (
                  <span className="dev-badge dev-badge-teal">Giống nhau</span>
                )}
                <ul className="rule-action-diff-list">
                  {diffReport.actionEntries.map((entry) => (
                    <li key={entry.id}>
                      <code>{entry.id.slice(0, 8)}</code> [{entry.status}]
                      {entry.localAction ? ` · Nháp #${(entry.localIndex ?? 0) + 1}: ${formatActionSummary(entry.localAction)}` : ''}
                      {entry.serverAction ? ` · Server #${(entry.serverIndex ?? 0) + 1}: ${formatActionSummary(entry.serverAction)}` : ''}
                    </li>
                  ))}
                </ul>
              </div>
              {diffReport.actionsChanged ? (
                <button
                  type="button"
                  className="dev-btn dev-btn-ghost"
                  onClick={
                    /** Lấy danh sách actions từ bản server vào working draft. */
                    () => onSelectFieldSource('actions', 'server')
                  }
                >
                  Lấy Actions từ Server
                </button>
              ) : null}
            </div>

            <div className="rule-conflict-row">
              <div>
                <strong>Policy</strong>{' '}
                {diffReport.policyChanged ? (
                  <span className="dev-badge dev-badge-amber">Khác nhau</span>
                ) : (
                  <span className="dev-badge dev-badge-teal">Giống nhau</span>
                )}
                <p className="op-hint-line">
                  Nháp của bạn: {working.policy.priority} · cooldown {working.policy.cooldownSeconds}s · {working.policy.onFailure}
                </p>
                <p className="op-hint-line">
                  Server: {serverContent.policy.priority} · cooldown {serverContent.policy.cooldownSeconds}s · {serverContent.policy.onFailure}
                </p>
              </div>
              {diffReport.policyChanged ? (
                <button
                  type="button"
                  className="dev-btn dev-btn-ghost"
                  onClick={
                    /** Lấy policy từ bản server vào working draft. */
                    () => onSelectFieldSource('policy', 'server')
                  }
                >
                  Lấy Policy từ Server
                </button>
              ) : null}
            </div>
          </div>

          <div className="rule-inline-actions">
            <button
              type="button"
              className="dev-btn dev-btn-primary"
              onClick={onReapplyOntoServer}
            >
              Áp dụng bản nháp lên revision {serverSnapshot.revision}
            </button>

            {!confirmDiscard ? (
              <button
                type="button"
                className="dev-btn dev-btn-ghost"
                onClick={
                  /** Yêu cầu xác nhận lần hai trước khi hủy bỏ bản nháp cục bộ. */
                  () => setConfirmDiscard(true)
                }
              >
                Bỏ nháp cục bộ &amp; nạp bản Server
              </button>
            ) : (
              <>
                <button
                  type="button"
                  className="dev-btn dev-btn-danger"
                  onClick={
                    /** Xác nhận bỏ toàn bộ thay đổi chưa lưu để đồng bộ sạch với server. */
                    () => {
                      setConfirmDiscard(false);
                      onDiscardWorking();
                    }
                  }
                >
                  Xác nhận bỏ toàn bộ thay đổi cục bộ
                </button>
                <button
                  type="button"
                  className="dev-btn dev-btn-ghost"
                  onClick={
                    /** Hủy yêu cầu discard để tiếp tục đối chiếu. */
                    () => setConfirmDiscard(false)
                  }
                >
                  Giữ lại để đối chiếu
                </button>
              </>
            )}
          </div>
        </div>
      ) : null}
    </section>
  );
}
