import { useState } from 'react';
import {
  diffDashboardWidgetsById,
  type DashboardConflictState,
  type DashboardDraftContent,
  type DashboardWidgetDiffStatus,
} from './dashboardDraftState.ts';

export interface DashboardConflictPanelProps {
  conflict: DashboardConflictState;
  localWorking: DashboardDraftContent;
  onRetryFetchServer: () => void;
  onCopyServerField: (field: 'name' | 'widgets') => void;
  onApplyDraftOntoServerRevision: () => void;
  onDismissComparison: () => void;
  onDiscardDraftToServer: () => void;
}

/**
 * Chuyển mã trạng thái diff từng widget sang nhãn tiếng Việt dễ đọc.
 * Input
 * Param: status — trạng thái so sánh theo `widget.id`.
 * Output: nhãn mô tả sự khác biệt giữa bản nháp cục bộ và bản Server.
 */
function formatWidgetDiffStatusLabel(status: DashboardWidgetDiffStatus): string {
  switch (status) {
    case 'UNCHANGED':
      return 'Giống nhau';
    case 'MODIFIED':
      return 'Khác cấu hình / bố cục';
    case 'REORDERED':
      return 'Đổi vị trí mảng';
    case 'LOCAL_ONLY':
      return 'Chỉ có trong nháp';
    case 'SERVER_ONLY':
      return 'Chỉ có trên Server';
  }
}

/**
 * Panel đối chiếu xung đột CAS `412 VERSION_CONFLICT` dành riêng cho Dashboard Builder (`FEAT-TN-022`).
 * Giữ nguyên toàn bộ bản nháp cục bộ, hiển thị diff Tên + danh sách Widget theo `widget.id`,
 * hỗ trợ chép từng phần từ Server, nâng đích `If-Match` (không auto-save) hoặc xác nhận 2 bước bỏ nháp.
 * Input
 * Param: props — snapshot server mới nhất, bản nháp cục bộ và các handler hợp nhất không mất dữ liệu.
 * Output: JSX hộp thoại đối chiếu hoặc null khi không ở trạng thái xung đột.
 */
export function DashboardConflictPanel({
  conflict,
  localWorking,
  onRetryFetchServer,
  onCopyServerField,
  onApplyDraftOntoServerRevision,
  onDismissComparison,
  onDiscardDraftToServer,
}: DashboardConflictPanelProps) {
  const [confirmDiscardOpen, setConfirmDiscardOpen] = useState<boolean>(false);

  const serverSnapshot = conflict.serverSnapshot;
  const widgetDiffs = serverSnapshot
    ? diffDashboardWidgetsById(localWorking.widgets, serverSnapshot.widgets)
    : [];
  const nameChanged = serverSnapshot ? localWorking.name !== serverSnapshot.name : false;

  return (
    <div
      className="rule-conflict-panel"
      role="alert"
      aria-label="Đối chiếu xung đột phiên bản Dashboard"
    >
      <div className="op-panel-header">
        <div>
          <h4>Xung đột phiên bản (412 VERSION_CONFLICT) — Dashboard</h4>
          <p className="op-hint-line">
            Bản gốc đang sửa: <code>rev {conflict.baseRevision}</code>
            {conflict.currentRevisionFrom412 !== null && (
              <>
                {' '}
                · Server báo ở 412: <code>rev {conflict.currentRevisionFrom412}</code>
              </>
            )}
            {serverSnapshot && (
              <>
                {' '}
                · Bản đọc mới nhất: <code>rev {serverSnapshot.revision}</code>
              </>
            )}
          </p>
        </div>
        <button
          type="button"
          className="dev-btn"
          onClick={onDismissComparison}
        >
          Đóng so sánh (giữ nháp)
        </button>
      </div>

      <p className="op-hint-line">
        Bản nháp cục bộ của bạn không bị xóa. Hãy chọn từng phần từ Server hoặc áp dụng nháp lên revision hiện tại rồi kiểm tra trước khi tự bấm Lưu Dashboard.
      </p>

      {conflict.loadingServer && (
        <p className="op-hint-line">Đang tự động tải bản Dashboard mới nhất từ server (GET) để đối chiếu…</p>
      )}

      {conflict.fetchError && (
        <div className="dev-notice dev-notice-error" role="status">
          <span>Không tải được bản mới nhất từ server: {conflict.fetchError}</span>
          <div className="dev-actions-row">
            <button
              type="button"
              className="dev-btn"
              onClick={onRetryFetchServer}
            >
              Tải lại bản Server
            </button>
          </div>
        </div>
      )}

      {serverSnapshot && (
        <div className="rule-conflict-grid">
          <div className="rule-conflict-card">
            <div className="op-panel-header">
              <strong>
                Tên Dashboard ({nameChanged ? 'Khác nhau' : 'Giống nhau'})
              </strong>
              <button
                type="button"
                className="dev-btn"
                onClick={() => onCopyServerField('name')}
              >
                Lấy tên từ Server
              </button>
            </div>
            <p className="op-hint-line">
              Nháp cục bộ: <code>{localWorking.name || '(trống)'}</code>
            </p>
            <p className="op-hint-line">
              Server rev {serverSnapshot.revision}: <code>{serverSnapshot.name}</code>
            </p>
          </div>

          <div className="rule-conflict-card">
            <div className="op-panel-header">
              <strong>
                Danh sách Widget ({localWorking.widgets.length} nháp / {serverSnapshot.widgets.length} server)
              </strong>
              <button
                type="button"
                className="dev-btn"
                onClick={() => onCopyServerField('widgets')}
              >
                Lấy danh sách widget từ Server
              </button>
            </div>
            {widgetDiffs.length === 0 ? (
              <p className="op-hint-line">Cả hai bên đều chưa có widget nào.</p>
            ) : (
              <ul className="op-reason-list">
                {widgetDiffs.map((item) => {
                  const refWidget = item.localWidget ?? item.serverWidget!;
                  return (
                    <li key={item.widgetId}>
                      <code>{item.widgetId.slice(0, 8)}</code> ({refWidget.type}) —{' '}
                      <strong>{formatWidgetDiffStatusLabel(item.status)}</strong>
                    </li>
                  );
                })}
              </ul>
            )}
          </div>
        </div>
      )}

      <div className="dev-actions-row">
        {serverSnapshot && (
          <button
            type="button"
            className="dev-btn dev-btn-primary"
            onClick={onApplyDraftOntoServerRevision}
          >
            Áp dụng bản nháp lên revision {serverSnapshot.revision}
          </button>
        )}

        {!confirmDiscardOpen ? (
          <button
            type="button"
            className="dev-btn dev-btn-danger"
            onClick={() => setConfirmDiscardOpen(true)}
          >
            Bỏ nháp cục bộ & nạp bản Server
          </button>
        ) : (
          <>
            <button
              type="button"
              className="dev-btn dev-btn-danger"
              onClick={() => {
                setConfirmDiscardOpen(false);
                onDiscardDraftToServer();
              }}
            >
              Xác nhận bỏ nháp hiện tại
            </button>
            <button
              type="button"
              className="dev-btn"
              onClick={() => setConfirmDiscardOpen(false)}
            >
              Hủy bỏ
            </button>
          </>
        )}
      </div>
    </div>
  );
}
