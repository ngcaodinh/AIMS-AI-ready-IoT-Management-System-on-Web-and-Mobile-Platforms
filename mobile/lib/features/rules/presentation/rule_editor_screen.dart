import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../../ui/nexa_status_badge.dart';
import '../../auth/data/workspace_transport.dart';
import '../../devices/data/device_detail_snapshot.dart';
import '../data/rule_draft_models.dart';
import '../data/rule_draft_validator.dart';
import 'rule_action_editor.dart';
import 'rule_condition_editor.dart';
import 'rule_conflict_panel.dart';
import 'rule_draft_state.dart';
import 'rule_editor_controller.dart';
import 'rule_trigger_editor.dart';
import 'rule_ui_helpers.dart';

/// Màn soạn thảo `RuleDraft` (`FEAT-TN-023-G` + `FEAT-TN-022` CAS), tùy chọn mở bảng kiểm thử/xuất bản `029`/`030`.
class RuleEditorScreen extends StatefulWidget {
  /// Khởi tạo màn soạn thảo gắn chặt với `RuleEditorController` theo scope hiện hành.
  /// Input
  /// Param: controller — controller sở hữu draft state và repository.
  /// Param: workspaceName — tên workspace hiển thị ngữ cảnh.
  /// Param: onToggleTheme — chuyển theme sáng/tối tùy chọn.
  /// Param: onOpenParityPanel — mở màn kiểm thử Dry-run / Publish / Lịch sử thực thi khi host cung cấp.
  /// Param: isWorkspaceAdmin — true để hiển thị tra cứu thiết bị theo exact `serial` khi controller hỗ trợ.
  /// Param: realtimeInvalidationMessage — cảnh báo không phá hủy khi WS `RULE` báo có revision mới trên server.
  /// Param: onRefreshAfterRealtime — tải lại bản nháp mới nhất từ server sau invalidation WS.
  const RuleEditorScreen({
    super.key,
    required this.controller,
    required this.workspaceName,
    this.onToggleTheme,
    this.onOpenParityPanel,
    this.isWorkspaceAdmin = false,
    this.realtimeInvalidationMessage,
    this.onRefreshAfterRealtime,
  });

  final RuleEditorController controller;
  final String workspaceName;
  final VoidCallback? onToggleTheme;
  final VoidCallback? onOpenParityPanel;
  final bool isWorkspaceAdmin;
  final String? realtimeInvalidationMessage;
  final VoidCallback? onRefreshAfterRealtime;

  /// Tạo state giữ controller nhập UUID hoặc serial thiết bị cục bộ.
  @override
  State<RuleEditorScreen> createState() => _RuleEditorScreenState();
}

class _RuleEditorScreenState extends State<RuleEditorScreen> {
  final TextEditingController _deviceUuidController = TextEditingController();
  final TextEditingController _serialLookupController = TextEditingController();

  /// Giải phóng `TextEditingController` khi màn bị gỡ khỏi cây widget.
  @override
  void dispose() {
    _deviceUuidController.dispose();
    _serialLookupController.dispose();
    super.dispose();
  }

  /// Dựng màn soạn thảo responsive có đầy đủ metadata chỉ đọc, banner lỗi/CAS, catalog thiết bị và 4 khối cấu hình.
  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final editor = controller.editor;
        final base = editor.base;
        final working = editor.working;
        final readOnly = editor.isReadOnly;
        final sources = controller.loadedDeviceSources;
        final distinctDevices = collectDistinctRuleDeviceIds(
          trigger: working.trigger,
          conditions: working.conditions,
          actions: working.actions,
        );
        final fieldErrors = controller.combinedFieldErrors;

