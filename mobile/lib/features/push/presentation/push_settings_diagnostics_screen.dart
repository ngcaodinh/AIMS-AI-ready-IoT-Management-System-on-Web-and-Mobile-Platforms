import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../batch3/data/batch3_capability_gates.dart';
import '../../preferences/data/preferences_models.dart';
import '../../preferences/data/timezone_formatter.dart';
import '../../preferences/presentation/preferences_controller.dart';
import '../data/push_models.dart';
import 'push_installation_coordinator.dart';

/// Màn hình cài đặt nhận thông báo theo workspace và chẩn đoán push Android (`MB-12`, `FEAT-TN-045` / `048`).
/// Tách bạch hoàn toàn 3 nguồn sự thật: Quyền OS Android, Đăng ký thiết bị trên server, và Tùy chọn workspace.
class PushSettingsDiagnosticsScreen extends StatelessWidget {
  /// Khởi tạo màn hình cài đặt & chẩn đoán push.
  /// Input
  /// Param: pushCoordinator — quản lý quyền OS, cài đặt push, push-test và chẩn đoán Admin.
  /// Param: preferencesController — quản lý `pushEnabled`/`minSeverity` theo workspace hiện tại.
  /// Param: workspaceName — tên workspace đang hiển thị.
  const PushSettingsDiagnosticsScreen({
    super.key,
    required this.pushCoordinator,
    required this.preferencesController,
    required this.workspaceName,
  });

