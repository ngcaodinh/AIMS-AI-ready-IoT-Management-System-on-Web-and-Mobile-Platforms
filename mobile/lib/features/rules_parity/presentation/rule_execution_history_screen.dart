import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../batch3/data/batch3_capability_gates.dart';
import '../../preferences/data/timezone_formatter.dart';
import 'rule_parity_controller.dart';

/// Màn hình kiểm thử mô phỏng (`029`), xác nhận `RunNow` (`030`) và lịch sử thực thi `MB-08` (`FEAT-TN-044`).
/// Tách khỏi editor `dcb36b72` và hiển thị cổng `BLOCKED_DEPENDENCY` rõ ràng khi backend chưa mount route.
class RuleExecutionHistoryScreen extends StatelessWidget {
  /// Khởi tạo màn hình lịch sử thực thi và mô phỏng Rule.
  const RuleExecutionHistoryScreen({
    super.key,
    required this.controller,
    required this.displayTimezone,
    this.sampleRuleId,
  });

  final RuleParityController controller;
  final String displayTimezone;
  final String? sampleRuleId;

  @override
  Widget build(BuildContext context) {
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

        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _RuleCard(
              title: 'RuleDraft & Dry-run / RunNow Parity (FEAT-TN-044)',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Trình soạn 5 bước RuleDraftDTO schemaVersion=1 đã pin theo delta dcb36b72 / 483 @ 8e504ca8 (chỉ replay khi tích hợp).',
                  ),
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
                  if (controller.lastDryRun != null) ...[
                    Container(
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
                  if (controller.runNowMessage != null)
                    Text(
                      controller.runNowMessage!,
                      key: const ValueKey('rule-runnow-status'),
                    ),
                ],
              ),
            ),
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
                  if (sampleRuleId != null)
                    OutlinedButton(
                      key: const ValueKey('rule-history-load-btn'),
                      onPressed:
                          (controller.executionsLoading || !historyGate.isReady)
                          ? null
                          : () => controller.loadExecutions(sampleRuleId!),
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
                        'Trigger: ${exec.triggerType} · Tạo: ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(exec.createdAtUtc), displayTimezone).label}\n'
                        'Deadline: ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(exec.deadlineUtc), displayTimezone).label}'
                        '${exec.actionTimeline.any((s) => s.isCancelledByManualOverride) ? '\nCó bước bị hủy do điều khiển thủ công (CANCELLED_MANUAL_OVERRIDE)' : ''}',
                      ),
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
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 10),
          child,
        ],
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
