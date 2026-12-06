import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../../ui/nexa_status_badge.dart';
import '../data/command_models.dart';
import 'command_detail_state.dart';

/// Màn chi tiết lệnh điều khiển, theo dõi tiến trình và đối soát UNKNOWN (FEAT-TN-016–019, 043).
class CommandDetailScreen extends StatefulWidget {
  /// Nhận CommandDto / PendingCommandDescriptor từ host; không tự tạo Idempotency-Key mới.
  /// Input
  /// Param: state — snapshot lệnh bất biến gắn generation hiện tại.
  /// Param: onRefresh — gọi GET /commands/{id} để đồng bộ trạng thái mới nhất.
  /// Param: onLookupIntent — gọi GET /devices/{id}/commands/lookup chỉ đọc khi mất response 202.
  /// Param: onRetrySameKey — chỉ gửi lại POST cùng key/body khi người dùng chủ động bấm xác nhận.
  /// Param: onAcknowledgeUnknown — gửi POST acknowledge-unknown với If-Match và Idempotency-Key.
  /// Param: onBack — quay lại màn trước.
  /// Param: onToggleTheme — đổi sáng/tối ở host.
  const CommandDetailScreen({
    super.key,
    required this.state,
    this.onRefresh,
    this.onLookupIntent,
    this.onRetrySameKey,
    this.onAcknowledgeUnknown,
    this.onBack,
    this.onToggleTheme,
  });

  final CommandDetailState state;
  final Future<void> Function(int expectedGeneration)? onRefresh;
  final Future<void> Function(int expectedGeneration)? onLookupIntent;
  final Future<void> Function(int expectedGeneration)? onRetrySameKey;
  final Future<void> Function({
    required String reason,
    Object? observedValue,
    required int expectedRevision,
    required int expectedGeneration,
  })?
  onAcknowledgeUnknown;
  final VoidCallback? onBack;
  final VoidCallback? onToggleTheme;

  /// Tạo controller giữ bản nháp lý do đối soát trong RAM khi gặp xung đột 412.
  @override
  State<CommandDetailScreen> createState() => _CommandDetailScreenState();
}

class _CommandDetailScreenState extends State<CommandDetailScreen> {
  final _reasonController = TextEditingController();
  final _observedController = TextEditingController();
  final _formKey = GlobalKey<FormState>();
  // Lựa chọn quan sát thủ công tách riêng: null nghĩa là bỏ qua (không gửi observedValue).
  String _observedChoice = 'OMIT';

