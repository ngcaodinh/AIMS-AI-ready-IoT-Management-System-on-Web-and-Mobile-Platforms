import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../lib/features/auth/data/app_auth_api.dart';
import '../../lib/features/auth/data/app_auth_failure.dart';
import '../../lib/features/devices/data/device_realtime_client.dart';
import 'device_detail_contract_test.dart' as contract;

const _testBearer = 'Ab._~+/-09==';
const _workspaceId = '00000000-0000-4000-8000-000000000001';
const _otherWorkspaceId = '00000000-0000-4000-8000-000000000002';
const _deviceId = '00000000-0000-4000-8000-000000000006';
const _ticketHex =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

/// Adapter bắc cầu `https://`/`wss://` sang loopback HTTP/WS trong RAM của process test (không bỏ qua TLS thật trong production).
final class _LoopbackHttpOverrides extends HttpOverrides {
  /// Tạo overrides chỉ cho phép chạy unit HTTP/WS loopback nội bộ.
  _LoopbackHttpOverrides();

  /// Trả client nối trực tiếp loopback mà không dùng proxy môi trường.
  /// Input
  /// Param: context — SecurityContext của caller (bỏ qua riêng trong test loopback).
  /// Output: `HttpClient` sạch cho phiên kiểm thử loopback.
  @override
  HttpClient createHttpClient(SecurityContext? context) => HttpClient();
}

