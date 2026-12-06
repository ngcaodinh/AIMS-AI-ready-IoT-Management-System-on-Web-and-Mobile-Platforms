import { useEffect, useState } from 'react';
import type { SessionMetadata } from '../auth/api.ts';
import { dryRunRuleApi } from './ruleApi.ts';
import {
  MAX_DRY_RUN_SAMPLES,
  type DryRunSampleInput,
  type DryRunSampleQuality,
  type PinnedRuleDeviceSource,
  type RuleDraftContentDto,
  type RuleDryRunRequestInput,
  type RuleDryRunResultDto,
  type RuleScalarValue,
  type RuleStatus,
} from './ruleContract.ts';
import { formatRuleApiError, getReadableRuleStreams, type DeviceCatalogEntry } from './ruleUiHelpers.ts';

interface RuleDryRunPanelProps {
  workspaceId: string;
  session: SessionMetadata;
  ruleId: string;
  ruleStatus: RuleStatus;
  aggregateRevision: number;
  publishedVersionId: string | null;
  workingDraft: RuleDraftContentDto;
  deviceCatalog: Readonly<Record<string, DeviceCatalogEntry>>;
  loadedDeviceIds: readonly string[];
  dryRunSupported: boolean;
  onAuthError: (error: unknown) => boolean;
}

/**
 * Tạo dòng sample mẫu ban đầu lấy từ thiết bị và datastream đọc được đầu tiên trong catalog.
 * Input
 * Param: loadedDeviceIds — danh sách UUID thiết bị đã nạp trong workspace.
 * Param: deviceCatalog — bản đồ metadata thiết bị đã tải.
 * Output: một phần tử `DryRunSampleInput` chuẩn `GOOD`/`DEVICE` tại thời điểm UTC hiện tại.
 */
function createStarterDryRunSample(
  loadedDeviceIds: readonly string[],
  deviceCatalog: Readonly<Record<string, DeviceCatalogEntry>>,
): DryRunSampleInput {
  const deviceId = loadedDeviceIds[0] ?? '';
  const entry = deviceId ? deviceCatalog[deviceId.toLowerCase()] : undefined;
  const firstStream = getReadableRuleStreams(entry?.source)[0];
  const nowIso = new Date().toISOString();
  let defaultVal: RuleScalarValue = 32;
  if (firstStream?.type === 'BOOLEAN') {
    defaultVal = true;
  } else if (firstStream?.type === 'ENUM' && firstStream.enumValues?.length) {
    defaultVal = firstStream.enumValues[0];
  } else if (typeof firstStream?.min === 'number') {
    defaultVal = firstStream.min;
  }
  return {
    deviceId,
    stream: firstStream?.key ?? 'temperature',
    receivedAt: nowIso,
    observedAt: nowIso,
    quality: 'GOOD',
    timeBasis: 'DEVICE',
    value: defaultVal,
  };
}

/**
 * Bảng chạy thử không tác dụng phụ (`FEAT-TN-029`, hợp đồng ứng viên `POST /api/v1/rules/{id}/dry-run`):
 * chỉ mở điều khiển khi runtime backend xác nhận hỗ trợ endpoint, gắn nhãn `SIMULATION` bắt buộc,
 * hiển thị cây đánh giá AST `TRUE/FALSE/UNKNOWN`, timeline `WOULD_*` và xóa sạch khi đổi rule/workspace.
 * Input
 * Param: props — ngữ cảnh Rule hiện hành, trạng thái capability `dryRunSupported`, working draft và catalog thiết bị.
 * Output: vùng mô phỏng an toàn không thay đổi dữ liệu thật và không tự phát lệnh thiết bị.
 */
