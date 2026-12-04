import 'package:flutter/material.dart';

import '../../../ui/nexa_auth_theme.dart';
import '../../../ui/nexa_status_badge.dart';
import '../../devices/data/device_detail_snapshot.dart';
import '../data/rule_draft_models.dart';
import '../data/rule_draft_validator.dart';
import 'rule_ui_helpers.dart';

/// Bộ soạn thảo cây điều kiện AST `AND`/`OR` tối đa 2 tầng nhóm và 8 lá (`VALUE`, `DEVICE_STATE`, `TIME_WINDOW`).
class RuleConditionEditor extends StatelessWidget {
  /// Khởi tạo editor bất biến cho cây điều kiện gốc.
  /// Input
  /// Param: root — nhóm điều kiện gốc (`depth = 1`).
  /// Param: deviceSources — catalog thiết bị đã nạp.
  /// Param: readOnly — khóa thao tác khi `ARCHIVED` hoặc `schemaVersion != 1`.
  /// Param: onChanged — callback trả về cây `RuleConditionGroup` mới.
  const RuleConditionEditor({
    super.key,
    required this.root,
    required this.deviceSources,
    required this.readOnly,
    required this.onChanged,
  });

  final RuleConditionGroup root;
  final Map<String, PinnedRuleDeviceSource> deviceSources;
  final bool readOnly;
  final ValueChanged<RuleConditionGroup> onChanged;

  /// Dựng nhóm gốc kèm bộ đếm số lá `X / 8` và giới hạn tầng nhóm `<= 2`.
  @override
  Widget build(BuildContext context) {
    final leafCount = countConditionLeaves(root);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            NexaStatusBadge(
              label: 'Lá điều kiện: $leafCount / $maxRuleConditionLeaves',
              tone: leafCount > maxRuleConditionLeaves
                  ? NexaStatusTone.danger
                  : NexaStatusTone.info,
              icon: Icons.account_tree_outlined,
            ),
            const NexaStatusBadge(
              label: 'Tối đa 2 tầng AND/OR',
              tone: NexaStatusTone.neutral,
            ),
          ],
        ),
        const SizedBox(height: 12),
        _ConditionGroupCard(
          group: root,
          depth: 1,
          totalLeafCount: leafCount,
          deviceSources: deviceSources,
          readOnly: readOnly,
          pathPrefix: 'root',
          onChanged: onChanged,
        ),
      ],
    );
  }
}

/// Thẻ hiển thị và chỉnh sửa một nhóm `AND`/`OR` tại `depth` 1 hoặc 2.
class _ConditionGroupCard extends StatelessWidget {
  const _ConditionGroupCard({
    required this.group,
    required this.depth,
    required this.totalLeafCount,
    required this.deviceSources,
    required this.readOnly,
    required this.pathPrefix,
    required this.onChanged,
    this.onRemoveSelf,
  });

  final RuleConditionGroup group;
  final int depth;
  final int totalLeafCount;
  final Map<String, PinnedRuleDeviceSource> deviceSources;
  final bool readOnly;
  final String pathPrefix;
  final ValueChanged<RuleConditionGroup> onChanged;
  final VoidCallback? onRemoveSelf;

  /// Tạo node mặc định mới khi người dùng bấm thêm lá hoặc nhóm con.
  RuleConditionLeaf _defaultLeaf(String kind) {
    final firstDevice =
        deviceSources.values.isNotEmpty ? deviceSources.values.first : null;
    final defaultDeviceId = firstDevice?.deviceId ?? '';
    final readableStreams = [
      if (firstDevice != null)
        for (final stream in firstDevice.streams)
          if (stream.direction != TemplateStreamDirection.write &&
              stream.type != TemplateStreamType.string)
            stream,
    ];
    final defaultStream =
        readableStreams.isNotEmpty ? readableStreams.first.key : 'temperature';
    return switch (kind) {
      'DEVICE_STATE' => DeviceStateConditionLeaf(
        deviceId: defaultDeviceId,
        operator: RuleEqualityOperator.eq,
        value: RuleDeviceStateValue.online,
      ),
      'TIME_WINDOW' => TimeWindowConditionLeaf(
        timezone: 'Asia/Bangkok',
        start: '08:00',
        end: '18:00',
        weekdays: const [1, 2, 3, 4, 5],
      ),
      _ => ValueConditionLeaf(
        deviceId: defaultDeviceId,
        stream: defaultStream,
        operator: RuleOperator.gte,
        value: 0,
      ),
    };
  }

