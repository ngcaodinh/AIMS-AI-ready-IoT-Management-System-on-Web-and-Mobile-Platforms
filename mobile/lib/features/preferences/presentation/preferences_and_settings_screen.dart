import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../audit/presentation/admin_audit_section.dart';
import '../../audit/presentation/audit_log_controller.dart';
import '../../batch3/data/batch3_capability_gates.dart';
import '../data/timezone_formatter.dart';
import 'preferences_controller.dart';

/// Màn hình tùy chọn múi giờ cá nhân (`MB-10`, `FEAT-TN-041`) và cấu hình workspace Admin (`FEAT-TN-065`).
class PreferencesAndSettingsScreen extends StatefulWidget {
  /// Khởi tạo màn hình thuần presentation gắn với `PreferencesController`.
  /// Input
  /// Param: controller — bộ điều phối múi giờ cá nhân và cấu hình workspace.
  /// Param: workspaceName — tên hiển thị của workspace đang chọn (null nếu mở ở mức global).
  /// Param: onBack — callback quay lại màn trước đó.
  /// Param: sampleObservedAtUtc — mốc UTC minh họa nhãn trước/sau khi đổi múi giờ (không mutate instant).
  /// Param: sampleScheduleDueAtUtc — mốc lịch rule cố định để đối chiếu bất biến theo `AT-WF-041-01`.
  /// Param: sampleScheduleTimezone — múi giờ riêng đã pin trên `RuleVersion`.
  const PreferencesAndSettingsScreen({
    super.key,
    required this.controller,
    this.workspaceName,
    this.onBack,
    this.auditController,
    this.sampleObservedAtUtc = '2026-09-22T03:00:00Z',
    this.sampleScheduleDueAtUtc = '2026-09-22T03:00:00Z',
    this.sampleScheduleTimezone = 'Asia/Ho_Chi_Minh',
  });

  final PreferencesController controller;
  final String? workspaceName;
  final VoidCallback? onBack;
  final AuditLogController? auditController;
  final String sampleObservedAtUtc;
  final String sampleScheduleDueAtUtc;
  final String sampleScheduleTimezone;

  @override
  State<PreferencesAndSettingsScreen> createState() =>
      _PreferencesAndSettingsScreenState();
}

