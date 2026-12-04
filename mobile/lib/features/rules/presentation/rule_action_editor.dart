import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../../ui/nexa_status_badge.dart';
import '../../devices/data/device_detail_snapshot.dart';
import '../data/rule_draft_models.dart';
import '../data/rule_draft_validator.dart';
import 'rule_ui_helpers.dart';

/// Bộ soạn thảo danh sách hành động có thứ tự (`SET_VALUE`, `WAIT`, `NOTIFY`) giữ nguyên UUID khi reorder.
class RuleActionEditor extends StatelessWidget {
  /// Khởi tạo editor bất biến cho chuỗi hành động 1..5 bước.
  /// Input
  /// Param: actions — danh sách hành động hiện hành trong `working`.
  /// Param: deviceSources — catalog thiết bị đã nạp để lọc stream có capability `SET_VALUE`.
  /// Param: readOnly — khóa chỉnh sửa khi `ARCHIVED` hoặc `schemaVersion != 1`.
  /// Param: onChanged — callback phát danh sách hành động mới.
  const RuleActionEditor({
    super.key,
    required this.actions,
    required this.deviceSources,
    required this.readOnly,
    required this.onChanged,
  });

  final List<RuleAction> actions;
  final Map<String, PinnedRuleDeviceSource> deviceSources;
  final bool readOnly;
  final ValueChanged<List<RuleAction>> onChanged;

  /// Thêm một hành động mới với UUID v4 vừa sinh phía client.
  void _addAction(String kind) {
    if (readOnly || actions.length >= maxRuleActions) return;
    final firstSource =
        deviceSources.values.isNotEmpty ? deviceSources.values.first : null;
    final writable = _writableStreams(firstSource);
    final newId = createRuleActionUuid();
    final RuleAction created;
    switch (kind) {
      case 'SET_VALUE':
        final firstStream = writable.isNotEmpty ? writable.first : null;
        final Object defaultVal;
        if (firstStream?.type == TemplateStreamType.boolean) {
          defaultVal = true;
        } else if (firstStream?.type == TemplateStreamType.enumType &&
            firstStream?.enumValues?.isNotEmpty == true) {
          defaultVal = firstStream!.enumValues!.first;
        } else {
          defaultVal = 1;
        }
        created = SetValueAction(
          id: newId,
          deviceId: firstSource?.deviceId ?? '',
          stream: firstStream?.key ?? 'fan',
          value: defaultVal,
        );
      case 'WAIT':
        created = WaitAction(id: newId, seconds: minRuleWaitSeconds);
      default:
        created = NotifyAction(
          id: newId,
          message: 'Rule {{rule.name}} đã kích hoạt',
        );
    }
    onChanged([...actions, created]);
  }

  /// Đổi vị trí action `index` sang `index + delta` mà vẫn giữ nguyên `action.id`.
  void _moveAction(int index, int delta) {
    if (readOnly) return;
    final target = index + delta;
    if (target < 0 || target >= actions.length) return;
    final next = [...actions];
    final item = next.removeAt(index);
    next.insert(target, item);
    onChanged(next);
  }

  /// Nhân bản action tại `index` sang một UUID mới (`FEAT-TN-023` §8.5).
  void _duplicateAction(int index) {
    if (readOnly || actions.length >= maxRuleActions) return;
    final current = actions[index];
    if (current is NotifyAction &&
        actions.whereType<NotifyAction>().length >= maxRuleNotifyActions) {
      return;
    }
    final next = [...actions]
      ..insert(index + 1, current.duplicateWithNewId(createRuleActionUuid()));
    onChanged(next);
  }

  /// Lọc danh sách stream ghi được có capability `SET_VALUE`.
  List<PinnedTemplateStream> _writableStreams(PinnedRuleDeviceSource? source) {
    if (source == null) return const [];
    final commandStreams = {
      for (final cmd in source.commands)
        if (cmd.type == 'SET_VALUE') cmd.stream,
    };
    return [
      for (final stream in source.streams)
        if (stream.direction != TemplateStreamDirection.read &&
            stream.type != TemplateStreamType.string &&
            commandStreams.contains(stream.key))
          stream,
    ];
  }

