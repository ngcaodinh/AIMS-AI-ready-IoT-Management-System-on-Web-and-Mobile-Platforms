import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../../core/validation/uuid_validation.dart';

/// Callback vận chuyển HTTP cho các tính năng Batch 3, tách biệt hoàn toàn với cookie Web.
typedef Batch3Transport = Future<Batch3HttpResponse> Function(
  Batch3HttpRequest request, {
  bool Function()? isCurrent,
});

/// Lỗi từng trường theo cấu trúc JSON Pointer (`path`, `code`) từ backend.
final class Batch3FieldError {
  /// Khởi tạo thông tin lỗi trường an toàn, không giữ giá trị nhạy cảm người dùng nhập.
  /// Input
  /// Param: path — JSON Pointer trỏ tới trường vi phạm (hoặc chuỗi rỗng cho toàn body).
  /// Param: code — mã lỗi cố định theo ErrorEnvelope.
  const Batch3FieldError({required this.path, required this.code});

  final String path;
  final String code;
}

/// Ngoại lệ chuẩn hóa cho mọi lỗi REST/transport trong các lát cắt Batch 3.
final class Batch3ApiException implements Exception {
  /// Khởi tạo lỗi đã phân loại an toàn để UI/controller quyết định nhánh phục hồi.
  /// Input
  /// Param: code — mã lỗi chuẩn từ server hoặc mã transport cục bộ.
  /// Param: message — thông điệp công khai tiếng Việt an toàn, không lộ secret.
  /// Param: status — HTTP status thật nếu có phản hồi từ server.
  /// Param: currentRevision — revision hiện hành khi server trả 412 `VERSION_CONFLICT`.
  /// Param: retryAfterSeconds — số giây chờ tối thiểu khi server trả 429 `RATE_LIMITED`.
  /// Param: fieldErrors — danh sách lỗi từng trường khi validation thất bại.
  /// Param: outcomeUnknown — true khi mutation đã gửi bytes nhưng mất phản hồi/hết hạn.
  const Batch3ApiException({
    required this.code,
    this.message = 'Không thể xử lý yêu cầu.',
    this.status,
    this.currentRevision,
    this.retryAfterSeconds,
    this.fieldErrors = const [],
    this.outcomeUnknown = false,
    this.reason,
    this.correlationId,
  });

  final String code;
  final String message;
  final int? status;
  final int? currentRevision;
  final int? retryAfterSeconds;
  final List<Batch3FieldError> fieldErrors;
  final bool outcomeUnknown;
  final String? reason;
  final String? correlationId;

  /// Output: true khi phiên hiện tại hết hạn hoặc bị thu hồi (401 SESSION_EXPIRED/REVOKED).
  bool get isSessionInvalid =>
      status == 401 ||
      code == 'SESSION_EXPIRED' ||
      code == 'SESSION_REVOKED' ||
      code == 'AUTH_INVALID';

  /// Output: true khi lỗi là mất kết nối hoặc dịch vụ tạm gián đoạn.
  bool get isTransientNetworkOrUnavailable =>
      code == 'NETWORK_UNAVAILABLE' ||
      code == 'SERVICE_UNAVAILABLE' ||
      status == 503;

  /// Output: true khi backend trả xung đột CAS revision (412).
  bool get isRevisionConflict => status == 412 || code == 'VERSION_CONFLICT';

  /// Output: mô tả lỗi chỉ gồm mã và trạng thái, không in dữ liệu nhạy cảm.
  @override
  String toString() => 'Batch3ApiException($code, status=$status)';
}

/// Mô tả request REST cho Batch 3 trên cùng origin HTTPS đã cấu hình.
final class Batch3HttpRequest {
  /// Tạo descriptor bất biến cho một request REST Batch 3.
  /// Input
  /// Param: method — phương thức HTTP (`GET`, `POST`, `PATCH`, `DELETE`).
  /// Param: pathSegments — các đoạn path sau `/api/v1` (không chứa query/fragment).
  /// Param: queryParameters — tham số truy vấn đã chuẩn hóa, không chứa secret.
  /// Param: body — object JSON cho POST/PATCH; null khi body phải vắng.
  /// Param: workspaceId — UUID gửi qua `X-Workspace-Id` cho route scoped; null với route global.
  /// Param: ifMatchRevision — revision CAS gửi qua header `If-Match: "<N>"`.
  /// Param: idempotencyKey — khóa idempotency 16–128 ASCII cho POST tạo/kích hoạt.
  /// Param: installationProof — secret proof sở hữu cài đặt cho `X-Installation-Proof` (không log).
  /// Param: expectedStatuses — các HTTP status thành công được phép cho endpoint này.
  const Batch3HttpRequest({
    required this.method,
    required this.pathSegments,
    this.queryParameters = const {},
    this.body,
    this.workspaceId,
    this.ifMatchRevision,
    this.idempotencyKey,
    this.installationProof,
    this.expectedStatuses = const {200},
  });

