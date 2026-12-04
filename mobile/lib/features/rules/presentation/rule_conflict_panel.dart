import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../../ui/nexa_status_badge.dart';
import '../data/rule_draft_models.dart';
import 'rule_draft_state.dart';
import 'rule_ui_helpers.dart';

/// Bảng đối chiếu xung đột revision 412 `VERSION_CONFLICT` (`FEAT-TN-022` §8.4).
class RuleConflictPanel extends StatefulWidget {
  /// Khởi tạo bảng so sánh tường minh giữa bản nháp cục bộ (`working`) và bản authoritative từ server.
  /// Input
  /// Param: conflict — trạng thái xung đột gồm `currentRevisionFrom412` và `serverSnapshot`.
  /// Param: working — bản nháp người dùng đang giữ trong RAM.
  /// Param: baseRevision — revision nền trước khi xảy ra xung đột.
  /// Param: onRetryFetchServer — tải lại `GET /rules/{id}/draft` nếu lần fetch sau 412 lỗi.
  /// Param: onSelectFieldFromServer — chọn lấy riêng một top-level field từ bản server.
  /// Param: onReapplyOntoServer — chuyển nền `base` sang `serverSnapshot`, giữ nguyên `working`.
  /// Param: onDiscardWorking — bỏ toàn bộ nháp cục bộ sau xác nhận hai bước.
  /// Param: onCancelComparison — đóng bảng đối chiếu nhưng giữ nguyên `working` và `base`.
  const RuleConflictPanel({
    super.key,
    required this.conflict,
    required this.working,
    required this.baseRevision,
    required this.onRetryFetchServer,
    required this.onSelectFieldFromServer,
    required this.onReapplyOntoServer,
    required this.onDiscardWorking,
    required this.onCancelComparison,
  });

  final RuleConflictState conflict;
  final RuleDraftContent working;
  final int? baseRevision;
  final VoidCallback onRetryFetchServer;
  final ValueChanged<RuleDiffField> onSelectFieldFromServer;
  final VoidCallback onReapplyOntoServer;
  final VoidCallback onDiscardWorking;
  final VoidCallback onCancelComparison;

  /// Tạo state nội bộ chỉ quản lý xác nhận 2 bước khi bỏ nháp cục bộ.
  @override
  State<RuleConflictPanel> createState() => _RuleConflictPanelState();
}

class _RuleConflictPanelState extends State<RuleConflictPanel> {
  bool _confirmDiscard = false;

