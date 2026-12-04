import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nexa_iot/features/dashboards/data/dashboard_detail.dart';

typedef JsonObject = Map<String, Object?>;

const stagedFixture = '.dart_tool/batch1-021a-v012/dashboard.v1.json';
const sharedFixture = '../contracts/fixtures/api/dashboard.v1.json';

/// Dựng hình dạng wire trong test để phát hiện mất field qua model production.
/// Input
/// Param: widget — widget đã đọc bằng parser production.
JsonObject widgetFields(DashboardWidget widget) {
  final config = switch (widget.config) {
    null => null,
    DashboardEmptyConfig() => <String, Object?>{},
    DashboardGaugeConfig(:final min, :final max) => {'min': min, 'max': max},
    DashboardStatusConfig(:final source) => {
      'source': source.name.toUpperCase(),
    },
    DashboardButtonConfig(:final value) => {'value': value},
    DashboardChartConfig(
      :final windowSeconds,
      :final resolution,
      :final aggregate,
    ) =>
      {
        if (windowSeconds != null) 'windowSeconds': windowSeconds,
        if (resolution != null) 'resolution': resolution.name.toUpperCase(),
        if (aggregate != null) 'aggregate': aggregate.name,
      },
  };
  final layout = widget.layout;
  final binding = widget.binding;
  return {
    'id': widget.id,
    'type': widget.type == DashboardWidgetType.switchControl
        ? 'SWITCH'
        : widget.type.name.toUpperCase(),
    'binding': {
      'deviceId': binding.deviceId,
      if (binding.stream != null) 'stream': binding.stream,
    },
    'layout': {'x': layout.x, 'y': layout.y, 'w': layout.w, 'h': layout.h},
    'mobileOrder': widget.mobileOrder,
    if (config != null) 'config': config,
  };
}

/// Ghép các biến thể widget vào DTO gốc để mọi ca lỗi kiểm cả dashboard.
/// Input
/// Param: detail — metadata hợp lệ từ fixture detail.
/// Param: widgets — widget gốc hoặc biến thể dùng cho test.
JsonObject withWidgets(JsonObject detail, List<Object?> widgets) => {
  ...detail,
  'widgets': widgets,
};

/// Kiểm kiểu kết quả fallback thay vì đọc widget từ cấu hình không hợp lệ.
/// Input
/// Param: value — input JSON của ca kiểm.
/// Param: reason — lý do fallback mong đợi.
/// Param: scenario — tên ca dùng để chẩn đoán lỗi test.
void expectFallback(
  Object? value,
  DashboardFallbackReason reason,
  String scenario,
) {
  expect(
    DashboardReadResult.fromJson(value),
    isA<DashboardReadOnly>().having(
      /// Đọc nguyên nhân an toàn do parser xuất ra.
      (fallback) => fallback.reason,
      'reason',
      reason,
    ),
    reason: scenario,
  );
}

