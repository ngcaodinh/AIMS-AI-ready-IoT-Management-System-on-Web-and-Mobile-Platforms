import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../../ui/nexa_status_badge.dart';
import '../../batch3/data/batch3_capability_gates.dart';
import '../../preferences/data/timezone_formatter.dart';
import '../../sync/data/ambiguous_intent_tracker.dart';
import '../../rules/data/rule_draft_models.dart';
import '../../rules/data/rule_draft_validator.dart';
import '../data/rule_parity_models.dart';
import 'rule_parity_controller.dart';

/// Màn hình kiểm thử mô phỏng (`029`), xuất bản & vòng đời (`030`), xác nhận `RunNow` và lịch sử `MB-08` (`FEAT-TN-044`).
/// Giữ cổng `BLOCKED_DEPENDENCY` trung thực từng năng lực khi backend chưa mount route tương ứng.
class RuleExecutionHistoryScreen extends StatefulWidget {
  /// Khởi tạo màn hình lịch sử thực thi, xuất bản và mô phỏng Rule.
  /// Input
  /// Param: controller — `RuleParityController` quản lý dry-run, publish, lifecycle, RunNow và history.
  /// Param: displayTimezone — múi giờ IANA hiển thị nhãn thời gian không đổi UTC gốc.
  /// Param: sampleRuleId — UUID rule tùy chọn khi mở từ hub Batch 3.
  /// Param: ruleDraft — bản nháp Rule đã lưu trên server (nếu mở từ trình soạn Rule).
  /// Param: workingDraftContent — nội dung nháp hiện hành (bao gồm thay đổi chưa lưu) để dry-run `DRAFT`.
  /// Param: draftEditGeneration — bộ đếm sửa đổi draft để đánh dấu kết quả dry-run cũ khi sửa tiếp.
  /// Param: onRuleLifecycleChanged — callback đồng bộ lại `RuleEditorController` sau publish/enable/disable/archive.
  /// Param: ambiguousIntents — danh sách descriptor lệnh/RunNow chưa rõ kết quả thuộc workspace hiện tại.
  /// Param: onReconcileIntent — callback đối soát chỉ đọc (`GET`) cho một descriptor cụ thể (không tự replay POST).
  /// Param: onDismissReconciledIntent — callback xóa descriptor sau khi đã về trạng thái terminal.
  /// Param: onOpenRuleEditor — callback mở màn hình soạn thảo `RuleDraft` 5 bước khi host hỗ trợ.
  const RuleExecutionHistoryScreen({
    super.key,
    required this.controller,
    required this.displayTimezone,
    this.sampleRuleId,
    this.ruleDraft,
    this.workingDraftContent,
    this.draftEditGeneration = 0,
    this.onRuleLifecycleChanged,
    this.ambiguousIntents = const [],
    this.onReconcileIntent,
    this.onDismissReconciledIntent,
    this.onOpenRuleEditor,
  });

  final RuleParityController controller;
  final String displayTimezone;
  final String? sampleRuleId;
  final RuleDraft? ruleDraft;
  final RuleDraftContent? workingDraftContent;
  final int draftEditGeneration;
  final ValueChanged<RuleLifecycleSummaryDto>? onRuleLifecycleChanged;
  final List<AmbiguousIntentDescriptor> ambiguousIntents;
  final Future<void> Function(AmbiguousIntentDescriptor descriptor)?
  onReconcileIntent;
  final Future<void> Function(AmbiguousIntentDescriptor descriptor)?
  onDismissReconciledIntent;
  final VoidCallback? onOpenRuleEditor;

  /// Tạo state giữ bộ điều khiển nhập liệu và cấu hình mô phỏng Dry-run cục bộ.
  @override
  State<RuleExecutionHistoryScreen> createState() =>
      _RuleExecutionHistoryScreenState();
}

