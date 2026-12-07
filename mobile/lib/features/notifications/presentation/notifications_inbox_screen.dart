import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../batch3/data/batch3_capability_gates.dart';
import '../../preferences/data/timezone_formatter.dart';
import '../data/notification_models.dart';
import 'notifications_inbox_controller.dart';
import 'push_deep_link_coordinator.dart';

/// Màn hình Hộp thư cá nhân (`MB-09`), Sự kiện workspace (`FEAT-TN-038`) và chi tiết Deep Link (`MB-15`).
class NotificationsInboxScreen extends StatefulWidget {
  /// Khởi tạo màn hình hộp thư gắn controller hộp thư và coordinator điều hướng push.
  const NotificationsInboxScreen({
    super.key,
    required this.inboxController,
    required this.deepLinkCoordinator,
    required this.displayTimezone,
  });

  final NotificationsInboxController inboxController;
  final PushDeepLinkCoordinator deepLinkCoordinator;
  final String displayTimezone;

  @override
  State<NotificationsInboxScreen> createState() =>
      _NotificationsInboxScreenState();
}

class _NotificationsInboxScreenState extends State<NotificationsInboxScreen> {
  final TextEditingController _resolveReasonController =
      TextEditingController();
  int? _confirmedReadForNavGen;

  @override
  void dispose() {
    _resolveReasonController.dispose();
    super.dispose();
  }