  /// Thay thế phần tử tại chỉ số `index` bằng nút mới.
  void _replaceChild(int index, RuleConditionNode nextChild) {
    final next = [...group.children];
    next[index] = nextChild;
    onChanged(group.copyWith(children: next));
  }

  /// Xóa phần tử tại chỉ số `index`.
  void _removeChild(int index) {
    final next = [...group.children]..removeAt(index);
    onChanged(group.copyWith(children: next));
  }

  /// Thêm một lá mới vào cuối nhóm hiện tại nếu chưa vượt giới hạn 8 lá.
  void _addLeaf(String kind) {
    if (readOnly || totalLeafCount >= maxRuleConditionLeaves) return;
    onChanged(
      group.copyWith(children: [...group.children, _defaultLeaf(kind)]),
    );
  }

  /// Thêm một nhóm con `OR` kèm 1 lá mặc định ở tầng 2 (`depth == 1` mới được phép).
  void _addNestedGroup() {
    if (readOnly ||
        depth >= maxRuleConditionDepth ||
        totalLeafCount >= maxRuleConditionLeaves) {
      return;
    }
    final childGroup = RuleConditionGroup(
      op: RuleLogicalOp.or,
      children: [_defaultLeaf('VALUE')],
    );
    onChanged(group.copyWith(children: [...group.children, childGroup]));
  }

