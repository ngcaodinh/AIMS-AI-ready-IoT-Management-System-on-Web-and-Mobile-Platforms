import 'package:flutter/material.dart';

import '../../../ui/nexa_status_badge.dart';
import '../../devices/data/device_detail_snapshot.dart';
import '../data/rule_draft_models.dart';
import 'rule_ui_helpers.dart';

/// Widget soạn thảo 4 biến thể Trigger v1 (`MANUAL`, `THRESHOLD`, `SCHEDULE`, `CONNECTIVITY`).
class RuleTriggerEditor extends StatelessWidget {
  /// Khởi tạo bộ chỉnh sửa trigger bất biến, tự loại bỏ field cũ khi đổi biến thể.
  /// Input
  /// Param: trigger — biến thể trigger hiện hành trong `working`.
  /// Param: deviceSources — catalog thiết bị đã nạp để chọn stream/device nhanh.
  /// Param: readOnly — khóa chỉnh sửa khi `ARCHIVED` hoặc `schemaVersion != 1`.
  /// Param: onChanged — callback phát `RuleTrigger` mới.
  const RuleTriggerEditor({
    super.key,
    required this.trigger,
    required this.deviceSources,
    required this.readOnly,
    required this.onChanged,
  });

  final RuleTrigger trigger;
  final Map<String, PinnedRuleDeviceSource> deviceSources;
  final bool readOnly;
  final ValueChanged<RuleTrigger> onChanged;

  /// Đổi sang biến thể mới với bộ trường mặc định sạch, không giữ field của biến thể cũ.
  void _switchVariant(String kind) {
    if (readOnly || kind == trigger.type) return;
    final firstDevice =
        deviceSources.values.isNotEmpty ? deviceSources.values.first : null;
    final defaultDeviceId = firstDevice?.deviceId ?? '';
    final readableStreams = _readableStreams(firstDevice);
    final defaultStream =
        readableStreams.isNotEmpty ? readableStreams.first.key : 'temperature';
    switch (kind) {
      case 'MANUAL':
        onChanged(const ManualTrigger());
      case 'THRESHOLD':
        onChanged(
          ThresholdTrigger(
            deviceId: defaultDeviceId,
            stream: defaultStream,
            operator: RuleOperator.gt,
            value: 30,
            clearOperator: RuleOperator.lte,
            clearValue: 28,
            holdSeconds: 0,
          ),
        );
      case 'SCHEDULE':
        onChanged(
          const ScheduleDailyTrigger(timezone: 'Asia/Bangkok', localTime: '09:00'),
        );
      case 'CONNECTIVITY':
        onChanged(
          ConnectivityTrigger(
            deviceId: defaultDeviceId,
            transition: RuleConnectivityTransition.onlineToOffline,
          ),
        );
    }
  }

  /// Lọc danh sách stream đọc được (không bao gồm `WRITE`-only hoặc `STRING`).
  List<PinnedTemplateStream> _readableStreams(PinnedRuleDeviceSource? source) {
    if (source == null) return const [];
    return [
      for (final stream in source.streams)
        if (stream.direction != TemplateStreamDirection.write &&
            stream.type != TemplateStreamType.string)
          stream,
    ];
  }