/// Chạy UT-APPDASH-001/002 qua parser production với fixture đúng bản pin.
void main() {
  test(
    'UT-APPDASH-002 rejects invalid roots and separates unsupported versions',

    /// Kiểm fallback cơ bản ngay cả khi checkout chưa có fixture tích hợp.
    () {
      expectFallback(
        null,
        DashboardFallbackReason.malformedConfiguration,
        'null root',
      );
      expectFallback(
        [],
        DashboardFallbackReason.malformedConfiguration,
        'array root',
      );
      expectFallback(
        {'schemaVersion': '1'},
        DashboardFallbackReason.malformedConfiguration,
        'string version',
      );
      expectFallback(
        {'schemaVersion': 2},
        DashboardFallbackReason.unsupportedSchema,
        'future version',
      );
    },
  );

  // Checkout tích hợp dùng fixture chuẩn. C: checkout riêng có thể stage bản pin vào .dart_tool.
  final archived = File(stagedFixture);
  final fixtureFile = archived.existsSync() ? archived : File(sharedFixture);
  if (!fixtureFile.existsSync()) {
    test(
      'UT-APPDASH-001/002 require pinned dashboard fixture',

      /// Báo thiếu fixture rõ ràng trong checkout chưa tích hợp contract.
      () {},
      skip: 'Stage v0.1.2 dashboard.v1.json at $stagedFixture',
    );
    return;
  }
  final fixture = jsonDecode(fixtureFile.readAsStringSync()) as JsonObject;
  final examples = {
    for (final example
        in (fixture['examples'] as List<Object?>).cast<JsonObject>())
      example['name'] as String: example,
  };
  final detail =
      examples['six-widgets-sparse-mobile-order']!['payload'] as JsonObject;
  final original = (detail['widgets'] as List<Object?>).cast<JsonObject>();
  final byId = {for (final widget in original) widget['id']: widget};
  final expectedIds = (fixture['expectedMobileWidgetIds'] as List<Object?>)
      .cast<String>();
  final expectedOrders = (fixture['expectedMobileWidgetOrder'] as List<Object?>)
      .cast<int>();
  final candidateChecks = (fixture['candidateChecks'] as List<Object?>)
      .cast<JsonObject>();

  test(
    'UT-APPDASH-001 preserves canonical metadata and all six sparse widgets',

    /// Đối chiếu snapshot immutable với đúng DTO pin, kể cả binding và layout Web.
    () {
      expect(fixture['contractVersion'], '0.1.2');
      final parsed = DashboardReadResult.fromJson(detail) as DashboardDetail;
      final widgets = [
        for (final widget in parsed.widgets) widgetFields(widget),
      ];
      expect(
        {
          'id': parsed.id,
          'workspaceId': parsed.workspaceId,
          'ownerId': parsed.ownerId,
          'name': parsed.name,
          'schemaVersion': parsed.schemaVersion,
          'revision': parsed.revision,
          'createdAt': parsed.createdAt,
          'updatedAt': parsed.updatedAt,
          'widgets': widgets,
        },
        {
          ...detail,
          'widgets': [for (final id in expectedIds) byId[id]],
        },
      );
      expect([
        for (final widget in parsed.widgets) widget.mobileOrder,
      ], expectedOrders);
      expect(expectedOrders, [2, 4, 8, 10, 15, 20]);
      expect(
        parsed.widgets
            .map(
              /// Đối chiếu đủ sáu loại trong snapshot đã giải mã.
              (widget) => widget.type,
            )
            .toSet(),
        DashboardWidgetType.values.toSet(),
      );
      expect(
        /// Thử sửa danh sách để bảo đảm caller không thể làm hỏng thứ tự đã kiểm.
        () => parsed.widgets.clear(),
        throwsUnsupportedError,
      );

      final presence = parsed.widgets[2];
      expect(presence.binding.stream, isNull);
      expect(
        (presence.config as DashboardStatusConfig).source,
        DashboardStatusSource.presence,
      );
      final stream =
          examples['status-stream-default']!['payload'] as JsonObject;
      final streamDetail = DashboardReadResult.fromJson(
        withWidgets(detail, [stream]),
      ) as DashboardDetail;
      expect(widgetFields(streamDetail.widgets.single), stream);
      expect(streamDetail.widgets.single.binding.stream, isNotEmpty);
      expect(
        (parsed.widgets.last.config as DashboardButtonConfig).value,
        isFalse,
      );
      final empty = DashboardReadResult.fromJson(
        examples['empty-dashboard']!['payload'],
      ) as DashboardDetail;
      expect(empty.widgets, isEmpty);
    },
  );

  test(
    'UT-APPDASH-001 preserves valid v1 field variants and wire timestamp precision',

    /// Kiểm shape hợp lệ ngoài ví dụ chính, gồm UUID rộng, zero và config rỗng/vắng.
    () {
      final variant = {
        ...withWidgets(detail, [
          {...byId['gauge']!, 'config': <String, Object?>{}},
          {
            ...byId['chart']!,
            'config': {'resolution': 'RAW'},
          },
          {
            ...byId['button']!,
            'config': {'value': 0},
          },
        ]),
        'revision': 9007199254740991,
        'id': '00000000-0000-0000-0000-000000000000',
        'updatedAt': '2026-09-22T03:00:00.123456789Z',
      };
      final parsed = DashboardReadResult.fromJson(variant) as DashboardDetail;
      expect(parsed.id, variant['id']);
      expect(parsed.revision, variant['revision']);
      expect(parsed.updatedAt, variant['updatedAt']);
      expect(parsed.widgets.first.config, isA<DashboardEmptyConfig>());
      final raw = parsed.widgets[1].config as DashboardChartConfig;
      expect(raw.resolution, DashboardChartResolution.raw);
      expect(raw.aggregate, isNull);
      expect((parsed.widgets.last.config as DashboardButtonConfig).value, 0);
      const digits = '123456789';
      for (var length = 1; length <= digits.length; length++) {
        final timestamp = '2024-02-29T23:59:59.${digits.substring(0, length)}Z';
        final result = DashboardReadResult.fromJson({
          ...variant,
          'createdAt': '0001-01-01T00:00:00Z',
          'updatedAt': timestamp,
        }) as DashboardDetail;
        expect(result.createdAt, '0001-01-01T00:00:00Z');
        expect(result.updatedAt, timestamp);
      }
    },
  );

  test(
    'UT-APPDASH-002 honors changed sparse order and preserves stable widget identity',

    /// Đổi thứ tự ở revision mới và giữ các field còn lại của từng widget.
    () {
      final reordered = [
        for (final widget in original)
          {...widget, 'mobileOrder': 20 - (widget['mobileOrder'] as int)},
      ];
      final updated = {...withWidgets(detail, reordered), 'revision': 2};
      final parsed = DashboardReadResult.fromJson(updated) as DashboardDetail;
      expect(parsed.revision, 2);
      final updatedById = {
        for (final widget in reordered) widget['id']: widget,
      };
      expect(
        [for (final widget in parsed.widgets) widgetFields(widget)],
        [for (final id in expectedIds.reversed) updatedById[id]],
      );
    },
  );

  test(
    'UT-APPDASH-002 rejects malformed whole dashboards and unsupported detail',

    /// Đưa ví dụ âm và invariant liên widget qua parser production, không qua prototype.
    () {
      expectFallback(
        examples['unsupported-version']!['payload'],
        DashboardFallbackReason.unsupportedSchema,
        'unsupported-version',
      );
      final malformed = <String, JsonObject>{
        'missing root id': {...detail}..remove('id'),
        'missing widget id': withWidgets(detail, [
          {...original.first}..remove('id'),
        ]),
        'unknown root field': {...detail, 'extra': false},
        'timestamp overflow': {...detail, 'createdAt': '2026-02-30T03:00:00Z'},
        'revision overflow': {...detail, 'revision': 9007199254740992},
        'widget order overflow': withWidgets(detail, [
          {...original.first, 'mobileOrder': 2147483648},
        ]),
        'null config': withWidgets(detail, [
          {...original.first, 'config': null},
        ]),
      };
      for (final entry in examples.entries) {
        final example = entry.value;
        if (example['definition'] == 'Widget' && example['valid'] == false) {
          malformed[entry.key] = withWidgets(detail, [example['payload']]);
        }
      }
      for (final candidate in candidateChecks) {
        if (candidate['expectedReaderEffect'] == 'WHOLE_DASHBOARD_READ_ONLY') {
          malformed[candidate['reason'] as String] = withWidgets(
            detail,
            candidate['widgets'] as List<Object?>,
          );
        }
      }
      for (final entry in malformed.entries) {
        expectFallback(
          entry.value,
          DashboardFallbackReason.malformedConfiguration,
          entry.key,
        );
      }
    },
  );

  for (final invalidTimestamp in const {
    'year zero': '0000-01-01T00:00:00Z',
    'leap second': '2021-02-28T23:59:60Z',
  }.entries) {
    test(
      'UT-APPDASH-002 A021-TS-01 rejects ${invalidTimestamp.key}',

      /// Giữ sáu widget hợp lệ để chỉ lỗi lịch buộc cả dashboard về fallback.
      () {
        expectFallback(
          {...detail, 'createdAt': invalidTimestamp.value},
          DashboardFallbackReason.malformedConfiguration,
          invalidTimestamp.key,
        );
      },
    );
  }

  test(
    'UT-APPDASH-002 keeps denied bindings widget-local and unrelated bindings unverified',

    /// Đưa denial synthetic vào phép chiếu riêng; parser vẫn giữ DTO và không cấp quyền.
    () {
      final deniedFixture = candidateChecks.singleWhere(
        /// Chọn ca denial runtime đã được đưa vào fixture 020-A.
        (item) => item['expectedReaderEffect'] == 'WIDGET_UNAVAILABLE',
      );
      final deniedWidget =
          (deniedFixture['widgets'] as List<Object?>).single as JsonObject;
      final parsed = DashboardReadResult.fromJson(detail) as DashboardDetail;
      final target = parsed.widgets.singleWhere(
        /// Xác định binding gốc từ ID của ca runtime trong fixture.
        (widget) => widget.id == deniedWidget['id'],
      );
      expect(widgetFields(target), deniedWidget);
      expect(
        {
          for (final widget in parsed.widgets)
            widget.id: widget.bindingAvailability({target.binding}),
        },
        {
          for (final widget in parsed.widgets)
            widget.id: {target.id, 'button'}.contains(widget.id)
                ? DashboardBindingAvailability.unavailable
                : DashboardBindingAvailability.unverified,
        },
      );

      // Fixture gốc có hai control cùng fan; biến thể stream riêng cô lập một widget.
      final isolated = [
        for (final widget in original)
          if (widget['id'] == 'button')
            {
              ...widget,
              'binding': {
                'deviceId': target.binding.deviceId,
                'stream': 'backupFan',
              },
            }
          else
            widget,
      ];
      final isolatedParsed = DashboardReadResult.fromJson(
        withWidgets(detail, isolated),
      ) as DashboardDetail;
      expect(
        {
          for (final widget in isolatedParsed.widgets)
            widget.id: widget.bindingAvailability({target.binding}),
        },
        {
          for (final widget in isolatedParsed.widgets)
            widget.id: widget.id == target.id
                ? DashboardBindingAvailability.unavailable
                : DashboardBindingAvailability.unverified,
        },
      );
      expect(isolatedParsed.widgets.length, 6);
    },
  );
}
