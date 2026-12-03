/// Kiểm tra object wire đóng để trường thiếu không bị hiểu thành null.
Map<String, Object?> wireObject(Object? value, [Set<String>? keys]) {
  if (value is! Map<String, Object?> ||
      (keys != null &&
          (keys.length != value.length || !value.keys.every(keys.contains)))) {
    throw const FormatException('INVALID_BATCH_RESPONSE');
  }
  return value;
}

/// Kiểm tra chính xác kiểu dữ liệu, kể cả các trường cho phép null.
T wireType<T>(Object? value) {
  if (value is! T) throw const FormatException('INVALID_BATCH_RESPONSE');
  return value;
}

/// Giữ định danh UUID nguyên văn theo contract Batch 1.
String wireUuid(Object? value) {
  final id = wireType<String>(value);
  if (id.length != 36 ||
      !RegExp(r'^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')
          .hasMatch(id)) {
    throw const FormatException('INVALID_BATCH_UUID');
  }
  return id;
}

/// Kiểm tra timestamp UTC và ngày hợp lệ, giữ nguyên độ chính xác wire.
String wireUtc(Object? value) {
  final text = wireType<String>(value);
  final match = RegExp(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,9})?Z$')
      .firstMatch(text);
  final parsed = DateTime.tryParse(text);
  if (match?.end != text.length ||
      parsed == null ||
      !parsed.toIso8601String().startsWith(text.substring(0, 19))) {
    throw const FormatException('INVALID_BATCH_TIMESTAMP');
  }
  return text;
}

/// Kiểm tra thành phần UTC tùy chọn mà không làm mất chuỗi gốc.
String? wireOptionalUtc(Object? value) => value == null ? null : wireUtc(value);

/// Kiểm tra giới hạn số nguyên để tránh revision hoặc số đếm không hợp lệ.
int wireInt(Object? value, {int min = 0, int max = 9007199254740991}) {
  final count = wireType<int>(value);
  if (count < min || count > max)
    throw const FormatException('INVALID_BATCH_INTEGER');
  return count;
}

/// Kiểm tra giá trị scalar của stream hoặc lệnh, bao gồm số 0 và false.
Object wireScalar(Object? value) {
  if (value is String || value is bool || (value is num && value.isFinite))
    return value!;
  throw const FormatException('INVALID_BATCH_SCALAR');
}

/// Kiểm tra giá trị số thực hữu hạn, giữ null riêng với số 0.
num? wireOptionalNumber(Object? value) {
  final number = wireType<num?>(value);
  if (number != null && !number.isFinite)
    throw const FormatException('INVALID_BATCH_NUMBER');
  return number;
}

/// So sánh UUID không phụ thuộc dạng hex hoa hoặc thường.
bool sameWireId(String left, String right) =>
    left.toLowerCase() == right.toLowerCase();

/// Kiểm tra cursor opaque để trang lỗi không bị xem là trang cuối.
String? wireCursor(Object? value) {
  final cursor = wireType<String?>(value);
  if (cursor == '') throw const FormatException('INVALID_BATCH_CURSOR');
  return cursor;
}

/// Ánh xạ literal wire thành enum, từ chối literal ngoài phiên bản.
T wireEnum<T>(Map<String, T> values, Object? value) {
  final result = values[value];
  if (result == null) throw const FormatException('INVALID_BATCH_ENUM');
  return result;
}