export function RuleDryRunPanel({
  workspaceId,
  session,
  ruleId,
  ruleStatus,
  aggregateRevision,
  publishedVersionId,
  workingDraft,
  deviceCatalog,
  loadedDeviceIds,
  dryRunSupported,
  onAuthError,
}: RuleDryRunPanelProps) {
  const [sourceMode, setSourceMode] = useState<'DRAFT' | 'PUBLISHED'>('DRAFT');
  const [inputMode, setInputMode] = useState<'LIVE_SNAPSHOT' | 'SAMPLES'>('SAMPLES');
  const [simulatedClock, setSimulatedClock] = useState<string>('');
  const [samples, setSamples] = useState<DryRunSampleInput[]>(
    /** Khởi tạo 1 dòng sample mẫu phục vụ điền kịch bản khi người dùng chọn chế độ `SAMPLES`. */
    () => [createStarterDryRunSample(loadedDeviceIds, deviceCatalog)],
  );
  const [running, setRunning] = useState<boolean>(false);
  const [runError, setRunError] = useState<string | null>(null);
  const [result, setResult] = useState<RuleDryRunResultDto | null>(null);

  // Xóa kết quả trace nhạy cảm và reset lựa chọn phiên bản ngay khi chuyển workspace, phiên hoặc Rule.
  useEffect(() => {
    setResult(null);
    setRunError(null);
    setSourceMode('DRAFT');
  }, [workspaceId, session.contextId, ruleId]);

  /** Tạo map PinnedRuleDeviceSource từ catalog hiện tại để kiểm binding trước khi gửi dry-run. */
  function buildDeviceSourceMap(): ReadonlyMap<string, PinnedRuleDeviceSource> {
    const map = new Map<string, PinnedRuleDeviceSource>();
    for (const [key, entry] of Object.entries(deviceCatalog)) {
      if (entry.status === 'loaded' && entry.source) {
        map.set(key, entry.source);
      }
    }
    return map;
  }

  /** Cập nhật một trường trên mẫu mô phỏng tại vị trí `index`. */
  function handleUpdateSample(index: number, patch: Partial<DryRunSampleInput>): void {
    setSamples((prev) =>
      prev.map((item, idx) => {
        if (idx !== index) return item;
        const merged: DryRunSampleInput = { ...item, ...patch };
        if (patch.quality === 'GOOD') {
          merged.timeBasis = 'DEVICE';
          merged.observedAt = merged.observedAt ?? merged.receivedAt;
          if (merged.value === null) merged.value = 0;
        } else if (patch.quality === 'SERVER_TIME') {
          merged.timeBasis = 'SERVER';
          if (merged.value === null) merged.value = 0;
        } else if (patch.quality === 'NULL') {
          merged.value = null;
        }
        return merged;
      }),
    );
  }

  /** Gửi yêu cầu mô phỏng tới `POST /api/v1/rules/{id}/dry-run` với rào phạm vi và không tác dụng phụ. */
  async function handleRunDryRun(): Promise<void> {
    if (!dryRunSupported || running) return;
    if (sourceMode === 'PUBLISHED' && !publishedVersionId) {
      setRunError('Rule chưa có phiên bản publish; hãy chọn mô phỏng bản nháp hiện tại.');
      return;
    }

    const requestBody: RuleDryRunRequestInput = {
      ...(sourceMode === 'PUBLISHED' && publishedVersionId
        ? { versionId: publishedVersionId }
        : { draft: workingDraft }),
      ...(inputMode === 'LIVE_SNAPSHOT'
        ? { liveSnapshot: true as const }
        : { samples }),
      ...(simulatedClock.trim() ? { simulatedClock: simulatedClock.trim() } : {}),
    };

    setRunning(true);
    setRunError(null);
    try {
      const response = await dryRunRuleApi({ workspaceId, session }, ruleId, requestBody, {
        ...(sourceMode === 'DRAFT' ? { ifMatchRevision: aggregateRevision } : {}),
        deviceSources: buildDeviceSourceMap(),
      });
      setResult(response);
    } catch (error) {
      if (onAuthError(error)) return;
      setResult(null);
      setRunError(formatRuleApiError(error));
    } finally {
      setRunning(false);
    }
  }

  return (
    <section className="rule-section-card" aria-label="Chạy thử không tác dụng phụ (Dry-Run FEAT-TN-029)">
      <div className="rule-section-head">
        <div>
          <h4>5. Chạy thử mô phỏng (Dry-Run · <code>SIMULATION</code>)</h4>
          <p className="op-hint-line">
            Mọi kết quả chỉ là dự đoán mô phỏng (<code>simulation: true</code>), không lưu nháp và không gửi lệnh thật tới thiết bị.
          </p>
        </div>
        <span className={`dev-badge ${dryRunSupported ? 'dev-badge-teal' : 'dev-badge-amber'}`}>
          {dryRunSupported ? 'SIMULATION READY' : 'BLOCKED_DEPENDENCY (Candidate v1)'}
        </span>
      </div>

      {!dryRunSupported ? (
        <div className="rule-inline-warn" role="status">
          <strong>Hợp đồng ứng viên 029 chưa mở trên backend:</strong> Endpoint{' '}
          <code>POST /api/v1/rules/{ruleId}/dry-run</code> chưa được kích hoạt hoặc còn chờ kiểm thử ngân sách xử lý.
          Giao diện giữ khóa thao tác chạy thử để không mô phỏng giả trên trình duyệt.
        </div>
      ) : (
        <div className="rule-stack">
          <div className="op-filter-grid">
            <label className="op-field">
              <span>Nguồn mô phỏng</span>
              <select
                aria-label="Nguồn mô phỏng Dry-Run"
                value={sourceMode}
                disabled={running}
                onChange={(e) => setSourceMode(e.target.value as 'DRAFT' | 'PUBLISHED')}
              >
                <option value="DRAFT">Bản nháp hiện tại (If-Match rev {aggregateRevision})</option>
                <option value="PUBLISHED" disabled={!publishedVersionId}>
                  Phiên bản đã publish {publishedVersionId ? `(${publishedVersionId.slice(0, 8)}…)` : '(Chưa có)'}
                </option>
              </select>
            </label>

            <label className="op-field">
              <span>Dữ liệu đầu vào</span>
              <select
                aria-label="Loại đầu vào Dry-Run"
                value={inputMode}
                disabled={running}
                onChange={(e) => setInputMode(e.target.value as 'LIVE_SNAPSHOT' | 'SAMPLES')}
              >
                <option value="SAMPLES">Kịch bản mẫu thủ công (≤ {MAX_DRY_RUN_SAMPLES} mẫu)</option>
                <option value="LIVE_SNAPSHOT">Snapshot thiết bị thực tế trên server (liveSnapshot)</option>
              </select>
            </label>

            <label className="op-field">
              <span>Đồng hồ giả lập UTC (tùy chọn)</span>
              <input
                type="text"
                aria-label="Đồng hồ giả lập UTC Dry-Run"
                placeholder="2026-12-06T12:00:00Z"
                value={simulatedClock}
                disabled={running}
                onChange={(e) => setSimulatedClock(e.target.value)}
              />
            </label>
          </div>

          {ruleStatus !== 'ENABLED' ? (
            <p className="op-hint-line">
              Lưu ý: Rule đang ở trạng thái <strong>{ruleStatus}</strong>; mô phỏng giúp kiểm tra biểu thức trước nhưng không thể tự bật hay kích hoạt production.
            </p>
          ) : null}

          {inputMode === 'SAMPLES' ? (
            <div className="rule-stack">
              <div className="rule-inline-actions">
                <button
                  type="button"
                  className="dev-btn dev-btn-ghost"
                  disabled={running || samples.length >= MAX_DRY_RUN_SAMPLES}
                  onClick={() => setSamples((prev) => [...prev, createStarterDryRunSample(loadedDeviceIds, deviceCatalog)])}
                >
                  + Thêm mẫu ({samples.length}/{MAX_DRY_RUN_SAMPLES})
                </button>
              </div>
              {samples.map((sample, idx) => (
                <div key={`dry-sample-${idx}`} className="rule-leaf-card">
                  <div className="rule-leaf-head">
                    <strong>Mẫu #{idx + 1}</strong>
                    <button
                      type="button"
                      className="dev-btn dev-btn-ghost"
                      disabled={running || samples.length <= 1}
                      onClick={() => setSamples((prev) => prev.filter((_, i) => i !== idx))}
                    >
                      Xóa mẫu
                    </button>
                  </div>
                  <div className="op-filter-grid">
                    <label className="op-field">
                      <span>Device UUID</span>
                      <input
                        type="text"
                        value={sample.deviceId}
                        disabled={running}
                        onChange={(e) => handleUpdateSample(idx, { deviceId: e.target.value.trim() })}
                      />
                    </label>
                    <label className="op-field">
                      <span>Stream</span>
                      <input
                        type="text"
                        value={sample.stream}
                        disabled={running}
                        onChange={(e) => handleUpdateSample(idx, { stream: e.target.value.trim() })}
                      />
                    </label>
                    <label className="op-field">
                      <span>receivedAt (UTC Z, không giảm)</span>
                      <input
                        type="text"
                        value={sample.receivedAt}
                        disabled={running}
                        onChange={(e) => handleUpdateSample(idx, { receivedAt: e.target.value.trim() })}
                      />
                    </label>
                    <label className="op-field">
                      <span>Chất lượng / Nguồn thời gian</span>
                      <select
                        value={sample.quality}
                        disabled={running}
                        onChange={(e) => handleUpdateSample(idx, { quality: e.target.value as DryRunSampleQuality })}
                      >
                        <option value="GOOD">GOOD (DEVICE + observedAt)</option>
                        <option value="SERVER_TIME">SERVER_TIME (SERVER)</option>
                        <option value="NULL">NULL (value=null)</option>
                      </select>
                    </label>
                    <label className="op-field">
                      <span>observedAt (UTC Z hoặc trống)</span>
                      <input
                        type="text"
                        value={sample.observedAt ?? ''}
                        disabled={running || sample.quality === 'NULL'}
                        onChange={(e) => {
                          const raw = e.target.value.trim();
                          handleUpdateSample(idx, { observedAt: raw ? raw : null });
                        }}
                      />
                    </label>
                    <label className="op-field">
                      <span>Giá trị (value)</span>
                      <input
                        type="text"
                        value={sample.value === null ? '' : String(sample.value)}
                        disabled={running || sample.quality === 'NULL'}
                        onChange={(e) => {
                          const raw = e.target.value.trim();
                          if (raw === 'true' || raw === 'false') {
                            handleUpdateSample(idx, { value: raw === 'true' });
                          } else if (raw !== '' && Number.isFinite(Number(raw))) {
                            handleUpdateSample(idx, { value: Number(raw) });
                          } else {
                            handleUpdateSample(idx, { value: raw });
                          }
                        }}
                      />
                    </label>
                  </div>
                </div>
              ))}
            </div>
          ) : null}

          <div className="rule-inline-actions">
            <button
              type="button"
              className="dev-btn dev-btn-primary"
              disabled={running}
              onClick={() => void handleRunDryRun()}
            >
              {running ? 'Đang chạy mô phỏng…' : 'Chạy mô phỏng SIMULATION (POST /dry-run)'}
            </button>
          </div>

          {runError ? (
            <div className="rule-inline-error" role="alert">
              {runError}
            </div>
          ) : null}

          {result ? (
            <div className="rule-inline-warn" role="status" aria-label="Kết quả mô phỏng Dry-Run">
              <p>
                <strong>SIMULATION ({result.source.kind === 'DRAFT' ? `DRAFT rev ${result.source.revision}` : `PUBLISHED ${result.source.versionId}`}):</strong>{' '}
                Trigger: <code>{result.triggerTrace.type}/{result.triggerTrace.outcome}</code> ({result.triggerTrace.reasonCode}) · Root:{' '}
                <strong>{result.conditionTrace.rootTruth}</strong> · InputHash:{' '}
                <code>{result.input.inputHash.slice(0, 16)}…</code> ({result.input.mode}, {result.input.sampleCount} mẫu)
              </p>
              <ul>
                {result.conditionTrace.nodes.map((node) => (
                  <li key={node.path}>
                    <code>{node.path}</code> ({node.kind}) → <strong>{node.truth}</strong> [{node.reasonCode}]
                  </li>
                ))}
              </ul>
              {result.actionTimeline.length > 0 ? (
                <ul>
                  {result.actionTimeline.map((step) => (
                    <li key={`dry-step-${step.index}`}>
                      Bước #{step.index + 1} <code>{step.type}</code> @ {step.plannedAt} →{' '}
                      <strong>{step.predictedOutcome}</strong> [{step.reasonCode}]
                      {step.waitUntil ? ` (waitUntil: ${step.waitUntil})` : ''}
                    </li>
                  ))}
                </ul>
              ) : null}
              {result.warnings.length > 0 ? (
                <ul>
                  {result.warnings.map((warn, i) => (
                    <li key={`dry-warn-${i}`}>
                      [{warn.severity}] <code>{warn.code}</code> — {warn.messageKey}
                    </li>
                  ))}
                </ul>
              ) : null}
            </div>
          ) : null}
        </div>
      )}
    </section>
  );
}
