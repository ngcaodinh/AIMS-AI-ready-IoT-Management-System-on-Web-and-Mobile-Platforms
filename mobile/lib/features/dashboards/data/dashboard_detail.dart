/// Hai nguyên nhân khiến App chỉ hiển thị thông báo cấu hình, không có widget điều khiển.
enum DashboardFallbackReason { unsupportedSchema, malformedConfiguration }

enum DashboardWidgetType { value, gauge, status, switchControl, button, chart }

enum DashboardStatusSource { stream, presence }

enum DashboardChartResolution { raw, minute, hour }

enum DashboardChartAggregate { min, max, avg, count }

/// Cấu hình hợp lệ chỉ xác nhận hình dạng binding; quyền runtime chưa được xác minh.
enum DashboardBindingAvailability { unverified, unavailable }

typedef DashboardBinding = ({String deviceId, String? stream});
typedef DashboardLayout = ({int x, int y, int w, int h});

sealed class DashboardWidgetConfig {
  /// Giới hạn config vào các nhánh của contract DashboardDTO v1.
  const DashboardWidgetConfig._();
}

final class DashboardEmptyConfig extends DashboardWidgetConfig {
  /// Giữ object rỗng khác với trường config vắng mặt trên wire.
  const DashboardEmptyConfig._() : super._();
}

final class DashboardGaugeConfig extends DashboardWidgetConfig {
  /// Giữ cặp min/max đã kiểm để thang hiển thị không đổi nghĩa dữ liệu.
  /// Input
  /// Param: min — cận dưới hữu hạn.
  /// Param: max — cận trên hữu hạn và lớn hơn min.
  const DashboardGaugeConfig._(this.min, this.max) : super._();

  final num min;
  final num max;
}

final class DashboardStatusConfig extends DashboardWidgetConfig {
  /// Bảo toàn nhánh nguồn để STATUS presence không bị đọc như datastream.
  /// Input
  /// Param: source — nguồn STATUS ghi rõ trên wire.
  const DashboardStatusConfig._(this.source) : super._();

  final DashboardStatusSource source;
}

final class DashboardButtonConfig extends DashboardWidgetConfig {
  /// Bảo toàn literal SET_VALUE, kể cả false, số 0 và chuỗi rỗng.
  /// Input
  /// Param: value — literal hữu hạn thuộc union NUMBER, BOOLEAN hoặc STRING.
  const DashboardButtonConfig._(this.value) : super._();

  final Object value;
}

final class DashboardChartConfig extends DashboardWidgetConfig {
  /// Giữ tham số lịch sử gốc; trường vắng vẫn vắng để không tự thêm aggregate cho RAW.
  /// Input
  /// Param: windowSeconds — khoảng xem lịch sử do cấu hình đặt, nếu có.
  /// Param: resolution — độ phân giải ghi rõ, nếu có.
  /// Param: aggregate — phép tổng hợp ghi rõ cho bucket, nếu có.
  const DashboardChartConfig._(
    this.windowSeconds,
    this.resolution,
    this.aggregate,
  ) : super._();

  final int? windowSeconds;
  final DashboardChartResolution? resolution;
  final DashboardChartAggregate? aggregate;
}

final class DashboardWidget {
  /// Lưu widget đã kiểm thành snapshot bất biến, độc lập quyền dữ liệu lúc chạy.
  /// Input
  /// Param: id — định danh widget ổn định khi đổi thứ tự.
  /// Param: type — loại hiển thị đã kiểm theo union v1.
  /// Param: binding — Device và stream chính xác trên wire, presence không có stream.
  /// Param: layout — tọa độ Web được bảo toàn cho parity.
  /// Param: mobileOrder — thứ tự một cột trên Android.
  /// Param: config — config đã giải mã; null khi trường vắng.
  const DashboardWidget._({
    required this.id,
    required this.type,
    required this.binding,
    required this.layout,
    required this.mobileOrder,
    required this.config,
  });