  /// Dựng bảng đối chiếu 412 kèm hành động cherry-pick, reapply và xác nhận discard.
  @override
  Widget build(BuildContext context) {
    final conflict = widget.conflict;
    final serverSnapshot = conflict.serverSnapshot;
    final diffReport = serverSnapshot == null
        ? null
        : computeRuleConflictDiff(widget.working, serverSnapshot.content);
    final tokens = NexaAuthTokens.of(context);
    final scheme = Theme.of(context).colorScheme;

    return Semantics(
      container: true,
      liveRegion: true,
      child: Container(
        key: const ValueKey('rule-conflict-panel'),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: scheme.tertiaryContainer.withValues(alpha: .42),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: scheme.tertiary.withValues(alpha: .55)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  'Xung đột chỉnh sửa đồng thời (412 VERSION_CONFLICT)',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                OutlinedButton(
                  key: const ValueKey('conflict-cancel'),
                  onPressed: widget.onCancelComparison,
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 44),
                  ),
                  child: const Text('Đóng so sánh (giữ nháp)'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              'Bản nháp của bạn dựa trên revision ${widget.baseRevision ?? "?"}'
              '${conflict.currentRevisionFrom412 != null ? " · Server báo lỗi tại revision ${conflict.currentRevisionFrom412}" : ""}'
              '${serverSnapshot != null ? " · Bản mới nhất vừa tải: revision ${serverSnapshot.revision}" : ""}. '
              'Toàn bộ dữ liệu nháp chưa lưu của bạn vẫn được giữ nguyên.',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            if (conflict.loadingServer) ...[
              const SizedBox(height: 12),
              const Row(
                children: [
                  SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Đang tải bản Rule mới nhất từ server để đối chiếu…',
                    ),
                  ),
                ],
              ),
            ],
            if (conflict.fetchError != null) ...[
              const SizedBox(height: 12),
              NexaInlineBanner(
                title: 'Chưa tải được bản server mới nhất',
                description: conflict.fetchError!,
                tone: NexaStatusTone.danger,
                icon: Icons.error_outline_rounded,
                actionLabel: 'Thử tải lại bản Server',
                onAction: widget.onRetryFetchServer,
              ),
            ],
            if (serverSnapshot != null && diffReport != null) ...[
              const SizedBox(height: 14),
              _ConflictDiffCard(
                tokens: tokens,
                title: 'Tên Rule',
                changed: diffReport.nameChanged,
                localSummary: widget.working.name,
                serverSummary: serverSnapshot.content.name,
                fieldKey: 'name',
                onUseServer: () =>
                    widget.onSelectFieldFromServer(RuleDiffField.name),
              ),
              const SizedBox(height: 10),
              _ConflictDiffCard(
                tokens: tokens,
                title: 'Trigger',
                changed: diffReport.triggerChanged,
                localSummary: formatRuleTriggerSummary(widget.working.trigger),
                serverSummary: formatRuleTriggerSummary(
                  serverSnapshot.content.trigger,
                ),
                fieldKey: 'trigger',
                onUseServer: () =>
                    widget.onSelectFieldFromServer(RuleDiffField.trigger),
              ),
              const SizedBox(height: 10),
              _ConflictDiffCard(
                tokens: tokens,
                title: 'Điều kiện (Conditions)',
                changed: diffReport.conditionsChanged,
                localSummary: formatRuleConditionsSummary(
                  widget.working.conditions,
                ),
                serverSummary: formatRuleConditionsSummary(
                  serverSnapshot.content.conditions,
                ),
                fieldKey: 'conditions',
                onUseServer: () =>
                    widget.onSelectFieldFromServer(RuleDiffField.conditions),
              ),
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: scheme.surface,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: tokens.line),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          'Hành động (Actions theo UUID & thứ tự)',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        NexaStatusBadge(
                          label: diffReport.actionsChanged
                              ? 'Khác nhau'
                              : 'Giống nhau',
                          tone: diffReport.actionsChanged
                              ? NexaStatusTone.warning
                              : NexaStatusTone.success,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    for (final entry in diffReport.actionEntries) ...[
                      Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            NexaStatusBadge(
                              label: getActionDiffBadge(entry.status).label,
                              tone: getActionDiffBadge(entry.status).tone,
                            ),
                            Text(
                              entry.id.substring(0, 8),
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            if (entry.localAction != null)
                              Text(
                                'Nháp #${(entry.localIndex ?? 0) + 1}: ${formatRuleActionSummary(entry.localAction!)}',
                              ),
                            if (entry.serverAction != null)
                              Text(
                                'Server #${(entry.serverIndex ?? 0) + 1}: ${formatRuleActionSummary(entry.serverAction!)}',
                              ),
                          ],
                        ),
                      ),
                    ],
                    if (diffReport.actionsChanged)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: OutlinedButton(
                          key: const ValueKey('conflict-use-server-actions'),
                          onPressed: () => widget.onSelectFieldFromServer(
                            RuleDiffField.actions,
                          ),
                          style: OutlinedButton.styleFrom(
                            minimumSize: const Size(48, 44),
                          ),
                          child: const Text('Lấy Actions từ Server'),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              _ConflictDiffCard(
                tokens: tokens,
                title: 'Policy',
                changed: diffReport.policyChanged,
                localSummary:
                    '${widget.working.policy.priority.wireValue} · cooldown ${widget.working.policy.cooldownSeconds}s · ${widget.working.policy.onFailure.wireValue}',
                serverSummary:
                    '${serverSnapshot.content.policy.priority.wireValue} · cooldown ${serverSnapshot.content.policy.cooldownSeconds}s · ${serverSnapshot.content.policy.onFailure.wireValue}',
                fieldKey: 'policy',
                onUseServer: () =>
                    widget.onSelectFieldFromServer(RuleDiffField.policy),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton(
                    key: const ValueKey('conflict-reapply'),
                    onPressed: widget.onReapplyOntoServer,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(48, 48),
                    ),
                    child: Text(
                      'Áp dụng bản nháp lên revision ${serverSnapshot.revision}',
                    ),
                  ),
                  if (!_confirmDiscard)
                    OutlinedButton(
                      key: const ValueKey('conflict-discard-ask'),
                      onPressed: () => setState(() => _confirmDiscard = true),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(48, 48),
                      ),
                      child: const Text('Bỏ nháp cục bộ & nạp bản Server'),
                    )
                  else ...[
                    FilledButton(
                      key: const ValueKey('conflict-discard-confirm'),
                      onPressed: () {
                        setState(() => _confirmDiscard = false);
                        widget.onDiscardWorking();
                      },
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(48, 48),
                        backgroundColor: scheme.error,
                        foregroundColor: scheme.onError,
                      ),
                      child: const Text('Xác nhận bỏ toàn bộ thay đổi'),
                    ),
                    OutlinedButton(
                      key: const ValueKey('conflict-discard-cancel'),
                      onPressed: () => setState(() => _confirmDiscard = false),
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(48, 48),
                      ),
                      child: const Text('Giữ lại để đối chiếu'),
                    ),
                  ],
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Thẻ hiển thị diff của một top-level field trong bảng đối chiếu 412.
class _ConflictDiffCard extends StatelessWidget {
  const _ConflictDiffCard({
    required this.tokens,
    required this.title,
    required this.changed,
    required this.localSummary,
    required this.serverSummary,
    required this.fieldKey,
    required this.onUseServer,
  });

  final NexaAuthTokens tokens;
  final String title;
  final bool changed;
  final String localSummary;
  final String serverSummary;
  final String fieldKey;
  final VoidCallback onUseServer;

  /// Dựng một khối so sánh `Nháp` và `Server` kèm nút `Lấy từ Server` khi khác nhau.
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: tokens.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleSmall),
              NexaStatusBadge(
                label: changed ? 'Khác nhau' : 'Giống nhau',
                tone: changed ? NexaStatusTone.warning : NexaStatusTone.success,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text('Nháp của bạn: $localSummary'),
          const SizedBox(height: 2),
          Text('Server: $serverSummary'),
          if (changed) ...[
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton(
                key: ValueKey('conflict-use-server-$fieldKey'),
                onPressed: onUseServer,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 44),
                ),
                child: Text('Lấy $title từ Server'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