  /// Dựng card nhóm điều kiện kèm các nút thêm lá/nhóm con có kiểm giới hạn.
  @override
  Widget build(BuildContext context) {
    final tokens = NexaAuthTokens.of(context);
    final canAddLeaf = !readOnly && totalLeafCount < maxRuleConditionLeaves;
    final canAddGroup = canAddLeaf && depth < maxRuleConditionDepth;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: tokens.surfaceAlt,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: tokens.line),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                depth == 1 ? 'Nhóm gốc (Tầng 1)' : 'Nhóm con (Tầng 2)',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              SegmentedButton<RuleLogicalOp>(
                key: ValueKey('cond-op-$pathPrefix'),
                segments: const [
                  ButtonSegment(value: RuleLogicalOp.and, label: Text('AND')),
                  ButtonSegment(value: RuleLogicalOp.or, label: Text('OR')),
                ],
                selected: {group.op},
                onSelectionChanged: readOnly
                    ? null
                    : (selection) {
                        if (selection.isNotEmpty) {
                          onChanged(group.copyWith(op: selection.first));
                        }
                      },
              ),
              if (onRemoveSelf != null && !readOnly)
                TextButton.icon(
                  onPressed: onRemoveSelf,
                  icon: const Icon(Icons.delete_outline_rounded, size: 18),
                  label: const Text('Xóa nhóm'),
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (group.children.isEmpty)
            Text(
              group.op == RuleLogicalOp.and
                  ? 'Nhóm AND rỗng biểu diễn điều kiện luôn đúng (TRUE).'
                  : 'Nhóm OR rỗng không hợp lệ; hãy thêm ít nhất 1 điều kiện.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          for (var i = 0; i < group.children.length; i++) ...[
            const SizedBox(height: 10),
            switch (group.children[i]) {
              RuleConditionGroup() => _ConditionGroupCard(
                group: group.children[i] as RuleConditionGroup,
                depth: depth + 1,
                totalLeafCount: totalLeafCount,
                deviceSources: deviceSources,
                readOnly: readOnly,
                pathPrefix: '$pathPrefix-$i',
                onChanged: (nextGroup) => _replaceChild(i, nextGroup),
                onRemoveSelf: () => _removeChild(i),
              ),
              RuleConditionLeaf() => _ConditionLeafCard(
                leaf: group.children[i] as RuleConditionLeaf,
                leafKeyPrefix: '$pathPrefix-$i',
                deviceSources: deviceSources,
                readOnly: readOnly,
                onChanged: (nextLeaf) => _replaceChild(i, nextLeaf),
                onRemove: () => _removeChild(i),
              ),
            },
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                key: ValueKey('cond-add-value-$pathPrefix'),
                onPressed: canAddLeaf ? () => _addLeaf('VALUE') : null,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 44),
                ),
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('+ VALUE'),
              ),
              OutlinedButton.icon(
                key: ValueKey('cond-add-state-$pathPrefix'),
                onPressed: canAddLeaf ? () => _addLeaf('DEVICE_STATE') : null,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 44),
                ),
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('+ DEVICE_STATE'),
              ),
              OutlinedButton.icon(
                key: ValueKey('cond-add-window-$pathPrefix'),
                onPressed: canAddLeaf ? () => _addLeaf('TIME_WINDOW') : null,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 44),
                ),
                icon: const Icon(Icons.add_rounded, size: 18),
                label: const Text('+ TIME_WINDOW'),
              ),
              if (depth < maxRuleConditionDepth)
                OutlinedButton.icon(
                  key: ValueKey('cond-add-group-$pathPrefix'),
                  onPressed: canAddGroup ? _addNestedGroup : null,
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 44),
                  ),
                  icon: const Icon(Icons.folder_outlined, size: 18),
                  label: const Text('+ Nhóm AND/OR'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Thẻ chỉnh sửa một lá điều kiện (`VALUE`, `DEVICE_STATE`, hoặc `TIME_WINDOW`).
class _ConditionLeafCard extends StatelessWidget {
  const _ConditionLeafCard({
    required this.leaf,
    required this.leafKeyPrefix,
    required this.deviceSources,
    required this.readOnly,
    required this.onChanged,
    required this.onRemove,
  });

  final RuleConditionLeaf leaf;
  final String leafKeyPrefix;
  final Map<String, PinnedRuleDeviceSource> deviceSources;
  final bool readOnly;
  final ValueChanged<RuleConditionLeaf> onChanged;
  final VoidCallback onRemove;

  /// Dựng card lá tương ứng với biến thể hiện hành.
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final tokens = NexaAuthTokens.of(context);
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
          Row(
            children: [
              NexaStatusBadge(label: leaf.type, tone: NexaStatusTone.info),
              const Spacer(),
              if (!readOnly)
                IconButton(
                  key: ValueKey('cond-remove-$leafKeyPrefix'),
                  tooltip: 'Xóa điều kiện',
                  constraints: const BoxConstraints(
                    minWidth: 44,
                    minHeight: 44,
                  ),
                  onPressed: onRemove,
                  icon: const Icon(Icons.delete_outline_rounded),
                ),
            ],
          ),
          const SizedBox(height: 8),
          switch (leaf) {
            ValueConditionLeaf() => _buildValueLeaf(
              leaf as ValueConditionLeaf,
            ),
            DeviceStateConditionLeaf() => _buildDeviceStateLeaf(
              leaf as DeviceStateConditionLeaf,
            ),
            TimeWindowConditionLeaf() => _buildTimeWindowLeaf(
              leaf as TimeWindowConditionLeaf,
            ),
          },
        ],
      ),
    );
  }

  /// Dựng các trường nhập cho lá `VALUE`.
  Widget _buildValueLeaf(ValueConditionLeaf current) {
    final source =
        deviceSources[current.deviceId.toLowerCase()] ??
        deviceSources[current.deviceId];
    final readable = [
      if (source != null)
        for (final s in source.streams)
          if (s.direction != TemplateStreamDirection.write &&
              s.type != TemplateStreamType.string)
            s,
    ];
    final selectedStream = readable.cast<PinnedTemplateStream?>().firstWhere(
      (s) => s?.key == current.stream,
      orElse: () => null,
    );
    final numericStream = selectedStream?.type == TemplateStreamType.number;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextFormField(
          key: ValueKey('cond-val-dev-$leafKeyPrefix-${current.deviceId}'),
          initialValue: current.deviceId,
          readOnly: readOnly,
          decoration: const InputDecoration(labelText: 'Device UUID'),
          onChanged: (val) => onChanged(current.copyWith(deviceId: val.trim())),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: TextFormField(
                key: ValueKey('cond-val-stream-$leafKeyPrefix-${current.stream}'),
                initialValue: current.stream,
                readOnly: readOnly,
                decoration: const InputDecoration(labelText: 'Stream'),
                onChanged: (val) =>
                    onChanged(current.copyWith(stream: val.trim())),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: DropdownButtonFormField<RuleOperator>(
                key: ValueKey('cond-val-op-$leafKeyPrefix'),
                initialValue: current.operator,
                decoration: const InputDecoration(labelText: 'Toán tử'),
                items: [
                  for (final op in RuleOperator.values)
                    DropdownMenuItem(value: op, child: Text(op.wireValue)),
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
          ],
        ),
        const SizedBox(height: 10),
        TextFormField(
          key: ValueKey('cond-val-lit-$leafKeyPrefix-${current.stream}'),
          initialValue: '${current.value}',
          readOnly: readOnly,
          decoration: const InputDecoration(labelText: 'Giá trị so sánh'),
          onChanged: (raw) => onChanged(
            current.copyWith(
              value: parseRuleScalarInput(raw, preferNumeric: numericStream),
            ),
          ),
        ),
      ],
    );
  }

  /// Dựng các trường nhập cho lá `DEVICE_STATE`.
  Widget _buildDeviceStateLeaf(DeviceStateConditionLeaf current) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextFormField(
          key: ValueKey('cond-state-dev-$leafKeyPrefix-${current.deviceId}'),
          initialValue: current.deviceId,
          readOnly: readOnly,
          decoration: const InputDecoration(labelText: 'Device UUID'),
          onChanged: (val) => onChanged(current.copyWith(deviceId: val.trim())),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: DropdownButtonFormField<RuleEqualityOperator>(
                key: ValueKey('cond-state-op-$leafKeyPrefix'),
                initialValue: current.operator,
                decoration: const InputDecoration(labelText: 'Toán tử'),
                items: [
                  for (final op in RuleEqualityOperator.values)
                    DropdownMenuItem(value: op, child: Text(op.wireValue)),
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
            const SizedBox(width: 8),
            Expanded(
              child: DropdownButtonFormField<RuleDeviceStateValue>(
                key: ValueKey('cond-state-val-$leafKeyPrefix'),
                initialValue: current.value,
                decoration: const InputDecoration(labelText: 'Trạng thái'),
                items: [
                  for (final v in RuleDeviceStateValue.values)
                    DropdownMenuItem(value: v, child: Text(v.wireValue)),
                ],
                onChanged: readOnly
                    ? null
                    : (next) {
                        if (next != null) {
                          onChanged(current.copyWith(value: next));
                        }
                      },
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// Dựng các trường nhập cho lá `TIME_WINDOW`.
  Widget _buildTimeWindowLeaf(TimeWindowConditionLeaf current) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextFormField(
          key: ValueKey('cond-tw-tz-$leafKeyPrefix-${current.timezone}'),
          initialValue: current.timezone,
          readOnly: readOnly,
          decoration: const InputDecoration(labelText: 'IANA Timezone'),
          onChanged: (val) => onChanged(current.copyWith(timezone: val.trim())),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: TextFormField(
                key: ValueKey('cond-tw-start-$leafKeyPrefix-${current.start}'),
                initialValue: current.start,
                readOnly: readOnly,
                decoration: const InputDecoration(labelText: 'Bắt đầu (HH:mm)'),
                onChanged: (val) =>
                    onChanged(current.copyWith(start: val.trim())),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextFormField(
                key: ValueKey('cond-tw-end-$leafKeyPrefix-${current.end}'),
                initialValue: current.end,
                readOnly: readOnly,
                decoration: const InputDecoration(labelText: 'Kết thúc (HH:mm)'),
                onChanged: (val) => onChanged(current.copyWith(end: val.trim())),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final day in ruleWeekdayOptions)
              FilterChip(
                key: ValueKey('cond-tw-day-$leafKeyPrefix-${day.value}'),
                label: Text(day.label),
                selected: current.weekdays.contains(day.value),
                onSelected: readOnly
                    ? null
                    : (selected) {
                        final next = {...current.weekdays};
                        if (selected) {
                          next.add(day.value);
                        } else if (next.length > 1) {
                          next.remove(day.value);
                        }
                        final sorted = next.toList()..sort();
                        onChanged(current.copyWith(weekdays: sorted));
                      },
              ),
          ],
        ),
      ],
    );
  }
}
