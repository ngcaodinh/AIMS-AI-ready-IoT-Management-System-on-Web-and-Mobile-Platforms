import { countCodePoints, type ApiFieldError } from '../workspace/workspaceApi.ts';
import {
  computeTotalWaitSeconds,
  createRuleActionUuid,
  MAX_RULE_ACTIONS,
  MAX_RULE_NOTIFY_ACTIONS,
  MAX_RULE_NOTIFY_MESSAGE_CODE_POINTS,
  MAX_RULE_WAIT_SECONDS,
  MAX_RULE_WAIT_TOTAL_SECONDS,
  MIN_RULE_WAIT_SECONDS,
  RULE_NOTIFY_ALLOWED_TOKENS,
  type RuleActionDto,
} from './ruleContract.ts';
import {
  formatDeviceBindingLabel,
  getDefaultScalarForStream,
  getWritableRuleStreams,
  parseRuleScalarInput,
  type DeviceCatalogEntry,
} from './ruleUiHelpers.ts';

interface RuleActionEditorProps {
  actions: readonly RuleActionDto[];
  readOnly: boolean;
  deviceCatalog: Readonly<Record<string, DeviceCatalogEntry>>;
  loadedDeviceIds: readonly string[];
  fieldErrors: readonly ApiFieldError[];
  onChange: (nextActions: RuleActionDto[]) => void;
}

/**
 * Biểu mẫu quản lý chuỗi hành động có thứ tự (`SET_VALUE`, `WAIT`, `NOTIFY`) cho `FEAT-TN-023` (023-F):
 * giữ nguyên UUID `id` của hành động khi sửa hoặc đổi thứ tự, tạo UUID mới khi nhân bản,
 * đếm `1..5` hành động, `WAIT` 5–600s / tổng <= 600s và tối đa 1 `NOTIFY` (<= 500 code points, allowlist token).
 * Input
 * Param: props — mảng `actions`, trạng thái chỉ đọc, catalog thiết bị đã nạp, lỗi field và callback cập nhật.
 * Output: danh sách thẻ hành động hỗ trợ sắp xếp thứ tự bằng bàn phím (Lên/Xuống).
 */
