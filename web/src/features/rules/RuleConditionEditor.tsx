import { COMMON_IANA_TIMEZONES } from '../workspace/workspaceContract.ts';
import type { ApiFieldError } from '../workspace/workspaceApi.ts';
import {
  countConditionLeaves,
  MAX_RULE_CONDITION_DEPTH,
  MAX_RULE_CONDITION_LEAVES,
  type RuleConditionGroupDto,
  type RuleConditionLeafDto,
  type RuleConditionNodeDto,
  type RuleDeviceStateValue,
  type RuleEqualityOperator,
  type RuleOperator,
} from './ruleContract.ts';
import {
  formatDeviceBindingLabel,
  getAllowedOperatorsForKind,
  getDefaultScalarForStream,
  getReadableRuleStreams,
  OPERATOR_LABELS,
  parseRuleScalarInput,
  WEEKDAY_OPTIONS,
  type DeviceCatalogEntry,
} from './ruleUiHelpers.ts';

interface RuleConditionEditorProps {
  conditions: RuleConditionGroupDto;
  readOnly: boolean;
  deviceCatalog: Readonly<Record<string, DeviceCatalogEntry>>;
  loadedDeviceIds: readonly string[];
  fieldErrors: readonly ApiFieldError[];
  onChange: (nextConditions: RuleConditionGroupDto) => void;
}

/**
 * Tạo lá điều kiện mới (`VALUE` / `DEVICE_STATE` / `TIME_WINDOW`) từ thiết bị đầu tiên đã nạp trong catalog.
 * Input
 * Param: kind — loại lá điều kiện cần tạo.
 * Param: loadedDeviceIds — danh sách UUID thiết bị đã nạp.
 * Param: deviceCatalog — map metadata thiết bị.
 * Output: `RuleConditionLeafDto` khởi tạo hợp lệ tối thiểu.
 */
function createLeafTemplate(
  kind: RuleConditionLeafDto['type'],
  loadedDeviceIds: readonly string[],
  deviceCatalog: Readonly<Record<string, DeviceCatalogEntry>>,
): RuleConditionLeafDto {
  const firstDeviceId = loadedDeviceIds[0] ?? '';
  const firstSource = firstDeviceId ? deviceCatalog[firstDeviceId.toLowerCase()]?.source : undefined;
  const firstStream = getReadableRuleStreams(firstSource)[0];
  if (kind === 'VALUE') {
    return {
      type: 'VALUE',
      deviceId: firstDeviceId,
      stream: firstStream?.key ?? '',
      operator: firstStream && firstStream.type !== 'NUMBER' ? 'EQ' : 'GTE',
      value: getDefaultScalarForStream(firstStream),
    };
  }
  if (kind === 'DEVICE_STATE') {
    return {
      type: 'DEVICE_STATE',
      deviceId: firstDeviceId,
      operator: 'EQ',
      value: 'ONLINE',
    };
  }
  return {
    type: 'TIME_WINDOW',
    timezone: 'Asia/Bangkok',
    start: '08:00',
    end: '18:00',
    weekdays: [1, 2, 3, 4, 5],
  };
}

/**
 * Biểu mẫu chỉnh sửa cây điều kiện `AND`/`OR` tối đa 2 tầng nhóm và tối đa 8 lá (`VALUE`, `DEVICE_STATE`, `TIME_WINDOW`)
 * theo hợp đồng `023-D/E`. Cho phép gốc `AND` rỗng (`children: []`) làm dấu hiệu luôn `TRUE`.
 * Input
 * Param: props — cây điều kiện hiện tại, quyền chỉnh sửa, catalog thiết bị và lỗi field.
 * Output: vùng chỉnh sửa nhóm điều kiện có bộ đếm lá/tầng rõ ràng.
 */