        return Stack(
          fit: StackFit.expand,
          children: [
            const Positioned.fill(
              child: IgnorePointer(
                child: RepaintBoundary(child: NexaAuroraBackdrop()),
              ),
            ),
            Scaffold(
              backgroundColor: Colors.transparent,
              appBar: AppBar(
                automaticallyImplyLeading: false,
                backgroundColor: Colors.transparent,
                surfaceTintColor: Colors.transparent,
                scrolledUnderElevation: 0,
                elevation: 0,
                toolbarHeight: 72,
                leading: IconButton(
                  key: const ValueKey('rule-editor-back'),
                  tooltip: 'Về danh sách Rule',
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  onPressed: controller.backToList,
                  icon: const Icon(Icons.arrow_back_rounded),
                ),
                title: const NexaBrand(),
                actions: [
                  if (widget.onToggleTheme != null)
                    NexaThemeToggleButton(onPressed: widget.onToggleTheme!),
                  const SizedBox(width: 12),
                ],
              ),
              body: SafeArea(
                child: Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(24, 12, 24, 36),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _buildMetadataHeader(
                            context,
                            base,
                            editor,
                            distinctDevices,
                          ),
                          if (controller.loadingDetail) ...[
                            const SizedBox(height: 14),
                            const NexaInlineBanner(
                              title: 'Đang tải bản nháp Rule',
                              description: 'Đang xác minh quyền owner và kiểm tra ETag aggregate từ server.',
                              tone: NexaStatusTone.warning,
                              icon: Icons.sync_rounded,
                            ),
                          ],
                          if (editor.unsupportedSchemaVersion != null) ...[
                            const SizedBox(height: 14),
                            NexaInlineBanner(
                              title: 'Schema phiên bản mới — Chỉ đọc',
                              description:
                                  'Bản nháp này dùng schemaVersion ${editor.unsupportedSchemaVersion} chưa được phiên bản ứng dụng hỗ trợ; đã khóa Lưu để tránh làm mất dữ liệu.',
                              tone: NexaStatusTone.warning,
                              icon: Icons.lock_outline_rounded,
                            ),
                          ],
                          if (base?.status == RuleStatus.archived) ...[
                            const SizedBox(height: 14),
                            const NexaInlineBanner(
                              title: 'Rule đã lưu trữ (ARCHIVED)',
                              description: 'Bản nháp ở chế độ chỉ đọc; mọi chỉnh sửa mới sẽ không được lưu đè.',
                              tone: NexaStatusTone.warning,
                              icon: Icons.inventory_2_outlined,
                            ),
                          ],
                          if (editor.stateConflictMessage != null) ...[
                            const SizedBox(height: 14),
                            NexaInlineBanner(
                              title:
                                  'Không thể lưu ở trạng thái hiện tại (409)',
                              description: editor.stateConflictMessage!,
                              tone: NexaStatusTone.danger,
                              icon: Icons.block_rounded,
                              actionLabel: base != null
                                  ? 'Tải lại từ server'
                                  : null,
                              onAction: base != null
                                  ? () => controller.openRuleDraft(base.id)
                                  : null,
                            ),
                          ],
                          if (editor.uncertainSave) ...[
                            const SizedBox(height: 14),
                            NexaInlineBanner(
                              title: 'Chưa xác nhận kết quả lưu',
                              description: 'Phản hồi lưu gặp 428 / 503 / mất mạng. Không tự gửi lại để tránh ghi đè sai; hãy tải lại từ server để đối chiếu revision trước khi lưu tiếp.',
                              tone: NexaStatusTone.warning,
                              icon: Icons.warning_amber_rounded,
                              actionLabel: base != null
                                  ? 'Tải lại từ server để đối chiếu'
                                  : 'Tải lại danh sách',
                              onAction: base != null
                                  ? () => controller.openRuleDraft(
                                      base.id,
                                      preserveWorking: editor.conflict != null,
                                    )
                                  : () {
                                      controller.backToList();
                                      controller.loadRules();
                                    },
                            ),
                          ],
                          if (controller.detailError != null) ...[
                            const SizedBox(height: 14),
                            NexaInlineBanner(
                              title: 'Thông báo từ máy chủ',
                              description: controller.detailError!,
                              tone: NexaStatusTone.danger,
                              icon: Icons.error_outline_rounded,
                            ),
                          ],
                          if (widget.realtimeInvalidationMessage != null) ...[
                            const SizedBox(height: 14),
                            NexaInlineBanner(
                              key: const ValueKey(
                                'rule-ws-invalidation-banner',
                              ),
                              title: 'Máy chủ vừa cập nhật Rule (WS config.updated)',
                              description: widget.realtimeInvalidationMessage!,
                              tone: NexaStatusTone.warning,
                              icon: Icons.sync_rounded,
                              actionLabel: base != null
                                  ? 'Tải lại từ server'
                                  : null,
                              onAction: base != null
                                  ? widget.onRefreshAfterRealtime
                                  : null,
                            ),
                          ],
                          if (controller.actionStatus != null) ...[
                            const SizedBox(height: 14),
                            NexaInlineBanner(
                              title: 'Đã lưu bản nháp',
                              description: controller.actionStatus!,
                              tone: NexaStatusTone.success,
                              icon: Icons.check_circle_outline_rounded,
                            ),
                          ],
                          if (editor.lastCommitNotice != null) ...[
                            const SizedBox(height: 14),
                            NexaInlineBanner(
                              title: 'Giữ nguyên chỉnh sửa mới nhất',
                              description: editor.lastCommitNotice!,
                              tone: NexaStatusTone.info,
                              icon: Icons.edit_note_rounded,
                            ),
                          ],
                          if (editor.conflict != null) ...[
                            const SizedBox(height: 16),
                            RuleConflictPanel(
                              conflict: editor.conflict!,
                              working: working,
                              baseRevision: base?.revision,
                              onRetryFetchServer: () {
                                if (base != null) {
                                  controller.openRuleDraft(
                                    base.id,
                                    preserveWorking: true,
                                  );
                                }
                              },
                              onSelectFieldFromServer: (field) =>
                                  controller.selectConflictFieldSource(
                                    field,
                                    useServer: true,
                                  ),
                              onReapplyOntoServer:
                                  controller.reapplyOntoServerSnapshot,
                              onDiscardWorking:
                                  controller.discardWorkingToServer,
                              onCancelComparison:
                                  controller.cancelConflictComparison,
                            ),
                          ],
                          const SizedBox(height: 16),
                          _buildDeviceCatalogCard(context, controller),
                          const SizedBox(height: 16),
                          _buildSectionCard(
                            context,
                            title: '1. Tên Rule & Schema',
                            child: TextFormField(
                              key: ValueKey(
                                'rule-name-${base?.id ?? "new"}-${base?.revision ?? 0}',
                              ),
                              initialValue: working.name,
                              readOnly: readOnly,
                              decoration: const InputDecoration(
                                labelText: 'Tên Rule (1–100 ký tự)',
                              ),
                              onChanged: (val) => controller.updateWorking(
                                (curr) => curr.copyWith(name: val),
                              ),
                            ),
                          ),
                          const SizedBox(height: 16),
                          _buildSectionCard(
                            context,
                            title: '2. Trigger kích hoạt',
                            child: RuleTriggerEditor(
                              trigger: working.trigger,
                              deviceSources: sources,
                              readOnly: readOnly,
                              onChanged: (nextTrigger) =>
                                  controller.updateWorking(
                                    (curr) =>
                                        curr.copyWith(trigger: nextTrigger),
                                  ),
                            ),
                          ),
                          const SizedBox(height: 16),
                          _buildSectionCard(
                            context,
                            title: '3. Điều kiện (AND/OR)',
                            child: RuleConditionEditor(
                              root: working.conditions,
                              deviceSources: sources,
                              readOnly: readOnly,
                              onChanged: (nextConditions) =>
                                  controller.updateWorking(
                                    (curr) => curr.copyWith(
                                      conditions: nextConditions,
                                    ),
                                  ),
                            ),
                          ),
                          const SizedBox(height: 16),
                          _buildSectionCard(
                            context,
                            title: '4. Chuỗi hành động (Actions)',
                            child: RuleActionEditor(
                              actions: working.actions,
                              deviceSources: sources,
                              readOnly: readOnly,
                              onChanged: (nextActions) =>
                                  controller.updateWorking(
                                    (curr) =>
                                        curr.copyWith(actions: nextActions),
                                  ),
                            ),
                          ),
                          const SizedBox(height: 16),
                          _buildSectionCard(
                            context,
                            title: '5. Policy thực thi',
                            child: _buildPolicyFields(
                              context,
                              controller,
                              working.policy,
                              readOnly,
                            ),
                          ),
                          if (fieldErrors.isNotEmpty) ...[
                            const SizedBox(height: 16),
                            _buildFieldErrorsCard(context, fieldErrors),
                          ],
                          const SizedBox(height: 20),
                          _buildSaveBar(
                            context,
                            controller,
                            base,
                            editor,
                            readOnly,
                            fieldErrors.length,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  /// Dựng phần đầu hiển thị trạng thái, revision aggregate, draftRevision và các con trỏ version chỉ đọc.
  Widget _buildMetadataHeader(
    BuildContext context,
    RuleDraft? base,
    RuleEditorState editor,
    List<String> distinctDevices,
  ) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        NexaEyebrow(text: widget.workspaceName.toUpperCase()),
        const SizedBox(height: 8),
        NexaGradientHeading(
          text: base == null ? 'Tạo Rule nháp mới' : base.name,
          style: theme.textTheme.headlineMedium,
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            NexaStatusBadge(
              label: base == null ? 'NEW DRAFT' : base.status.wireValue,
              tone: base == null
                  ? NexaStatusTone.info
                  : getRuleStatusTone(base.status),
              icon: Icons.flag_outlined,
            ),
            if (base != null) ...[
              NexaStatusBadge(
                label: 'Aggregate Rev ${base.revision}',
                tone: NexaStatusTone.info,
                icon: Icons.verified_outlined,
              ),
              NexaStatusBadge(
                label: 'Draft Rev ${base.draftRevision}',
                tone: NexaStatusTone.neutral,
              ),
              NexaStatusBadge(
                label:
                    'Published: ${base.publishedVersionId?.substring(0, 8) ?? "null"}',
                tone: NexaStatusTone.neutral,
              ),
              NexaStatusBadge(
                label:
                    'Active: ${base.activeVersionId?.substring(0, 8) ?? "null"}',
                tone: base.activeVersionId != null
                    ? NexaStatusTone.success
                    : NexaStatusTone.neutral,
              ),
              if (base.nextRunAt != null)
                NexaStatusBadge(
                  label:
                      'NextRun: ${formatNexaTimestamp(base.nextRunAt, includeUtc: true)}',
                  tone: NexaStatusTone.neutral,
                  icon: Icons.schedule_rounded,
                ),
            ],
            NexaStatusBadge(
              label: 'Thiết bị: ${distinctDevices.length} / $maxRuleDevices',
              tone: distinctDevices.length > maxRuleDevices
                  ? NexaStatusTone.danger
                  : NexaStatusTone.neutral,
              icon: Icons.memory_rounded,
            ),
            if (editor.dirty)
              const NexaStatusBadge(
                label: 'Chưa lưu server',
                tone: NexaStatusTone.warning,
                icon: Icons.edit_outlined,
              ),
          ],
        ),
      ],
    );
  }

  /// Dựng khối nạp thiết bị theo UUID vào catalog RAM (không dùng route admin).
  Widget _buildDeviceCatalogCard(
    BuildContext context,
    RuleEditorController controller,
  ) {
    final catalog = controller.deviceCatalog;
    return _buildSectionCard(
      context,
      title: 'Danh mục thiết bị đã nạp (Device UUID)',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const ValueKey('rule-device-uuid-input'),
                  controller: _deviceUuidController,
                  decoration: const InputDecoration(
                    labelText: 'Nhập UUID thiết bị trong workspace',
                  ),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton(
                key: const ValueKey('rule-device-uuid-load'),
                onPressed: () {
                  final raw = _deviceUuidController.text.trim();
                  if (raw.isEmpty) return;
                  controller.loadDeviceSource(raw);
                },
                style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
                child: const Text('Nạp'),
              ),
            ],
          ),
          if (widget.isWorkspaceAdmin && controller.canLookupBySerial) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('rule-device-serial-input'),
                    controller: _serialLookupController,
                    decoration: const InputDecoration(
                      labelText: 'Hoặc tra cứu theo Serial (Admin)',
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                OutlinedButton(
                  key: const ValueKey('rule-device-serial-load'),
                  onPressed: () {
                    final raw = _serialLookupController.text.trim();
                    if (raw.isEmpty) return;
                    controller.lookupDeviceBySerial(raw);
                  },
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 48),
                  ),
                  child: const Text('Tìm Serial'),
                ),
              ],
            ),
          ],
          if (controller.catalogNotice != null) ...[
            const SizedBox(height: 8),
            Text(
              controller.catalogNotice!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ],
          if (catalog.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final entry in catalog.entries)
                  NexaStatusBadge(
                    label: switch (entry.value.status) {
                      'loading' => 'Đang nạp ${entry.key.substring(0, 8)}…',
                      'loaded' =>
                        '${entry.value.source!.name} (${entry.value.source!.lifecycle.label})',
                      _ =>
                        '${entry.key.substring(0, 8)} · ${entry.value.errorCode ?? "UNAVAILABLE"}',
                    },
                    tone: switch (entry.value.status) {
                      'loaded' =>
                        entry.value.source!.lifecycle ==
                                DeviceLifecycle.archived
                            ? NexaStatusTone.warning
                            : NexaStatusTone.success,
                      'loading' => NexaStatusTone.info,
                      _ => NexaStatusTone.danger,
                    },
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  /// Dựng 4 trường cấu hình bắt buộc của `RulePolicy` (`priority`, `cooldownSeconds`, `onFailure`, `executionDeadlineSeconds=900`).
  Widget _buildPolicyFields(
    BuildContext context,
    RuleEditorController controller,
    RulePolicy policy,
    bool readOnly,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<RulePriority>(
          key: const ValueKey('policy-priority'),
          initialValue: policy.priority,
          decoration: const InputDecoration(labelText: 'Độ ưu tiên (priority)'),
          items: [
            for (final item in RulePriority.values)
              DropdownMenuItem(value: item, child: Text(item.label)),
          ],
          onChanged: readOnly
              ? null
              : (next) {
                  if (next != null) {
                    controller.updateWorking(
                      (curr) => curr.copyWith(
                        policy: curr.policy.copyWith(priority: next),
                      ),
                    );
                  }
                },
        ),
        const SizedBox(height: 12),
        TextFormField(
          key: ValueKey(
            'policy-cooldown-${controller.editor.base?.id ?? "new"}',
          ),
          initialValue: '${policy.cooldownSeconds}',
          readOnly: readOnly,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            labelText: 'Thời gian nghỉ (cooldownSeconds, 10–3600 giây)',
          ),
          onChanged: (raw) {
            final parsed = int.tryParse(raw.trim());
            if (parsed != null) {
              controller.updateWorking(
                (curr) => curr.copyWith(
                  policy: curr.policy.copyWith(cooldownSeconds: parsed),
                ),
              );
            }
          },
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<RuleOnFailure>(
          key: const ValueKey('policy-on-failure'),
          initialValue: policy.onFailure,
          decoration: const InputDecoration(
            labelText: 'Khi bước hành động lỗi (onFailure)',
          ),
          items: [
            for (final item in RuleOnFailure.values)
              DropdownMenuItem(value: item, child: Text(item.label)),
          ],
          onChanged: readOnly
              ? null
              : (next) {
                  if (next != null) {
                    controller.updateWorking(
                      (curr) => curr.copyWith(
                        policy: curr.policy.copyWith(onFailure: next),
                      ),
                    );
                  }
                },
        ),
        const SizedBox(height: 12),
        TextFormField(
          key: const ValueKey('policy-deadline'),
          initialValue: '${policy.executionDeadlineSeconds}',
          readOnly: true,
          enabled: false,
          decoration: const InputDecoration(
            labelText: 'Giới hạn thực thi (executionDeadlineSeconds)',
          ),
        ),
      ],
    );
  }

  /// Dựng danh sách lỗi `fieldErrors` theo JSON Pointer path + code cố định.
  Widget _buildFieldErrorsCard(
    BuildContext context,
    List<WorkspaceFieldError> errors,
  ) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey('rule-field-errors'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.errorContainer.withValues(alpha: .55),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: scheme.error.withValues(alpha: .4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Cần kiểm tra ${errors.length} lỗi hợp lệ:',
            style: Theme.of(context).textTheme.titleSmall
                ?.copyWith(color: scheme.error),
          ),
          const SizedBox(height: 6),
          for (final err in errors.take(10)) Text('• ${err.path}: ${err.code}'),
        ],
      ),
    );
  }

  /// Dựng thanh thao tác lưu bản nháp (`POST` hoặc `PATCH If-Match`) và nút tải lại từ server.
  Widget _buildSaveBar(
    BuildContext context,
    RuleEditorController controller,
    RuleDraft? base,
    RuleEditorState editor,
    bool readOnly,
    int errorCount,
  ) {
    final saving = controller.saving;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            FilledButton.icon(
              key: const ValueKey('rule-save-button'),
              onPressed: readOnly || saving ? null : controller.saveRule,
              style: FilledButton.styleFrom(minimumSize: const Size(48, 48)),
              icon: saving
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.save_outlined),
              label: Text(
                saving
                    ? 'Đang lưu bản nháp…'
                    : base == null
                    ? 'Tạo Rule mới (POST)'
                    : 'Lưu nháp (PATCH If-Match "${base.revision}")',
              ),
            ),
            if (base != null)
              OutlinedButton.icon(
                key: const ValueKey('rule-reload-button'),
                onPressed: controller.loadingDetail || saving
                    ? null
                    : () => controller.openRuleDraft(base.id),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 48),
                ),
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('Tải lại từ server'),
              ),
            if (base != null && widget.onOpenParityPanel != null)
              OutlinedButton.icon(
                key: const ValueKey('rule-open-parity-panel'),
                onPressed: saving ? null : widget.onOpenParityPanel,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 48),
                ),
                icon: const Icon(Icons.tune_rounded),
                label: const Text('Kiểm thử & Vòng đời'),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          errorCount > 0
              ? 'Còn $errorCount mục cần kiểm tra trước khi gửi server.'
              : 'Cấu trúc bản nháp hợp lệ schema v1 (không tạo execution/MQTT khi lưu).',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }

  /// Bọc mỗi khối cấu hình trong thẻ surface đồng bộ với Nexa theme.
  Widget _buildSectionCard(
    BuildContext context, {
    required String title,
    required Widget child,
  }) {
    final tokens = NexaAuthTokens.of(context);
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: scheme.surface.withValues(alpha: .94),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: tokens.line, width: 1.5),
        boxShadow: tokens.shadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }
}