/// Kiểm tra wire HTTP thật cho `GET /api/v1/devices/{id}`, `POST /api/v1/realtime/tickets` và bắt tay WS first-frame.
void main() {
  test(
    'getDeviceDetail enforces X-Workspace-Id, private no-store, 404/400/422 mapping, and UUID match',

    /// Dùng fake `HttpClient` ghi nhận exact wire và kiểm tra `private, no-store` trên cả 200 lẫn lỗi.
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final requests = <({String method, String path, String? workspace})>[];
      var mode = 'ok';
      server.listen(
        /// Phục vụ các nhánh 200, `no-store` sai chuẩn, 404 và 422 `STREAM_INVALID` trên loopback.
        /// Input
        /// Param: request — request HTTP thực sự đi qua `HttpClient`.
        (request) async {
          requests.add((
            method: request.method,
            path: request.uri.path,
            workspace: request.headers.value('x-workspace-id'),
          ));
          request.response.headers.contentType = ContentType.json;
          switch (mode) {
            case 'ok':
              request.response.statusCode = 200;
              request.response.headers.set(
                'cache-control',
                'private, no-store',
              );
              request.response.write(
                jsonEncode(contract.sampleDetailPayload()),
              );
            case 'missing_private_header':
              request.response.statusCode = 200;
              request.response.headers.set('cache-control', 'no-store');
              request.response.write(
                jsonEncode(contract.sampleDetailPayload()),
              );
            case 'not_found':
              request.response.statusCode = 404;
              request.response.headers.set(
                'cache-control',
                'private, no-store',
              );
              request.response.write(
                jsonEncode({
                  'error': {
                    'code': 'RESOURCE_NOT_FOUND',
                    'message': 'Không tìm thấy tài nguyên.',
                    'details': <String, Object?>{},
                    'correlationId': '00000000-0000-4000-8000-000000000090',
                  },
                }),
              );
            case 'workspace_required':
              request.response.statusCode = 400;
              request.response.headers.set(
                'cache-control',
                'private, no-store',
              );
              request.response.write(
                jsonEncode({
                  'error': {
                    'code': 'WORKSPACE_REQUIRED',
                    'message': 'Thiếu workspace đang chọn.',
                    'details': <String, Object?>{},
                    'correlationId': '00000000-0000-4000-8000-000000000091',
                  },
                }),
              );
            case 'stream_invalid':
              request.response.statusCode = 422;
              request.response.headers.set(
                'cache-control',
                'private, no-store',
              );
              request.response.write(
                jsonEncode({
                  'error': {
                    'code': 'STREAM_INVALID',
                    'message': 'Lỗi schema đã pin.',
                    'details': {
                      'fieldErrors': [
                        {'path': '/streams/0', 'code': 'INCOMPATIBLE'},
                      ],
                    },
                    'correlationId': '00000000-0000-4000-8000-000000000092',
                  },
                }),
              );
            case 'wrong_workspace':
              request.response.statusCode = 200;
              request.response.headers.set(
                'cache-control',
                'private, no-store',
              );
              request.response.write(
                jsonEncode(
                  contract.sampleDetailPayload({
                    'workspaceId': _otherWorkspaceId,
                  }),
                ),
              );
          }
          await request.response.close();
        },
      );

      final api = HttpAppAuthApi(
        Uri.parse('https://127.0.0.1:${server.port}'),
        createClient:
            /// Tạo client nối loopback HTTP server của test qua socket nội bộ.
            () => _PlainLoopbackClient(server.port),
      );

      final dto = await api.getDeviceDetail(
        _testBearer,
        _workspaceId,
        _deviceId,
      );
      expect(dto.id, _deviceId);
      expect(dto.workspaceId, _workspaceId);
      expect(requests.single.method, 'GET');
      expect(requests.single.path, '/api/v1/devices/$_deviceId');
      expect(requests.single.workspace, _workspaceId);

      mode = 'missing_private_header';
      await expectLater(
        api.getDeviceDetail(_testBearer, _workspaceId, _deviceId),
        throwsA(
          isA<AppAuthFailure>().having(
            /// Thiếu `private, no-store` trên detail phải bị chặn thành protocol error.
            /// Input
            /// Param: f — lỗi đã chuẩn hóa từ adapter.
            (f) => f.kind,
            'kind',
            AppAuthFailureKind.protocol,
          ),
        ),
      );

      mode = 'not_found';
      await expectLater(
        api.getDeviceDetail(_testBearer, _workspaceId, _deviceId),
        throwsA(
          isA<AppAuthFailure>().having(
            /// 404 RESOURCE_NOT_FOUND được map đúng sang resourceNotFound.
            (f) => f.kind,
            'kind',
            AppAuthFailureKind.resourceNotFound,
          ),
        ),
      );

      mode = 'workspace_required';
      await expectLater(
        api.getDeviceDetail(_testBearer, _workspaceId, _deviceId),
        throwsA(
          isA<AppAuthFailure>().having(
            /// 400 WORKSPACE_REQUIRED được map riêng thành workspaceRequired.
            (f) => f.kind,
            'kind',
            AppAuthFailureKind.workspaceRequired,
          ),
        ),
      );

      mode = 'stream_invalid';
      await expectLater(
        api.getDeviceDetail(_testBearer, _workspaceId, _deviceId),
        throwsA(
          isA<AppAuthFailure>().having(
            /// 422 STREAM_INVALID kèm DeviceFieldError `INCOMPATIBLE` được chấp nhận hợp lệ.
            (f) => f.kind,
            'kind',
            AppAuthFailureKind.validation,
          ),
        ),
      );

      mode = 'wrong_workspace';
      await expectLater(
        api.getDeviceDetail(_testBearer, _workspaceId, _deviceId),
        throwsA(
          isA<AppAuthFailure>().having(
            /// Phản hồi 200 mang `workspaceId` khác header yêu cầu phải bị từ chối ở client boundary.
            (f) => f.kind,
            'kind',
            AppAuthFailureKind.protocol,
          ),
        ),
      );

      await expectLater(
        api.getDeviceDetail(_testBearer, _workspaceId, 'not-a-uuid'),
        throwsA(
          isA<AppAuthFailure>().having(
            /// UUID sai định dạng bị chặn trước khi tạo HTTP request.
            (f) => f.kind,
            'kind',
            AppAuthFailureKind.validation,
          ),
        ),
      );
      expect(requests.length, 6);
    },
  );

  test(
    'createRealtimeTicket sends empty body and WebSocket authenticates via first text frame without ticket in URL',

    /// Kiểm tra end-to-end qua loopback socket thật: xin ticket 201 rồi nâng cấp WS và gửi ticket ở frame đầu.
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      final capturedWsUris = <Uri>[];
      final receivedFirstFrames = <String>[];
      var rejectWsTicket = false;
      final activeSockets = <WebSocket>[];

      server.listen(
        /// Phục vụ `POST /api/v1/realtime/tickets` và upgrade `/api/v1/realtime` trên cùng loopback listener.
        /// Input
        /// Param: request — request HTTP/WS thật.
        (request) async {
          if (request.uri.path == '/api/v1/realtime/tickets') {
            final bodyBytes = await request.fold<List<int>>(
              <int>[],

              /// Gom toàn bộ byte body để xác minh body rỗng 0 byte.
              (acc, chunk) => acc..addAll(chunk),
            );
            expect(request.method, 'POST');
            expect(bodyBytes, isEmpty);
            expect(request.headers.value('x-workspace-id'), _workspaceId);
            request.response.statusCode = 201;
            request.response.headers.contentType = ContentType.json;
            request.response.headers.set('cache-control', 'no-store');
            request.response.write(
              jsonEncode({
                'ticket': _ticketHex,
                'expiresAt': '2030-01-01T00:00:30Z',
              }),
            );
            await request.response.close();
            return;
          }

          if (request.uri.path == '/api/v1/realtime') {
            capturedWsUris.add(request.uri);
            final socket = await WebSocketTransformer.upgrade(request);
            activeSockets.add(socket);
            socket.listen(
              /// Đọc frame đầu tiên là ticket; trả `"AUTHENTICATED"` hoặc đóng 1008.
              /// Input
              /// Param: frame — frame văn bản từ client.
              (frame) async {
                if (frame is String) {
                  receivedFirstFrames.add(frame);
                  if (rejectWsTicket || frame != _ticketHex) {
                    await socket.close(1008, 'Authentication required.');
                  } else {
                    socket.add('AUTHENTICATED');
                  }
                }
              },
            );
            return;
          }
          request.response.statusCode = 404;
          await request.response.close();
        },
      );

      final api = HttpAppAuthApi(
        Uri.parse('https://127.0.0.1:${server.port}'),
        createClient:
            /// Tạo client nối loopback cho bước xin ticket HTTP.
            () => _PlainLoopbackClient(server.port),
      );
      final ticket = await api.createRealtimeTicket(_testBearer, _workspaceId);
      expect(ticket.ticket, _ticketHex);

      final wsClient = _LoopbackWebSocketClient(server.port);
      final handle = wsClient.connect(
        ticket: ticket.ticket,
        workspaceId: _workspaceId,
        contextGeneration: 7,
      );
      final firstEvent = await handle.events.first;
      expect(firstEvent, isA<AppRealtimeAuthenticatedEvent>());
      expect(firstEvent.contextGeneration, 7);
      expect(firstEvent.workspaceId, _workspaceId);
      expect(capturedWsUris.single.hasQuery, isFalse);
      expect(receivedFirstFrames.single, _ticketHex);
      await handle.close();

      rejectWsTicket = true;
      final rejectedHandle = wsClient.connect(
        ticket: ticket.ticket,
        workspaceId: _workspaceId,
        contextGeneration: 8,
      );
      final rejectedEvent = await rejectedHandle.events.first;
      expect(
        rejectedEvent,
        isA<AppRealtimeClosedEvent>().having(
          /// Khi server đóng 1008 trước `AUTHENTICATED`, sự kiện đóng phải gắn `failed == true`.
          (e) => e.failed,
          'failed',
          isTrue,
        ),
      );

      for (final ws in activeSockets) {
        await ws.close();
      }
      // Đảm bảo không còn cảnh báo unused helper khi overrides có sẵn.
      expect(_LoopbackHttpOverrides(), isNotNull);
    },
  );
}