  final String method;
  final List<String> pathSegments;
  final Map<String, String> queryParameters;
  final Map<String, Object?>? body;
  final String? workspaceId;
  final int? ifMatchRevision;
  final String? idempotencyKey;
  final String? installationProof;
  final Set<int> expectedStatuses;

  /// Output: true khi request có khả năng thay đổi trạng thái server (POST/PATCH/DELETE).
  bool get isMutation => method != 'GET';
}

/// Phản hồi đã kiểm biên độ bytes và header cơ bản từ `Batch3Transport`.
final class Batch3HttpResponse {
  /// Giữ status, payload bytes và header đã chuẩn hóa key chữ thường.
  /// Input
  /// Param: status — HTTP status thành công đã qua đối chiếu `expectedStatuses`.
  /// Param: bytes — nội dung UTF-8 thô nằm trong giới hạn dung lượng.
  /// Param: headers — các header phản hồi có key chữ thường.
  const Batch3HttpResponse({
    required this.status,
    required this.bytes,
    this.headers = const {},
  });

  final int status;
  final Uint8List bytes;
  final Map<String, String> headers;

  /// Giải mã body UTF-8 thành JSON; trả null nếu 204/body rỗng.
  /// Output: object JSON đã giải mã hoặc null khi body trống.
  /// Errors: `FormatException` nếu UTF-8 hoặc JSON hỏng.
  Object? get json => bytes.isEmpty ? null : jsonDecode(utf8.decode(bytes));
}

/// Adapter HTTPS dùng `AppBearer` và `HttpClient` cô lập theo từng request Batch 3.
final class HttpBatch3Client {
  /// Chốt origin HTTPS cố định và hàm đọc bearer hiện tại từ repository/coordinator.
  /// Input
  /// Param: baseUri — origin HTTPS hợp lệ, không path/query/userInfo/fragment.
  /// Param: tokenProvider — callback trả bearer hiện tại hoặc null khi chưa đăng nhập.
  /// Param: createClient — factory tạo `HttpClient` mới cho mỗi request.
  /// Param: timeout — hạn mức thời gian mỗi request (mặc định 10s theo `FEAT-TN-042` §8.4).
  HttpBatch3Client({
    required Uri baseUri,
    required String? Function() tokenProvider,
    HttpClient Function()? createClient,
    Duration timeout = const Duration(seconds: 10),
  }) : _baseUri = baseUri,
       _tokenProvider = tokenProvider,
       _createClient = createClient ?? HttpClient.new,
       _timeout = timeout {
    if (baseUri.scheme != 'https' ||
        !baseUri.hasAuthority ||
        baseUri.host.isEmpty ||
        baseUri.userInfo.isNotEmpty ||
        baseUri.hasQuery ||
        baseUri.hasFragment ||
        (baseUri.path.isNotEmpty && baseUri.path != '/') ||
        baseUri.port < 1 ||
        baseUri.port > 65535) {
      throw ArgumentError('INVALID_BATCH3_API_ORIGIN');
    }
    if (timeout <= Duration.zero || timeout > const Duration(seconds: 15)) {
      throw ArgumentError('INVALID_BATCH3_REQUEST_TIMEOUT');
    }
  }

  static const int _maxRequestBytes = 64 * 1024;
  static const int _maxResponseBytes = 1024 * 1024;
  static final _bearerPattern = RegExp(r"^[A-Za-z0-9\-._~+/]+=*$");

  final Uri _baseUri;
  final String? Function() _tokenProvider;
  final HttpClient Function() _createClient;
  final Duration _timeout;