  final String id;
  final DashboardWidgetType type;
  final DashboardBinding binding;
  final DashboardLayout layout;
  final int mobileOrder;
  final DashboardWidgetConfig? config;

  /// Chiếu một binding đã bị từ chối thành trạng thái widget-local.
  /// Input
  /// Param: deniedBindings — các binding bị từ chối từ lớp kiểm quyền hiện hành.
  /// Output: unavailable khi trùng binding, còn lại unverified; không cấp quyền điều khiển.
  DashboardBindingAvailability bindingAvailability(
    Set<DashboardBinding> deniedBindings,
  ) {
    final deviceId = binding.deviceId.toLowerCase();
    for (final denied in deniedBindings) {
      if (denied.deviceId.toLowerCase() == deviceId &&
          denied.stream == binding.stream) {
        return DashboardBindingAvailability.unavailable;
      }
    }
    return DashboardBindingAvailability.unverified;
  }
}

/// Kết quả đọc detail có một cấu hình hợp lệ hoặc chỉ lý do fallback.
sealed class DashboardReadResult {
  /// Chỉ cho phép kết quả của parser thuộc hai nhánh đã định nghĩa.
  const DashboardReadResult._();

  /// Giải mã detail FEAT-TN-020 v0.1.2; không giữ widget nào nếu cả cấu hình không hợp lệ.
  /// Input
  /// Param: value — object JSON đã decode, lấy từ body của detail GET.
  /// Output: snapshot v1 hoặc fallback chỉ đọc; không cung cấp authority cho control.
  factory DashboardReadResult.fromJson(Object? value) {
    if (value is! _JsonObject || !_isInteger(value['schemaVersion'])) {
      return const DashboardReadOnly._(
        DashboardFallbackReason.malformedConfiguration,
      );
    }
    if (value['schemaVersion'] != 1) {
      return const DashboardReadOnly._(
        DashboardFallbackReason.unsupportedSchema,
      );
    }
    try {
      return _parseDashboard(value);
    } on FormatException {
      return const DashboardReadOnly._(
        DashboardFallbackReason.malformedConfiguration,
      );
    }
  }
}

/// Nhánh fallback không mang cấu hình cũ, widget hoặc callback điều khiển.
final class DashboardReadOnly extends DashboardReadResult {
  /// Tách version lạ khỏi body lỗi để lớp hiển thị chọn thông báo phù hợp.
  /// Input
  /// Param: reason — nguyên nhân chỉ đọc, không mang payload không tin cậy.
  const DashboardReadOnly._(this.reason) : super._();

  final DashboardFallbackReason reason;
}

final class DashboardDetail extends DashboardReadResult {
  /// Giữ metadata gốc và danh sách widget đã sắp xếp, chỉ tạo sau khi kiểm cả dashboard.
  /// Input
  /// Param: id — định danh dashboard từ detail.
  /// Param: workspaceId — workspace trong body, cần đối chiếu ở lớp dùng dữ liệu.
  /// Param: ownerId — owner từ body, không chứng minh quyền hiện hành.
  /// Param: name — tên plain text từ server.
  /// Param: schemaVersion — version đã kiểm của cấu hình.
  /// Param: revision — revision riêng của dashboard.
  /// Param: createdAt — UTC wire timestamp đã kiểm, giữ đủ chữ số thập phân.
  /// Param: updatedAt — UTC wire timestamp đã kiểm, giữ đủ chữ số thập phân.
  /// Param: widgets — danh sách bất biến đã sắp xếp theo mobileOrder.
  const DashboardDetail._({
    required this.id,
    required this.workspaceId,
    required this.ownerId,
    required this.name,
    required this.schemaVersion,
    required this.revision,
    required this.createdAt,
    required this.updatedAt,
    required this.widgets,
  }) : super._();

  final String id;
  final String workspaceId;
  final String ownerId;
  final String name;
  final int schemaVersion;
  final int revision;
  final String createdAt;
  final String updatedAt;
  final List<DashboardWidget> widgets;
}

typedef _JsonObject = Map<String, Object?>;

