import 'package:flutter/material.dart';

import '../../../core/validation/uuid_validation.dart';
import '../../../ui/nexa_auth_theme.dart';
import '../../batch3/data/batch3_capability_gates.dart';
import '../../preferences/data/timezone_formatter.dart';
import '../../sync/data/ambiguous_intent_tracker.dart';
import 'rule_parity_controller.dart';

/// Màn hình kiểm thử mô phỏng (`029`), xác nhận `RunNow` (`030`), đối soát intent (`043`) và lịch sử thực thi `MB-08` (`FEAT-TN-044`).
class RuleExecutionHistoryScreen extends StatefulWidget {
  /// Khởi tạo màn hình lịch sử thực thi và mô phỏng Rule.
  /// Input
  /// Param: controller — bộ điều phối Dry-run, RunNow và lịch sử thực thi theo scope.
  /// Param: displayTimezone — múi giờ IANA hiển thị nhãn từ UTC gốc (`FEAT-TN-041`).
  /// Param: sampleRuleId — UUID rule khởi tạo mặc định (tùy chọn).
  /// Param: ambiguousIntents — danh sách descriptor lệnh/RunNow chưa rõ kết quả thuộc workspace hiện tại.
  /// Param: onReconcileIntent — callback đối soát chỉ đọc (`GET`) cho một descriptor cụ thể (không tự replay POST).
  /// Param: onDismissReconciledIntent — callback xóa descriptor sau khi đã về trạng thái terminal.
  /// Param: onOpenRuleEditor — callback mở màn hình soạn thảo `RuleDraft` 5 bước khi host hỗ trợ.
  const RuleExecutionHistoryScreen({
    super.key,
    required this.controller,
    required this.displayTimezone,
    this.sampleRuleId,
    this.ambiguousIntents = const [],
    this.onReconcileIntent,
    this.onDismissReconciledIntent,
    this.onOpenRuleEditor,
  });

  final RuleParityController controller;
  final String displayTimezone;
  final String? sampleRuleId;
  final List<AmbiguousIntentDescriptor> ambiguousIntents;
  final Future<void> Function(AmbiguousIntentDescriptor descriptor)?
  onReconcileIntent;
  final Future<void> Function(AmbiguousIntentDescriptor descriptor)?
  onDismissReconciledIntent;
  final VoidCallback? onOpenRuleEditor;

  @override
  State<RuleExecutionHistoryScreen> createState() =>
      _RuleExecutionHistoryScreenState();
}