  /// Xóa bộ điều khiển text khi đổi account/workspace generation để không rò bản nháp sang scope khác.
  /// Input
  /// Param: oldWidget — widget của frame trước để đối chiếu generation và commandId.
  @override
  void didUpdateWidget(CommandDetailScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.state.generation != widget.state.generation &&
        oldWidget.state.workspaceId != widget.state.workspaceId) {
      _reasonController.clear();
      _observedController.clear();
      _observedChoice = 'OMIT';
    }
  }

  /// Giải phóng TextEditingController khi rời màn hình.
  @override
  void dispose() {
    _reasonController.dispose();
    _observedController.dispose();
    super.dispose();
  }

  /// Dựng toàn bộ màn chi tiết lệnh: banner trạng thái, timeline 3 bước, giá trị đọc lại và đối soát UNKNOWN.
  /// Input
  /// Param: context — theme và kích thước cửa sổ hiện hành.
  /// Output: giao diện một cột chuẩn Nexa hỗ trợ font lớn và WCAG.
  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final cmd = state.command;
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
            leading: widget.onBack != null
                ? IconButton(
                    key: const ValueKey('command-detail-back'),
                    tooltip: 'Quay lại',
                    constraints: const BoxConstraints(
                      minWidth: 48,
                      minHeight: 48,
                    ),
                    onPressed: widget.onBack,
                    icon: const Icon(Icons.arrow_back_rounded),
                  )
                : null,
            title: Text(
              'Chi tiết lệnh · ${state.deviceName}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            actions: [
              if (widget.onRefresh != null && cmd != null)
                IconButton(
                  key: const ValueKey('command-detail-refresh'),
                  tooltip: 'Đồng bộ trạng thái lệnh',
                  constraints: const BoxConstraints(
                    minWidth: 48,
                    minHeight: 48,
                  ),
                  onPressed:
                      /// Chỉ đồng bộ lại đúng commandId đang xem ở generation hiện tại.
                      () => widget.onRefresh!(state.generation),
                  icon: const Icon(Icons.refresh_rounded),
                ),
              if (widget.onToggleTheme != null)
                NexaThemeToggleButton(onPressed: widget.onToggleTheme!),
              const SizedBox(width: 12),
            ],
          ),
          body: SafeArea(
            child: Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 680),
                child: ListView(
                  key: ValueKey(
                    'command-detail-list-${cmd?.id ?? 'uncertain'}',
                  ),
                  padding: const EdgeInsets.fromLTRB(24, 12, 24, 32),
                  children: [
                    if (state.phase == CommandDetailPhase.loading)
                      const NexaSurfaceCard(
                        padding: EdgeInsets.all(24),
                        child: Center(child: CircularProgressIndicator()),
                      )
                    else if (state.phase == CommandDetailPhase.notFound)
                      const NexaInlineBanner(
                        title: 'Không tìm thấy lệnh điều khiển',
                        description: 'Lệnh không tồn tại hoặc không thuộc quyền truy cập của bạn.',
                        tone: NexaStatusTone.danger,
                        icon: Icons.search_off_rounded,
                      )
                    else if (state.phase == CommandDetailPhase.unauthorized)
                      const NexaInlineBanner(
                        title: 'Phiên hoặc quyền truy cập đã thay đổi',
                        description: 'Không thể tiếp tục xem chi tiết lệnh. Vui lòng xác thực lại phiên.',
                        tone: NexaStatusTone.danger,
                        icon: Icons.lock_outline_rounded,
                      )
                    else if (state.isSubmissionUncertain)
                      _buildSubmissionUncertainCard(context, state)
                    else if (cmd != null) ...[
                      if (state.phase == CommandDetailPhase.offline) ...[
                        const NexaInlineBanner(
                          title: 'OFFLINE — Đang xem dữ liệu lệnh lưu tạm',
                          description:
                              'Không tự gửi lại lệnh điều khiển khi mất mạng.',
                          tone: NexaStatusTone.warning,
                          icon: Icons.wifi_off_rounded,
                        ),
                        const SizedBox(height: 14),
                      ],
                      if (state.phase ==
                          CommandDetailPhase.versionConflict) ...[
                        NexaInlineBanner(
                          title: 'Cấu hình lệnh vừa được cập nhật (412)',
                          description:
                              'Revision mới nhất trên máy chủ là ${cmd.revision}. Bản nháp lý do của bạn vẫn được giữ nguyên để kiểm tra trước khi gửi lại.',
                          tone: NexaStatusTone.warning,
                          icon: Icons.sync_problem_rounded,
                        ),
                        const SizedBox(height: 14),
                      ],
                      if (state.phase == CommandDetailPhase.error &&
                          state.errorMessage != null) ...[
                        NexaInlineBanner(
                          title: 'Thao tác chưa hoàn tất',
                          description: state.errorMessage!,
                          tone: NexaStatusTone.danger,
                          icon: Icons.error_outline_rounded,
                        ),
                        const SizedBox(height: 14),
                      ],
                      _buildCommandSummaryCard(context, cmd),
                      const SizedBox(height: 14),
                      _buildRequestedVsReportedCard(context, cmd),
                      if (cmd.manualObservation != null ||
                          cmd.resolutionStatus !=
                              CommandResolutionStatus.unresolved) ...[
                        const SizedBox(height: 14),
                        _buildResolutionCard(context, cmd),
                      ],
                      if (cmd.lateEvidence.isNotEmpty) ...[
                        const SizedBox(height: 14),
                        _buildLateEvidenceCard(context, cmd),
                      ],
                      if (cmd.canAcknowledgeUnknown &&
                          state.canAcknowledge &&
                          state.phase != CommandDetailPhase.offline) ...[
                        const SizedBox(height: 14),
                        _buildAcknowledgeForm(context, state, cmd),
                      ],
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// Dựng thẻ riêng cho nhánh `SUBMISSION_UNCERTAIN` (mất phản hồi HTTP 202 trước khi có commandId).
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: state — snapshot chứa pendingDescriptor và cờ lookupInconclusive.
  /// Output: thẻ tra cứu chỉ đọc bằng Idempotency-Key, không tự sinh key mới.
  Widget _buildSubmissionUncertainCard(
    BuildContext context,
    CommandDetailState state,
  ) {
    final descriptor = state.pendingDescriptor!;
    return NexaSurfaceCard(
      accentColor: Theme.of(context).colorScheme.tertiary,
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const NexaStatusBadge(
            label: 'Chưa xác định việc tiếp nhận',
            tone: NexaStatusTone.warning,
            icon: Icons.sync_problem_rounded,
          ),
          const SizedBox(height: 12),
          if (state.errorMessage != null) ...[
            NexaInlineBanner(
              key: const ValueKey('command-retry-preflight-blocked'),
              title: 'Đã chặn gửi lại cùng Idempotency-Key',
              description: state.errorMessage!,
              tone: NexaStatusTone.danger,
              icon: Icons.gpp_bad_outlined,
            ),
            const SizedBox(height: 12),
          ],
          Text(
            'Yêu cầu điều khiển cho "${descriptor.actuatorKey}" đã gửi nhưng mất phản hồi HTTP 202.',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 6),
          Text(
            state.lookupInconclusive
                ? 'Tra cứu chưa tìm thấy lệnh (404 COMMAND_INTENT_NOT_FOUND). Điều này chưa chứng minh yêu cầu gốc chưa được máy chủ tiếp nhận; không tự phát khóa mới.'
                : 'Ứng dụng sẽ chỉ tra cứu bằng Idempotency-Key đã ghi trước khi gửi, không tự tạo ý định mới.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          Text(
            'Thời điểm gửi: ${formatNexaTimestamp(descriptor.submittedAt, includeUtc: true)}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              if (widget.onLookupIntent != null)
                FilledButton.icon(
                  key: const ValueKey('command-lookup-intent'),
                  onPressed:
                      /// Tra cứu chỉ đọc qua Idempotency-Key đã lưu, không tạo key mới.
                      () => widget.onLookupIntent!(state.generation),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    shape: const StadiumBorder(),
                  ),
                  icon: const Icon(Icons.search_rounded),
                  label: const Text('Tra cứu lại (chỉ đọc)'),
                ),
              if (widget.onRetrySameKey != null)
                OutlinedButton.icon(
                  key: const ValueKey('command-retry-same-key'),
                  onPressed:
                      /// Người dùng chủ động gửi lại đúng key/body cũ để đối soát 202.
                      () => widget.onRetrySameKey!(state.generation),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 48),
                  ),
                  icon: const Icon(Icons.replay_rounded),
                  label: const Text('Gửi lại đúng Idempotency-Key cũ'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  /// Dựng thẻ tóm tắt ID, revision, nguồn, outcome và 3 bước tiến trình theo design-system.md.
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: cmd — CommandDto đã kiểm schema v0.1.2.
  /// Output: thẻ trạng thái tách rõ ACCEPTED (vẫn PENDING) với terminal thật.
  Widget _buildCommandSummaryCard(BuildContext context, CommandDto cmd) {
    final (outcomeLabel, outcomeTone, outcomeIcon) = switch (cmd.outcome) {
      CommandOutcome.pending => (
        'ĐANG CHỜ (${cmd.state.name.toUpperCase()})',
        NexaStatusTone.warning,
        Icons.hourglass_top_rounded,
      ),
      CommandOutcome.succeeded => (
        'HOÀN TẤT (${cmd.resultCode ?? 'APPLIED'})',
        NexaStatusTone.success,
        Icons.check_circle_outline_rounded,
      ),
      CommandOutcome.failed => (
        'THẤT BẠI (${cmd.resultCode ?? cmd.state.name.toUpperCase()})',
        NexaStatusTone.danger,
        Icons.error_outline_rounded,
      ),
      CommandOutcome.unknown => (
        'CHƯA XÁC ĐỊNH (${cmd.state.name.toUpperCase()})',
        NexaStatusTone.warning,
        Icons.help_outline_rounded,
      ),
    };

    return NexaSurfaceCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              NexaStatusBadge(
                label: outcomeLabel,
                tone: outcomeTone,
                icon: outcomeIcon,
              ),
              NexaStatusBadge(
                label: 'Rev ${cmd.revision} · ${cmd.source.name.toUpperCase()}',
                tone: NexaStatusTone.info,
              ),
            ],
          ),
          const SizedBox(height: 12),
          _buildThreeStepProgress(context, cmd),
          const SizedBox(height: 12),
          Text(
            'Command ID: ${cmd.id}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          Text(
            'Khóa actuator: ${cmd.actuatorKey}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          Text(
            'Tiếp nhận: ${formatNexaTimestamp(cmd.issuedAt, includeUtc: true)}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          Text(
            'Hết hạn TTL (10s): ${formatNexaTimestamp(cmd.expiresAt, includeUtc: true)}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (cmd.acceptedAt != null)
            Text(
              'Thiết bị nhận (ACCEPTED): ${formatNexaTimestamp(cmd.acceptedAt, includeUtc: true)}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          if (cmd.completedAt != null)
            Text(
              'Mốc kết thúc/timeout server: ${formatNexaTimestamp(cmd.completedAt, includeUtc: true)}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
        ],
      ),
    );
  }

  /// Vẽ 3 đoạn tiến trình (Tiếp nhận → Thiết bị nhận → Kết quả cuối) như `.steps` trong design-system.md.
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: cmd — CommandDto để xác định màu từng bước.
  /// Output: hàng 3 thanh trạng thái kèm nhãn chữ rõ ràng.
  Widget _buildThreeStepProgress(BuildContext context, CommandDto cmd) {
    final scheme = Theme.of(context).colorScheme;
    final tokens = NexaAuthTokens.of(context);
    final step2Reached =
        cmd.acceptedAt != null ||
        cmd.state == CommandState.accepted ||
        cmd.outcome == CommandOutcome.succeeded;
    final step3Color = switch (cmd.outcome) {
      CommandOutcome.succeeded => scheme.primary,
      CommandOutcome.failed => scheme.error,
      CommandOutcome.unknown => scheme.tertiary,
      CommandOutcome.pending => tokens.line,
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Container(
                height: 4,
                decoration: BoxDecoration(
                  color: scheme.primary,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Container(
                height: 4,
                decoration: BoxDecoration(
                  color: step2Reached
                      ? (cmd.outcome == CommandOutcome.pending
                            ? scheme.tertiary
                            : scheme.primary)
                      : tokens.line,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Container(
                height: 4,
                decoration: BoxDecoration(
                  color: step3Color,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text('Đã tiếp nhận', style: Theme.of(context).textTheme.bodySmall),
            Text('Thiết bị nhận', style: Theme.of(context).textTheme.bodySmall),
            Text(
              cmd.outcome == CommandOutcome.unknown
                  ? 'Chưa xác định'
                  : cmd.outcome == CommandOutcome.failed
                  ? 'Thất bại'
                  : cmd.outcome == CommandOutcome.succeeded
                  ? 'Đã xác nhận'
                  : 'Chờ kết quả',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ],
    );
  }

  /// Tách biệt giá trị yêu cầu (requested) với bằng chứng đọc lại (reported) của chính lệnh này.
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: cmd — CommandDto hiện tại.
  /// Output: thẻ khẳng định ranh giới đọc lại GPIO/relay theo FEAT-TN-017.
  Widget _buildRequestedVsReportedCard(BuildContext context, CommandDto cmd) {
    final reportedEntry = cmd.reported?[cmd.actuatorKey];
    return NexaSurfaceCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Đối chiếu giá trị yêu cầu & đọc lại',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 10),
          Text(
            'Giá trị yêu cầu (requestedValue): ${cmd.requestedValue}',
            style: Theme.of(context).textTheme.bodyLarge,
          ),
          const SizedBox(height: 6),
          Text(
            reportedEntry == null
                ? 'Đọc lại của lệnh này (reported): Chưa có bằng chứng'
                : 'Đọc lại đầu ra từ thiết bị (reported): $reportedEntry',
            style: Theme.of(context).textTheme.bodyLarge,
          ),
          if (cmd.provenance != null) ...[
            const SizedBox(height: 6),
            Text(
              'Nguồn: DEVICE_RESULT · Thời điểm thiết bị áp dụng: ${formatNexaTimestamp(cmd.observedAt, includeUtc: true)}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          const SizedBox(height: 10),
          Text(
            cmd.outcome == CommandOutcome.unknown
                ? 'Lưu ý: Quá thời hạn TTL mà chưa có kết quả cuối. Hãy kiểm tra trạng thái vật lý thực tế trước khi gửi lệnh SET_VALUE mới.'
                : 'Lưu ý: Giá trị đọc lại phản ánh đầu ra GPIO/relay do thiết bị báo cáo, không thay thế cảm biến chuyển động cơ khí nếu thiết bị không có.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }

  /// Hiển thị kết quả đối soát thủ công (`ACKNOWLEDGED_UNKNOWN` / `MANUAL_OBSERVATION`).
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: cmd — CommandDto chứa resolutionStatus và manualObservation.
  /// Output: thẻ ghi rõ kết quả vẫn giữ UNKNOWN và rule cũ không tự chạy tiếp.
  Widget _buildResolutionCard(BuildContext context, CommandDto cmd) {
    final obs = cmd.manualObservation;
    return NexaSurfaceCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          NexaStatusBadge(
            label:
                cmd.resolutionStatus ==
                    CommandResolutionStatus.deviceConfirmedLate
                ? 'Thiết bị xác nhận muộn (DEVICE_CONFIRMED_LATE)'
                : 'Đã đối soát thủ công (ACKNOWLEDGED_UNKNOWN)',
            tone: NexaStatusTone.info,
            icon: Icons.assignment_turned_in_outlined,
          ),
          const SizedBox(height: 10),
          if (cmd.resolutionReason != null)
            Text(
              'Lý do đối soát: ${cmd.resolutionReason}',
              style: Theme.of(context).textTheme.bodyLarge,
            ),
          if (obs != null) ...[
            const SizedBox(height: 6),
            Text(
              'Quan sát thủ công (MANUAL_OBSERVATION): ${obs.value}',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            Text(
              'Ghi nhận lúc: ${formatNexaTimestamp(obs.recordedAt, includeUtc: true)}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          const SizedBox(height: 8),
          Text(
            'Outcome lịch sử vẫn giữ UNKNOWN và mọi rule đang dừng NEEDS_ATTENTION sẽ không tự tiếp tục.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }

  /// Hiển thị danh sách bằng chứng muộn `lateEvidence[]` nhận sau khi lệnh đã TIMED_OUT.
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: cmd — CommandDto có `lateEvidence` không rỗng.
  /// Output: thẻ liệt kê các gói result muộn kèm thời điểm server nhận.
  Widget _buildLateEvidenceCard(BuildContext context, CommandDto cmd) {
    final tokens = NexaAuthTokens.of(context);
    return NexaSurfaceCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Bằng chứng thiết bị gửi muộn (${cmd.lateEvidence.length})',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          const SizedBox(height: 10),
          for (final item in cmd.lateEvidence)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: tokens.surfaceAlt,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: tokens.line),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${item.state.name.toUpperCase()} · ${item.resultCode}',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  if (item.reported != null)
                    Text('Đọc lại muộn: ${item.reported}'),
                  Text(
                    'Server nhận lúc: ${formatNexaTimestamp(item.receivedAt, includeUtc: true)}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// Dựng biểu mẫu `acknowledge-unknown` cho Admin/owner khi lệnh đang TIMED_OUT/UNKNOWN & UNRESOLVED.
  /// Input
  /// Param: context — theme hiện hành.
  /// Param: state — snapshot chứa generation và phase submit.
  /// Param: cmd — lệnh cần đối soát với revision CAS hiện tại.
  /// Output: thẻ form có validation độ dài 1..1000 codepoints và lựa chọn quan sát thủ công.
  Widget _buildAcknowledgeForm(
    BuildContext context,
    CommandDetailState state,
    CommandDto cmd,
  ) {
    final submitting = state.phase == CommandDetailPhase.submittingAck;
    return NexaSurfaceCard(
      padding: const EdgeInsets.all(18),
      child: Form(
        key: _formKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Xác nhận đã đối soát lệnh chưa xác định',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 6),
            Text(
              'Thao tác này dùng If-Match revision ${cmd.revision} và không gửi lệnh mới tới thiết bị.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            TextFormField(
              key: const ValueKey('ack-unknown-reason'),
              controller: _reasonController,
              enabled: !submitting,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: 'Lý do đối soát (bắt buộc)',
                hintText: 'Ví dụ: Đã kiểm tra thực tế trạng thái thiết bị tại hiện trường.',
              ),
              validator:
                  /// Kiểm độ dài 1..1000 Unicode codepoints sau trim theo FEAT-TN-019 §8.4.
                  (value) {
                    final trimmed = (value ?? '').trim();
                    if (trimmed.isEmpty) {
                      return 'Vui lòng nhập lý do đối soát.';
                    }
                    if (trimmed.runes.length > 1000) {
                      return 'Lý do không được vượt quá 1.000 ký tự.';
                    }
                    return null;
                  },
            ),
            if (cmd.requestedValue is bool) ...[
              const SizedBox(height: 12),
              Text(
                'Quan sát thủ công (MANUAL_OBSERVATION — tùy chọn)',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ChoiceChip(
                    key: const ValueKey('ack-observed-omit'),
                    label: const Text('Không ghi giá trị'),
                    selected: _observedChoice == 'OMIT',
                    onSelected: submitting
                        ? null
                        :
                          /// Bỏ qua observedValue khi người dùng chỉ muốn ghi nhận lý do.
                          (_) => setState(() => _observedChoice = 'OMIT'),
                  ),
                  ChoiceChip(
                    key: const ValueKey('ack-observed-true'),
                    label: const Text('Thực tế đang BẬT (true)'),
                    selected: _observedChoice == 'TRUE',
                    onSelected: submitting
                        ? null
                        :
                          /// Ghi nhận quan sát thủ công true mà không sửa reported thiết bị.
                          (_) => setState(() => _observedChoice = 'TRUE'),
                  ),
                  ChoiceChip(
                    key: const ValueKey('ack-observed-false'),
                    label: const Text('Thực tế đang TẮT (false)'),
                    selected: _observedChoice == 'FALSE',
                    onSelected: submitting
                        ? null
                        :
                          /// Ghi nhận quan sát thủ công false mà không sửa reported thiết bị.
                          (_) => setState(() => _observedChoice = 'FALSE'),
                  ),
                ],
              ),
            ] else if (cmd.requestedValue is num ||
                cmd.requestedValue is String) ...[
              const SizedBox(height: 12),
              Text(
                'Quan sát thủ công (MANUAL_OBSERVATION — tùy chọn)',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ChoiceChip(
                    key: const ValueKey('ack-observed-omit'),
                    label: const Text('Không ghi giá trị'),
                    selected: _observedChoice == 'OMIT',
                    onSelected: submitting
                        ? null
                        :
                          /// Bỏ qua observedValue khi người dùng chỉ muốn ghi nhận lý do.
                          (_) => setState(() => _observedChoice = 'OMIT'),
                  ),
                  ChoiceChip(
                    key: const ValueKey('ack-observed-custom'),
                    label: Text(
                      cmd.requestedValue is num
                          ? 'Ghi số quan sát'
                          : 'Ghi trạng thái quan sát',
                    ),
                    selected: _observedChoice == 'CUSTOM',
                    onSelected: submitting
                        ? null
                        :
                          /// Mở ô nhập giá trị quan sát cho actuator NUMBER hoặc ENUM.
                          (_) => setState(() => _observedChoice = 'CUSTOM'),
                  ),
                ],
              ),
              if (_observedChoice == 'CUSTOM') ...[
                const SizedBox(height: 10),
                TextFormField(
                  key: ValueKey(
                    cmd.requestedValue is num
                        ? 'ack-observed-number'
                        : 'ack-observed-enum',
                  ),
                  controller: _observedController,
                  enabled: !submitting,
                  keyboardType: cmd.requestedValue is num
                      ? const TextInputType.numberWithOptions(
                          decimal: true,
                          signed: true,
                        )
                      : TextInputType.text,
                  decoration: InputDecoration(
                    labelText: cmd.requestedValue is num
                        ? 'Giá trị số quan sát được'
                        : 'Giá trị chuỗi/enum quan sát được',
                    hintText: cmd.requestedValue is num
                        ? 'Ví dụ: 42.5'
                        : 'Ví dụ: AUTO',
                  ),
                  validator:
                      /// Kiểm tra kiểu scalar của observedValue khớp actuator (NUMBER hoặc ENUM).
                      (rawValue) {
                        if (_observedChoice != 'CUSTOM') return null;
                        final trimmed = (rawValue ?? '').trim();
                        if (trimmed.isEmpty) {
                          return 'Nhập giá trị quan sát hoặc chọn Không ghi giá trị.';
                        }
                        if (cmd.requestedValue is num) {
                          final parsed = num.tryParse(trimmed);
                          if (parsed == null || !parsed.isFinite) {
                            return 'Giá trị số quan sát phải là số hữu hạn hợp lệ.';
                          }
                        }
                        return null;
                      },
                ),
              ],
            ],
            const SizedBox(height: 14),
            FilledButton.icon(
              key: const ValueKey('ack-unknown-submit'),
              onPressed: !submitting && widget.onAcknowledgeUnknown != null
                  ? () {
                      if (!_formKey.currentState!.validate()) return;
                      final Object? observed = switch (_observedChoice) {
                        'TRUE' => true,
                        'FALSE' => false,
                        'CUSTOM' =>
                          cmd.requestedValue is num
                              ? num.parse(_observedController.text.trim())
                              : _observedController.text.trim(),
                        _ => null,
                      };
                      widget.onAcknowledgeUnknown!(
                        reason: _reasonController.text.trim(),
                        observedValue: observed,
                        expectedRevision: cmd.revision,
                        expectedGeneration: state.generation,
                      );
                    }
                  : null,
              style: FilledButton.styleFrom(
                minimumSize: const Size(double.infinity, 48),
                shape: const StadiumBorder(),
              ),
              icon: const Icon(Icons.fact_check_rounded),
              label: Text(
                submitting
                    ? 'Đang gửi xác nhận...'
                    : 'Xác nhận đối soát UNKNOWN',
              ),
            ),
          ],
        ),
      ),
    );
  }
}