const _invalidDetail = FormatException('DASHBOARD_INVALID_CONFIGURATION');
const _maxRevision = 9007199254740991;

// Mẫu UUID của DashboardDTO rộng hơn chính sách UUID của phiên xác thực.
final _dashboardUuid = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);
final _widgetId = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
final _utcTimestamp = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d{1,9})?Z$',
);

/// Kiểm header và toàn bộ widget trước khi tạo snapshot theo thứ tự Android.
/// Input
/// Param: body — object detail với schemaVersion 1 đã nhận diện.
/// Errors: FormatException cố định khi hình dạng hoặc bất biến dashboard sai.
DashboardDetail _parseDashboard(_JsonObject body) {
  _checkFields(body, {
    'id',
    'workspaceId',
    'ownerId',
    'name',
    'schemaVersion',
    'revision',
    'createdAt',
    'updatedAt',
    'widgets',
  });
  final name = _text(body['name']);
  final entries = body['widgets'];
  if (name.runes.length > 100 ||
      entries is! List<Object?> ||
      entries.length > 20) {
    throw _invalidDetail;
  }
  final ids = <String>{};
  final orders = <int>{};
  final widgets = <DashboardWidget>[];
  for (final entry in entries) {
    final widget = _parseWidget(_object(entry));
    // Trùng ID/order hoặc lưới giao nhau làm hỏng cả cấu hình, không bỏ riêng widget.
    if (!ids.add(widget.id) || !orders.add(widget.mobileOrder)) {
      throw _invalidDetail;
    }
    for (final previous in widgets) {
      if (_overlaps(previous.layout, widget.layout)) throw _invalidDetail;
    }
    widgets.add(widget);
  }
  widgets.sort(
    /// Dùng thứ tự lưu cho App, không dùng tọa độ Web hay chỉ số mảng.
    (left, right) => left.mobileOrder.compareTo(right.mobileOrder),
  );
  return DashboardDetail._(
    id: _pattern(body['id'], _dashboardUuid),
    workspaceId: _pattern(body['workspaceId'], _dashboardUuid),
    ownerId: _pattern(body['ownerId'], _dashboardUuid),
    name: name,
    schemaVersion: 1,
    revision: _integer(body['revision'], 1, _maxRevision),
    createdAt: _timestamp(body['createdAt']),
    updatedAt: _timestamp(body['updatedAt']),
    widgets: List.unmodifiable(widgets),
  );
}

/// Giải mã một widget theo loại, config và nhánh binding đã duyệt.
/// Input
/// Param: value — object widget chưa được kiểm schema.
/// Errors: FormatException cố định nếu field, layout hoặc union không hợp lệ.
DashboardWidget _parseWidget(_JsonObject value) {
  _checkFields(
    value,
    {'id', 'type', 'binding', 'layout', 'mobileOrder'},
    {'config'},
  );
  final type = switch (value['type']) {
    'VALUE' => DashboardWidgetType.value,
    'GAUGE' => DashboardWidgetType.gauge,
    'STATUS' => DashboardWidgetType.status,
    'SWITCH' => DashboardWidgetType.switchControl,
    'BUTTON' => DashboardWidgetType.button,
    'CHART' => DashboardWidgetType.chart,
    _ => throw _invalidDetail,
  };
  final config = _parseConfig(type, value);
  final presence =
      config is DashboardStatusConfig &&
      config.source == DashboardStatusSource.presence;
  final binding = _object(value['binding']);
  _checkFields(binding, {'deviceId', if (!presence) 'stream'});
  final layout = _object(value['layout']);
  _checkFields(layout, {'x', 'y', 'w', 'h'});
  final x = _integer(layout['x'], 0, 11);
  final y = _integer(layout['y'], 0, 999);
  final w = _integer(layout['w'], 1, 12);
  final h = _integer(layout['h'], 1, 1000);
  if (x + w > 12 || y + h > 1000) throw _invalidDetail;
  return DashboardWidget._(
    id: _pattern(value['id'], _widgetId),
    type: type,
    binding: (
      deviceId: _pattern(binding['deviceId'], _dashboardUuid),
      stream: presence ? null : _text(binding['stream']),
    ),
    layout: (x: x, y: y, w: w, h: h),
    mobileOrder: _integer(value['mobileOrder'], 0, 2147483647),
    config: config,
  );
}