  /// Dựng danh sách thẻ action kèm bộ đếm số bước, tổng `WAIT` và giới hạn `NOTIFY`.
  @override
  Widget build(BuildContext context) {
    final totalWait = computeTotalWaitSeconds(actions);
    final notifyCount = actions.whereType<NotifyAction>().length;
    final canAdd = !readOnly && actions.length < maxRuleActions;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            NexaStatusBadge(
              label: 'Hành động: ${actions.length} / $maxRuleActions',
              tone: actions.isEmpty || actions.length > maxRuleActions
                  ? NexaStatusTone.danger
                  : NexaStatusTone.info,
              icon: Icons.playlist_play_rounded,
            ),
            NexaStatusBadge(
              label: 'Tổng WAIT: ${totalWait}s / ${maxRuleWaitTotalSeconds}s',
              tone: totalWait > maxRuleWaitTotalSeconds
                  ? NexaStatusTone.danger
                  : NexaStatusTone.neutral,
              icon: Icons.hourglass_bottom_rounded,
            ),
            NexaStatusBadge(
              label: 'NOTIFY: $notifyCount / $maxRuleNotifyActions',
              tone: notifyCount > maxRuleNotifyActions
                  ? NexaStatusTone.danger
                  : NexaStatusTone.neutral,
              icon: Icons.notifications_outlined,
            ),
          ],
        ),
        const SizedBox(height: 12),
        for (var i = 0; i < actions.length; i++) ...[
          _ActionCard(
            index: i,
            totalCount: actions.length,
            action: actions[i],
            deviceSources: deviceSources,
            writableStreamsFor: _writableStreams,
            readOnly: readOnly,
            canDuplicate:
                canAdd &&
                !(actions[i] is NotifyAction &&
                    notifyCount >= maxRuleNotifyActions),
            onMoveUp: i > 0 ? () => _moveAction(i, -1) : null,
            onMoveDown:
                i < actions.length - 1 ? () => _moveAction(i, 1) : null,
            onDuplicate: () => _duplicateAction(i),
            onRemove: actions.length > 1
                ? () => onChanged([...actions]..removeAt(i))
                : null,
            onChanged: (next) {
              final updated = [...actions];
              updated[i] = next;
              onChanged(updated);
            },
          ),
          const SizedBox(height: 10),
        ],
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            OutlinedButton.icon(
              key: const ValueKey('action-add-set-value'),
              onPressed: canAdd ? () => _addAction('SET_VALUE') : null,
              style: OutlinedButton.styleFrom(minimumSize: const Size(48, 44)),
              icon: const Icon(Icons.tune_rounded, size: 18),
              label: const Text('+ SET_VALUE'),
            ),
            OutlinedButton.icon(
              key: const ValueKey('action-add-wait'),
              onPressed: canAdd ? () => _addAction('WAIT') : null,
              style: OutlinedButton.styleFrom(minimumSize: const Size(48, 44)),
              icon: const Icon(Icons.timer_outlined, size: 18),
              label: const Text('+ WAIT'),
            ),
            OutlinedButton.icon(
              key: const ValueKey('action-add-notify'),
              onPressed: canAdd && notifyCount < maxRuleNotifyActions
                  ? () => _addAction('NOTIFY')
                  : null,
              style: OutlinedButton.styleFrom(minimumSize: const Size(48, 44)),
              icon: const Icon(Icons.notifications_active_outlined, size: 18),
              label: const Text('+ NOTIFY'),
            ),
          ],
        ),
      ],
    );
  }
}

/// Thẻ hiển thị và chỉnh sửa một action riêng lẻ gắn chặt với `action.id`.
class _ActionCard extends StatelessWidget {
  const _ActionCard({
    required this.index,
    required this.totalCount,
    required this.action,
    required this.deviceSources,
    required this.writableStreamsFor,
    required this.readOnly,
    required this.canDuplicate,
    required this.onMoveUp,
    required this.onMoveDown,
    required this.onDuplicate,
    required this.onRemove,
    required this.onChanged,
  });

  final int index;
  final int totalCount;
  final RuleAction action;
  final Map<String, PinnedRuleDeviceSource> deviceSources;
  final List<PinnedTemplateStream> Function(PinnedRuleDeviceSource?)
  writableStreamsFor;
  final bool readOnly;
  final bool canDuplicate;
  final VoidCallback? onMoveUp;
  final VoidCallback? onMoveDown;
  final VoidCallback onDuplicate;
  final VoidCallback? onRemove;
  final ValueChanged<RuleAction> onChanged;