class _RuleExecutionHistoryScreenState
    extends State<RuleExecutionHistoryScreen> {
  late final TextEditingController _ruleIdController = TextEditingController(
    text: widget.sampleRuleId ?? '',
  );
  final TextEditingController _versionIdController = TextEditingController();
  final TextEditingController _deviceIdController = TextEditingController();
  final TextEditingController _streamController = TextEditingController(
    text: 'temperature',
  );
  final TextEditingController _sampleValueController = TextEditingController(
    text: '32',
  );

  bool _useSyntheticSamples = false;
  int _draftEditGeneration = 1;
  String? _reconcilingKey;

  @override
  void didUpdateWidget(RuleExecutionHistoryScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.sampleRuleId != oldWidget.sampleRuleId &&
        widget.sampleRuleId != null &&
        _ruleIdController.text.trim().isEmpty) {
      _ruleIdController.text = widget.sampleRuleId!;
    }
  }

  @override
  void dispose() {
    _ruleIdController.dispose();
    _versionIdController.dispose();
    _deviceIdController.dispose();
    _streamController.dispose();
    _sampleValueController.dispose();
    super.dispose();
  }

  String? get _effectiveRuleId {
    final entered = _ruleIdController.text.trim();
    if (entered.isNotEmpty) return entered;
    return widget.sampleRuleId;
  }

  /// Dựng request body chuẩn `FEAT-TN-029` (`liveSnapshot` XOR `samples`) và chạy mô phỏng.
  Future<void> _submitDryRun() async {
    final ruleId = _effectiveRuleId;
    if (ruleId == null || !isUuid(ruleId)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Cần nhập UUID Rule hợp lệ để chạy thử mô phỏng.'),
        ),
      );
      return;
    }
    final versionId = _versionIdController.text.trim();
    final Map<String, Object?> body = {};
    if (versionId.isNotEmpty) {
      if (!isUuid(versionId)) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Version ID phải là UUID hợp lệ.')),
        );
        return;
      }
      body['versionId'] = versionId;
    }
    if (_useSyntheticSamples) {
      final devId = _deviceIdController.text.trim();
      final stream = _streamController.text.trim();
      final numValue = num.tryParse(_sampleValueController.text.trim());
      if (!isUuid(devId) || stream.isEmpty || numValue == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Mẫu giả lập cần Device UUID hợp lệ, tên stream và giá trị số.',
            ),
          ),
        );
        return;
      }
      body['samples'] = [
        {
          'deviceId': devId,
          'stream': stream,
          'value': numValue,
          'receivedAt': DateTime.now().toUtc().toIso8601String(),
        },
      ];
    } else {
      body['liveSnapshot'] = true;
    }

    _draftEditGeneration++;
    await widget.controller.executeDryRun(
      ruleId: ruleId,
      body: body,
      draftEditGeneration: _draftEditGeneration,
    );
  }

  /// Mở hộp thoại xác nhận rõ ràng `versionId` trước khi gọi `POST /rules/{id}/run` (`AT-WF-044`, `RC-WIZARD-003`).
  Future<void> _confirmAndRunNow() async {
    final ruleId = _effectiveRuleId;
    final versionId = _versionIdController.text.trim();
    if (ruleId == null || !isUuid(ruleId) || !isUuid(versionId)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Cần nhập đủ Rule UUID và Active Version UUID hợp lệ để xác nhận RunNow.',
          ),
        ),
      );
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Xác nhận thực thi tức thì (RunNow)'),
        content: Text(
          'Hành động này sẽ gửi yêu cầu thực thi THẬT lên thiết bị theo Active RuleVersion:\n'
          '$versionId\n\n'
          'Khác với Dry-run SIMULATION, hệ thống vẫn kiểm tra điều kiện IF, cooldown và giới hạn tại máy chủ.',
        ),
        actions: [
          TextButton(
            key: const ValueKey('rule-runnow-dialog-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Hủy'),
          ),
          FilledButton(
            key: const ValueKey('rule-runnow-dialog-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Xác nhận RunNow'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await widget.controller.confirmAndRunNow(
        ruleId: ruleId,
        confirmedVersionId: versionId,
      );
    }
  }

  /// Gọi callback đối soát chỉ đọc cho descriptor đang mất phản hồi (`FEAT-TN-043` / `044`).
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

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final dryRunGate = controller.capabilities.describe(
          Batch3CapabilityId.ruleDryRun,
        );
        final lifecycleGate = controller.capabilities.describe(
          Batch3CapabilityId.ruleLifecycle,
        );
        final historyGate = controller.capabilities.describe(
          Batch3CapabilityId.ruleExecutions,
        );
        final activeRuleId = _effectiveRuleId;

        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _RuleCard(
              title: 'RuleDraft & Dry-run / RunNow Parity (FEAT-TN-044)',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Trình soạn 5 bước RuleDraftDTO schemaVersion=1 giữ nguyên AST/actions/policy; Dry-run SIMULATION tách biệt hoàn toàn với RunNow thật.',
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
                  if (!lifecycleGate.isReady)
                    _RuleGateBox(
                      key: const ValueKey('rule-lifecycle-blocked'),
                      text:
                          'BLOCKED_DEPENDENCY (${lifecycleGate.endpoint}): ${lifecycleGate.reason}',
                    ),
                  TextField(
                    key: const ValueKey('rule-parity-rule-id-input'),
                    controller: _ruleIdController,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      labelText: 'Rule UUID',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    key: const ValueKey('rule-parity-version-id-input'),
                    controller: _versionIdController,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      labelText: 'RuleVersion UUID (dùng cho RunNow hoặc Test version cố định)',
                      border: OutlineInputBorder(),
                    ),
                  ),
                  SwitchListTile(
                    key: const ValueKey('rule-dryrun-mode-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Dùng mẫu dữ liệu giả lập (SAMPLES)'),
                    subtitle: const Text(
                      'Tắt để dùng LIVE_SNAPSHOT chỉ đọc tại thời điểm chạy thử.',
                    ),
                    value: _useSyntheticSamples,
                    onChanged: dryRunGate.isReady
                        ? (val) => setState(() => _useSyntheticSamples = val)
                        : null,
                  ),
                  if (_useSyntheticSamples) ...[
                    TextField(
                      key: const ValueKey('rule-dryrun-device-input'),
                      controller: _deviceIdController,
                      decoration: const InputDecoration(
                        labelText: 'Device UUID nguồn mẫu',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: const ValueKey('rule-dryrun-stream-input'),
                            controller: _streamController,
                            decoration: const InputDecoration(
                              labelText: 'Stream',
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            key: const ValueKey('rule-dryrun-value-input'),
                            controller: _sampleValueController,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(
                              labelText: 'Giá trị số',
                              border: OutlineInputBorder(),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                  ],
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.tonal(
                        key: const ValueKey('rule-dryrun-submit-btn'),
                        onPressed:
                            (controller.dryRunBusy || !dryRunGate.isReady)
                            ? null
                            : _submitDryRun,
                        child: const Text('Chạy thử Dry-run (SIMULATION)'),
                      ),
                      FilledButton(
                        key: const ValueKey('rule-runnow-submit-btn'),
                        onPressed:
                            (controller.runNowBusy || !lifecycleGate.isReady)
                            ? null
                            : _confirmAndRunNow,
                        child: const Text('Thực thi tức thì (RunNow)'),
                      ),
                    ],
                  ),
                  if (controller.dryRunMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      controller.dryRunMessage!,
                      key: const ValueKey('rule-dryrun-status'),
                    ),
                  ],
                  if (controller.lastDryRun != null) ...[
                    const SizedBox(height: 8),
                    Container(
                      key: const ValueKey('rule-dryrun-result-card'),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.secondaryContainer,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            controller.isDryRunStaleByEdit
                                ? 'SIMULATION (đã cũ do draft vừa chỉnh sửa)'
                                : 'SIMULATION (không tác động thiết bị)',
                            style: Theme.of(context).textTheme.labelLarge,
                          ),
                          for (final step
                              in controller.lastDryRun!.actionTimeline)
                            Text(
                              'Bước ${step.stepIndex + 1} · ${step.actionType}: ${step.outcome.wireValue}',
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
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
                  if (activeRuleId != null && activeRuleId.isNotEmpty)
                    OutlinedButton(
                      key: const ValueKey('rule-history-load-btn'),
                      onPressed:
                          (controller.executionsLoading || !historyGate.isReady)
                          ? null
                          : () => controller.loadExecutions(activeRuleId),
                      child: const Text('Tải lịch sử thực thi'),
                    ),
                  if (controller.executionsMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      controller.executionsMessage!,
                      key: const ValueKey('rule-history-status'),
                    ),
                  ],
                  for (final exec in controller.executions)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        '${exec.status.wireValue} · Version ${exec.ruleVersionId}',
                      ),
                      subtitle: Text(
                        'Trigger: ${exec.triggerType} · Tạo: ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(exec.createdAtUtc), widget.displayTimezone).label}\n'
                        'Deadline: ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(exec.deadlineUtc), widget.displayTimezone).label}'
                        '${exec.reason != null ? '\nLý do: ${exec.reason}' : ''}'
                        '${exec.actionTimeline.any((s) => s.isCancelledByManualOverride) ? '\nCó bước bị hủy do điều khiển thủ công (CANCELLED_MANUAL_OVERRIDE)' : ''}',
                      ),
                    ),
                  if (controller.hasMoreExecutions &&
                      activeRuleId != null &&
                      activeRuleId.isNotEmpty)
                    TextButton(
                      key: const ValueKey('rule-history-more-btn'),
                      onPressed: controller.executionsLoading
                          ? null
                          : () => controller.loadExecutions(
                              activeRuleId,
                              loadMore: true,
                            ),
                      child: const Text('Tải thêm lịch sử thực thi'),
                    ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _RuleCard extends StatelessWidget {
  const _RuleCard({required this.title, required this.child});

  final String title;
  final Widget child;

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

class _RuleGateBox extends StatelessWidget {
  const _RuleGateBox({super.key, required this.text});

  final String text;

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