export function RuleActionEditor({
  actions,
  readOnly,
  deviceCatalog,
  loadedDeviceIds,
  fieldErrors,
  onChange,
}: RuleActionEditorProps) {
  const totalWait = computeTotalWaitSeconds(actions);
  const notifyCount = actions.filter((action) => action.type === 'NOTIFY').length;
  const actionErrors = fieldErrors.filter(
    (item) => item.path === '/actions' || item.path.startsWith('/actions/'),
  );

  /** Thêm một hành động mới ở cuối danh sách (với UUID mới do client tạo). */
  function handleAddAction(type: RuleActionDto['type']): void {
    if (readOnly || actions.length >= MAX_RULE_ACTIONS) return;
    if (type === 'NOTIFY' && notifyCount >= MAX_RULE_NOTIFY_ACTIONS) return;
    const id = createRuleActionUuid();
    if (type === 'WAIT') {
      onChange([...actions, { id, type: 'WAIT', seconds: 20 }]);
      return;
    }
    if (type === 'NOTIFY') {
      onChange([...actions, { id, type: 'NOTIFY', message: 'Thông báo từ {{rule.name}}' }]);
      return;
    }
    const firstDeviceId = loadedDeviceIds[0] ?? '';
    const firstSource = firstDeviceId ? deviceCatalog[firstDeviceId.toLowerCase()]?.source : undefined;
    const firstWritable = getWritableRuleStreams(firstSource)[0];
    onChange([
      ...actions,
      {
        id,
        type: 'SET_VALUE',
        deviceId: firstDeviceId,
        stream: firstWritable?.key ?? '',
        value: getDefaultScalarForStream(firstWritable),
      },
    ]);
  }

  /** Di chuyển một hành động lên hoặc xuống trong mảng mà giữ nguyên `id` UUID gốc của nó. */
  function handleMoveAction(index: number, delta: -1 | 1): void {
    const targetIndex = index + delta;
    if (readOnly || targetIndex < 0 || targetIndex >= actions.length) return;
    const next = [...actions];
    const [moved] = next.splice(index, 1);
    next.splice(targetIndex, 0, moved);
    onChange(next);
  }

  /** Nhân bản một hành động kèm cấp UUID mới (từ chối nhân bản `NOTIFY` thứ hai). */
  function handleDuplicateAction(index: number): void {
    if (readOnly || actions.length >= MAX_RULE_ACTIONS) return;
    const source = actions[index];
    if (source.type === 'NOTIFY' && notifyCount >= MAX_RULE_NOTIFY_ACTIONS) return;
    const copy: RuleActionDto = { ...source, id: createRuleActionUuid() };
    const next = [...actions];
    next.splice(index + 1, 0, copy);
    onChange(next);
  }

  /** Cập nhật một hành động tại vị trí `index`. */
  function handleUpdateAction(index: number, nextAction: RuleActionDto): void {
    onChange(actions.map((item, idx) => (idx === index ? nextAction : item)));
  }

  return (
    <section className="rule-section-card" aria-label="Chuỗi hành động">
      <div className="rule-section-head">
        <div>
          <h4>3. Chuỗi hành động (Actions)</h4>
          <p className="op-hint-line">
            Số bước: <strong>{actions.length} / {MAX_RULE_ACTIONS}</strong> · Tổng WAIT:{' '}
            <strong>{totalWait} / {MAX_RULE_WAIT_TOTAL_SECONDS}s</strong> · NOTIFY:{' '}
            <strong>{notifyCount} / {MAX_RULE_NOTIFY_ACTIONS}</strong>
          </p>
        </div>
        <div className="rule-inline-actions">
          <button
            type="button"
            className="dev-btn dev-btn-ghost"
            disabled={readOnly || actions.length >= MAX_RULE_ACTIONS}
            onClick={
              /** Thêm action SET_VALUE vào cuối chuỗi. */
              () => handleAddAction('SET_VALUE')
            }
          >
            + SET_VALUE
          </button>
          <button
            type="button"
            className="dev-btn dev-btn-ghost"
            disabled={readOnly || actions.length >= MAX_RULE_ACTIONS}
            onClick={
              /** Thêm action WAIT vào cuối chuỗi. */
              () => handleAddAction('WAIT')
            }
          >
            + WAIT
          </button>
          <button
            type="button"
            className="dev-btn dev-btn-ghost"
            disabled={readOnly || actions.length >= MAX_RULE_ACTIONS || notifyCount >= MAX_RULE_NOTIFY_ACTIONS}
            onClick={
              /** Thêm action NOTIFY (tối đa 1 trong một rule). */
              () => handleAddAction('NOTIFY')
            }
          >
            + NOTIFY
          </button>
        </div>
      </div>

      <div className="rule-stack">
        {actions.map(
          /** Hiển thị thẻ chỉnh sửa từng bước hành động và nút sắp xếp thứ tự. */
          (action, index) => {
          const actionPath = `/actions/${index}`;
          const deviceOptions = Array.from(
            new Set([
              ...loadedDeviceIds,
              ...(action.type === 'SET_VALUE' && action.deviceId ? [action.deviceId] : []),
            ]),
          );

          return (
            <div key={action.id} className="rule-leaf-card">
              <div className="rule-leaf-head">
                <div>
                  <strong>
                    Bước #{index + 1} · {action.type}
                  </strong>{' '}
                  <span className="op-hint-line">ID {action.id.slice(0, 8)}</span>
                </div>
                <div className="rule-inline-actions">
                  <button
                    type="button"
                    className="dev-btn dev-btn-ghost"
                    disabled={readOnly || index === 0}
                    aria-label={`Đưa bước ${index + 1} lên trên`}
                    onClick={
                      /** Đưa hành động lên trước một bậc, giữ nguyên action.id. */
                      () => handleMoveAction(index, -1)
                    }
                  >
                    ↑ Lên
                  </button>
                  <button
                    type="button"
                    className="dev-btn dev-btn-ghost"
                    disabled={readOnly || index === actions.length - 1}
                    aria-label={`Đưa bước ${index + 1} xuống dưới`}
                    onClick={
                      /** Đưa hành động xuống sau một bậc, giữ nguyên action.id. */
                      () => handleMoveAction(index, 1)
                    }
                  >
                    ↓ Xuống
                  </button>
                  <button
                    type="button"
                    className="dev-btn dev-btn-ghost"
                    disabled={
                      readOnly
                      || actions.length >= MAX_RULE_ACTIONS
                      || (action.type === 'NOTIFY' && notifyCount >= MAX_RULE_NOTIFY_ACTIONS)
                    }
                    onClick={
                      /** Nhân bản hành động với UUID mới. */
                      () => handleDuplicateAction(index)
                    }
                  >
                    Nhân bản
                  </button>
                  <button
                    type="button"
                    className="dev-btn dev-btn-ghost"
                    disabled={readOnly || actions.length <= 1}
                    onClick={
                      /** Xóa hành động khỏi chuỗi (giữ tối thiểu 1 bước theo schema v1). */
                      () => onChange(actions.filter((_, idx) => idx !== index))
                    }
                  >
                    Xóa
                  </button>
                </div>
              </div>

              {action.type === 'SET_VALUE' ? (
                <div className="op-filter-grid">
                  {(() => {
                    /** Truy xuất metadata thiết bị và danh sách stream ghi được cho bước SET_VALUE. */
                    const entry = action.deviceId ? deviceCatalog[action.deviceId.toLowerCase()] : undefined;
                    const writableStreams = getWritableRuleStreams(entry?.source);
                    const streamObj = writableStreams.find((s) => s.key === action.stream);
                    return (
                      <>
                        <label className="op-field">
                          <span>Thiết bị đích</span>
                          <select
                            aria-label={`Thiết bị ${actionPath}`}
                            value={action.deviceId}
                            disabled={readOnly}
                            onChange={
                              /** Đổi thiết bị đích cho SET_VALUE và tự chọn stream điều khiển đầu tiên. */
                              (e) => {
                                const nextDeviceId = e.target.value;
                                const nextSource = deviceCatalog[nextDeviceId.toLowerCase()]?.source;
                                const nextStream = getWritableRuleStreams(nextSource)[0];
                                handleUpdateAction(index, {
                                  ...action,
                                  deviceId: nextDeviceId,
                                  stream: nextStream?.key ?? action.stream,
                                  value: nextStream ? getDefaultScalarForStream(nextStream) : action.value,
                                });
                              }
                            }
                          >
                            <option value="">-- Chọn thiết bị --</option>
                            {deviceOptions.map((id) => (
                              <option key={id} value={id}>
                                {formatDeviceBindingLabel(id, deviceCatalog).label}
                              </option>
                            ))}
                          </select>
                        </label>
                        <label className="op-field">
                          <span>Stream điều khiển (SET_VALUE)</span>
                          {writableStreams.length > 0 ? (
                            <select
                              aria-label={`Stream ${actionPath}`}
                              value={action.stream}
                              disabled={readOnly}
                              onChange={
                                /** Đổi stream đích SET_VALUE và đặt lại literal mặc định đúng kiểu. */
                                (e) => {
                                  const nextKey = e.target.value;
                                  const nextStream = writableStreams.find((s) => s.key === nextKey);
                                  handleUpdateAction(index, {
                                    ...action,
                                    stream: nextKey,
                                    value: getDefaultScalarForStream(nextStream),
                                  });
                                }
                              }
                            >
                              {!writableStreams.some((s) => s.key === action.stream) && action.stream ? (
                                <option value={action.stream}>{action.stream} (không còn quyền SET_VALUE)</option>
                              ) : null}
                              {writableStreams.map((stream) => (
                                <option key={stream.key} value={stream.key}>
                                  {stream.key} ({stream.type})
                                </option>
                              ))}
                            </select>
                          ) : (
                            <input
                              type="text"
                              aria-label={`Tên stream ${actionPath}`}
                              value={action.stream}
                              disabled={readOnly}
                              onChange={
                                /** Nhập tay stream key khi thiết bị chưa hydrate. */
                                (e) => handleUpdateAction(index, { ...action, stream: e.target.value.trim() })
                              }
                            />
                          )}
                        </label>
                        <label className="op-field">
                          <span>Giá trị lệnh</span>
                          {streamObj?.type === 'BOOLEAN' ? (
                            <select
                              aria-label={`Giá trị boolean ${actionPath}`}
                              value={String(action.value)}
                              disabled={readOnly}
                              onChange={
                                /** Chọn true/false cho lệnh SET_VALUE kiểu BOOLEAN. */
                                (e) => handleUpdateAction(index, { ...action, value: e.target.value === 'true' })
                              }
                            >
                              <option value="true">true</option>
                              <option value="false">false</option>
                            </select>
                          ) : streamObj?.type === 'ENUM' && streamObj.enumValues ? (
                            <select
                              aria-label={`Giá trị enum ${actionPath}`}
                              value={String(action.value)}
                              disabled={readOnly}
                              onChange={
                                /** Chọn thành viên enum cho lệnh SET_VALUE kiểu ENUM. */
                                (e) => handleUpdateAction(index, {
                                  ...action,
                                  value: parseRuleScalarInput(e.target.value, streamObj),
                                })
                              }
                            >
                              {streamObj.enumValues.map((member) => (
                                <option key={String(member)} value={String(member)}>
                                  {String(member)}
                                </option>
                              ))}
                            </select>
                          ) : (
                            <input
                              type="number"
                              step="any"
                              aria-label={`Giá trị số ${actionPath}`}
                              value={Number.isNaN(action.value) ? '' : String(action.value)}
                              disabled={readOnly}
                              onChange={
                                /** Nhập literal số cho lệnh SET_VALUE. */
                                (e) => handleUpdateAction(index, {
                                  ...action,
                                  value: parseRuleScalarInput(e.target.value, streamObj, action.value),
                                })
                              }
                            />
                          )}
                        </label>
                      </>
                    );
                  })()}
                </div>
              ) : null}

              {action.type === 'WAIT' ? (
                <label className="op-field">
                  <span>Thời gian chờ ({MIN_RULE_WAIT_SECONDS}–{MAX_RULE_WAIT_SECONDS} giây)</span>
                  <input
                    type="number"
                    min={MIN_RULE_WAIT_SECONDS}
                    max={MAX_RULE_WAIT_SECONDS}
                    step={1}
                    aria-label={`Số giây WAIT ${actionPath}`}
                    value={Number.isFinite(action.seconds) ? action.seconds : ''}
                    disabled={readOnly}
                    onChange={
                      /** Cập nhật số giây chờ của action WAIT; cho phép xóa trống khi đang gõ lại. */
                      (e) => {
                        const raw = e.target.value;
                        handleUpdateAction(index, {
                          ...action,
                          seconds: raw === '' ? Number.NaN : Number.parseInt(raw, 10),
                        });
                      }
                    }
                  />
                </label>
              ) : null}

              {action.type === 'NOTIFY' ? (
                <div className="rule-stack">
                  <label className="op-field">
                    <span>
                      Nội dung thông báo ({countCodePoints(action.message)} / {MAX_RULE_NOTIFY_MESSAGE_CODE_POINTS} ký tự)
                    </span>
                    <textarea
                      rows={3}
                      aria-label={`Nội dung thông báo ${actionPath}`}
                      value={action.message}
                      disabled={readOnly}
                      onChange={
                        /** Giữ nguyên literal xuống dòng của thông báo NOTIFY; không tự sửa nội dung. */
                        (e) => handleUpdateAction(index, { ...action, message: e.target.value })
                      }
                    />
                  </label>
                  <div className="rule-inline-actions">
                    <span className="op-hint-line">
                      Người nhận cố định: chủ sở hữu Rule. Token cho phép:
                    </span>
                    {RULE_NOTIFY_ALLOWED_TOKENS.map((token) => (
                      <button
                        key={token}
                        type="button"
                        className="dev-btn dev-btn-ghost"
                        disabled={readOnly}
                        onClick={
                          /** Chèn token allowlist vào cuối nội dung NOTIFY. */
                          () => handleUpdateAction(index, {
                            ...action,
                            message: action.message ? `${action.message} ${token}` : token,
                          })
                        }
                      >
                        + {token}
                      </button>
                    ))}
                  </div>
                </div>
              ) : null}
            </div>
          );
        })}
      </div>

      {actionErrors.length > 0 ? (
        <ul className="rule-field-error-list" role="alert">
          {actionErrors.map((err, idx) => (
            <li key={`${err.path}-${err.code}-${idx}`}>
              <code>{err.path}</code>: {err.code}
            </li>
          ))}
        </ul>
      ) : null}
    </section>
  );
}