  final PushInstallationCoordinator pushCoordinator;
  final PreferencesController preferencesController;
  final String workspaceName;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([pushCoordinator, preferencesController]),
      builder: (context, _) {
        final prefGate = preferencesController.capabilities.describe(
          Batch3CapabilityId.workspacePushPreference,
        );
        final installGate = pushCoordinator.capabilities.describe(
          Batch3CapabilityId.pushInstallations,
        );
        final testGate = pushCoordinator.capabilities.describe(
          Batch3CapabilityId.pushTest,
        );
        final diagGate = pushCoordinator.capabilities.describe(
          Batch3CapabilityId.adminPushDiagnostics,
        );
        final displayTz = preferencesController.activeDisplayTimezone;

        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _CardBox(
              title:
                  '1. Trạng thái thiết bị & Quyền hệ điều hành (FEAT-TN-045)',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!installGate.isReady)
                    _WarningNote(
                      key: const ValueKey('push-install-blocked'),
                      text:
                          'BLOCKED_DEPENDENCY (${installGate.endpoint}): ${installGate.reason}',
                    ),
                  Text(
                    'Quyền OS Android: ${pushCoordinator.osPermissionStatus.wireValue}',
                    key: const ValueKey('push-os-permission-label'),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'FCM SDK khả dụng: ${pushCoordinator.isSdkAvailable ? 'Có' : 'Chưa cấu hình'} · Notification Channel: ${pushCoordinator.isChannelEnabled ? 'Đang bật' : 'Tắt / Chưa xác định'}',
                    key: const ValueKey('push-sdk-channel-label'),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Trạng thái server installation: ${pushCoordinator.isServerInstallationEnabled ? 'Đã kích hoạt' : 'Chưa kích hoạt'} (Health: ${pushCoordinator.healthState.name})',
                    key: const ValueKey('push-server-binding-label'),
                  ),
                  if (pushCoordinator.installationId != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      'Installation ID: ${pushCoordinator.installationId}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                  if (pushCoordinator.osPermissionStatus ==
                      PushPermissionStatus.denied) ...[
                    const SizedBox(height: 8),
                    const _WarningNote(
                      key: ValueKey('push-os-denied-note'),
                      text: 'Quyền thông báo đang bị từ chối ở cấp hệ điều hành. Bật tùy chọn workspace trên server không tự cấp quyền OS; inbox và điều khiển thiết bị vẫn hoạt động bình thường.',
                    ),
                  ],
                  if (pushCoordinator.showRationalePrompt) ...[
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.primaryContainer,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Bật nhận thông báo giúp cảnh báo sự cố thiết bị kịp thời ngay cả khi đóng ứng dụng. Bạn vẫn có thể tắt theo từng workspace hoặc xem trong Hộp thư.',
                          ),
                          const SizedBox(height: 8),
                          FilledButton(
                            key: const ValueKey('push-confirm-os-prompt-btn'),
                            onPressed: pushCoordinator.busy
                                ? null
                                : pushCoordinator.confirmAndRequestOsPermission,
                            child: const Text('Tiếp tục xin quyền thông báo'),
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (pushCoordinator.statusMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      pushCoordinator.statusMessage!,
                      key: const ValueKey('push-install-status-message'),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton(
                        key: const ValueKey('push-sync-resume-btn'),
                        onPressed: pushCoordinator.busy
                            ? null
                            : pushCoordinator.syncOnResume,
                        child: const Text('Đồng bộ trạng thái'),
                      ),
                      if (pushCoordinator.osPermissionStatus ==
                          PushPermissionStatus.notDetermined)
                        FilledButton.tonal(
                          key: const ValueKey('push-optin-explain-btn'),
                          onPressed: pushCoordinator.busy
                              ? null
                              : pushCoordinator.beginOptInExplanation,
                          child: const Text('Bật nhận cảnh báo'),
                        ),
                      if (pushCoordinator.osPermissionStatus ==
                              PushPermissionStatus.denied ||
                          !pushCoordinator.isChannelEnabled)
                        OutlinedButton(
                          key: const ValueKey('push-open-settings-btn'),
                          onPressed: pushCoordinator.openSystemSettings,
                          child: const Text('Mở Cài đặt OS'),
                        ),
                      if (pushCoordinator.healthState ==
                          PushClientHealthState.registrationRecoveryRequired)
                        FilledButton(
                          key: const ValueKey('push-recover-install-btn'),
                          onPressed: pushCoordinator.busy
                              ? null
                              : pushCoordinator.recoverWithNewInstallation,
                          child: const Text('Khôi phục định danh cài đặt'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            _CardBox(
              title:
                  '2. Tùy chọn Push của Workspace "$workspaceName" (FEAT-TN-048)',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!prefGate.isReady)
                    _WarningNote(
                      key: const ValueKey('push-pref-blocked'),
                      text:
                          'BLOCKED_DEPENDENCY (${prefGate.endpoint}): ${prefGate.reason}',
                    ),
                  SwitchListTile(
                    key: const ValueKey('push-ws-enabled-switch'),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Nhận thông báo đẩy cho workspace này'),
                    subtitle: const Text(
                      'Tắt tùy chọn này chỉ dừng gửi push, không xóa Hộp thư hay sự kiện.',
                    ),
                    value: preferencesController.workingPushEnabled,
                    onChanged: prefGate.isReady
                        ? preferencesController.setWorkingPushEnabled
                        : null,
                  ),
                  DropdownButtonFormField<PushMinSeverity>(
                    key: const ValueKey('push-ws-severity-dropdown'),
                    initialValue: preferencesController.workingMinSeverity,
                    decoration: const InputDecoration(
                      labelText: 'Mức độ tối thiểu (minSeverity)',
                      border: OutlineInputBorder(),
                    ),
                    items: [
                      for (final sev in PushMinSeverity.values)
                        DropdownMenuItem(
                          value: sev,
                          child: Text(sev.wireValue),
                        ),
                    ],
                    onChanged: prefGate.isReady
                        ? (value) {
                            if (value != null) {
                              preferencesController.setWorkingMinSeverity(
                                value,
                              );
                            }
                          }
                        : null,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Revision: ${preferencesController.workspacePushRevision}${preferencesController.workspacePushEffectiveAt != null ? ' · Hiệu lực: ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(preferencesController.workspacePushEffectiveAt!), displayTz).label}' : ''}',
                    key: const ValueKey('push-ws-revision-label'),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  if (preferencesController.workspacePushMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      preferencesController.workspacePushMessage!,
                      key: const ValueKey('push-ws-status-message'),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton(
                        key: const ValueKey('push-ws-load-btn'),
                        onPressed: prefGate.isReady
                            ? preferencesController.loadWorkspacePushPreference
                            : null,
                        child: const Text('Tải tùy chọn'),
                      ),
                      FilledButton(
                        key: const ValueKey('push-ws-save-btn'),
                        onPressed: prefGate.isReady
                            ? preferencesController.saveWorkspacePushPreference
                            : null,
                        child: const Text('Lưu tùy chọn workspace'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            _CardBox(
              title: '3. Kiểm thử Push cho cài đặt hiện tại (1 lần / phút)',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!testGate.isReady)
                    _WarningNote(
                      key: const ValueKey('push-test-blocked'),
                      text:
                          'BLOCKED_DEPENDENCY (${testGate.endpoint}): ${testGate.reason}',
                    ),
                  if (pushCoordinator.pushTestMessage != null) ...[
                    Text(
                      pushCoordinator.pushTestMessage!,
                      key: const ValueKey('push-test-status-message'),
                    ),
                    const SizedBox(height: 8),
                  ],
                  if (pushCoordinator.lastPushTestStatus != null) ...[
                    Text(
                      'Kết quả test trên server: ${pushCoordinator.lastPushTestStatus!.status.wireValue} · Lần thử: ${pushCoordinator.lastPushTestStatus!.attemptCount}/4'
                      '${pushCoordinator.lastPushTestStatus!.reasonCode != null ? ' · ${describeSafePushReason(pushCoordinator.lastPushTestStatus!.reasonCode)}' : ''}',
                      key: const ValueKey('push-test-server-projection'),
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 8),
                  ],
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.tonal(
                        key: const ValueKey('push-test-send-btn'),
                        onPressed:
                            (pushCoordinator.pushTestBusy || !testGate.isReady)
                            ? null
                            : pushCoordinator.sendPushTest,
                        child: const Text('Gửi thông báo kiểm thử (Push Test)'),
                      ),
                      if (pushCoordinator.lastPushTestAdmission != null &&
                          pushCoordinator.canRefreshPushTestStatus)
                        OutlinedButton(
                          key: const ValueKey('push-test-refresh-btn'),
                          onPressed: pushCoordinator.pushTestBusy
                              ? null
                              : pushCoordinator.refreshPushTestStatus,
                          child: const Text('Làm mới trạng thái test'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            if (preferencesController.isWorkspaceAdmin) ...[
              const SizedBox(height: 16),
              _CardBox(
                title: '4. Chẩn đoán giao Push (Admin, đã redaction)',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!diagGate.isReady)
                      _WarningNote(
                        key: const ValueKey('push-diag-blocked'),
                        text:
                            'BLOCKED_DEPENDENCY (${diagGate.endpoint}): ${diagGate.reason}',
                      ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        DropdownButton<PushDeliveryStatus?>(
                          key: const ValueKey('push-diag-status-filter'),
                          value: pushCoordinator.diagnosticsFilterStatus,
                          hint: const Text('Tất cả trạng thái'),
                          items: [
                            const DropdownMenuItem<PushDeliveryStatus?>(
                              value: null,
                              child: Text('Tất cả trạng thái'),
                            ),
                            for (final st in PushDeliveryStatus.values)
                              DropdownMenuItem<PushDeliveryStatus?>(
                                value: st,
                                child: Text(st.wireValue),
                              ),
                          ],
                          onChanged: diagGate.isReady
                              ? (status) =>
                                    pushCoordinator.loadAdminDiagnostics(
                                      status: status,
                                      updateFilter: true,
                                    )
                              : null,
                        ),
                        OutlinedButton(
                          key: const ValueKey('push-diag-load-btn'),
                          onPressed:
                              (pushCoordinator.diagnosticsLoading ||
                                  !diagGate.isReady)
                              ? null
                              : () => pushCoordinator.loadAdminDiagnostics(),
                          child: const Text('Tải chẩn đoán'),
                        ),
                      ],
                    ),
                    if (pushCoordinator.diagnosticsMessage != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        pushCoordinator.diagnosticsMessage!,
                        key: const ValueKey('push-diag-status-message'),
                      ),
                    ],
                    for (final item in pushCoordinator.diagnostics)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(
                          '${item.status.wireValue} · Attempts: ${item.attemptCount}/4',
                        ),
                        subtitle: Text(
                          '${describeSafePushReason(item.reasonCode)}\nTạo lúc: ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(item.createdAt), displayTz).label}',
                        ),
                      ),
                    if (pushCoordinator.diagnosticsHasMore)
                      TextButton(
                        key: const ValueKey('push-diag-more-btn'),
                        onPressed: pushCoordinator.diagnosticsLoading
                            ? null
                            : () => pushCoordinator.loadAdminDiagnostics(
                                loadMore: true,
                              ),
                        child: const Text('Tải thêm bản ghi'),
                      ),
                  ],
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

class _CardBox extends StatelessWidget {
  const _CardBox({required this.title, required this.child});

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

class _WarningNote extends StatelessWidget {
  const _WarningNote({super.key, required this.text});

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
