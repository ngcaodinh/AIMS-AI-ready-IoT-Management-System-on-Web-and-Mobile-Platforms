import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../batch3/data/batch3_capability_gates.dart';
import '../../preferences/data/timezone_formatter.dart';
import 'audit_log_controller.dart';

/// Khối hiển thị nhật ký kiểm toán đã ẩn dữ liệu nhạy cảm dành riêng cho Admin workspace (`FEAT-TN-040`).
class AdminAuditSection extends StatefulWidget {
  /// Khởi tạo thẻ Audit & Correlation có bộ lọc `correlationId` và `resourceType`.
  const AdminAuditSection({
    super.key,
    required this.controller,
    required this.displayTimezone,
  });

  final AuditLogController controller;
  final String displayTimezone;

  /// Tạo state quản lý bộ lọc `correlationId` và `resourceType` cục bộ.
  @override
  State<AdminAuditSection> createState() => _AdminAuditSectionState();
}

class _AdminAuditSectionState extends State<AdminAuditSection> {
  final TextEditingController _correlationController = TextEditingController();
  String _resourceType = '';

  /// Giải phóng controller nhập `correlationId` khi widget bị gỡ khỏi cây.
  @override
  void dispose() {
    _correlationController.dispose();
    super.dispose();
  }

  /// Dựng giao diện nhật ký kiểm toán Admin hoặc thông báo bị chặn theo vai trò/gate.
  @override
  Widget build(BuildContext context) {
    final tokens = NexaAuthTokens.of(context);
    final colors = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final ctrl = widget.controller;
        final gate = ctrl.capabilities.describe(
          Batch3CapabilityId.adminAuditLogs,
        );
        return Container(
          key: const ValueKey('admin-audit-section'),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: colors.surface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: tokens.line),
            boxShadow: tokens.shadow,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Nhật ký kiểm toán & Tương quan (FEAT-TN-040)',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 4),
              Text(
                'Chỉ hiển thị cho Admin trong workspace hiện tại (chỉ đọc, đã ẩn giá trị/secret).',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 10),
              if (!ctrl.isWorkspaceAdmin)
                Text(
                  'Vai trò hiện tại không có quyền truy cập GET /api/v1/audit-logs.',
                  key: const ValueKey('admin-audit-role-denied'),
                  style: Theme.of(context).textTheme.bodySmall,
                )
              else ...[
                if (!gate.isReady)
                  Container(
                    key: const ValueKey('admin-audit-blocked'),
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: colors.tertiaryContainer,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      'BLOCKED_DEPENDENCY (${gate.endpoint}): ${gate.reason}',
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: colors.onTertiaryContainer),
                    ),
                  ),
                if (ctrl.coverageHeader != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      'Coverage: ${ctrl.coverageHeader}',
                      key: const ValueKey('admin-audit-coverage'),
                      style: Theme.of(context).textTheme.labelMedium,
                    ),
                  ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final option in const [
                      '',
                      'RULE',
                      'MEMBERSHIP',
                      'NOTIFICATION',
                    ])
                      ChoiceChip(
                        label: Text(option.isEmpty ? 'Tất cả' : option),
                        selected: _resourceType == option,
                        onSelected: ctrl.loading
                            ? null
                            : (_) => setState(() => _resourceType = option),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  key: const ValueKey('admin-audit-correlation-input'),
                  controller: _correlationController,
                  decoration: const InputDecoration(
                    labelText: 'Lọc theo correlationId (UUID tùy chọn)',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton(
                      key: const ValueKey('admin-audit-load-btn'),
                      onPressed: (!gate.isReady || ctrl.loading)
                          ? null
                          : () => ctrl.loadAuditLogs(
                              correlationId: _correlationController.text,
                              resourceType: _resourceType,
                            ),
                      child: const Text('Tải audit logs'),
                    ),
                    if (ctrl.hasMore)
                      OutlinedButton(
                        key: const ValueKey('admin-audit-more-btn'),
                        onPressed: (!gate.isReady || ctrl.loading)
                            ? null
                            : () => ctrl.loadAuditLogs(loadMore: true),
                        child: const Text('Tải thêm'),
                      ),
                  ],
                ),
                if (ctrl.statusMessage != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    ctrl.statusMessage!,
                    key: const ValueKey('admin-audit-status'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
                for (final event in ctrl.items)
                  ListTile(
                    key: ValueKey('audit-item-${event.id}'),
                    contentPadding: EdgeInsets.zero,
                    title: Text('${event.action} · ${event.resourceType}'),
                    subtitle: Text(
                      'ID: ${event.resourceId} · Rev: ${event.revisionBefore ?? '-'} → ${event.revisionAfter ?? '-'}\n'
                      'Correlation: ${event.correlationId}\n'
                      'Trường đổi: ${event.changes.isEmpty ? 'no-op' : event.changes.map((c) => c.field).join(', ')}\n'
                      '${event.entryPoint} · ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(event.occurredAtUtc), widget.displayTimezone).label}',
                    ),
                  ),
              ],
            ],
          ),
        );
      },
    );
  }
}