  /// Thực thi một request Batch 3 dưới deadline đơn điệu và generation fence.
  /// Input
  /// Param: request — đặc tả method, path, header và body của endpoint.
  /// Param: isCurrent — callback kiểm tra generation/scope vẫn còn hiệu lực trước/sau I/O.
  /// Output: `Batch3HttpResponse` khi server trả status thuộc `expectedStatuses`.
  /// Errors: `Batch3ApiException` chuẩn hóa cho mọi lỗi validation, auth, CAS hoặc mạng.
  Future<Batch3HttpResponse> send(
    Batch3HttpRequest request, {
    bool Function()? isCurrent,
  }) async {
    final token = _tokenProvider();
    if (token == null || !_isValidBearer(token)) {
      throw const Batch3ApiException(
        code: 'SESSION_EXPIRED',
        message: 'Phiên đăng nhập không hợp lệ hoặc đã hết hạn.',
        status: 401,
      );
    }
    if (request.workspaceId != null && !isUuid(request.workspaceId!)) {
      throw const Batch3ApiException(
        code: 'VALIDATION_ERROR',
        message: 'Định danh workspace không hợp lệ.',
      );
    }
    if (request.idempotencyKey != null &&
        !_isPrintableAsciiKey(request.idempotencyKey!)) {
      throw const Batch3ApiException(
        code: 'VALIDATION_ERROR',
        message: 'Idempotency-Key không hợp lệ.',
      );
    }
    if (request.ifMatchRevision != null && request.ifMatchRevision! < 0) {
      throw const Batch3ApiException(
        code: 'VALIDATION_ERROR',
        message: 'Revision If-Match không hợp lệ.',
      );
    }

    final uri = _baseUri.replace(
      pathSegments: ['api', 'v1', ...request.pathSegments],
      queryParameters: request.queryParameters.isEmpty
          ? null
          : request.queryParameters,
    );
    final bytes = request.body == null
        ? null
        : utf8.encode(jsonEncode(request.body));
    if (utf8.encode(uri.toString()).length > _maxRequestBytes ||
        (bytes != null && bytes.length > _maxRequestBytes)) {
      throw const Batch3ApiException(
        code: 'VALIDATION_ERROR',
        message: 'Dữ liệu gửi vượt quá giới hạn 64 KiB.',
        status: 413,
      );
    }

    final watch = Stopwatch()..start();
    var sent = false;
    HttpClient? client;
    try {
      if (isCurrent?.call() == false) {
        throw const Batch3ApiException(
          code: 'CONTEXT_CHANGED',
          message: 'Ngữ cảnh phiên hoặc workspace đã thay đổi.',
        );
      }
      client = _createClient()
        ..findProxy = null
        ..connectionTimeout = _timeout
        ..autoUncompress = false;
      final remainingBeforeConnect = _timeout - watch.elapsed;
      if (remainingBeforeConnect <= Duration.zero) {
        throw TimeoutException('BATCH3_TIMEOUT');
      }
      final httpReq = await client
          .openUrl(request.method, uri)
          .timeout(remainingBeforeConnect);
      if (isCurrent?.call() == false) {
        throw const Batch3ApiException(
          code: 'CONTEXT_CHANGED',
          message: 'Ngữ cảnh phiên hoặc workspace đã thay đổi.',
        );
      }
      httpReq
        ..followRedirects = false
        ..maxRedirects = 0
        ..persistentConnection = false
        ..contentLength = bytes?.length ?? 0;
      httpReq.cookies.clear();
      httpReq.headers
        ..set(HttpHeaders.acceptHeader, 'application/json')
        ..set(HttpHeaders.acceptEncodingHeader, 'identity')
        ..set(HttpHeaders.authorizationHeader, 'Bearer $token')
        ..set(HttpHeaders.cacheControlHeader, 'no-store');
      if (request.workspaceId case final workspaceId?) {
        httpReq.headers.set('X-Workspace-Id', workspaceId);
      }
      if (request.ifMatchRevision case final revision?) {
        httpReq.headers.set('If-Match', '"$revision"');
      }
      if (request.idempotencyKey case final idem?) {
        httpReq.headers.set('Idempotency-Key', idem);
      }
      if (request.installationProof case final proof?) {
        httpReq.headers.set('X-Installation-Proof', proof);
      }
      if (bytes != null) {
        httpReq.headers.contentType = ContentType.json;
        sent = true;
        httpReq.add(bytes);
      } else {
        // Khi không gửi body vẫn đánh dấu đã phát request nếu là mutation (ví dụ POST read/ack/DELETE).
        sent = request.isMutation;
      }

      final remainingBeforeResponse = _timeout - watch.elapsed;
      if (remainingBeforeResponse <= Duration.zero) {
        throw TimeoutException('BATCH3_TIMEOUT');
      }
      final httpRes = await httpReq.close().timeout(remainingBeforeResponse);
      final responseBytes = await _readBoundedBytes(
        httpRes,
        _timeout - watch.elapsed,
      );
      if (isCurrent?.call() == false) {
        throw const Batch3ApiException(
          code: 'CONTEXT_CHANGED',
          message: 'Ngữ cảnh phiên hoặc workspace đã thay đổi.',
        );
      }
      final headers = <String, String>{};
      httpRes.headers.forEach(
        /// Gom header theo khóa chữ thường để tra cứu nhất quán không phân biệt hoa thường.
        /// Input
        /// Param: name — tên header từ phản hồi HTTP.
        /// Param: values — danh sách giá trị của header đó.
        (name, values) {
          if (values.isNotEmpty) {
            headers[name.toLowerCase()] = values.join(', ');
          }
        },
      );

      if (request.expectedStatuses.contains(httpRes.statusCode)) {
        if (httpRes.statusCode == 204 && responseBytes.isNotEmpty) {
          throw const Batch3ApiException(
            code: 'PROTOCOL_ERROR',
            message: 'Phản hồi 204 không được phép chứa nội dung.',
            status: 204,
          );
        }
        return Batch3HttpResponse(
          status: httpRes.statusCode,
          bytes: responseBytes,
          headers: headers,
        );
      }

      throw _parseErrorResponse(
        httpRes.statusCode,
        responseBytes,
        headers,
        outcomeUnknown: false,
      );
    } on Batch3ApiException {
      rethrow;
    } on FormatException {
      throw Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Phản hồi máy chủ không đúng định dạng JSON hợp lệ.',
        outcomeUnknown: request.isMutation && sent,
      );
    } catch (_) {
      throw Batch3ApiException(
        code: 'NETWORK_UNAVAILABLE',
        message: 'Không thể kết nối máy chủ hoặc hết thời gian chờ.',
        outcomeUnknown: request.isMutation && sent,
      );
    } finally {
      client?.close(force: true);
    }
  }

  /// Đọc stream phản hồi với trần 1 MiB và thời gian còn lại trong deadline chung.
  /// Input
  /// Param: response — luồng phản hồi HTTP đang mở.
  /// Param: remaining — quỹ thời gian còn lại trước timeout.
  /// Output: mảng bytes đã đọc đủ khi kết thúc stream.
  Future<Uint8List> _readBoundedBytes(
    HttpClientResponse response,
    Duration remaining,
  ) async {
    if (remaining <= Duration.zero) {
      throw TimeoutException('BATCH3_TIMEOUT');
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(remaining)) {
      if (builder.length + chunk.length > _maxResponseBytes) {
        throw const Batch3ApiException(
          code: 'PROTOCOL_ERROR',
          message: 'Phản hồi máy chủ vượt quá giới hạn cho phép.',
        );
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  /// Kiểm tra bearer khớp định dạng token68 không chứa khoảng trắng hay ký tự điều khiển.
  /// Input
  /// Param: token — chuỗi bearer do session repository giữ.
  /// Output: true nếu chuỗi hợp lệ để gửi header Authorization.
  bool _isValidBearer(String token) =>
      token.isNotEmpty &&
      token.length <= 4096 &&
      _bearerPattern.hasMatch(token);

  /// Kiểm tra khóa Idempotency-Key nằm trong 16–128 ký tự printable ASCII (`0x20..0x7E`).
  /// Input
  /// Param: key — chuỗi khóa cần gửi trong header.
  /// Output: true khi hợp lệ theo hợp đồng `FEAT-TN-018/048`.
  bool _isPrintableAsciiKey(String key) {
    if (key.length < 16 || key.length > 128) return false;
    for (final code in key.codeUnits) {
      if (code < 0x20 || code > 0x7E) return false;
    }
    return true;
  }

  /// Giải mã ErrorEnvelope và header Retry-After an toàn, không lộ payload lỗi thô.
  /// Input
  /// Param: status — mã HTTP lỗi (4xx/5xx).
  /// Param: bytes — body UTF-8 của phản hồi lỗi.
  /// Param: headers — map header chữ thường.
  /// Param: outcomeUnknown — cờ chỉ thị mất ACK sau khi đã phát request mutation.
  /// Output: `Batch3ApiException` với mã lỗi, fieldErrors và currentRevision (nếu có).
  Batch3ApiException _parseErrorResponse(
    int status,
    Uint8List bytes,
    Map<String, String> headers, {
    required bool outcomeUnknown,
  }) {
    final retryAfter = _parseRetryAfter(headers['retry-after']);
    if (bytes.isEmpty) {
      return Batch3ApiException(
        code: _fallbackCodeForStatus(status),
        message: 'Yêu cầu chưa được máy chủ chấp nhận (HTTP $status).',
        status: status,
        retryAfterSeconds: retryAfter,
        outcomeUnknown: outcomeUnknown,
      );
    }
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      if (decoded is! Map<String, Object?>) {
        return Batch3ApiException(
          code: _fallbackCodeForStatus(status),
          message: 'Yêu cầu thất bại (HTTP $status).',
          status: status,
          retryAfterSeconds: retryAfter,
          outcomeUnknown: outcomeUnknown,
        );
      }
      final err = decoded['error'];
      if (err is! Map<String, Object?>) {
        return Batch3ApiException(
          code: _fallbackCodeForStatus(status),
          message: 'Yêu cầu thất bại (HTTP $status).',
          status: status,
          retryAfterSeconds: retryAfter,
          outcomeUnknown: outcomeUnknown,
        );
      }
      final code = err['code'] is String && (err['code'] as String).isNotEmpty
          ? err['code'] as String
          : _fallbackCodeForStatus(status);
      final message =
          err['message'] is String && (err['message'] as String).isNotEmpty
          ? err['message'] as String
          : 'Yêu cầu thất bại ($code).';
      final details = err['details'];
      final fieldErrors = <Batch3FieldError>[];
      int? currentRevision;
      String? reason;
      if (details is Map<String, Object?>) {
        if (details['currentRevision'] is int) {
          currentRevision = details['currentRevision'] as int;
        }
        final rawReason = details['reason'];
        if (rawReason is String && rawReason.isNotEmpty) {
          reason = rawReason;
        }
        final rawFields = details['fieldErrors'];
        if (rawFields is List<Object?>) {
          for (final item in rawFields) {
            if (item is Map<String, Object?> &&
                item['path'] is String &&
                item['code'] is String) {
              fieldErrors.add(
                Batch3FieldError(
                  path: item['path'] as String,
                  code: item['code'] as String,
                ),
              );
            }
          }
        }
      }
      final rawCorrelation = err['correlationId'];
      final correlationId =
          rawCorrelation is String && rawCorrelation.isNotEmpty
          ? rawCorrelation
          : null;
      return Batch3ApiException(
        code: code,
        message: message,
        status: status,
        currentRevision: currentRevision,
        retryAfterSeconds: retryAfter,
        fieldErrors: List<Batch3FieldError>.unmodifiable(fieldErrors),
        outcomeUnknown: outcomeUnknown,
        reason: reason,
        correlationId: correlationId,
      );
    } catch (_) {
      // Nếu proxy trả về 5xx HTML/text không phải JSON, phân loại 503 an toàn thay vì PROTOCOL_ERROR.
      if (status >= 500) {
        return Batch3ApiException(
          code: 'SERVICE_UNAVAILABLE',
          message: 'Dịch vụ tạm thời gián đoạn.',
          status: status,
          retryAfterSeconds: retryAfter,
          outcomeUnknown: outcomeUnknown,
        );
      }
      return Batch3ApiException(
        code: _fallbackCodeForStatus(status),
        message: 'Phản hồi lỗi không hợp lệ (HTTP $status).',
        status: status,
        retryAfterSeconds: retryAfter,
        outcomeUnknown: outcomeUnknown,
      );
    }
  }

  /// Đọc số giây chờ từ header `Retry-After` dạng số nguyên dương.
  /// Input
  /// Param: raw — chuỗi header `Retry-After` hoặc null.
  /// Output: số giây nguyên dương hoặc null nếu thiếu/sai định dạng.
  int? _parseRetryAfter(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    final parsed = int.tryParse(trimmed);
    if (parsed == null || parsed < 1) return null;
    return parsed;
  }

  /// Ánh xạ fallback mã lỗi ổn định theo HTTP status khi body không có `error.code`.
  /// Input
  /// Param: status — mã HTTP status.
  /// Output: mã lỗi chuẩn cùng quy ước ErrorEnvelope.
  String _fallbackCodeForStatus(int status) => switch (status) {
    400 => 'VALIDATION_ERROR',
    401 => 'SESSION_EXPIRED',
    403 => 'FORBIDDEN',
    404 => 'RESOURCE_NOT_FOUND',
    409 => 'CONFLICT',
    412 => 'VERSION_CONFLICT',
    413 => 'BODY_TOO_LARGE',
    415 => 'CONTENT_TYPE',
    422 => 'VALIDATION_ERROR',
    428 => 'PRECONDITION_REQUIRED',
    429 => 'RATE_LIMITED',
    503 => 'SERVICE_UNAVAILABLE',
    _ => 'HTTP_ERROR_$status',
  };
}

/// Kiểm tra JSON object đóng với tập khóa bắt buộc tối thiểu và không chứa khóa ngoài allowlist.
/// Input
/// Param: value — object JSON cần xác thực.
/// Param: requiredKeys — tập các khóa bắt buộc phải có mặt.
/// Param: optionalKeys — tập các khóa tùy chọn được phép xuất hiện.
/// Output: map đã ép kiểu an toàn.
/// Errors: `FormatException` nếu thiếu khóa hoặc có khóa ngoài allowlist.
Map<String, Object?> requireClosedJsonObject(
  Object? value, {
  required Set<String> requiredKeys,
  Set<String> optionalKeys = const {},
}) {
  if (value is! Map<String, Object?>) {
    throw const FormatException('INVALID_WIRE_OBJECT');
  }
  for (final key in requiredKeys) {
    if (!value.containsKey(key)) {
      throw const FormatException('MISSING_REQUIRED_WIRE_KEY');
    }
  }
  for (final key in value.keys) {
    if (!requiredKeys.contains(key) && !optionalKeys.contains(key)) {
      throw const FormatException('UNKNOWN_WIRE_KEY');
    }
  }
  return value;
}

/// Kiểm tra chuỗi UUID chuẩn theo policy chung của mobile/web.
/// Input
/// Param: value — giá trị JSON bất kỳ.
/// Output: chuỗi UUID nguyên bản nếu hợp lệ.
/// Errors: `FormatException` nếu không phải chuỗi hoặc sai chuẩn UUID.
String requireWireUuid(Object? value) {
  if (value is! String || value.length != 36 || !isUuid(value)) {
    throw const FormatException('INVALID_WIRE_UUID');
  }
  return value;
}

/// Kiểm tra timestamp UTC RFC3339 kết thúc bằng `Z` và ngày hợp lệ theo lịch.
/// Input
/// Param: value — chuỗi timestamp từ server.
/// Output: chuỗi UTC nguyên bản nếu hợp lệ.
/// Errors: `FormatException` nếu thiếu Z, sai lịch hoặc không phải chuỗi.
String requireWireUtc(Object? value) {
  if (value is! String) {
    throw const FormatException('INVALID_WIRE_UTC');
  }
  final match = RegExp(
    r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d{1,9})?Z$',
  ).firstMatch(value);
  if (match == null || match.end != value.length) {
    throw const FormatException('INVALID_WIRE_UTC');
  }
  final year = int.parse(match[1]!);
  final month = int.parse(match[2]!);
  final day = int.parse(match[3]!);
  final hour = int.parse(match[4]!);
  final minute = int.parse(match[5]!);
  final second = int.parse(match[6]!);
  if (month < 1 ||
      month > 12 ||
      day < 1 ||
      day > DateTime.utc(year, month + 1, 0).day ||
      hour > 23 ||
      minute > 59 ||
      second > 59) {
    throw const FormatException('INVALID_WIRE_UTC');
  }
  return value;
}

/// Kiểm tra số nguyên nằm trong đoạn [min, max], loại trừ bool/double.
/// Input
/// Param: value — giá trị JSON cần kiểm tra.
/// Param: min — giá trị nhỏ nhất hợp lệ (mặc định 0).
/// Param: max — giá trị lớn nhất an toàn JSON.
/// Output: số nguyên đã kiểm tra biên.
/// Errors: `FormatException` nếu sai kiểu hoặc ngoài biên.
int requireWireInt(Object? value, {int min = 0, int max = 9007199254740991}) {
  if (value is! int || value < min || value > max) {
    throw const FormatException('INVALID_WIRE_INT');
  }
  return value;
}

/// Đếm số Unicode code points của một chuỗi để đối chiếu giới hạn BA (ví dụ <=500).
/// Input
/// Param: text — chuỗi cần đếm code points (runes).
/// Output: tổng số Unicode scalar/code points.
int countUnicodeCodePoints(String text) => text.runes.length;