class _RuleExecutionHistoryScreenState
    extends State<RuleExecutionHistoryScreen> {
  String? _reconcilingKey;
  RuleExecutionStatus? _historyStatus;
  DateTimeRange? _historyRange;

  /// Chọn tối đa 30 ngày UTC; cận trên là đầu ngày liền sau ngày cuối.
  Future<void> _chooseHistoryRange() async {
    final now = DateTime.now().toUtc();
    final range = await showDateRangePicker(
      context: context,
      firstDate: now.subtract(const Duration(days: 29)),
      lastDate: now,
      initialDateRange: _historyRange,
      helpText: 'Khoảng ngày thực thi (UTC)',
    );
    if (mounted && range != null) setState(() => _historyRange = range);
  }

  /// Nạp trang đầu theo trạng thái và cửa sổ UTC mà người dùng đã chọn.
  Future<void> _loadHistory(String ruleId) {
    final range = _historyRange;
    return widget.controller.loadExecutions(
      ruleId,
      status: _historyStatus,
      from: range == null
          ? null
          : DateTime.utc(range.start.year, range.start.month, range.start.day),
      to: range == null
          ? null
          : DateTime.utc(range.end.year, range.end.month, range.end.day + 1),
    );
  }

  /// Đối soát intent qua GET và khóa thao tác đến khi hoàn tất.
  Future<void> _handleReconcileIntent(AmbiguousIntentDescriptor item) async {
    final reconcile = widget.onReconcileIntent;
    if (reconcile == null) return;
    setState(() => _reconcilingKey = item.idempotencyKey);
    try {
      await reconcile(item);
    } finally {
      if (mounted) setState(() => _reconcilingKey = null);
    }
  }

  String _dryRunSourceKind = 'DRAFT';
  String _dryRunInputMode = 'LIVE_SNAPSHOT';
  DryRunSampleQuality _sampleQuality = DryRunSampleQuality.good;
  final TextEditingController _sampleDeviceController = TextEditingController();
  final TextEditingController _sampleStreamController = TextEditingController(
    text: 'temperature',
  );
  final TextEditingController _sampleValueController = TextEditingController(
    text: '32',
  );
  final TextEditingController _simulatedClockController =
      TextEditingController();
  String? _localDryRunError;

  /// Khởi tạo giá trị device mẫu mặc định từ bản nháp hiện hành.
  @override
  void initState() {
    super.initState();
    _syncDefaultDevice();
  }

  /// Đồng bộ lại device mẫu mặc định khi chuyển sang Rule khác.
  @override
  void didUpdateWidget(RuleExecutionHistoryScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ruleDraft?.id != widget.ruleDraft?.id) {
      _syncDefaultDevice();
    }
  }

  /// Điền UUID thiết bị đầu tiên tìm thấy trong trigger/conditions/actions vào ô mẫu Dry-run nếu đang trống.
  void _syncDefaultDevice() {
    if (_sampleDeviceController.text.isNotEmpty) return;
    final content = widget.workingDraftContent ?? widget.ruleDraft?.content;
    if (content == null) return;
    final ids = collectDistinctRuleDeviceIds(
      trigger: content.trigger,
      conditions: content.conditions,
      actions: content.actions,
    );
    if (ids.isNotEmpty) {
      _sampleDeviceController.text = ids.first;
    }
  }

  /// Giải phóng các `TextEditingController` cục bộ khi đóng màn hình.
  @override
  void dispose() {
    _sampleDeviceController.dispose();
    _sampleStreamController.dispose();
    _sampleValueController.dispose();
    _simulatedClockController.dispose();
    super.dispose();
  }

  /// Lấy UUID từ mục đang mở, vì controller được dùng lại giữa các Rule.
  String? _resolveRuleId() => widget.ruleDraft?.id ?? widget.sampleRuleId;

  /// Chỉ dùng tóm tắt từ mutation nếu khớp Rule và mới bằng bản đọc hiện tại.
  RuleLifecycleSummaryDto? get _currentLifecycle {
    final summary = widget.controller.lastLifecycleSummary;
    return summary != null &&
            summary.id == _resolveRuleId() &&
            summary.revision >= (widget.ruleDraft?.revision ?? 0)
        ? summary
        : null;
  }

  /// Lấy trạng thái vòng đời Rule mới nhất đang đồng bộ.
  RuleStatus? _resolveStatus() =>
      _currentLifecycle?.status ?? widget.ruleDraft?.status;

  /// Lấy aggregate revision mới nhất phục vụ kiểm tra If-Match.
  int? _resolveRevision() =>
      _currentLifecycle?.revision ?? widget.ruleDraft?.revision;

  /// Lấy ID phiên bản đã xuất bản từ cùng snapshot vòng đời.
  String? _resolvePublishedVersionId() => _currentLifecycle == null
      ? widget.ruleDraft?.publishedVersionId
      : _currentLifecycle!.publishedVersionId;

  /// Lấy ID phiên bản đang chạy; null xác nhận Rule không còn kích hoạt.
  String? _resolveActiveVersionId() => _currentLifecycle == null
      ? widget.ruleDraft?.activeVersionId
      : _currentLifecycle!.activeVersionId;

  /// Lấy mốc UTC chạy tiếp theo nếu scheduler còn một lần chạy đã lập lịch.
  String? _resolveNextRunAt() => _currentLifecycle == null
      ? widget.ruleDraft?.nextRunAt
      : _currentLifecycle!.nextRunAtUtc;

  /// Phân tích giá trị mẫu thô người dùng nhập thành `bool`, `num` hữu hạn hoặc `String`.
  Object? _parseSampleScalar(String raw) {
    final trimmed = raw.trim();
    if (trimmed == 'true') return true;
    if (trimmed == 'false') return false;
    final parsedNum = num.tryParse(trimmed);
    if (parsedNum != null && parsedNum.isFinite) return parsedNum;
    return trimmed;
  }

  /// Xác thực tham số và phát yêu cầu mô phỏng `POST /api/v1/rules/{id}/dry-run` (zero side effects).
  Future<void> _submitDryRun() async {
    final ruleId = _resolveRuleId();
    if (ruleId == null) {
      setState(
        () =>
            _localDryRunError = 'Cần lưu Rule để có ruleId trước khi mô phỏng.',
      );
      return;
    }
    final useDraft = _dryRunSourceKind == 'DRAFT';
    final draftContent =
        widget.workingDraftContent ?? widget.ruleDraft?.content;
    final revision = _resolveRevision();
    final versionId = _resolveActiveVersionId() ?? _resolvePublishedVersionId();

    Map<String, Object?>? draftBody;
    if (useDraft) {
      if (draftContent == null || revision == null) {
        setState(
          () => _localDryRunError = 'Thiếu nội dung bản nháp hoặc aggregate revision để chạy Dry-run DRAFT.',
        );
        return;
      }
      draftBody = buildRuleCreatePayload(draftContent);
    } else if (versionId == null) {
      setState(
        () => _localDryRunError =
            'Rule chưa có phiên bản publishedVersionId để mô phỏng PUBLISHED.',
      );
      return;
    }

    List<DryRunSampleInput>? samples;
    if (_dryRunInputMode == 'SAMPLES') {
      final nowUtc = DateTime.now().toUtc().toIso8601String();
      final basis = _sampleQuality == DryRunSampleQuality.serverTime
          ? DryRunSampleTimeBasis.server
          : DryRunSampleTimeBasis.device;
      final value = _sampleQuality == DryRunSampleQuality.nullQuality
          ? null
          : _parseSampleScalar(_sampleValueController.text);
      samples = [
        DryRunSampleInput(
          deviceId: _sampleDeviceController.text.trim(),
          stream: _sampleStreamController.text.trim(),
          receivedAtUtc: nowUtc,
          observedAtUtc: _sampleQuality == DryRunSampleQuality.nullQuality
              ? null
              : nowUtc,
          quality: _sampleQuality,
          timeBasis: basis,
          value: value,
        ),
      ];
    }

    final clockText = _simulatedClockController.text.trim();
    final Map<String, Object?> body;
    try {
      body = buildDryRunRequestBody(
        draftBody: draftBody,
        versionId: useDraft ? null : versionId,
        liveSnapshot: _dryRunInputMode == 'LIVE_SNAPSHOT',
        samples: samples,
        simulatedClockUtc: clockText.isEmpty ? null : clockText,
      );
    } on FormatException catch (e) {
      setState(
        () => _localDryRunError = 'Dữ liệu Dry-run chưa hợp lệ (${e.message}).',
      );
      return;
    }

    setState(() => _localDryRunError = null);
    await widget.controller.executeDryRun(
      ruleId: ruleId,
      body: body,
      draftEditGeneration: widget.draftEditGeneration,
      ifMatchRevision: useDraft ? revision : null,
    );
  }

  /// Hiển thị hộp thoại xác nhận rõ `versionId` trước khi gọi `RunNow` (`FEAT-TN-030`).
  Future<void> _confirmAndRunNow(String ruleId, String versionId) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: const Text('Xác nhận chạy ngay (RunNow)'),
        content: Text(
          'Thực thi thật phiên bản đang kích hoạt $versionId với Idempotency-Key?\n'
          'Thao tác này không chạy lại bản nháp chưa publish.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: const Text('Hủy'),
          ),
          FilledButton(
            key: const ValueKey('rule-runnow-confirm-dialog-btn'),
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: const Text('Chạy ngay'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await widget.controller.confirmAndRunNow(
      ruleId: ruleId,
      confirmedVersionId: versionId,
    );
  }

  /// Hiển thị hộp thoại xác nhận lưu trữ vĩnh viễn trước khi gọi `POST /rules/{id}/archive`.
  Future<void> _confirmAndArchive(String ruleId, int revision) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        title: const Text('Xác nhận lưu trữ Rule (ARCHIVE)'),
        content: const Text(
          'Sau khi chuyển sang ARCHIVED, Rule trở thành chỉ đọc vĩnh viễn và không thể sửa hay kích hoạt lại. Lịch sử thực thi cũ vẫn được giữ nguyên.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: const Text('Hủy'),
          ),
          FilledButton(
            key: const ValueKey('rule-archive-confirm-dialog-btn'),
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: const Text('Lưu trữ'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final updated = await widget.controller.archiveRule(
      ruleId: ruleId,
      ifMatchRevision: revision,
    );
    if (updated != null) {
      widget.onRuleLifecycleChanged?.call(updated);
    }
  }

  /// Dựng danh sách thẻ Dry-run, Xuất bản/Vòng đời và Lịch sử thực thi theo từng capability gate.
  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final dryRunGate = controller.capabilities.describe(
          Batch3CapabilityId.ruleDryRun,
        );
        final publishGate = controller.capabilities.describe(
          Batch3CapabilityId.rulePublish,
        );
        final lifecycleGate = controller.capabilities.describe(
          Batch3CapabilityId.ruleLifecycle,
        );
        final historyGate = controller.capabilities.describe(
          Batch3CapabilityId.ruleExecutions,
        );
        final effectiveRuleId = _resolveRuleId();
        final effectiveStatus = _resolveStatus();
        final effectiveRevision = _resolveRevision();
        final publishedVersionId = _resolvePublishedVersionId();
        final activeVersionId = _resolveActiveVersionId();
        final nextRunAt = _resolveNextRunAt();
        final isArchived = effectiveStatus == RuleStatus.archived;
        final needsReview = effectiveStatus == RuleStatus.errorDisabled;

        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (widget.ruleDraft != null ||
                controller.lastLifecycleSummary != null) ...[
              _RuleCard(
                title:
                    'Trạng thái & Con trỏ Phiên bản (${controller.lastLifecycleSummary?.name ?? widget.ruleDraft?.name ?? ''})',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: [
                        if (effectiveStatus != null)
                          NexaStatusBadge(
                            label: effectiveStatus.wireValue,
                            tone: effectiveStatus == RuleStatus.enabled
                                ? NexaStatusTone.success
                                : (effectiveStatus == RuleStatus.errorDisabled
                                      ? NexaStatusTone.danger
                                      : NexaStatusTone.info),
                          ),
                        if (effectiveRevision != null)
                          NexaStatusBadge(
                            label: 'Aggregate Rev $effectiveRevision',
                            tone: NexaStatusTone.info,
                          ),
                        NexaStatusBadge(
                          label: 'Published: ${publishedVersionId ?? 'null'}',
                          tone: NexaStatusTone.neutral,
                        ),
                        NexaStatusBadge(
                          label: 'Active: ${activeVersionId ?? 'null'}',
                          tone: activeVersionId != null
                              ? NexaStatusTone.success
                              : NexaStatusTone.neutral,
                        ),
                      ],
                    ),
                    if (nextRunAt != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        'NextRun: ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(nextRunAt), widget.displayTimezone).label}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 16),
            ],
            _RuleCard(
              title: 'Kiểm thử Mô phỏng Dry-run (FEAT-TN-029)',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Trình mô phỏng đánh giá điều kiện/timeline (`dry-run.v1.json`, luôn gắn `simulation: true`, không phát lệnh thật).',
                  ),
                  if (needsReview)
                    const Text(
                      'Luật đã dừng do cơ chế bảo vệ. Kiểm tra lịch sử và sự kiện chẩn đoán, sau đó xác nhận để chuyển sang DISABLED trước khi bật lại.',
                      key: ValueKey('rule-error-disabled-diagnostic'),
                    ),
                  if (widget.onOpenRuleEditor != null) ...[
                    const SizedBox(height: 8),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: OutlinedButton.icon(
                        key: const ValueKey('rule-parity-open-editor-btn'),
                        onPressed: widget.onOpenRuleEditor,
                        icon: const Icon(Icons.edit_note_outlined),
                        label: const Text('Mở trình soạn thảo Rule 5 bước'),
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  if (!dryRunGate.isReady)
                    _RuleGateBox(
                      key: const ValueKey('rule-dryrun-blocked'),
                      text:
                          'BLOCKED_DEPENDENCY (${dryRunGate.endpoint}): ${dryRunGate.reason}',
                    ),
                  if (dryRunGate.isReady && effectiveRuleId != null) ...[
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        ChoiceChip(
                          label: const Text('Bản nháp + If-Match'),
                          selected: _dryRunSourceKind == 'DRAFT',
                          onSelected: controller.dryRunBusy
                              ? null
                              : (_) =>
                                    setState(() => _dryRunSourceKind = 'DRAFT'),
                        ),
                        ChoiceChip(
                          label: const Text('Phiên bản Published'),
                          selected: _dryRunSourceKind == 'PUBLISHED',
                          onSelected: controller.dryRunBusy
                              ? null
                              : (_) => setState(
                                  () => _dryRunSourceKind = 'PUBLISHED',
                                ),
                        ),
                        ChoiceChip(
                          label: const Text('Live snapshot'),
                          selected: _dryRunInputMode == 'LIVE_SNAPSHOT',
                          onSelected: controller.dryRunBusy
                              ? null
                              : (_) => setState(
                                  () => _dryRunInputMode = 'LIVE_SNAPSHOT',
                                ),
                        ),
                        ChoiceChip(
                          label: const Text('Mẫu tổng hợp'),
                          selected: _dryRunInputMode == 'SAMPLES',
                          onSelected: controller.dryRunBusy
                              ? null
                              : (_) => setState(
                                  () => _dryRunInputMode = 'SAMPLES',
                                ),
                        ),
                      ],
                    ),
                    if (_dryRunInputMode == 'SAMPLES') ...[
                      const SizedBox(height: 10),
                      TextField(
                        key: const ValueKey('rule-dryrun-sample-device'),
                        controller: _sampleDeviceController,
                        decoration: const InputDecoration(
                          labelText: 'Device UUID mẫu',
                          border: OutlineInputBorder(),
                          isDense: true,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              key: const ValueKey('rule-dryrun-sample-stream'),
                              controller: _sampleStreamController,
                              decoration: const InputDecoration(
                                labelText: 'Stream',
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: DropdownButtonFormField<DryRunSampleQuality>(
                              initialValue: _sampleQuality,
                              decoration: const InputDecoration(
                                labelText: 'Quality',
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                              items: [
                                for (final q in DryRunSampleQuality.values)
                                  DropdownMenuItem(
                                    value: q,
                                    child: Text(q.wireValue),
                                  ),
                              ],
                              onChanged: (next) {
                                if (next != null) {
                                  setState(() => _sampleQuality = next);
                                }
                              },
                            ),
                          ),
                        ],
                      ),
                      if (_sampleQuality !=
                          DryRunSampleQuality.nullQuality) ...[
                        const SizedBox(height: 8),
                        TextField(
                          key: const ValueKey('rule-dryrun-sample-value'),
                          controller: _sampleValueController,
                          decoration: const InputDecoration(
                            labelText: 'Giá trị mẫu (số / bool / chuỗi)',
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ],
                    ],
                    const SizedBox(height: 8),
                    TextField(
                      key: const ValueKey('rule-dryrun-clock-input'),
                      controller: _simulatedClockController,
                      decoration: const InputDecoration(
                        labelText: 'simulatedClock UTC (tùy chọn, ví dụ 2026-01-01T00:00:00Z)',
                        border: OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                    const SizedBox(height: 10),
                    FilledButton.icon(
                      key: const ValueKey('rule-dryrun-run-btn'),
                      onPressed: controller.dryRunBusy ? null : _submitDryRun,
                      icon: const Icon(Icons.science_outlined),
                      label: Text(
                        controller.dryRunBusy
                            ? 'Đang chạy SIMULATION...'
                            : 'Chạy thử Dry-run (SIMULATION)',
                      ),
                    ),
                  ],
                  if (_localDryRunError != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      _localDryRunError!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                  if (controller.dryRunMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      controller.dryRunMessage!,
                      key: const ValueKey('rule-dryrun-status'),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                  if (controller.lastDryRun case final dryRun?) ...[
                    const SizedBox(height: 10),
                    _DryRunResultCard(
                      dryRun: dryRun,
                      staleByEdit: controller.isDryRunStaleByEdit,
                      displayTimezone: widget.displayTimezone,
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 16),
            _RuleCard(
              title: 'Xuất bản & Vòng đời Rule (FEAT-TN-030)',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!publishGate.isReady)
                    _RuleGateBox(
                      key: const ValueKey('rule-publish-blocked'),
                      text:
                          'BLOCKED_DEPENDENCY (${publishGate.endpoint}): ${publishGate.reason}',
                    ),
                  if (!lifecycleGate.isReady)
                    _RuleGateBox(
                      key: const ValueKey('rule-lifecycle-blocked'),
                      text:
                          'BLOCKED_DEPENDENCY (${lifecycleGate.endpoint}): ${lifecycleGate.reason}',
                    ),
                  if (effectiveRuleId != null && effectiveRevision != null)
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.tonalIcon(
                          key: const ValueKey('rule-publish-inactive-btn'),
                          onPressed:
                              (!publishGate.isReady ||
                                  controller.lifecycleBusy ||
                                  isArchived)
                              ? null
                              : () async {
                                  final updated = await controller.publishRule(
                                    ruleId: effectiveRuleId,
                                    ifMatchRevision: effectiveRevision,
                                    activate: false,
                                  );
                                  if (updated != null) {
                                    widget.onRuleLifecycleChanged?.call(
                                      updated,
                                    );
                                  }
                                },
                          icon: const Icon(Icons.publish_outlined),
                          label: const Text(
                            'Xuất bản bất hoạt (activate=false)',
                          ),
                        ),
                        OutlinedButton(
                          key: const ValueKey('rule-publish-activate-btn'),
                          onPressed:
                              (!publishGate.isReady ||
                                  !lifecycleGate.isReady ||
                                  controller.lifecycleBusy ||
                                  isArchived ||
                                  needsReview)
                              ? null
                              : () async {
                                  final updated = await controller.publishRule(
                                    ruleId: effectiveRuleId,
                                    ifMatchRevision: effectiveRevision,
                                    activate: true,
                                  );
                                  if (updated != null) {
                                    widget.onRuleLifecycleChanged?.call(
                                      updated,
                                    );
                                  }
                                },
                          child: const Text('Publish & Kích hoạt'),
                        ),
                        OutlinedButton(
                          key: const ValueKey('rule-toggle-enable-btn'),
                          onPressed:
                              (!lifecycleGate.isReady ||
                                  controller.lifecycleBusy ||
                                  isArchived ||
                                  (!needsReview && publishedVersionId == null))
                              ? null
                              : () async {
                                  // Máy chủ chỉ cho phép khôi phục qua DISABLED trước khi bật lại.
                                  final nextEnable =
                                      !needsReview &&
                                      effectiveStatus != RuleStatus.enabled;
                                  final updated = await controller
                                      .setRuleEnabled(
                                        ruleId: effectiveRuleId,
                                        enable: nextEnable,
                                        ifMatchRevision: effectiveRevision,
                                      );
                                  if (updated != null) {
                                    widget.onRuleLifecycleChanged?.call(
                                      updated,
                                    );
                                  }
                                },
                          child: Text(
                            needsReview
                                ? 'Đã kiểm tra · Chuyển sang DISABLED'
                                : effectiveStatus == RuleStatus.enabled
                                ? 'Tắt Rule (Disable)'
                                : 'Bật Rule (Enable)',
                          ),
                        ),
                        OutlinedButton(
                          key: const ValueKey('rule-archive-btn'),
                          onPressed:
                              (!lifecycleGate.isReady ||
                                  controller.lifecycleBusy ||
                                  isArchived)
                              ? null
                              : () => _confirmAndArchive(
                                  effectiveRuleId,
                                  effectiveRevision,
                                ),
                          child: const Text('Lưu trữ (Archive)'),
                        ),
                        FilledButton.icon(
                          key: const ValueKey('rule-runnow-btn'),
                          onPressed:
                              (!lifecycleGate.isReady ||
                                  controller.runNowBusy ||
                                  effectiveStatus != RuleStatus.enabled ||
                                  activeVersionId == null)
                              ? null
                              : () => _confirmAndRunNow(
                                  effectiveRuleId,
                                  activeVersionId,
                                ),
                          icon: const Icon(Icons.play_arrow_rounded),
                          label: const Text('Chạy ngay (RunNow)'),
                        ),
                      ],
                    ),
                  if (controller.lifecycleMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      controller.lifecycleMessage!,
                      key: const ValueKey('rule-lifecycle-status'),
                    ),
                  ],
                  if (controller.runNowMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      controller.runNowMessage!,
                      key: const ValueKey('rule-runnow-status'),
                    ),
                  ],
                ],
              ),
            ),
            if (widget.ambiguousIntents.isNotEmpty) ...[
              const SizedBox(height: 16),
              _RuleCard(
                title: 'Đối soát thao tác chưa rõ kết quả (FEAT-TN-043 / 044)',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text(
                      'Các lệnh hoặc RunNow mất phản hồi chỉ được tra cứu chỉ đọc (`GET`), tuyệt đối không tự động gửi lại `POST`.',
                    ),
                    const SizedBox(height: 8),
                    for (final item in widget.ambiguousIntents)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          '${item.kind.name} · Trạng thái: ${item.uiState.name}${item.serverState != null ? ' (${item.serverState})' : ''}',
                        ),
                        subtitle: Text(
                          'Thời điểm gửi: ${TimezoneDisplayFormatter.formatUtcInstant(item.submittedAtUtc, widget.displayTimezone).label}\n'
                          'Target: ${item.targetId}'
                          '${item.clockUntrusted ? '\nCảnh báo: phát hiện đồng hồ thiết bị bị lùi sau khi khởi động lại.' : ''}',
                        ),
                        trailing: Wrap(
                          spacing: 6,
                          children: [
                            if (widget.onReconcileIntent != null)
                              OutlinedButton(
                                key: ValueKey(
                                  'intent-reconcile-${item.idempotencyKey}',
                                ),
                                onPressed:
                                    _reconcilingKey == item.idempotencyKey
                                    ? null
                                    : () => _handleReconcileIntent(item),
                                child: const Text('Đối soát GET'),
                              ),
                            if (item.uiState ==
                                    AmbiguousIntentState.reconciledTerminal &&
                                widget.onDismissReconciledIntent != null)
                              TextButton(
                                onPressed: () =>
                                    widget.onDismissReconciledIntent!(item),
                                child: const Text('Đóng'),
                              ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 16),
            _RuleCard(
              title: 'Lịch sử thực thi Rule (MB-08 · FEAT-TN-035/044)',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!historyGate.isReady)
                    _RuleGateBox(
                      key: const ValueKey('rule-history-blocked'),
                      text:
                          'BLOCKED_DEPENDENCY (${historyGate.endpoint}): ${historyGate.reason}',
                    ),
                  if (effectiveRuleId != null && historyGate.isReady) ...[
                    DropdownButtonFormField<RuleExecutionStatus?>(
                      initialValue: _historyStatus,
                      decoration: const InputDecoration(
                        labelText: 'Trạng thái thực thi',
                      ),
                      items: [
                        const DropdownMenuItem(
                          value: null,
                          child: Text('Tất cả'),
                        ),
                        for (final status in RuleExecutionStatus.values)
                          if (status !=
                                  RuleExecutionStatus.cancelledManualOverride &&
                              status != RuleExecutionStatus.timedOutUnknown)
                            DropdownMenuItem(
                              value: status,
                              child: Text(status.wireValue),
                            ),
                      ],
                      onChanged: (status) =>
                          setState(() => _historyStatus = status),
                    ),
                    Wrap(
                      children: [
                        TextButton(
                          onPressed: _chooseHistoryRange,
                          child: Text(
                            _historyRange == null
                                ? 'Chọn ngày (UTC)'
                                : '${_historyRange!.start.toIso8601String().split('T').first} – '
                                      '${_historyRange!.end.toIso8601String().split('T').first} UTC',
                          ),
                        ),
                        if (_historyRange != null)
                          IconButton(
                            tooltip: 'Bỏ lọc theo ngày',
                            onPressed: () =>
                                setState(() => _historyRange = null),
                            icon: const Icon(Icons.clear),
                          ),
                      ],
                    ),
                  ],
                  if (effectiveRuleId != null)
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton(
                          key: const ValueKey('rule-history-load-btn'),
                          onPressed:
                              (controller.executionsLoading ||
                                  !historyGate.isReady)
                              ? null
                              : () => _loadHistory(effectiveRuleId),
                          child: const Text('Tải lịch sử thực thi'),
                        ),
                        if (controller.historyRuleId == effectiveRuleId &&
                            controller.hasMoreExecutions)
                          OutlinedButton(
                            key: const ValueKey('rule-history-more-btn'),
                            onPressed:
                                (controller.executionsLoading ||
                                    !historyGate.isReady)
                                ? null
                                : () => controller.loadExecutions(
                                    effectiveRuleId,
                                    loadMore: true,
                                  ),
                            child: const Text('Tải thêm'),
                          ),
                      ],
                    ),
                  if (controller.executionsMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      controller.executionsMessage!,
                      key: const ValueKey('rule-history-status'),
                    ),
                  ],
                  for (final exec in controller.executions.where(
                    (item) => item.ruleId == effectiveRuleId,
                  ))
                    ListTile(
                      key: ValueKey('rule-execution-item-${exec.id}'),
                      contentPadding: EdgeInsets.zero,
                      onTap: !historyGate.isReady
                          ? null
                          : () => controller.loadExecutionDetail(exec.id),
                      title: Text(
                        '${exec.status.wireValue} · Version ${exec.ruleVersionId}',
                      ),
                      subtitle: Text(
                        'Trigger: ${exec.triggerType} · Tạo: ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(exec.createdAtUtc), widget.displayTimezone).label}\n'
                        '${exec.reason != null ? '\nLý do: ${exec.reason}' : ''}'
                        '${exec.actionTimeline.any((s) => s.isCancelledByManualOverride) ? '\nCó bước bị hủy do điều khiển thủ công (CANCELLED_MANUAL_OVERRIDE)' : ''}',
                      ),
                    ),
                  if (controller.selectedExecution case final detail?
                      when controller.historyRuleId == effectiveRuleId) ...[
                    const Divider(),
                    Text(
                      'Chi tiết thực thi ${detail.id} (pinned version ${detail.ruleVersionId})',
                      key: const ValueKey('rule-execution-detail-panel'),
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    Text(
                      '${detail.status.wireValue} · Trigger ${detail.triggerType}',
                    ),
                    if (detail.reason != null) Text('Lý do: ${detail.reason}'),
                    if (detail.failurePolicy != null)
                      Text('Chính sách lỗi: ${detail.failurePolicy}'),
                    if (detail.deadlineUtc case final deadline?)
                      Text(
                        'Hạn: ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(deadline), widget.displayTimezone).label}',
                      ),
                    if (detail.inputSnapshotSummary case final snapshot?)
                      Text(
                        'Dữ liệu lúc quyết định: ${snapshot.isEmpty ? 'Trống' : snapshot}',
                      ),
                    Text(
                      'Condition trace: ${detail.conditionTrace.join(' → ')}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    for (final step in detail.actionTimeline)
                      Text(
                        'Bước ${step.stepIndex + 1} · ${step.actionType}: ${step.status}'
                        '${step.dueAtUtc != null ? ' (dueAt: ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(step.dueAtUtc!), widget.displayTimezone).label})' : ''}'
                        '${step.resultCode != null ? ' · ${step.resultCode}' : ''}'
                        '${step.terminalReason != null ? '\nLý do: ${step.terminalReason}' : ''}'
                        '${step.commandId != null ? '\nCommand: ${step.commandId}' : ''}'
                        '${step.lateEvidence != null ? '\nBằng chứng đến muộn: ${step.lateEvidence}' : ''}',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Thẻ hiển thị kết quả mô phỏng Dry-run (`SIMULATION`, `conditionTrace`, `triggerTrace`, `actionTimeline`).
class _DryRunResultCard extends StatelessWidget {
  /// Khởi tạo thẻ hiển thị kết quả Dry-run kèm đánh dấu nếu bản nháp đã bị sửa sau khi chạy thử.
  const _DryRunResultCard({
    required this.dryRun,
    required this.staleByEdit,
    required this.displayTimezone,
  });

  final DryRunResultDto dryRun;
  final bool staleByEdit;
  final String displayTimezone;

  /// Dựng chi tiết kết quả mô phỏng kèm nhãn múi giờ hiển thị.
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final sourceLabel = switch (dryRun.source) {
      DryRunDraftSourceDto(:final revision) => 'DRAFT rev $revision',
      DryRunPublishedSourceDto(:final versionId) => 'PUBLISHED $versionId',
    };
    return Container(
      key: const ValueKey('rule-dryrun-simulation-banner'),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            staleByEdit
                ? 'SIMULATION (đã cũ do draft vừa chỉnh sửa)'
                : 'SIMULATION (không tạo lệnh/audit/outbox)',
            style: Theme.of(context).textTheme.labelLarge,
          ),
          const SizedBox(height: 4),
          Text(
            'Nguồn: $sourceLabel · Chế độ: ${dryRun.input.mode} · '
            'Samples: ${dryRun.input.sampleCount} · PointRefs: ${dryRun.input.pointRefs.length}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          Text(
            'InputHash: ${dryRun.input.inputHash}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 6),
          Text(
            'Trigger: ${dryRun.triggerTrace.type} → ${dryRun.triggerTrace.outcome.wireValue} (${dryRun.triggerTrace.reasonCode})',
            style: Theme.of(context).textTheme.bodyMedium,
          ),
          const SizedBox(height: 4),
          Text(
            'Conditions (${dryRun.conditionTrace.rootTruth.wireValue}):',
            style: Theme.of(context).textTheme.labelMedium,
          ),
          for (final node in dryRun.conditionTrace.nodes)
            Text(
              '  ${node.path} [${node.kind.wireValue}] = ${node.truth.wireValue} (${node.reasonCode})',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          if (dryRun.warnings.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text('Cảnh báo:', style: Theme.of(context).textTheme.labelMedium),
            for (final w in dryRun.warnings)
              Text(
                '  [${w.severity.wireValue}] ${w.code} (${w.messageKey})',
                style: Theme.of(context).textTheme.bodySmall,
              ),
          ],
          const SizedBox(height: 6),
          Text(
            'Action Timeline:',
            style: Theme.of(context).textTheme.labelMedium,
          ),
          for (final step in dryRun.actionTimeline)
            Text(
              'Bước ${step.index + 1} · ${step.type}: ${step.predictedOutcome.wireValue} (${step.reasonCode})'
              '${step.waitUntilUtc != null ? ' · waitUntil ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(step.waitUntilUtc!), displayTimezone).label}' : ''}',
            ),
        ],
      ),
    );
  }
}

/// Khung thẻ giao diện chuẩn cho từng nhóm thao tác trên màn hình kiểm thử & vòng đời Rule.
class _RuleCard extends StatelessWidget {
  /// Khởi tạo thẻ chứa tiêu đề và nội dung con.
  const _RuleCard({required this.title, required this.child});

  final String title;
  final Widget child;

  /// Dựng khung thẻ theo token giao diện Nexa.
  @override
  Widget build(BuildContext context) {
    final tokens = NexaAuthTokens.of(context);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: tokens.line),
        boxShadow: tokens.shadow,
      ),
      child: Material(
        type: MaterialType.transparency,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(title, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 10),
            child,
          ],
        ),
      ),
    );
  }
}

/// Khung thông báo trạng thái `BLOCKED_DEPENDENCY` cho các endpoint chưa mở trên backend.
class _RuleGateBox extends StatelessWidget {
  /// Khởi tạo hộp cảnh báo gate cho biết endpoint và lý do chưa sẵn sàng.
  const _RuleGateBox({super.key, required this.text});

  final String text;

  /// Dựng hộp thông báo gate không giả lập dữ liệu.
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: scheme.tertiaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: scheme.onTertiaryContainer),
      ),
    );
  }
}