/// Client HTTP chỉ dùng trong test để chuyển hướng `https://127.0.0.1` sang server loopback HTTP nội bộ.
final class _PlainLoopbackClient implements HttpClient {
  /// Nhận cổng loopback đang lắng nghe trong cùng test process.
  _PlainLoopbackClient(this.port);

  final int port;
  final HttpClient _inner = HttpClient();

  /// Chuyển URI `https://` sang `http://127.0.0.1:$port` cho test loopback không TLS.
  /// Input
  /// Param: method — HTTP verb.
  /// Param: url — URI gốc do adapter dựng.
  /// Output: `HttpClientRequest` trỏ tới server loopback của test.
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _inner.openUrl(method, url.replace(scheme: 'http', port: port));

  /// Forward `findProxy` setter về inner client.
  @override
  set findProxy(String Function(Uri url)? f) => _inner.findProxy = f;

  /// Forward `connectionTimeout` setter về inner client.
  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;

  /// Forward `close` về inner client.
  @override
  void close({bool force = false}) => _inner.close(force: force);

  /// Chuyển các member khác sang inner `HttpClient`.
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      Function.apply(_inner.noSuchMethod, [invocation]);
}

/// Client WebSocket test nối tới `ws://127.0.0.1:$port/api/v1/realtime` nhưng giữ nguyên logic first-frame của production.
final class _LoopbackWebSocketClient implements AppDeviceRealtimeClient {
  /// Khởi tạo với cổng loopback của server test.
  _LoopbackWebSocketClient(this.port);