/// Chọn đúng config union, giữ phân biệt trường vắng và object rỗng.
/// Input
/// Param: type — loại widget đã xác thực.
/// Param: widget — object chứa trường config tùy chọn.
/// Errors: FormatException cố định nếu config sai loại hoặc field.
DashboardWidgetConfig? _parseConfig(
  DashboardWidgetType type,
  _JsonObject widget,
) {
  if (!widget.containsKey('config')) {
    if (type == DashboardWidgetType.button) throw _invalidDetail;
    return null;
  }
  final config = _object(widget['config']);
  switch (type) {
    case DashboardWidgetType.value:
    case DashboardWidgetType.switchControl:
      _checkFields(config, {});
      return const DashboardEmptyConfig._();
    case DashboardWidgetType.gauge:
      if (config.isEmpty) return const DashboardEmptyConfig._();
      _checkFields(config, {'min', 'max'});
      final min = config['min'];
      final max = config['max'];
      if (min is! num ||
          max is! num ||
          !min.isFinite ||
          !max.isFinite ||
          min >= max) {
        throw _invalidDetail;
      }
      return DashboardGaugeConfig._(min, max);
    case DashboardWidgetType.status:
      _checkFields(config, {'source'});
      final source = switch (config['source']) {
        'STREAM' => DashboardStatusSource.stream,
        'PRESENCE' => DashboardStatusSource.presence,
        _ => throw _invalidDetail,
      };
      return DashboardStatusConfig._(source);
    case DashboardWidgetType.button:
      _checkFields(config, {'value'});
      final literal = config['value'];
      if (literal is bool ||
          literal is String ||
          (literal is num && literal.isFinite)) {
        return DashboardButtonConfig._(literal!);
      }
      throw _invalidDetail;
    case DashboardWidgetType.chart:
      return _parseChart(config);
  }
}

/// Kiểm cấu hình CHART, giữ tham số vắng và cấm aggregate trong RAW.
/// Input
/// Param: config — object config của CHART.
/// Errors: FormatException cố định nếu cửa sổ, enum hoặc tổ hợp không hợp lệ.
DashboardChartConfig _parseChart(_JsonObject config) {
  _checkFields(config, {}, {'windowSeconds', 'resolution', 'aggregate'});
  final resolution = switch (config['resolution']) {
    null when !config.containsKey('resolution') => null,
    'RAW' => DashboardChartResolution.raw,
    'MINUTE' => DashboardChartResolution.minute,
    'HOUR' => DashboardChartResolution.hour,
    _ => throw _invalidDetail,
  };
  final aggregate = switch (config['aggregate']) {
    null when !config.containsKey('aggregate') => null,
    'min' => DashboardChartAggregate.min,
    'max' => DashboardChartAggregate.max,
    'avg' => DashboardChartAggregate.avg,
    'count' => DashboardChartAggregate.count,
    _ => throw _invalidDetail,
  };
  if (resolution == DashboardChartResolution.raw && aggregate != null) {
    throw _invalidDetail;
  }
  final window = config.containsKey('windowSeconds')
      ? _integer(config['windowSeconds'], 1, 604800)
      : null;
  return DashboardChartConfig._(window, resolution, aggregate);
}

/// Kiểm hai vùng lưới có giao nội thất; chạm mép vẫn hợp lệ.
/// Input
/// Param: left — vùng lưới thứ nhất đã kiểm biên.
/// Param: right — vùng lưới thứ hai đã kiểm biên.
bool _overlaps(DashboardLayout left, DashboardLayout right) =>
    left.x < right.x + right.w &&
    right.x < left.x + left.w &&
    left.y < right.y + right.h &&
    right.y < left.y + left.h;

