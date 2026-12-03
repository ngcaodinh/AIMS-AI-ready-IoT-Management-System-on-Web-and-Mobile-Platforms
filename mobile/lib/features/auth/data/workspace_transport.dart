import 'dart:convert';
import 'dart:typed_data';

/// Ràng buộc request vào phiên và workspace đã được kiểm tra.
typedef WorkspaceTransport = Future<WorkspaceResponse> Function(
  String workspaceId,
  WorkspaceRequest request,
);

final class WorkspaceRequest {
  /// Mô tả request REST cùng origin, dùng các đoạn path được URI mã hóa.
  const WorkspaceRequest(
    this.path, {
    this.query = const {},
    this.body,
    this.idempotencyKey,
    this.expectedRevision,
    this.successStatus = 200,
    this.csv = false,
  });

  final List<String> path;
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

final class WorkspaceFailure implements Exception {
  /// Giữ mã đã chuẩn hóa và revision nếu provider báo xung đột.
  const WorkspaceFailure(this.code, {this.status, this.currentRevision});
  final String code;
  final int? status;
  final int? currentRevision;
}