class _PreferencesAndSettingsScreenState
    extends State<PreferencesAndSettingsScreen> {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _descController = TextEditingController();
  String? _syncedDetailKey;

  @override
  void dispose() {
    _nameController.dispose();
    _descController.dispose();
    super.dispose();
  }

  /// Đồng bộ giá trị text field Admin workspace chỉ khi detail mới từ server tải về.
  void _syncWorkspaceTextFields(PreferencesController ctrl) {
    final detail = ctrl.workspaceDetail;
    if (detail == null) return;
    final key = '${detail.id}:${detail.revision}';
    if (_syncedDetailKey == key) return;
    _syncedDetailKey = key;
    _nameController.text = ctrl.workingWorkspaceName;
    _descController.text = ctrl.workingWorkspaceDescription;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final ctrl = widget.controller;
        _syncWorkspaceTextFields(ctrl);

        final patchGate = ctrl.capabilities.describe(
          Batch3CapabilityId.patchProfilePreferences,
        );
        final wsPatchGate = ctrl.capabilities.describe(
          Batch3CapabilityId.workspaceSettingsPatch,
        );
        final observedUtc = DateTime.parse(widget.sampleObservedAtUtc).toUtc();
        final dueUtc = DateTime.parse(widget.sampleScheduleDueAtUtc).toUtc();
        final previewLabel = TimezoneDisplayFormatter.formatUtcInstant(
          observedUtc,
          ctrl.workingDisplayTimezone,
        );
        final pinnedRuleLabel = TimezoneDisplayFormatter.formatUtcInstant(
          dueUtc,
          widget.sampleScheduleTimezone,
        );

        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (widget.onBack != null)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const ValueKey('pref-back-btn'),
                  onPressed: widget.onBack,
                  icon: const Icon(Icons.arrow_back),
                  label: const Text('Quay lại'),
                ),
              ),
            _SectionCard(
              title: 'Múi giờ hiển thị cá nhân (FEAT-TN-041)',
              subtitle: 'Áp dụng toàn tài khoản (global); chỉ đổi nhãn hiển thị từ UTC gốc, không sửa lịch Rule đã publish.',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!patchGate.isReady)
                    _BlockedBanner(
                      key: const ValueKey('pref-profile-blocked-banner'),
                      title: 'BLOCKED_DEPENDENCY · ${patchGate.endpoint}',
                      reason: patchGate.reason,
                    ),
                  Text(
                    'Đang áp dụng trên máy chủ: ${ctrl.activeDisplayTimezone} (revision ${ctrl.basePreferencesRevision})',
                    key: const ValueKey('pref-active-summary'),
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    key: const ValueKey('pref-timezone-dropdown'),
                    initialValue:
                        TimezoneDisplayFormatter.supportedDisplayTimezones
                            .contains(ctrl.workingDisplayTimezone)
                        ? ctrl.workingDisplayTimezone
                        : 'UTC',
                    decoration: const InputDecoration(
                      labelText: 'Múi giờ IANA hiển thị',
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      for (final tz
                          in TimezoneDisplayFormatter.supportedDisplayTimezones)
                        DropdownMenuItem(value: tz, child: Text(tz)),
                    ],
                    onChanged: (value) {
                      if (value != null) {
                        ctrl.setWorkingDisplayTimezone(value);
                      }
                    },
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHighest.withValues(
                        alpha: .45,
                      ),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Xem trước nhãn lịch sử (UTC gốc không đổi: ${previewLabel.rawUtcIso})',
                          style: Theme.of(context).textTheme.labelMedium,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          previewLabel.label,
                          key: const ValueKey('pref-preview-label'),
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'Lịch Rule đã publish giữ múi giờ riêng (${widget.sampleScheduleTimezone}): ${pinnedRuleLabel.label}',
                          key: const ValueKey('pref-pinned-rule-label'),
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  if (ctrl.profileMessage != null) ...[
                    const SizedBox(height: 12),
                    _StatusMessageBox(
                      key: const ValueKey('pref-profile-status'),
                      message: ctrl.profileMessage!,
                      isError:
                          ctrl.profilePhase == PreferenceMutationPhase.error ||
                          ctrl.profilePhase ==
                              PreferenceMutationPhase.conflict412,
                    ),
                  ],
                  if (ctrl.profilePhase ==
                      PreferenceMutationPhase.conflict412) ...[
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton(
                          key: const ValueKey('pref-adopt-server-btn'),
                          onPressed: ctrl.adoptServerTimezoneChoice,
                          child: const Text('Dùng bản máy chủ'),
                        ),
                        FilledButton.tonal(
                          key: const ValueKey('pref-reapply-draft-btn'),
                          onPressed: ctrl.prepareReapplyWorkingTimezone,
                          child: const Text('Giữ lựa chọn & cập nhật rev'),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 12),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton(
                        key: const ValueKey('pref-refresh-me-btn'),
                        onPressed:
                            ctrl.profilePhase == PreferenceMutationPhase.loading
                            ? null
                            : ctrl.refreshProfilePreferences,
                        child: const Text('Tải lại từ /me'),
                      ),
                      FilledButton(
                        key: const ValueKey('pref-save-timezone-btn'),
                        onPressed:
                            (ctrl.profilePhase ==
                                    PreferenceMutationPhase.saving ||
                                !patchGate.isReady)
                            ? null
                            : ctrl.saveProfileTimezone,
                        child: const Text('Lưu múi giờ'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (ctrl.workspaceId != null) ...[
              const SizedBox(height: 16),
              _SectionCard(
                title:
                    'Cấu hình Workspace (${widget.workspaceName ?? ctrl.workspaceId})',
                subtitle: ctrl.isWorkspaceAdmin
                    ? 'Chỉ Admin workspace có quyền sửa tên, mô tả và múi giờ mặc định cho rule mới (FEAT-TN-065).'
                    : 'Chế độ chỉ đọc: chỉ Quản trị viên (ADMIN) mới có quyền cập nhật cấu hình workspace.',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!wsPatchGate.isReady)
                      _BlockedBanner(
                        key: const ValueKey('ws-settings-blocked-banner'),
                        title: 'BLOCKED_DEPENDENCY · ${wsPatchGate.endpoint}',
                        reason: wsPatchGate.reason,
                      ),
                    if (ctrl.workspaceDetail != null) ...[
                      Text(
                        'Revision workspace: ${ctrl.workspaceDetail!.revision} · Trạng thái: ${ctrl.workspaceDetail!.status}',
                        key: const ValueKey('ws-settings-revision'),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        key: const ValueKey('ws-settings-name-field'),
                        controller: _nameController,
                        enabled: ctrl.isWorkspaceAdmin && wsPatchGate.isReady,
                        decoration: const InputDecoration(
                          labelText: 'Tên workspace (1–100 ký tự)',
                          border: OutlineInputBorder(),
                        ),
                        onChanged: (v) =>
                            ctrl.updateWorkspaceSettingsDraft(name: v),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        key: const ValueKey('ws-settings-desc-field'),
                        controller: _descController,
                        enabled: ctrl.isWorkspaceAdmin && wsPatchGate.isReady,
                        maxLines: 2,
                        decoration: const InputDecoration(
                          labelText: 'Mô tả (tối đa 500 ký tự)',
                          border: OutlineInputBorder(),
                        ),
                        onChanged: (v) =>
                            ctrl.updateWorkspaceSettingsDraft(description: v),
                      ),
                      const SizedBox(height: 12),
                      DropdownButtonFormField<String>(
                        key: const ValueKey('ws-settings-timezone-dropdown'),
                        initialValue:
                            TimezoneDisplayFormatter.supportedDisplayTimezones
                                .contains(ctrl.workingWorkspaceTimezone)
                            ? ctrl.workingWorkspaceTimezone
                            : 'UTC',
                        decoration: const InputDecoration(
                          labelText: 'Múi giờ mặc định cho rule mới',
                          border: OutlineInputBorder(),
                        ),
                        items: [
                          for (final tz
                              in TimezoneDisplayFormatter
                                  .supportedDisplayTimezones)
                            DropdownMenuItem(value: tz, child: Text(tz)),
                        ],
                        onChanged:
                            (ctrl.isWorkspaceAdmin && wsPatchGate.isReady)
                            ? (v) {
                                if (v != null) {
                                  ctrl.updateWorkspaceSettingsDraft(
                                    defaultTimezone: v,
                                  );
                                }
                              }
                            : null,
                      ),
                    ],
                    if (ctrl.workspaceSettingsMessage != null) ...[
                      const SizedBox(height: 12),
                      _StatusMessageBox(
                        key: const ValueKey('ws-settings-status'),
                        message: ctrl.workspaceSettingsMessage!,
                        isError:
                            ctrl.workspaceSettingsPhase ==
                                PreferenceMutationPhase.error ||
                            ctrl.workspaceSettingsPhase ==
                                PreferenceMutationPhase.conflict412,
                      ),
                    ],
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton(
                          key: const ValueKey('ws-settings-load-btn'),
                          onPressed:
                              ctrl.workspaceSettingsPhase ==
                                  PreferenceMutationPhase.loading
                              ? null
                              : ctrl.loadWorkspaceSettings,
                          child: const Text('Tải chi tiết workspace'),
                        ),
                        if (ctrl.isWorkspaceAdmin)
                          FilledButton(
                            key: const ValueKey('ws-settings-save-btn'),
                            onPressed:
                                (ctrl.workspaceDetail == null ||
                                    !wsPatchGate.isReady ||
                                    ctrl.workspaceSettingsPhase ==
                                        PreferenceMutationPhase.saving)
                                ? null
                                : ctrl.saveWorkspaceSettings,
                            child: const Text('Lưu cấu hình workspace'),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              if (widget.auditController != null && ctrl.isWorkspaceAdmin) ...[
                const SizedBox(height: 16),
                AdminAuditSection(
                  controller: widget.auditController!,
                  displayTimezone: ctrl.activeDisplayTimezone,
                ),
              ],
            ],
          ],
        );
      },
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({
    required this.title,
    required this.subtitle,
    required this.child,
  });

  final String title;
  final String subtitle;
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
          const SizedBox(height: 4),
          Text(subtitle, style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 14),
          child,
        ],
      ),
    );
  }
}

class _BlockedBanner extends StatelessWidget {
  const _BlockedBanner({super.key, required this.title, required this.reason});

  final String title;
  final String reason;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: scheme.tertiaryContainer,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: Theme.of(context).textTheme.labelLarge
                ?.copyWith(color: scheme.onTertiaryContainer),
          ),
          const SizedBox(height: 4),
          Text(
            reason,
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: scheme.onTertiaryContainer),
          ),
        ],
      ),
    );
  }
}

class _StatusMessageBox extends StatelessWidget {
  const _StatusMessageBox({
    super.key,
    required this.message,
    required this.isError,
  });

  final String message;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: isError ? scheme.errorContainer : scheme.primaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        message,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
          color: isError ? scheme.onErrorContainer : scheme.onPrimaryContainer,
        ),
      ),
    );
  }
}