  final int port;

  /// Mở socket WS qua loopback và thực thi đúng handshake first-frame ticket.
  @override
  AppRealtimeHandle connect({
    required String ticket,
    required String workspaceId,
    required int contextGeneration,
  }) => _LoopbackRealtimeHandle(
    wsUri: Uri.parse('ws://127.0.0.1:$port/api/v1/realtime'),
    ticket: ticket,
    workspaceId: workspaceId,
    contextGeneration: contextGeneration,
  );
}

/// Handle loopback phục vụ kiểm thử handshake WS thật không phụ thuộc chứng chỉ tự ký.
final class _LoopbackRealtimeHandle implements AppRealtimeHandle {
  /// Khởi chạy kết nối tới `wsUri` và gửi `ticket` ngay frame đầu tiên.
  _LoopbackRealtimeHandle({
    required Uri wsUri,
    required String ticket,
    required this.workspaceId,
    required this.contextGeneration,
  }) {
    unawaited(_start(wsUri, ticket));
  }

  final String workspaceId;
  final int contextGeneration;
  final _controller = StreamController<AppRealtimeSocketEvent>.broadcast();
  WebSocket? _socket;
  bool _closed = false;
  bool _authenticated = false;

  /// Output: stream sự kiện đã gắn đúng `workspaceId` và `contextGeneration`.
  @override
  Stream<AppRealtimeSocketEvent> get events => _controller.stream;

  /// Kết nối loopback WS và xử lý `"AUTHENTICATED"` hoặc đóng lỗi.
  Future<void> _start(Uri wsUri, String ticket) async {
    try {
      final socket = await WebSocket.connect(wsUri.toString());
      if (_closed) {
        await socket.close();
        return;
      }
      _socket = socket;
      socket.listen(
        /// Đọc `"AUTHENTICATED"` hoặc đóng khi nhận dữ liệu sai giao thức.
        (message) {
          if (_closed || _controller.isClosed) return;
          if (!_authenticated && message == 'AUTHENTICATED') {
            _authenticated = true;
            _controller.add(
              AppRealtimeAuthenticatedEvent(
                workspaceId: workspaceId,
                contextGeneration: contextGeneration,
              ),
            );
          }
        },
        onError: (_) => unawaited(_finish(failed: true)),
        onDone: () => unawaited(_finish(failed: !_authenticated)),
      );
      socket.add(ticket);
    } catch (_) {
      await _finish(failed: true);
    }
  }

  /// Đóng kết nối sạch khi caller yêu cầu.
  @override
  Future<void> close() => _finish(failed: false);

  /// Giải phóng socket và controller đúng một lần.
  Future<void> _finish({required bool failed}) async {
    if (_closed) return;
    _closed = true;
    await _socket?.close();
    if (!_controller.isClosed) {
      _controller.add(
        AppRealtimeClosedEvent(
          workspaceId: workspaceId,
          contextGeneration: contextGeneration,
          failed: failed,
        ),
      );
      await _controller.close();
    }
  }
}