  /// Dựng card hành động với nút lên/xuống/nhân bản/xóa đạt vùng chạm tối thiểu.
  @override
  Widget build(BuildContext context) {
    final tokens = NexaAuthTokens.of(context);
    final scheme = Theme.of(context).colorScheme;
    final shortId = action.id.length >= 8
        ? action.id.substring(0, 8)
        : action.id;

    return Container(
      key: ValueKey('action-card-${action.id}'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: tokens.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              NexaStatusBadge(
                label: '#${index + 1} · ${action.type}',
                tone: NexaStatusTone.info,
              ),
              NexaStatusBadge(label: 'id:$shortId', tone: NexaStatusTone.neutral),
              if (!readOnly) ...[
                IconButton(
                  key: ValueKey('action-up-${action.id}'),
                  tooltip: 'Đưa lên trên',
                  constraints: const BoxConstraints(
                    minWidth: 44,
                    minHeight: 44,
                  ),
                  onPressed: onMoveUp,
                  icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                ),
                IconButton(
                  key: ValueKey('action-down-${action.id}'),
                  tooltip: 'Đưa xuống dưới',
                  constraints: const BoxConstraints(
                    minWidth: 44,
                    minHeight: 44,
                  ),
                  onPressed: onMoveDown,
                  icon: const Icon(Icons.arrow_downward_rounded, size: 18),
                ),
                IconButton(
                  key: ValueKey('action-dup-${action.id}'),
                  tooltip: 'Nhân bản (tạo UUID mới)',
                  constraints: const BoxConstraints(
                    minWidth: 44,
                    minHeight: 44,
                  ),
                  onPressed: canDuplicate ? onDuplicate : null,
                  icon: const Icon(Icons.copy_rounded, size: 18),
                ),
                IconButton(
                  key: ValueKey('action-del-${action.id}'),
                  tooltip: 'Xóa hành động',
                  constraints: const BoxConstraints(
                    minWidth: 44,
                    minHeight: 44,
                  ),
                  onPressed: onRemove,
                  icon: const Icon(Icons.delete_outline_rounded, size: 18),
                ),
              ],
            ],
          ),
          const SizedBox(height: 10),
          switch (action) {
            SetValueAction() => _buildSetValueFields(
              action as SetValueAction,
            ),
            WaitAction() => _buildWaitFields(action as WaitAction),
            NotifyAction() => _buildNotifyFields(action as NotifyAction),
          },
        ],
      ),
    );
  }

  /// Dựng các trường nhập cho `SET_VALUE` theo schema stream ghi được đã pin.
  Widget _buildSetValueFields(SetValueAction current) {
    final source =
        deviceSources[current.deviceId.toLowerCase()] ??
        deviceSources[current.deviceId];
    final writable = writableStreamsFor(source);
    final selectedStream = writable.cast<PinnedTemplateStream?>().firstWhere(
      (s) => s?.key == current.stream,
      orElse: () => null,
    );
    final sources = deviceSources.values.toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (sources.isNotEmpty) ...[
          DropdownButtonFormField<String>(
            key: ValueKey('action-set-dev-select-${current.id}'),
            initialValue:
                sources.any(
                  (s) =>
                      s.deviceId.toLowerCase() ==
                      current.deviceId.toLowerCase(),
                )
                ? sources
                      .firstWhere(
                        (s) =>
                            s.deviceId.toLowerCase() ==
                            current.deviceId.toLowerCase(),
                      )
                      .deviceId
                : null,
            decoration: const InputDecoration(labelText: 'Thiết bị đích'),
            items: [
              for (final src in sources)
                DropdownMenuItem(
                  value: src.deviceId,
                  child: Text(
                    '${src.name} (${src.deviceId.substring(0, 8)})',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: readOnly
                ? null
                : (nextId) {
                    if (nextId == null) return;
                    final nextSrc =
                        deviceSources[nextId.toLowerCase()] ??
                        deviceSources[nextId];
                    final nextStreams = writableStreamsFor(nextSrc);
                    onChanged(
                      current.copyWith(
                        deviceId: nextId,
                        stream: nextStreams.isNotEmpty
                            ? nextStreams.first.key
                            : current.stream,
                      ),
                    );
                  },
          ),
          const SizedBox(height: 8),
        ],
        TextFormField(
          key: ValueKey('action-set-dev-${current.id}-${current.deviceId}'),
          initialValue: current.deviceId,
          readOnly: readOnly,
          decoration: const InputDecoration(labelText: 'Device UUID đích'),
          onChanged: (val) => onChanged(current.copyWith(deviceId: val.trim())),
        ),
        const SizedBox(height: 10),
        if (writable.isNotEmpty)
          DropdownButtonFormField<String>(
            key: ValueKey('action-set-stream-select-${current.id}'),
            initialValue: writable.any((s) => s.key == current.stream)
                ? current.stream
                : null,
            decoration: const InputDecoration(
              labelText: 'Stream điều khiển (SET_VALUE)',
            ),
            items: [
              for (final s in writable)
                DropdownMenuItem(
                  value: s.key,
                  child: Text('${s.key} (${s.type.name})'),
                ),
            ],
            onChanged: readOnly
                ? null
                : (next) {
                    if (next != null) {
                      onChanged(current.copyWith(stream: next));
                    }
                  },
          )
        else
          TextFormField(
            key: ValueKey('action-set-stream-${current.id}-${current.stream}'),
            initialValue: current.stream,
            readOnly: readOnly,
            decoration: const InputDecoration(labelText: 'Stream điều khiển'),
            onChanged: (val) => onChanged(current.copyWith(stream: val.trim())),
          ),
        const SizedBox(height: 10),
        if (selectedStream?.type == TemplateStreamType.boolean)
          DropdownButtonFormField<bool>(
            key: ValueKey('action-set-bool-${current.id}'),
            initialValue: current.value is bool ? current.value as bool : true,
            decoration: const InputDecoration(labelText: 'Giá trị boolean'),
            items: const [
              DropdownMenuItem(value: true, child: Text('true (Bật)')),
              DropdownMenuItem(value: false, child: Text('false (Tắt)')),
            ],
            onChanged: readOnly
                ? null
                : (next) {
                    if (next != null) {
                      onChanged(current.copyWith(value: next));
                    }
                  },
          )
        else if (selectedStream?.type == TemplateStreamType.enumType &&
            selectedStream?.enumValues?.isNotEmpty == true)
          DropdownButtonFormField<Object>(
            key: ValueKey('action-set-enum-${current.id}'),
            initialValue:
                selectedStream!.enumValues!.contains(current.value)
                ? current.value
                : selectedStream.enumValues!.first,
            decoration: const InputDecoration(labelText: 'Giá trị ENUM'),
            items: [
              for (final v in selectedStream.enumValues!)
                DropdownMenuItem(value: v, child: Text('$v')),
            ],
            onChanged: readOnly
                ? null
                : (next) {
                    if (next != null) {
                      onChanged(current.copyWith(value: next));
                    }
                  },
          )
        else
          TextFormField(
            key: ValueKey('action-set-val-${current.id}-${current.stream}'),
            initialValue: '${current.value}',
            readOnly: readOnly,
            decoration: const InputDecoration(
              labelText: 'Giá trị SET_VALUE (số / true / false / enum)',
            ),
            onChanged: (raw) => onChanged(
              current.copyWith(
                value: parseRuleScalarInput(
                  raw,
                  preferNumeric:
                      selectedStream?.type == TemplateStreamType.number,
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// Dựng trường nhập số giây chờ cho `WAIT` (`5..600s`).
  Widget _buildWaitFields(WaitAction current) {
    return TextFormField(
      key: ValueKey('action-wait-sec-${current.id}'),
      initialValue: '${current.seconds}',
      readOnly: readOnly,
      keyboardType: TextInputType.number,
      decoration: const InputDecoration(
        labelText: 'Số giây chờ (5–600 giây; tổng ≤ 600s)',
      ),
      onChanged: (raw) {
        final parsed = int.tryParse(raw.trim());
        if (parsed != null) {
          onChanged(current.copyWith(seconds: parsed));
        }
      },
    );
  }

  /// Dựng trường nhập thông điệp cho `NOTIFY` (chỉ tới rule owner, tối đa 500 ký tự).
  Widget _buildNotifyFields(NotifyAction current) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextFormField(
          key: ValueKey('action-notify-msg-${current.id}'),
          initialValue: current.message,
          readOnly: readOnly,
          maxLines: 3,
          decoration: const InputDecoration(
            labelText: 'Nội dung thông báo (NOTIFY)',
            helperText:
                'Chỉ hỗ trợ {{rule.name}} và {{execution.id}}; tối đa 500 ký tự.',
          ),
          onChanged: (val) => onChanged(current.copyWith(message: val)),
        ),
      ],
    );
  }
}
