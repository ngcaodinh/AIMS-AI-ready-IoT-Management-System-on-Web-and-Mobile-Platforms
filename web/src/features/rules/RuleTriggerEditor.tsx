import { useState, type ChangeEvent } from 'react';
import { COMMON_IANA_TIMEZONES } from '../workspace/workspaceContract.ts';
import type { ApiFieldError } from '../workspace/workspaceApi.ts';
import type { StreamOutputDto } from '../templates/templateContract.ts';
import {
  MAX_RULE_HOLD_SECONDS,
  validateThresholdDisjoint,
  type RuleConnectivityTransition,
  type RuleOperator,
  type RuleTriggerDto,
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

interface RuleTriggerEditorProps {
  trigger: RuleTriggerDto;
  readOnly: boolean;
  deviceCatalog: Readonly<Record<string, DeviceCatalogEntry>>;
  loadedDeviceIds: readonly string[];
  fieldErrors: readonly ApiFieldError[];
  onChange: (nextTrigger: RuleTriggerDto) => void;
}

/**
 * Kiểm tra xem trigger hiện tại có dữ liệu cấu hình cần xác nhận trước khi chuyển sang loại trigger khác hay không (`FEAT-TN-023` §8.5).
 * Input
 * Param: trigger — trigger hiện hành trước khi chuyển loại.
 * Output: true nếu chuyển loại sẽ làm mất tham số đã nhập.
 */
function hasConfiguredTriggerInput(trigger: RuleTriggerDto): boolean {
  return trigger.type !== 'MANUAL';
}

/**
 * Biểu mẫu chỉnh sửa 4 loại `trigger` của RuleDraft (`MANUAL`, `THRESHOLD`, `SCHEDULE`, `CONNECTIVITY`)
 * với kiểm tra toán tử theo kiểu dữ liệu và cảnh báo rời nhau của ngưỡng `THRESHOLD` (`023-B/D/E`).
 * Input
 * Param: props — cấu hình trigger hiện tại, trạng thái readOnly, danh mục thiết bị đã nạp, lỗi field và callback cập nhật.
 * Output: vùng chỉnh sửa trigger có nhãn rõ ràng và truy cập bằng bàn phím.
 */
export function RuleTriggerEditor({
  trigger,
  readOnly,
  deviceCatalog,
  loadedDeviceIds,
  fieldErrors,
  onChange,
}: RuleTriggerEditorProps) {
  const [pendingSwitchType, setPendingSwitchType] = useState<RuleTriggerDto['type'] | null>(null);

  const selectedDeviceId = trigger.type === 'THRESHOLD' || trigger.type === 'CONNECTIVITY'
    ? trigger.deviceId
    : loadedDeviceIds[0] ?? '';
  const selectedDeviceEntry = selectedDeviceId ? deviceCatalog[selectedDeviceId.toLowerCase()] : undefined;
  const readableStreams = getReadableRuleStreams(selectedDeviceEntry?.source);
  const selectedStream: StreamOutputDto | undefined = trigger.type === 'THRESHOLD'
    ? readableStreams.find((s) => s.key === trigger.stream)
    : undefined;

  const triggerErrors = fieldErrors.filter((item) => item.path === '/trigger' || item.path.startsWith('/trigger/'));

  /**
   * Tạo cấu trúc trigger mặc định sạch cho từng variant khi người dùng chuyển loại trigger.
   * Input
   * Param: nextType — loại trigger muốn chuyển sang.
   * Output: `RuleTriggerDto` đúng cấu trúc hợp lệ nhất có thể từ thiết bị đầu tiên đã nạp.
   */
  function buildTriggerForType(nextType: RuleTriggerDto['type']): RuleTriggerDto {
    const firstDeviceId = loadedDeviceIds[0] ?? '';
    const firstSource = firstDeviceId ? deviceCatalog[firstDeviceId.toLowerCase()]?.source : undefined;
    const firstStream = getReadableRuleStreams(firstSource)[0];
    switch (nextType) {
      case 'MANUAL':
        return { type: 'MANUAL' };
      case 'CONNECTIVITY':
        return {
          type: 'CONNECTIVITY',
          deviceId: firstDeviceId,
          transition: 'ONLINE_TO_OFFLINE',
        };
      case 'THRESHOLD': {
        const defaultVal = getDefaultScalarForStream(firstStream);
        const isNumber = !firstStream || firstStream.type === 'NUMBER';
        let triggerNum = typeof defaultVal === 'number' ? defaultVal : 32;
        let clearNum = triggerNum - 2;
        if (firstStream && firstStream.type === 'NUMBER') {
          const min = firstStream.min;
          const max = firstStream.max;
          if (typeof min === 'number' && typeof max === 'number' && max > min) {
            const span = max - min;
            triggerNum = Number((min + span * 0.6).toFixed(2));
            clearNum = Number(Math.max(min, triggerNum - Math.max(1, span * 0.1)).toFixed(2));
          } else if (typeof min === 'number' && clearNum < min) {
            triggerNum = min + 2;
            clearNum = min;
          } else if (typeof max === 'number' && triggerNum > max) {
            triggerNum = max;
            clearNum = max - 2;
          }
        }
        return {
          type: 'THRESHOLD',
          deviceId: firstDeviceId,
          stream: firstStream?.key ?? '',
          operator: isNumber ? 'GT' : 'EQ',
          value: isNumber ? triggerNum : defaultVal,
          clearOperator: isNumber ? 'LTE' : 'EQ',
          clearValue: isNumber ? clearNum : (typeof defaultVal === 'boolean' ? !defaultVal : defaultVal),
          holdSeconds: 20,
        };
      }
      case 'SCHEDULE':
        return {
          type: 'SCHEDULE',
          mode: 'DAILY',
          timezone: 'Asia/Bangkok',
          localTime: '09:00',
        };
    }
  }

  /**
   * Yêu cầu chuyển loại trigger; hỏi xác nhận nếu đang ở variant có tham số cấu hình để tránh mất nhầm (`FEAT-TN-023` §8.5).
   * Input
   * Param: event — sự kiện đổi `<select>` loại trigger.
   */
  function handleRequestTypeSwitch(event: ChangeEvent<HTMLSelectElement>): void {
    const nextType = event.target.value as RuleTriggerDto['type'];
    if (nextType === trigger.type) return;
    if (hasConfiguredTriggerInput(trigger)) {
      setPendingSwitchType(nextType);
      return;
    }
    setPendingSwitchType(null);
    onChange(buildTriggerForType(nextType));
  }

  /**
   * Xử lý chọn ngày trong tuần (0–6) cho lịch `WEEKLY`, giữ thứ tự tăng dần và tối thiểu 1 ngày.
   * Input
   * Param: day — chỉ số ngày (0 = Chủ nhật .. 6 = Thứ bảy).
   */
  function handleToggleWeeklyDay(day: number): void {
    if (trigger.type !== 'SCHEDULE' || trigger.mode !== 'WEEKLY') return;
    const exists = trigger.weekdays.includes(day);
    const nextDays = exists
      ? trigger.weekdays.filter((item) => item !== day)
      : [...trigger.weekdays, day].sort((a, b) => a - b);
    onChange({ ...trigger, weekdays: nextDays });
  }

  const thresholdDisjointOk = trigger.type === 'THRESHOLD'
    ? validateThresholdDisjoint(
        selectedStream ?? null,
        trigger.operator,
        trigger.value,
        trigger.clearOperator,
        trigger.clearValue,
      )
    : true;

  const thresholdUsesEqualityOnNumber = trigger.type === 'THRESHOLD'
    && (selectedStream?.type === 'NUMBER' || (!selectedStream && typeof trigger.value === 'number'))
    && (trigger.operator === 'EQ' || trigger.operator === 'NE' || trigger.clearOperator === 'EQ' || trigger.clearOperator === 'NE');

  const deviceOptions = Array.from(
    new Set([
      ...loadedDeviceIds,
      ...(selectedDeviceId ? [selectedDeviceId] : []),
    ]),
  );

  return (
    <section className="rule-section-card" aria-label="Cấu hình Trigger">
      <div className="rule-section-head">
        <h4>1. Điều kiện kích hoạt (Trigger)</h4>
        <label className="op-field rule-inline-select">
          <span>Loại trigger</span>
          <select
            aria-label="Loại trigger"
            value={trigger.type}
            disabled={readOnly}
            onChange={handleRequestTypeSwitch}
          >
            <option value="MANUAL">MANUAL — Kích hoạt thủ công</option>
            <option value="THRESHOLD">THRESHOLD — Vượt ngưỡng dữ liệu</option>
            <option value="SCHEDULE">SCHEDULE — Lịch cố định</option>
            <option value="CONNECTIVITY">CONNECTIVITY — Trạng thái kết nối</option>
          </select>
        </label>
      </div>

      {pendingSwitchType ? (
        <div className="rule-confirm-banner" role="alert">
          <p>
            Chuyển sang trigger <strong>{pendingSwitchType}</strong> sẽ xóa các trường riêng của trigger{' '}
            <strong>{trigger.type}</strong> hiện tại.
          </p>
          <div className="rule-inline-actions">
            <button
              type="button"
              className="dev-btn dev-btn-primary"
              onClick={
                /** Xác nhận xóa field variant cũ và chuyển sang cấu trúc trigger mới. */
                () => {
                  const target = pendingSwitchType;
                  setPendingSwitchType(null);
                  onChange(buildTriggerForType(target));
                }
              }
            >
              Xác nhận đổi trigger
            </button>
            <button
              type="button"
              className="dev-btn dev-btn-ghost"
              onClick={
                /** Giữ nguyên trigger hiện tại khi người dùng hủy chuyển loại. */
                () => setPendingSwitchType(null)
              }
            >
              Giữ trigger hiện tại
            </button>
          </div>
        </div>
      ) : null}

      {trigger.type === 'MANUAL' ? (
        <p className="op-hint-line">
          Trigger <code>MANUAL</code> chỉ lưu cấu hình nháp và không tự đăng ký lịch hay ngưỡng khi lưu.
        </p>
      ) : null}

      {trigger.type === 'CONNECTIVITY' ? (
        <div className="op-filter-grid">
          <label className="op-field">
            <span>Thiết bị theo dõi kết nối</span>
            <select
              aria-label="Thiết bị trigger CONNECTIVITY"
              value={trigger.deviceId}
              disabled={readOnly}
              onChange={
                /** Cập nhật deviceId cho trigger CONNECTIVITY. */
                (e) => onChange({ ...trigger, deviceId: e.target.value })
              }
            >
              <option value="">-- Chọn thiết bị đã nạp --</option>
              {deviceOptions.map(
                /** Hiển thị từng lựa chọn thiết bị an toàn trong dropdown CONNECTIVITY. */
                (id) => {
                const info = formatDeviceBindingLabel(id, deviceCatalog);
                return (
                  <option key={id} value={id}>
                    {info.label}
                  </option>
                );
              })}
            </select>
          </label>
          <label className="op-field">
            <span>Hoặc nhập UUID thiết bị trực tiếp</span>
            <input
              type="text"
              aria-label="UUID thiết bị trigger CONNECTIVITY"
              value={trigger.deviceId}
              disabled={readOnly}
              placeholder="00000000-0000-4000-8000-000000000000"
              onChange={
                /** Cho phép sửa/dán UUID trực tiếp khi thiết bị chưa nằm trong danh mục nạp sẵn. */
                (e) => onChange({ ...trigger, deviceId: e.target.value.trim() })
              }
            />
          </label>
          <label className="op-field">
            <span>Chuyển trạng thái</span>
            <select
              aria-label="Chuyển trạng thái kết nối"
              value={trigger.transition}
              disabled={readOnly}
              onChange={
                /** Chọn hướng chuyển trạng thái ONLINE/OFFLINE cho trigger. */
                (e) => onChange({ ...trigger, transition: e.target.value as RuleConnectivityTransition })
              }
            >
              <option value="ONLINE_TO_OFFLINE">ONLINE_TO_OFFLINE (Mất kết nối)</option>
              <option value="OFFLINE_TO_ONLINE">OFFLINE_TO_ONLINE (Kết nối lại)</option>
            </select>
          </label>
        </div>
      ) : null}

      {trigger.type === 'THRESHOLD' ? (
        <div className="rule-stack">
          <div className="op-filter-grid">
            <label className="op-field">
              <span>Thiết bị nguồn</span>
              <select
                aria-label="Thiết bị trigger THRESHOLD"
                value={trigger.deviceId}
                disabled={readOnly}
                onChange={
                  /** Đổi thiết bị nguồn cho THRESHOLD và tự động chọn stream đọc được đầu tiên nếu có. */
                  (e) => {
                    const nextDeviceId = e.target.value;
                    const nextSource = deviceCatalog[nextDeviceId.toLowerCase()]?.source;
                    const nextStreams = getReadableRuleStreams(nextSource);
                    const nextStream = nextStreams[0];
                    const defaultVal = nextStream ? getDefaultScalarForStream(nextStream) : trigger.value;
                    onChange({
                      ...trigger,
                      deviceId: nextDeviceId,
                      stream: nextStream?.key ?? trigger.stream,
                      operator: nextStream && nextStream.type !== 'NUMBER' ? 'EQ' : trigger.operator,
                      clearOperator: nextStream && nextStream.type !== 'NUMBER' ? 'EQ' : trigger.clearOperator,
                      value: nextStream ? defaultVal : trigger.value,
                      clearValue: nextStream
                        ? (typeof defaultVal === 'boolean' ? !defaultVal : defaultVal)
                        : trigger.clearValue,
                    });
                  }
                }
              >
                <option value="">-- Chọn thiết bị đã nạp --</option>
                {deviceOptions.map(
                  /** Hiển thị từng lựa chọn thiết bị an toàn trong dropdown THRESHOLD. */
                  (id) => {
                  const info = formatDeviceBindingLabel(id, deviceCatalog);
                  return (
                    <option key={id} value={id}>
                      {info.label}
                    </option>
                  );
                })}
              </select>
            </label>
            <label className="op-field">
              <span>Stream nguồn</span>
              {readableStreams.length > 0 ? (
                <select
                  aria-label="Stream trigger THRESHOLD"
                  value={trigger.stream}
                  disabled={readOnly}
                  onChange={
                    /** Đổi stream và đồng bộ lại toán tử/giá trị hợp lệ với kiểu stream mới. */
                    (e) => {
                      const nextKey = e.target.value;
                      const streamObj = readableStreams.find((s) => s.key === nextKey);
                      const allowedOps = getAllowedOperatorsForKind(streamObj?.type);
                      const defaultVal = getDefaultScalarForStream(streamObj);
                      onChange({
                        ...trigger,
                        stream: nextKey,
                        operator: allowedOps.includes(trigger.operator) ? trigger.operator : 'EQ',
                        clearOperator: allowedOps.includes(trigger.clearOperator) ? trigger.clearOperator : 'EQ',
                        value: defaultVal,
                        clearValue: typeof defaultVal === 'boolean' ? !defaultVal : defaultVal,
                      });
                    }
                  }
                >
                  {!readableStreams.some((s) => s.key === trigger.stream) && trigger.stream ? (
                    <option value={trigger.stream}>{trigger.stream} (không còn khả dụng)</option>
                  ) : null}
                  {readableStreams.map((stream) => (
                    <option key={stream.key} value={stream.key}>
                      {stream.key} ({stream.type}
                      {stream.min !== undefined || stream.max !== undefined
                        ? ` · ${stream.min ?? '-∞'}..${stream.max ?? '+∞'}`
                        : ''}
                      )
                    </option>
                  ))}
                </select>
              ) : (
                <input
                  type="text"
                  aria-label="Tên stream trigger THRESHOLD"
                  value={trigger.stream}
                  disabled={readOnly}
                  placeholder="temperature"
                  onChange={
                    /** Cho phép nhập tay stream key khi thiết bị chưa hydrate được metadata. */
                    (e) => onChange({ ...trigger, stream: e.target.value.trim() })
                  }
                />
              )}
            </label>
            <label className="op-field">
              <span>Thời gian giữ ngưỡng (holdSeconds, 0–{MAX_RULE_HOLD_SECONDS}s)</span>
              <input
                type="number"
                aria-label="Hold seconds"
                min={0}
                max={MAX_RULE_HOLD_SECONDS}
                step={1}
                value={Number.isFinite(trigger.holdSeconds) ? trigger.holdSeconds : 0}
                disabled={readOnly}
                onChange={
                  /** Cập nhật `holdSeconds` nguyên trong khoảng 0..300. */
                  (e) => onChange({
                    ...trigger,
                    holdSeconds: Number.parseInt(e.target.value || '0', 10),
                  })
                }
              />
            </label>
          </div>

          <div className="op-filter-grid">
            <label className="op-field">
              <span>Toán tử kích hoạt</span>
              <select
                aria-label="Toán tử kích hoạt THRESHOLD"
                value={trigger.operator}
                disabled={readOnly}
                onChange={
                  /** Cập nhật toán tử kích hoạt của THRESHOLD. */
                  (e) => onChange({ ...trigger, operator: e.target.value as RuleOperator })
                }
              >
                {getAllowedOperatorsForKind(selectedStream?.type).map((op) => (
                  <option key={op} value={op}>{OPERATOR_LABELS[op]}</option>
                ))}
              </select>
            </label>
            <label className="op-field">
              <span>Giá trị kích hoạt</span>
              {selectedStream?.type === 'BOOLEAN' ? (
                <select
                  aria-label="Giá trị kích hoạt BOOLEAN"
                  value={String(trigger.value)}
                  disabled={readOnly}
                  onChange={
                    /** Chọn giá trị boolean cho điều kiện kích hoạt. */
                    (e) => onChange({ ...trigger, value: e.target.value === 'true' })
                  }
                >
                  <option value="true">true</option>
                  <option value="false">false</option>
                </select>
              ) : selectedStream?.type === 'ENUM' && selectedStream.enumValues ? (
                <select
                  aria-label="Giá trị kích hoạt ENUM"
                  value={String(trigger.value)}
                  disabled={readOnly}
                  onChange={
                    /** Chọn phần tử enum cho điều kiện kích hoạt. */
                    (e) => onChange({ ...trigger, value: parseRuleScalarInput(e.target.value, selectedStream) })
                  }
                >
                  {selectedStream.enumValues.map((member) => (
                    <option key={String(member)} value={String(member)}>
                      {String(member)}
                    </option>
                  ))}
                </select>
              ) : (
                <input
                  type="number"
                  step="any"
                  aria-label="Giá trị kích hoạt số"
                  value={Number.isNaN(trigger.value) ? '' : String(trigger.value)}
                  disabled={readOnly}
                  onChange={
                    /** Nhập literal số cho điều kiện kích hoạt THRESHOLD. */
                    (e) => onChange({ ...trigger, value: parseRuleScalarInput(e.target.value, selectedStream, trigger.value) })
                  }
                />
              )}
            </label>

            <label className="op-field">
              <span>Toán tử phục hồi (clearOperator)</span>
              <select
                aria-label="Toán tử phục hồi THRESHOLD"
                value={trigger.clearOperator}
                disabled={readOnly}
                onChange={
                  /** Cập nhật toán tử re-arm (clear) của THRESHOLD. */
                  (e) => onChange({ ...trigger, clearOperator: e.target.value as RuleOperator })
                }
              >
                {getAllowedOperatorsForKind(selectedStream?.type).map((op) => (
                  <option key={op} value={op}>{OPERATOR_LABELS[op]}</option>
                ))}
              </select>
            </label>
            <label className="op-field">
              <span>Giá trị phục hồi (clearValue)</span>
              {selectedStream?.type === 'BOOLEAN' ? (
                <select
                  aria-label="Giá trị phục hồi BOOLEAN"
                  value={String(trigger.clearValue)}
                  disabled={readOnly}
                  onChange={
                    /** Chọn giá trị boolean cho điều kiện re-arm. */
                    (e) => onChange({ ...trigger, clearValue: e.target.value === 'true' })
                  }
                >
                  <option value="true">true</option>
                  <option value="false">false</option>
                </select>
              ) : selectedStream?.type === 'ENUM' && selectedStream.enumValues ? (
                <select
                  aria-label="Giá trị phục hồi ENUM"
                  value={String(trigger.clearValue)}
                  disabled={readOnly}
                  onChange={
                    /** Chọn phần tử enum cho điều kiện re-arm. */
                    (e) => onChange({ ...trigger, clearValue: parseRuleScalarInput(e.target.value, selectedStream) })
                  }
                >
                  {selectedStream.enumValues.map((member) => (
                    <option key={String(member)} value={String(member)}>
                      {String(member)}
                    </option>
                  ))}
                </select>
              ) : (
                <input
                  type="number"
                  step="any"
                  aria-label="Giá trị phục hồi số"
                  value={Number.isNaN(trigger.clearValue) ? '' : String(trigger.clearValue)}
                  disabled={readOnly}
                  onChange={
                    /** Nhập literal số cho điều kiện re-arm THRESHOLD. */
                    (e) => onChange({ ...trigger, clearValue: parseRuleScalarInput(e.target.value, selectedStream, trigger.clearValue) })
                  }
                />
              )}
            </label>
          </div>

          {!thresholdDisjointOk ? (
            <p className="rule-inline-error" role="status">
              Ngưỡng kích hoạt và ngưỡng phục hồi phải rời nhau hoàn toàn và đều có giá trị khả thi trên miền stream.
            </p>
          ) : null}
          {thresholdUsesEqualityOnNumber ? (
            <p className="rule-inline-warn" role="status">
              Gợi ý: So sánh bằng/khác (EQ/NE) trên giá trị số dễ nhạy nhiễu; cân nhắc dùng GT/GTE kết hợp LT/LTE.
            </p>
          ) : null}
        </div>
      ) : null}

      {trigger.type === 'SCHEDULE' ? (
        <div className="rule-stack">
          <div className="op-filter-grid">
            <label className="op-field">
              <span>Chế độ lịch</span>
              <select
                aria-label="Chế độ lịch SCHEDULE"
                value={trigger.mode}
                disabled={readOnly}
                onChange={
                  /** Chuyển đổi giữa ONCE, DAILY và WEEKLY mà bỏ các trường không thuộc variant tương ứng. */
                  (e) => {
                    const nextMode = e.target.value as 'ONCE' | 'DAILY' | 'WEEKLY';
                    if (nextMode === 'DAILY') {
                      onChange({
                        type: 'SCHEDULE',
                        mode: 'DAILY',
                        timezone: trigger.timezone,
                        localTime: trigger.localTime,
                      });
                    } else if (nextMode === 'WEEKLY') {
                      onChange({
                        type: 'SCHEDULE',
                        mode: 'WEEKLY',
                        timezone: trigger.timezone,
                        localTime: trigger.localTime,
                        weekdays: [1, 3, 5],
                      });
                    } else {
                      const tomorrow = new Date(Date.now() + 86_400_000).toISOString().slice(0, 10);
                      onChange({
                        type: 'SCHEDULE',
                        mode: 'ONCE',
                        timezone: trigger.timezone,
                        localTime: trigger.localTime,
                        date: tomorrow,
                      });
                    }
                  }
                }
              >
                <option value="DAILY">DAILY — Hằng ngày</option>
                <option value="WEEKLY">WEEKLY — Theo thứ trong tuần</option>
                <option value="ONCE">ONCE — Một lần ở tương lai</option>
              </select>
            </label>

            <label className="op-field">
              <span>Múi giờ IANA</span>
              <input
                type="text"
                list="rule-iana-timezones"
                aria-label="Múi giờ IANA SCHEDULE"
                value={trigger.timezone}
                disabled={readOnly}
                placeholder="Asia/Bangkok"
                onChange={
                  /** Cập nhật định danh múi giờ IANA cho lịch chạy. */
                  (e) => onChange({ ...trigger, timezone: e.target.value.trim() })
                }
              />
              <datalist id="rule-iana-timezones">
                {COMMON_IANA_TIMEZONES.map((zone) => (
                  <option key={zone} value={zone} />
                ))}
              </datalist>
              <span className="op-hint-line">
                Múi giờ riêng của lịch Rule (bất biến sau khi publish; không bị thay đổi khi đổi <code>displayTimezone</code> cá nhân).
              </span>
            </label>

            <label className="op-field">
              <span>Giờ địa phương (HH:mm)</span>
              <input
                type="time"
                aria-label="Giờ chạy lịch"
                value={trigger.localTime}
                disabled={readOnly}
                onChange={
                  /** Cập nhật giờ HH:mm của trigger SCHEDULE. */
                  (e) => onChange({ ...trigger, localTime: e.target.value })
                }
              />
            </label>

            {trigger.mode === 'ONCE' ? (
              <label className="op-field">
                <span>Ngày chạy ONCE (YYYY-MM-DD)</span>
                <input
                  type="date"
                  aria-label="Ngày chạy ONCE"
                  value={trigger.date}
                  disabled={readOnly}
                  onChange={
                    /** Cập nhật ngày YYYY-MM-DD cho trigger ONCE. */
                    (e) => onChange({ ...trigger, date: e.target.value })
                  }
                />
              </label>
            ) : null}
          </div>

          {trigger.mode === 'WEEKLY' ? (
            <fieldset className="rule-weekdays-fieldset">
              <legend>Ngày trong tuần (Chủ nhật = 0)</legend>
              <div className="rule-weekdays-row">
                {WEEKDAY_OPTIONS.map((opt) => (
                  <label key={opt.value} className="op-checkbox-pill">
                    <input
                      type="checkbox"
                      checked={trigger.weekdays.includes(opt.value)}
                      disabled={readOnly}
                      aria-label={`Lịch ${opt.fullLabel}`}
                      onChange={
                        /** Bật/tắt một ngày trong tuần cho lịch WEEKLY. */
                        () => handleToggleWeeklyDay(opt.value)
                      }
                    />
                    <span>{opt.shortLabel}</span>
                  </label>
                ))}
              </div>
            </fieldset>
          ) : null}
        </div>
      ) : null}

      {triggerErrors.length > 0 ? (
        <ul className="rule-field-error-list" role="alert">
          {triggerErrors.map((err, idx) => (
            <li key={`${err.path}-${err.code}-${idx}`}>
              <code>{err.path}</code>: {err.code}
            </li>
          ))}
        </ul>
      ) : null}
    </section>
  );
}