  /// Sau frame đầu tiên của `detailReady` ở foreground mới phát `POST /notifications/{id}/read` (`RC-DEEPLINK-008`).
  void _scheduleReadOnViewIfReady(PushDeepLinkCoordinator dl) {
    if (dl.phase != DeepLinkPhase.detailReady ||
        dl.openedNotification == null) {
      return;
    }
    final navGen = dl.navigationGeneration;
    if (_confirmedReadForNavGen == navGen) return;
    _confirmedReadForNavGen = navGen;
    WidgetsBinding.instance.addPostFrameCallback(
      /// Xác nhận frame đầu đã hiển thị trước khi đánh dấu readAt trên server.
      (_) => dl.confirmFirstFrameRendered(navGen),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.inboxController,
        widget.deepLinkCoordinator,
      ]),
      builder: (context, _) {
        final inbox = widget.inboxController;
        final dl = widget.deepLinkCoordinator;
        _scheduleReadOnViewIfReady(dl);

        final notifGate = inbox.capabilities.describe(
          Batch3CapabilityId.notificationsInbox,
        );
        final eventGate = inbox.capabilities.describe(
          Batch3CapabilityId.workspaceEvents,
        );
        final eventMutationGate = inbox.capabilities.describe(
          Batch3CapabilityId.workspaceEventMutations,
        );

        return ListView(
          padding: const EdgeInsets.all(16),
          children: [
            if (dl.phase != DeepLinkPhase.idle)
              _DeepLinkBannerCard(
                coordinator: dl,
                displayTimezone: widget.displayTimezone,
              ),
            _SectionContainer(
              title: 'Hộp thư thông báo cá nhân (MB-09)',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!notifGate.isReady)
                    _BlockedBox(
                      key: const ValueKey('inbox-notif-blocked'),
                      text:
                          'BLOCKED_DEPENDENCY (${notifGate.endpoint}): ${notifGate.reason}',
                    ),
                  OutlinedButton(
                    key: const ValueKey('inbox-load-notifications-btn'),
                    onPressed:
                        (inbox.loadingNotifications || !notifGate.isReady)
                        ? null
                        : () => inbox.loadNotifications(),
                    child: const Text('Tải hộp thư thông báo'),
                  ),
                  if (inbox.notificationsMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      inbox.notificationsMessage!,
                      key: const ValueKey('inbox-notifications-status'),
                    ),
                  ],
                  for (final n in inbox.notifications)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(n.text),
                      subtitle: Text(
                        'Loại: ${n.kind.wireValue} · Đích: ${n.target.type.wireValue}\n'
                        'Tạo: ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(n.createdAt), widget.displayTimezone).label}\n'
                        '${n.isRead ? 'Đã đọc lúc ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(n.readAt!), widget.displayTimezone).label}' : 'Chưa đọc'}',
                      ),
                      trailing: n.isRead
                          ? const Icon(Icons.mark_email_read_outlined)
                          : TextButton(
                              onPressed: !inbox.canMutate
                                  ? null
                                  : () => inbox.markRead(n.notificationId),
                              child: const Text('Đánh dấu đã đọc'),
                            ),
                    ),
                  if (inbox.hasMoreNotifications) ...[
                    const SizedBox(height: 8),
                    OutlinedButton(
                      key: const ValueKey('inbox-load-more-notifications-btn'),
                      onPressed: inbox.loadingNotifications
                          ? null
                          : () => inbox.loadNotifications(loadMore: true),
                      child: const Text('Tải thêm thông báo'),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 16),
            _SectionContainer(
              title: 'Sự kiện cảnh báo Workspace (FEAT-TN-038)',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!eventGate.isReady)
                    _BlockedBox(
                      key: const ValueKey('inbox-events-blocked'),
                      text:
                          'BLOCKED_DEPENDENCY (${eventGate.endpoint}): ${eventGate.reason}',
                    )
                  else if (!eventMutationGate.isReady)
                    _BlockedBox(
                      key: const ValueKey('inbox-events-mutation-blocked'),
                      text:
                          'BLOCKED_DEPENDENCY (${eventMutationGate.endpoint}): ${eventMutationGate.reason}',
                    ),
                  OutlinedButton(
                    key: const ValueKey('inbox-load-events-btn'),
                    onPressed: (inbox.loadingEvents || !eventGate.isReady)
                        ? null
                        : () => inbox.loadEvents(),
                    child: const Text('Tải danh sách sự kiện'),
                  ),
                  if (inbox.eventsMessage != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      inbox.eventsMessage!,
                      key: const ValueKey('inbox-events-status'),
                    ),
                  ],
                  if (inbox.mutationError != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      inbox.mutationError!,
                      key: const ValueKey('inbox-mutation-error'),
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                  if (inbox.events.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    TextField(
                      key: const ValueKey('event-resolve-reason-field'),
                      controller: _resolveReasonController,
                      decoration: const InputDecoration(
                        labelText: 'Lý do Resolve sự kiện (1–500 ký tự)',
                        border: OutlineInputBorder(),
                      ),
                    ),
                  ],
                  for (final ev in inbox.events)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text('${ev.eventType} · ${ev.severity.wireValue}'),
                      subtitle: Text(
                        'Trạng thái: ${ev.state.wireValue} · Tạo: ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(ev.createdAt), widget.displayTimezone).label}'
                        '${ev.eventType == 'RULE_RATE_LIMITED' ? '\nRule ${ev.ruleId ?? '—'} đã bị tắt do giới hạn tần suất.' : ''}'
                        '${ev.resolutionReason == null ? '' : '\nLý do đóng: ${ev.resolutionReason}'}',
                      ),
                      trailing: Wrap(
                        spacing: 6,
                        children: [
                          if (ev.state == EventLifecycleState.open)
                            OutlinedButton(
                              onPressed:
                                  (!eventMutationGate.isReady ||
                                      !inbox.canMutate)
                                  ? null
                                  : () => inbox.ackEvent(ev.eventId),
                              child: const Text('ACK'),
                            ),
                          if (ev.state != EventLifecycleState.resolved)
                            FilledButton.tonal(
                              onPressed:
                                  (!eventMutationGate.isReady ||
                                      !inbox.canMutate)
                                  ? null
                                  : () => inbox.resolveEvent(
                                      ev.eventId,
                                      _resolveReasonController.text,
                                    ),
                              child: const Text('Resolve'),
                            ),
                        ],
                      ),
                    ),
                  if (inbox.hasMoreEvents) ...[
                    const SizedBox(height: 8),
                    OutlinedButton(
                      key: const ValueKey('inbox-load-more-events-btn'),
                      onPressed: inbox.loadingEvents
                          ? null
                          : () => inbox.loadEvents(loadMore: true),
                      child: const Text('Tải thêm sự kiện'),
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

class _DeepLinkBannerCard extends StatelessWidget {
  const _DeepLinkBannerCard({
    required this.coordinator,
    required this.displayTimezone,
  });

  final PushDeepLinkCoordinator coordinator;
  final String displayTimezone;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final opened = coordinator.openedNotification;
    return Container(
      key: const ValueKey('deeplink-mb15-card'),
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Điều hướng thông báo (MB-15 · ${coordinator.phase.name})',
            style: Theme.of(context).textTheme.titleSmall,
          ),
          if (coordinator.statusMessage != null) ...[
            const SizedBox(height: 6),
            Text(coordinator.statusMessage!),
          ],
          if (opened != null) ...[
            const SizedBox(height: 8),
            Text(opened.text),
            const SizedBox(height: 4),
            Text(
              'Đích: ${opened.target.type.wireValue} · '
              '${opened.isRead ? 'Đã xác nhận đã đọc (readAt)' : (coordinator.readSyncUncertain ? 'Chưa xác nhận đồng bộ đã đọc' : 'Đang đồng bộ trạng thái đọc')}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (coordinator.openedAtTelemetryUtc != null)
              Text(
                'Chạm mở lúc (telemetry): ${TimezoneDisplayFormatter.formatUtcInstant(DateTime.parse(coordinator.openedAtTelemetryUtc!), displayTimezone).label}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
          ],
          const SizedBox(height: 8),
          TextButton(
            key: const ValueKey('deeplink-close-btn'),
            onPressed: coordinator.closeDetailOrCancel,
            child: const Text('Đóng'),
          ),
        ],
      ),
    );
  }
}

class _SectionContainer extends StatelessWidget {
  const _SectionContainer({required this.title, required this.child});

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

class _BlockedBox extends StatelessWidget {
  const _BlockedBox({super.key, required this.text});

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