  /// Dựng giao diện chọn loại trigger và các trường nhập riêng cho từng biến thể.
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Loại Trigger', style: theme.textTheme.titleMedium),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final variant in const [
              (type: 'MANUAL', label: 'MANUAL'),
              (type: 'THRESHOLD', label: 'THRESHOLD'),
              (type: 'SCHEDULE', label: 'SCHEDULE'),
              (type: 'CONNECTIVITY', label: 'CONNECTIVITY'),
            ])
              ChoiceChip(
                key: ValueKey('trigger-type-${variant.type}'),
                label: Text(variant.label),
                selected: trigger.type == variant.type,
                onSelected: readOnly
                    ? null
                    : (_) => _switchVariant(variant.type),
              ),
          ],
        ),
        const SizedBox(height: 14),
        switch (trigger) {
          ManualTrigger() => const NexaInlineBanner(
            title: 'Trigger chạy tay (MANUAL)',
            description:
                'Chỉ kích hoạt khi chạy thủ công (RunNow sau khi publish/enable); không gắn thiết bị ở trigger.',
            tone: NexaStatusTone.info,
            icon: Icons.touch_app_outlined,
          ),
          ConnectivityTrigger(:final deviceId, :final transition) =>
            _buildConnectivityEditor(context, deviceId, transition),
          ThresholdTrigger() => _buildThresholdEditor(
            context,
            trigger as ThresholdTrigger,
          ),
          ScheduleDailyTrigger() ||
          ScheduleWeeklyTrigger() ||
          ScheduleOnceTrigger() => _buildScheduleEditor(context, trigger),
        },
      ],
    );
  }

  /// Dựng trường cấu hình cho `CONNECTIVITY` trigger.
  Widget _buildConnectivityEditor(
    BuildContext context,
    String deviceId,
    RuleConnectivityTransition transition,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _DevicePickerField(
          fieldKey: const ValueKey('trigger-connectivity-device'),
          label: 'Device UUID',
          deviceId: deviceId,
          deviceSources: deviceSources,
          readOnly: readOnly,
          onChanged: (nextId) => onChanged(
            ConnectivityTrigger(deviceId: nextId, transition: transition),
          ),
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<RuleConnectivityTransition>(
          key: const ValueKey('trigger-connectivity-transition'),
          initialValue: transition,
          decoration: const InputDecoration(
            labelText: 'Chiều chuyển kết nối (transition)',
          ),
          items: [
            for (final item in RuleConnectivityTransition.values)
              DropdownMenuItem(value: item, child: Text(item.label)),
          ],
          onChanged: readOnly
              ? null
              : (next) {
                  if (next != null) {
                    onChanged(
                      ConnectivityTrigger(deviceId: deviceId, transition: next),
                    );
                  }
                },
        ),
      ],
    );
  }

  /// Dựng trường cấu hình cho `THRESHOLD` trigger (ngưỡng kích hoạt, ngưỡng giải phóng, holdSeconds).
  Widget _buildThresholdEditor(
    BuildContext context,
    ThresholdTrigger current,
  ) {
    final source =
        deviceSources[current.deviceId.toLowerCase()] ??
        deviceSources[current.deviceId];
    final readable = _readableStreams(source);
    final selectedStream = readable.cast<PinnedTemplateStream?>().firstWhere(
      (s) => s?.key == current.stream,
      orElse: () => null,
    );
    final numericStream = selectedStream?.type == TemplateStreamType.number;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _DevicePickerField(
          fieldKey: const ValueKey('trigger-threshold-device'),
          label: 'Device UUID (nguồn đo)',
          deviceId: current.deviceId,
          deviceSources: deviceSources,
          readOnly: readOnly,
          onChanged: (nextId) {
            final nextSource =
                deviceSources[nextId.toLowerCase()] ?? deviceSources[nextId];
            final nextStreams = _readableStreams(nextSource);
            final nextStream = nextStreams.isNotEmpty
                ? nextStreams.first.key
                : current.stream;
            onChanged(
              current.copyWith(deviceId: nextId, stream: nextStream),
            );
          },
        ),
        const SizedBox(height: 12),
        if (readable.isNotEmpty)
          DropdownButtonFormField<String>(
            key: const ValueKey('trigger-threshold-stream-select'),
            initialValue: readable.any((s) => s.key == current.stream)
                ? current.stream
                : null,
            decoration: const InputDecoration(labelText: 'Stream đọc được'),
            items: [
              for (final s in readable)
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
            key: ValueKey('trigger-threshold-stream-${current.stream}'),
            initialValue: current.stream,
            readOnly: readOnly,
            decoration: const InputDecoration(labelText: 'Stream key'),
            onChanged: (val) => onChanged(current.copyWith(stream: val.trim())),
          ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: DropdownButtonFormField<RuleOperator>(
                key: const ValueKey('trigger-threshold-op'),
                initialValue: current.operator,
                decoration: const InputDecoration(labelText: 'Toán tử kích hoạt'),
                items: [
                  for (final op in RuleOperator.values)
                    DropdownMenuItem(
                      value: op,
                      child: Text('${op.wireValue} (${op.symbol})'),
                    ),
                ],
                onChanged: readOnly
                    ? null
                    : (next) {
                        if (next != null) {
                          onChanged(current.copyWith(operator: next));
                        }
                      },
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextFormField(
                key: ValueKey(
                  'trigger-threshold-val-${current.deviceId}-${current.stream}',
                ),
                initialValue: '${current.value}',
                readOnly: readOnly,
                decoration: const InputDecoration(labelText: 'Giá trị kích hoạt'),
                onChanged: (raw) => onChanged(
                  current.copyWith(
                    value: parseRuleScalarInput(
                      raw,
                      preferNumeric: numericStream,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: DropdownButtonFormField<RuleOperator>(
                key: const ValueKey('trigger-threshold-clear-op'),
                initialValue: current.clearOperator,
                decoration: const InputDecoration(labelText: 'Toán tử giải phóng'),
                items: [
                  for (final op in RuleOperator.values)
                    DropdownMenuItem(
                      value: op,
                      child: Text('${op.wireValue} (${op.symbol})'),
                    ),
                ],
                onChanged: readOnly
                    ? null
                    : (next) {
                        if (next != null) {
                          onChanged(current.copyWith(clearOperator: next));
                        }
                      },
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextFormField(
                key: ValueKey(
                  'trigger-threshold-clear-val-${current.deviceId}-${current.stream}',
                ),
                initialValue: '${current.clearValue}',
                readOnly: readOnly,
                decoration: const InputDecoration(labelText: 'Giá trị giải phóng'),
                onChanged: (raw) => onChanged(
                  current.copyWith(
                    clearValue: parseRuleScalarInput(
                      raw,
                      preferNumeric: numericStream,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        TextFormField(
          key: ValueKey('trigger-threshold-hold-${current.deviceId}'),
          initialValue: '${current.holdSeconds}',
          readOnly: readOnly,
          keyboardType: TextInputType.number,
          decoration: const InputDecoration(
            labelText: 'Thời gian giữ (holdSeconds, 0–300s)',
          ),
          onChanged: (raw) {
            final parsed = int.tryParse(raw.trim());
            if (parsed != null) {
              onChanged(current.copyWith(holdSeconds: parsed));
            }
          },
        ),
      ],
    );
  }

  /// Dựng trường cấu hình cho `SCHEDULE` trigger (`ONCE`, `DAILY`, `WEEKLY`).
  Widget _buildScheduleEditor(BuildContext context, RuleTrigger current) {
    const defaultDate = '2027-01-01';
    const defaultWeekdays = [1];
    switch (current) {
      case ScheduleDailyTrigger(:final timezone, :final localTime):
        return _scheduleFields(
          context,
          mode: RuleScheduleMode.daily,
          timezone: timezone,
          localTime: localTime,
          date: defaultDate,
          weekdays: defaultWeekdays,
        );
      case ScheduleWeeklyTrigger(
        :final timezone,
        :final localTime,
        :final weekdays,
      ):
        return _scheduleFields(
          context,
          mode: RuleScheduleMode.weekly,
          timezone: timezone,
          localTime: localTime,
          date: defaultDate,
          weekdays: weekdays,
        );
      case ScheduleOnceTrigger(:final timezone, :final localTime, :final date):
        return _scheduleFields(
          context,
          mode: RuleScheduleMode.once,
          timezone: timezone,
          localTime: localTime,
          date: date,
          weekdays: defaultWeekdays,
        );
      default:
        return const SizedBox.shrink();
    }
  }

  /// Dựng các input chi tiết của `SCHEDULE` theo mode hiện hành.
  Widget _scheduleFields(
    BuildContext context, {
    required RuleScheduleMode mode,
    required String timezone,
    required String localTime,
    required String date,
    required List<int> weekdays,
  }) {
    /// Phát trigger SCHEDULE mới theo mode đang chọn mà không giữ field thừa của mode khác.
    void emitSchedule({
      RuleScheduleMode? nextMode,
      String? nextTz,
      String? nextTime,
      String? nextDate,
      List<int>? nextWeekdays,
    }) {
      final targetMode = nextMode ?? mode;
      final tz = nextTz ?? timezone;
      final time = nextTime ?? localTime;
      switch (targetMode) {
        case RuleScheduleMode.daily:
          onChanged(ScheduleDailyTrigger(timezone: tz, localTime: time));
        case RuleScheduleMode.weekly:
          onChanged(
            ScheduleWeeklyTrigger(
              timezone: tz,
              localTime: time,
              weekdays: nextWeekdays ?? weekdays,
            ),
          );
        case RuleScheduleMode.once:
          onChanged(
            ScheduleOnceTrigger(
              timezone: tz,
              localTime: time,
              date: nextDate ?? date,
            ),
          );
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<RuleScheduleMode>(
          key: const ValueKey('trigger-schedule-mode'),
          initialValue: mode,
          decoration: const InputDecoration(labelText: 'Chế độ lịch (mode)'),
          items: [
            for (final item in RuleScheduleMode.values)
              DropdownMenuItem(value: item, child: Text(item.label)),
          ],
          onChanged: readOnly
              ? null
              : (next) {
                  if (next != null) emitSchedule(nextMode: next);
                },
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: TextFormField(
                key: ValueKey('trigger-schedule-tz-${mode.wireValue}'),
                initialValue: timezone,
                readOnly: readOnly,
                decoration: const InputDecoration(
                  labelText: 'IANA Timezone (ví dụ Asia/Bangkok)',
                ),
                onChanged: (val) => emitSchedule(nextTz: val.trim()),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextFormField(
                key: ValueKey('trigger-schedule-time-${mode.wireValue}'),
                initialValue: localTime,
                readOnly: readOnly,
                decoration: const InputDecoration(
                  labelText: 'Giờ chạy (HH:mm)',
                ),
                onChanged: (val) => emitSchedule(nextTime: val.trim()),
              ),
            ),
          ],
        ),
        if (mode == RuleScheduleMode.once) ...[
          const SizedBox(height: 12),
          TextFormField(
            key: const ValueKey('trigger-schedule-date'),
            initialValue: date,
            readOnly: readOnly,
            decoration: const InputDecoration(
              labelText: 'Ngày chạy (YYYY-MM-DD)',
            ),
            onChanged: (val) => emitSchedule(nextDate: val.trim()),
          ),
        ],
        if (mode == RuleScheduleMode.weekly) ...[
          const SizedBox(height: 12),
          const Text('Ngày trong tuần (0 = Chủ nhật .. 6 = Thứ bảy)'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final day in ruleWeekdayOptions)
                FilterChip(
                  key: ValueKey('trigger-schedule-day-${day.value}'),
                  label: Text(day.label),
                  selected: weekdays.contains(day.value),
                  onSelected: readOnly
                      ? null
                      : (selected) {
                          final next = {...weekdays};
                          if (selected) {
                            next.add(day.value);
                          } else if (next.length > 1) {
                            next.remove(day.value);
                          }
                          final sorted = next.toList()..sort();
                          emitSchedule(nextWeekdays: sorted);
                        },
                ),
            ],
          ),
        ],
      ],
    );
  }
}

/// Trường nhập/chọn UUID thiết bị từ danh mục đã nạp hoặc gõ trực tiếp.
class _DevicePickerField extends StatelessWidget {
  const _DevicePickerField({
    required this.fieldKey,
    required this.label,
    required this.deviceId,
    required this.deviceSources,
    required this.readOnly,
    required this.onChanged,
  });

  final Key fieldKey;
  final String label;
  final String deviceId;
  final Map<String, PinnedRuleDeviceSource> deviceSources;
  final bool readOnly;
  final ValueChanged<String> onChanged;

  /// Dựng dropdown khi catalog có thiết bị hoặc TextFormField UUID khi chưa có.
  @override
  Widget build(BuildContext context) {
    final sources = deviceSources.values.toList();
    final matched = sources.any(
      (item) => item.deviceId.toLowerCase() == deviceId.toLowerCase(),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (sources.isNotEmpty) ...[
          DropdownButtonFormField<String>(
            key: fieldKey,
            initialValue: matched
                ? sources
                      .firstWhere(
                        (item) =>
                            item.deviceId.toLowerCase() ==
                            deviceId.toLowerCase(),
                      )
                      .deviceId
                : null,
            decoration: InputDecoration(labelText: label),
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
                : (next) {
                    if (next != null) onChanged(next);
                  },
          ),
          const SizedBox(height: 8),
        ],
        TextFormField(
          key: ValueKey('raw-${fieldKey.toString()}-$deviceId'),
          initialValue: deviceId,
          readOnly: readOnly,
          decoration: InputDecoration(
            labelText: sources.isNotEmpty ? '$label (nhập tay)' : label,
          ),
          onChanged: (val) => onChanged(val.trim()),
        ),
      ],
    );
  }
}