export function RuleConditionEditor({
  conditions,
  readOnly,
  deviceCatalog,
  loadedDeviceIds,
  fieldErrors,
  onChange,
}: RuleConditionEditorProps) {
  const leafCount = countConditionLeaves(conditions);
  const conditionErrors = fieldErrors.filter(
    (item) => item.path === '/conditions' || item.path.startsWith('/conditions/'),
  );

  /**
   * Hiển thị và chỉnh sửa một nhóm `AND`/`OR` ở tầng 1 (gốc) hoặc tầng 2 (nhóm con).
   * Input
   * Param: group — nhóm điều kiện tại độ sâu tương ứng.
   * Param: path — đường dẫn JSON Pointer của nhóm (ví dụ `/conditions`).
   * Param: depth — độ sâu nhóm (`1` hoặc `2`).
   * Param: onUpdateGroup — callback cập nhật lại đúng nhóm này.
   * Param: onRemoveGroup — callback xóa nhóm con khi ở tầng 2.
   */
  function renderGroup(
    group: RuleConditionGroupDto,
    path: string,
    depth: 1 | 2,
    onUpdateGroup: (nextGroup: RuleConditionGroupDto) => void,
    onRemoveGroup?: () => void,
  ) {
    const canAddLeaf = !readOnly && leafCount < MAX_RULE_CONDITION_LEAVES;
    const canAddNestedGroup = !readOnly && depth < MAX_RULE_CONDITION_DEPTH && leafCount < MAX_RULE_CONDITION_LEAVES;

    /** Cập nhật một nút con tại vị trí `index` trong nhóm hiện tại. */
    function updateChildAt(index: number, nextChild: RuleConditionNodeDto): void {
      const nextChildren = group.children.map((item, idx) => (idx === index ? nextChild : item));
      onUpdateGroup({ ...group, children: nextChildren });
    }

    /** Xóa một nút con tại vị trí `index` khỏi nhóm hiện tại. */
    function removeChildAt(index: number): void {
      const nextChildren = group.children.filter((_, idx) => idx !== index);
      onUpdateGroup({ ...group, children: nextChildren });
    }

    /** Thêm một lá mới vào cuối nhóm hiện tại. */
    function addLeaf(kind: RuleConditionLeafDto['type']): void {
      if (leafCount >= MAX_RULE_CONDITION_LEAVES) return;
      onUpdateGroup({
        ...group,
        children: [...group.children, createLeafTemplate(kind, loadedDeviceIds, deviceCatalog)],
      });
    }

    /** Thêm nhóm con tầng 2 kèm một lá khởi tạo hợp lệ để tránh nhóm con rỗng bị backend từ chối. */
    function addNestedGroup(op: 'AND' | 'OR'): void {
      if (depth >= MAX_RULE_CONDITION_DEPTH || leafCount >= MAX_RULE_CONDITION_LEAVES) return;
      const starterKind = loadedDeviceIds.length > 0 ? 'VALUE' : 'TIME_WINDOW';
      const starterLeaf = createLeafTemplate(starterKind, loadedDeviceIds, deviceCatalog);
      onUpdateGroup({
        ...group,
        children: [...group.children, { op, children: [starterLeaf] }],
      });
    }

    return (
      <div className={`rule-cond-group ${depth === 2 ? 'rule-cond-group-nested' : ''}`}>
        <div className="rule-cond-group-head">
          <div className="rule-inline-actions">
            <label className="op-field rule-inline-select">
              <span>{depth === 1 ? 'Toán tử gốc' : 'Nhóm con (tầng 2)'}</span>
              <select
                aria-label={depth === 1 ? 'Toán tử nhóm điều kiện gốc' : `Toán tử nhóm điều kiện ${path}`}
                value={group.op}
                disabled={readOnly}
                onChange={
                  /** Đổi toán tử AND/OR của nhóm hiện tại. */
                  (e) => onUpdateGroup({ ...group, op: e.target.value as 'AND' | 'OR' })
                }
              >
                <option value="AND">AND (Tất cả đúng)</option>
                <option value="OR">OR (Ít nhất một đúng)</option>
              </select>
            </label>
            {depth === 1 && group.op === 'AND' && group.children.length === 0 ? (
              <span className="dev-badge dev-badge-teal">Không có điều kiện phụ (AND [] = TRUE)</span>
            ) : null}
            {group.children.length === 0 && !(depth === 1 && group.op === 'AND') ? (
              <span className="dev-badge dev-badge-coral">Nhóm rỗng không hợp lệ</span>
            ) : null}
          </div>

          <div className="rule-inline-actions">
            <button
              type="button"
              className="dev-btn dev-btn-ghost"
              disabled={!canAddLeaf}
              onClick={
                /** Thêm lá VALUE (so sánh giá trị telemetry/trạng thái) vào nhóm. */
                () => addLeaf('VALUE')
              }
            >
              + Lá VALUE
            </button>
            <button
              type="button"
              className="dev-btn dev-btn-ghost"
              disabled={!canAddLeaf}
              onClick={
                /** Thêm lá DEVICE_STATE (ONLINE/OFFLINE) vào nhóm. */
                () => addLeaf('DEVICE_STATE')
              }
            >
              + Lá DEVICE_STATE
            </button>
            <button
              type="button"
              className="dev-btn dev-btn-ghost"
              disabled={!canAddLeaf}
              onClick={
                /** Thêm lá TIME_WINDOW (khung giờ địa phương theo múi giờ IANA) vào nhóm. */
                () => addLeaf('TIME_WINDOW')
              }
            >
              + Lá TIME_WINDOW
            </button>
            {depth === 1 ? (
              <button
                type="button"
                className="dev-btn dev-btn-ghost"
                disabled={!canAddNestedGroup}
                onClick={
                  /** Thêm nhóm con OR tầng 2 phục vụ tổ hợp lồng như AND(A, OR(B, C)). */
                  () => addNestedGroup('OR')
                }
              >
                + Nhóm con (tầng 2)
              </button>
            ) : null}
            {depth === 2 && onRemoveGroup ? (
              <button
                type="button"
                className="dev-btn dev-btn-ghost"
                disabled={readOnly}
                onClick={onRemoveGroup}
              >
                Xóa nhóm con
              </button>
            ) : null}
          </div>
        </div>

        {group.children.length > 0 ? (
          <div className="rule-cond-children">
            {group.children.map(
              /** Hiển thị từng nút con (nhóm lồng tầng 2 hoặc lá điều kiện). */
              (child, index) => {
              const childPath = `${path}/children/${index}`;
              if ('op' in child) {
                return (
                  <div key={childPath}>
                    {renderGroup(
                      child,
                      childPath,
                      2,
                      /** Cập nhật nhóm con tại chỉ số `index`. */
                      (updatedNested) => updateChildAt(index, updatedNested),
                      /** Xóa nhóm con tại chỉ số `index`. */
                      () => removeChildAt(index),
                    )}
                  </div>
                );
              }

              const deviceOptions = Array.from(
                new Set([
                  ...loadedDeviceIds,
                  ...('deviceId' in child && child.deviceId ? [child.deviceId] : []),
                ]),
              );

              if (child.type === 'VALUE') {
                const entry = child.deviceId ? deviceCatalog[child.deviceId.toLowerCase()] : undefined;
                const readableStreams = getReadableRuleStreams(entry?.source);
                const streamObj = readableStreams.find((s) => s.key === child.stream);

                return (
                  <div key={childPath} className="rule-leaf-card">
                    <div className="rule-leaf-head">
                      <strong>Lá VALUE ({childPath})</strong>
                      <button
                        type="button"
                        className="dev-btn dev-btn-ghost"
                        disabled={readOnly}
                        onClick={
                          /** Xóa lá VALUE khỏi nhóm điều kiện. */
                          () => removeChildAt(index)
                        }
                      >
                        Xóa lá
                      </button>
                    </div>
                    <div className="op-filter-grid">
                      <label className="op-field">
                        <span>Thiết bị</span>
                        <select
                          aria-label={`Thiết bị ${childPath}`}
                          value={child.deviceId}
                          disabled={readOnly}
                          onChange={
                            /** Đổi thiết bị của lá VALUE và chọn stream đọc được đầu tiên. */
                            (e) => {
                              const nextDeviceId = e.target.value;
                              const nextSource = deviceCatalog[nextDeviceId.toLowerCase()]?.source;
                              const nextStream = getReadableRuleStreams(nextSource)[0];
                              updateChildAt(index, {
                                ...child,
                                deviceId: nextDeviceId,
                                stream: nextStream?.key ?? child.stream,
                                operator: nextStream && nextStream.type !== 'NUMBER' ? 'EQ' : child.operator,
                                value: nextStream ? getDefaultScalarForStream(nextStream) : child.value,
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
                        <span>Stream</span>
                        {readableStreams.length > 0 ? (
                          <select
                            aria-label={`Stream ${childPath}`}
                            value={child.stream}
                            disabled={readOnly}
                            onChange={
                              /** Đổi stream của lá VALUE và cập nhật toán tử/giá trị theo kiểu mới. */
                              (e) => {
                                const nextKey = e.target.value;
                                const nextStream = readableStreams.find((s) => s.key === nextKey);
                                const allowedOps = getAllowedOperatorsForKind(nextStream?.type);
                                updateChildAt(index, {
                                  ...child,
                                  stream: nextKey,
                                  operator: allowedOps.includes(child.operator) ? child.operator : 'EQ',
                                  value: getDefaultScalarForStream(nextStream),
                                });
                              }
                            }
                          >
                            {!readableStreams.some((s) => s.key === child.stream) && child.stream ? (
                              <option value={child.stream}>{child.stream} (không còn khả dụng)</option>
                            ) : null}
                            {readableStreams.map((stream) => (
                              <option key={stream.key} value={stream.key}>
                                {stream.key} ({stream.type})
                              </option>
                            ))}
                          </select>
                        ) : (
                          <input
                            type="text"
                            aria-label={`Tên stream ${childPath}`}
                            value={child.stream}
                            disabled={readOnly}
                            onChange={
                              /** Nhập tay tên stream khi thiết bị chưa hydrate. */
                              (e) => updateChildAt(index, { ...child, stream: e.target.value.trim() })
                            }
                          />
                        )}
                      </label>
                      <label className="op-field">
                        <span>Toán tử</span>
                        <select
                          aria-label={`Toán tử ${childPath}`}
                          value={child.operator}
                          disabled={readOnly}
                          onChange={
                            /** Đổi toán tử của lá VALUE. */
                            (e) => updateChildAt(index, { ...child, operator: e.target.value as RuleOperator })
                          }
                        >
                          {getAllowedOperatorsForKind(streamObj?.type).map((op) => (
                            <option key={op} value={op}>{OPERATOR_LABELS[op]}</option>
                          ))}
                        </select>
                      </label>
                      <label className="op-field">
                        <span>Giá trị so sánh</span>
                        {streamObj?.type === 'BOOLEAN' ? (
                          <select
                            aria-label={`Giá trị boolean ${childPath}`}
                            value={String(child.value)}
                            disabled={readOnly}
                            onChange={
                              /** Chọn true/false cho lá VALUE kiểu BOOLEAN. */
                              (e) => updateChildAt(index, { ...child, value: e.target.value === 'true' })
                            }
                          >
                            <option value="true">true</option>
                            <option value="false">false</option>
                          </select>
                        ) : streamObj?.type === 'ENUM' && streamObj.enumValues ? (
                          <select
                            aria-label={`Giá trị enum ${childPath}`}
                            value={String(child.value)}
                            disabled={readOnly}
                            onChange={
                              /** Chọn thành viên enum cho lá VALUE kiểu ENUM. */
                              (e) => updateChildAt(index, {
                                ...child,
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
                            aria-label={`Giá trị số ${childPath}`}
                            value={Number.isNaN(child.value) ? '' : String(child.value)}
                            disabled={readOnly}
                            onChange={
                              /** Nhập literal số cho lá VALUE. */
                              (e) => updateChildAt(index, {
                                ...child,
                                value: parseRuleScalarInput(e.target.value, streamObj, child.value),
                              })
                            }
                          />
                        )}
                      </label>
                    </div>
                  </div>
                );
              }

              if (child.type === 'DEVICE_STATE') {
                return (
                  <div key={childPath} className="rule-leaf-card">
                    <div className="rule-leaf-head">
                      <strong>Lá DEVICE_STATE ({childPath})</strong>
                      <button
                        type="button"
                        className="dev-btn dev-btn-ghost"
                        disabled={readOnly}
                        onClick={
                          /** Xóa lá DEVICE_STATE khỏi nhóm. */
                          () => removeChildAt(index)
                        }
                      >
                        Xóa lá
                      </button>
                    </div>
                    <div className="op-filter-grid">
                      <label className="op-field">
                        <span>Thiết bị kiểm tra trạng thái</span>
                        <select
                          aria-label={`Thiết bị ${childPath}`}
                          value={child.deviceId}
                          disabled={readOnly}
                          onChange={
                            /** Chọn thiết bị cho lá DEVICE_STATE. */
                            (e) => updateChildAt(index, { ...child, deviceId: e.target.value })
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
                        <span>Toán tử</span>
                        <select
                          aria-label={`Toán tử ${childPath}`}
                          value={child.operator}
                          disabled={readOnly}
                          onChange={
                            /** Chọn EQ hoặc NE cho lá DEVICE_STATE. */
                            (e) => updateChildAt(index, { ...child, operator: e.target.value as RuleEqualityOperator })
                          }
                        >
                          <option value="EQ">EQ (=)</option>
                          <option value="NE">NE (!=)</option>
                        </select>
                      </label>
                      <label className="op-field">
                        <span>Trạng thái mục tiêu</span>
                        <select
                          aria-label={`Trạng thái ${childPath}`}
                          value={child.value}
                          disabled={readOnly}
                          onChange={
                            /** Chọn ONLINE hoặc OFFLINE cho lá DEVICE_STATE. */
                            (e) => updateChildAt(index, { ...child, value: e.target.value as RuleDeviceStateValue })
                          }
                        >
                          <option value="ONLINE">ONLINE</option>
                          <option value="OFFLINE">OFFLINE</option>
                        </select>
                      </label>
                    </div>
                  </div>
                );
              }

              return (
                <div key={childPath} className="rule-leaf-card">
                  <div className="rule-leaf-head">
                    <strong>Lá TIME_WINDOW ({childPath})</strong>
                    <button
                      type="button"
                      className="dev-btn dev-btn-ghost"
                      disabled={readOnly}
                      onClick={
                        /** Xóa lá TIME_WINDOW khỏi nhóm. */
                        () => removeChildAt(index)
                      }
                    >
                      Xóa lá
                    </button>
                  </div>
                  <datalist id="rule-condition-iana-timezones">
                    {COMMON_IANA_TIMEZONES.map((zone) => (
                      <option key={zone} value={zone} />
                    ))}
                  </datalist>
                  <div className="op-filter-grid">
                    <label className="op-field">
                      <span>Múi giờ IANA</span>
                      <input
                        type="text"
                        list="rule-condition-iana-timezones"
                        aria-label={`Múi giờ ${childPath}`}
                        value={child.timezone}
                        disabled={readOnly}
                        onChange={
                          /** Cập nhật múi giờ IANA cho lá TIME_WINDOW. */
                          (e) => updateChildAt(index, { ...child, timezone: e.target.value.trim() })
                        }
                      />
                    </label>
                    <label className="op-field">
                      <span>Bắt đầu [start</span>
                      <input
                        type="time"
                        aria-label={`Giờ bắt đầu ${childPath}`}
                        value={child.start}
                        disabled={readOnly}
                        onChange={
                          /** Cập nhật giờ bắt đầu của cửa sổ thời gian. */
                          (e) => updateChildAt(index, { ...child, start: e.target.value })
                        }
                      />
                    </label>
                    <label className="op-field">
                      <span>Kết thúc end)</span>
                      <input
                        type="time"
                        aria-label={`Giờ kết thúc ${childPath}`}
                        value={child.end}
                        disabled={readOnly}
                        onChange={
                          /** Cập nhật giờ kết thúc (exclusive) của cửa sổ thời gian. */
                          (e) => updateChildAt(index, { ...child, end: e.target.value })
                        }
                      />
                    </label>
                  </div>
                  <div className="rule-weekdays-row">
                    {WEEKDAY_OPTIONS.map((opt) => (
                      <label key={opt.value} className="op-checkbox-pill">
                        <input
                          type="checkbox"
                          checked={child.weekdays.includes(opt.value)}
                          disabled={readOnly}
                          aria-label={`${childPath} ${opt.fullLabel}`}
                          onChange={
                            /** Bật/tắt thứ áp dụng cho cửa sổ thời gian (qua nửa đêm theo ngày bắt đầu). */
                            () => {
                              const exists = child.weekdays.includes(opt.value);
                              const nextDays = exists
                                ? child.weekdays.filter((d) => d !== opt.value)
                                : [...child.weekdays, opt.value].sort((a, b) => a - b);
                              updateChildAt(index, { ...child, weekdays: nextDays });
                            }
                          }
                        />
                        <span>{opt.shortLabel}</span>
                      </label>
                    ))}
                  </div>
                </div>
              );
            })}
          </div>
        ) : null}
      </div>
    );
  }

  return (
    <section className="rule-section-card" aria-label="Cấu hình điều kiện IF">
      <div className="rule-section-head">
        <div>
          <h4>2. Điều kiện bổ sung (IF / AST AND-OR)</h4>
          <p className="op-hint-line">
            Lá: <strong>{leafCount} / {MAX_RULE_CONDITION_LEAVES}</strong> · Độ sâu tối đa{' '}
            <strong>{MAX_RULE_CONDITION_DEPTH}</strong> tầng nhóm.
          </p>
        </div>
      </div>

      {renderGroup(conditions, '/conditions', 1, onChange)}

      {conditionErrors.length > 0 ? (
        <ul className="rule-field-error-list" role="alert">
          {conditionErrors.map((err, idx) => (
            <li key={`${err.path}-${err.code}-${idx}`}>
              <code>{err.path}</code>: {err.code}
            </li>
          ))}
        </ul>
      ) : null}
    </section>
  );
}