/// Kiểm object JSON mà không chấp nhận key không phải chuỗi.
/// Input
/// Param: value — giá trị JSON ở vị trí phải là object.
/// Errors: FormatException cố định nếu kiểu không hợp lệ.
_JsonObject _object(Object? value) {
  if (value is! _JsonObject) throw _invalidDetail;
  return value;
}

/// Áp danh sách trường bắt buộc và tùy chọn của object schema.
/// Input
/// Param: value — object cần so với allowlist.
/// Param: required — tập khóa bắt buộc.
/// Param: optional — tập khóa có thể vắng.
/// Errors: FormatException cố định nếu thiếu hoặc có khóa lạ.
void _checkFields(
  _JsonObject value,
  Set<String> required, [
  Set<String> optional = const {},
]) {
  if (!value.keys.toSet().containsAll(required)) throw _invalidDetail;
  for (final key in value.keys) {
    if (!required.contains(key) && !optional.contains(key))
      throw _invalidDetail;
  }
}

/// Giữ chuỗi không rỗng đúng như wire, không chuẩn hóa hoặc thay thế dữ liệu.
/// Input
/// Param: value — giá trị trường phải là chuỗi không rỗng.
/// Errors: FormatException cố định nếu không phải chuỗi hoặc chuỗi rỗng.
String _text(Object? value) {
  if (value is! String || value.isEmpty) throw _invalidDetail;
  return value;
}

/// Kiểm định dạng bao phủ cả chuỗi; không chấp nhận ký tự thừa cuối dòng.
/// Input
/// Param: value — giá trị định danh chưa kiểm.
/// Param: pattern — mẫu wire đã được pin của trường.
/// Errors: FormatException cố định nếu chuỗi không khớp.
String _pattern(Object? value, RegExp pattern) {
  final text = _text(value);
  if (pattern.matchAsPrefix(text)?.end != text.length) throw _invalidDetail;
  return text;
}

/// Nhận số nguyên theo JSON Schema, kể cả biểu diễn số thực có giá trị nguyên.
/// Input
/// Param: value — giá trị JSON cần phân biệt với boolean và số thập phân.
bool _isInteger(Object? value) =>
    value is num && value.isFinite && value.truncateToDouble() == value;

/// Kiểm miền số trước khi đổi sang int của Dart để giữ chính xác.
/// Input
/// Param: value — giá trị JSON chưa kiểm.
/// Param: min — biên dưới bao gồm.
/// Param: max — biên trên bao gồm.
/// Errors: FormatException cố định nếu giá trị không nguyên hoặc ngoài miền.
int _integer(Object? value, int min, int max) {
  if (value is! num || !_isInteger(value) || value < min || value > max) {
    throw _invalidDetail;
  }
  return value.toInt();
}

/// Kiểm UTC timestamp và lịch mà vẫn giữ chính xác chuỗi tới nanosecond.
/// Input
/// Param: value — timestamp dashboard chưa kiểm.
/// Errors: FormatException cố định nếu timestamp sai múi giờ, hình dạng hoặc lịch.
String _timestamp(Object? value) {
  final text = _text(value);
  final match = _utcTimestamp.matchAsPrefix(text);
  if (match == null || match.end != text.length) throw _invalidDetail;
  final year = int.parse(match[1]!);
  final month = int.parse(match[2]!);
  final day = int.parse(match[3]!);
  final hour = int.parse(match[4]!);
  final minute = int.parse(match[5]!);
  final second = int.parse(match[6]!);
  // Validator của contract v0.1.2 từ chối năm 0000 và giây nhuận.
  if (year < 1 ||
      month < 1 ||
      month > 12 ||
      day < 1 ||
      hour > 23 ||
      minute > 59 ||
      second > 59) {
    throw _invalidDetail;
  }
  final lastDay = DateTime.utc(year, month + 1, 0).day;
  if (day > lastDay) throw _invalidDetail;
  return text;
}
