import 'dart:convert';
import 'dart:typed_data';

/// Ràng buộc request vào phiên và workspace đã được kiểm tra.
typedef WorkspaceTransport = Future<WorkspaceResponse> Function(
  String workspaceId,
  WorkspaceRequest request,
);

final class WorkspaceRequest {
  /// Mô tả request REST cùng origin, dùng các đoạn path được URI mã hóa.
  /// Input
  /// Param: path — các phân đoạn path sau `/api/v1`.
  /// Param: method — HTTP verb tường minh (ví dụ `PATCH`); null mặc định `GET` hoặc `POST`.
  /// Param: query — tham số query không chứa secret.
  /// Param: body — payload JSON mutation nếu có.
  /// Param: idempotencyKey — khóa idempotency cho endpoint hỗ trợ.
  /// Param: expectedRevision — revision aggregate dùng phát header `If-Match: "<N>"`.
  /// Param: successStatus — mã HTTP thành công duy nhất được chấp nhận.
  /// Param: csv — bật khi endpoint trả `text/csv` thay vì JSON.
  const WorkspaceRequest(
    this.path, {
    this.method,
    this.query = const {},
    this.body,
    this.idempotencyKey,
    this.expectedRevision,
    this.successStatus = 200,
    this.csv = false,
  });

  final List<String> path;
  final String? method;
  final Map<String, String> query;
  final Map<String, Object?>? body;
  final String? idempotencyKey;
  final int? expectedRevision;
  final int successStatus;
  final bool csv;
}

final class WorkspaceResponse {
  /// Giữ payload giới hạn và metadata cần kiểm tra cho adapter.
  const WorkspaceResponse(this.bytes, {this.headers = const {}});
  final Uint8List bytes;
  final Map<String, String> headers;

  /// Giải mã JSON UTF-8 sau khi transport đã kiểm tra media type.
  Object? get json => jsonDecode(utf8.decode(bytes));
}

/// Lỗi từng trường có cấu trúc (`path`, `code`) từ backend, không giữ giá trị nhập nhạy cảm.
final class WorkspaceFieldError {
  /// Khởi tạo cặp đường dẫn JSON Pointer và mã lỗi cố định từ contract.
  /// Input
  /// Param: path — JSON Pointer trỏ tới trường lỗi trong candidate.
  /// Param: code — mã lỗi cố định (ví dụ `LEAF_LIMIT`, `BINDING_UNAVAILABLE`).
  const WorkspaceFieldError({required this.path, required this.code});

  final String path;
  final String code;
}

final class WorkspaceFailure implements Exception {
  /// Giữ mã đã chuẩn hóa, revision xung đột và danh sách fieldErrors an toàn nếu có.
  /// Input
  /// Param: code — mã lỗi nghiệp vụ hoặc giao thức cố định.
  /// Param: status — HTTP status thật do response trả về.
  /// Param: currentRevision — revision hiện hành khi server trả 412 `VERSION_CONFLICT`.
  /// Param: fieldErrors — danh sách lỗi theo JSON Pointer khi validation thất bại.
  const WorkspaceFailure(
    this.code, {
    this.status,
    this.currentRevision,
    this.fieldErrors = const [],
  });
  final String code;
  final int? status;
  final int? currentRevision;
  final List<WorkspaceFieldError> fieldErrors;
}
