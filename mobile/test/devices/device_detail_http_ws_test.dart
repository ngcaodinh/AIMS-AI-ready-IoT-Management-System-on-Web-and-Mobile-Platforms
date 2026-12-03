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

  test('PR29-002: WebSocketDeviceRealtimeClient tu choi HTTP redirect khi upgrade, giu ticket o origin goc', () async {
    final originServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final targetServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(originServer.close);
    addTearDown(targetServer.close);

    var originHits = 0;
    var targetHits = 0;

    originServer.listen(
      /// Tra HTTP 302 sang origin thu hai de kiem tra client khong duoc di theo Location.
      /// Input
      /// Param: request — request upgrade WebSocket gui toi origin goc.
      (request) async {
        originHits++;
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          'https://127.0.0.1:${targetServer.port}/api/v1/realtime',
        );
        await request.response.close();
      },
    );

    targetServer.listen(
      /// Neu client sai quy tac redirect thi origin thu hai se nhan request va test fail ngay.
      /// Input
      /// Param: request — request le ra khong bao gio duoc toi server thu hai.
      (request) async {
        targetHits++;
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
      },
    );

    final wsClient = WebSocketDeviceRealtimeClient(
      Uri.parse('https://127.0.0.1:${originServer.port}'),
      createClient: () => _PlainLoopbackClient(originServer.port),
    );
    final handle = wsClient.connect(
      ticket: _ticketHex,
      workspaceId: _workspaceId,
      contextGeneration: 11,
    );
    final event = await handle.events.first;
    expect(
      event,
      isA<AppRealtimeClosedEvent>().having(
        /// Tu choi redirect khi upgrade phai dong ket noi o trang thai failed.
        (e) => e.failed,
        'failed',
        isTrue,
      ),
    );
    expect(originHits, 1);
    expect(targetHits, 0);
  });

  test('omitted HTTPS port uses effective 443 while explicit port is preserved without network', () async {
    final cases = <({String origin, int expectedPort})>[
      (origin: 'https://api.example.com', expectedPort: 443),
      (origin: 'https://api.example.com/', expectedPort: 443),
      (origin: 'https://api.example.com:443', expectedPort: 443),
      (origin: 'https://api.example.com:8443', expectedPort: 8443),
    ];

    for (final testCase in cases) {
      final capture = _CaptureUpgradeHttpClient();
      final client = WebSocketDeviceRealtimeClient(
        Uri.parse(testCase.origin),
        createClient: () => capture,
      );
      final handle = client.connect(
        ticket: _ticketHex,
        workspaceId: _workspaceId,
        contextGeneration: 15,
      );
      final event = await handle.events.first;
      expect(
        event,
        isA<AppRealtimeClosedEvent>().having(
          /// Request capture không mở mạng thật nên handle phải đóng ở trạng thái failed.
          (e) => e.failed,
          'failed',
          isTrue,
        ),
      );
      expect(capture.capturedCalls, hasLength(1));
      final call = capture.capturedCalls.single;
      expect(call.method, 'GET');
      expect(call.url.scheme, 'https');
      expect(call.url.host, 'api.example.com');
      expect(call.url.port, testCase.expectedPort);
      expect(call.url.port, isPositive);
      expect(call.url.path, '/api/v1/realtime');
      expect(call.url.query, isEmpty);
      expect(call.request.followRedirects, isFalse);
      expect(call.request.maxRedirects, 0);
    }

    for (final badOrigin in [
      'http://api.example.com',
      'https://api.example.com:0',
      'https://api.example.com/sub',
      'https://api.example.com?q=1',
      'https://user@api.example.com',
    ]) {
      expect(
        () => WebSocketDeviceRealtimeClient(Uri.parse(badOrigin)),
        throwsArgumentError,
      );
    }
  });

  test('WebSocketDeviceRealtimeClient completes positive and negative handshakes via guarded upgrade client', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    final capturedPaths = <String>[];
    final receivedTickets = <String>[];
    var rejectTicket = false;
    final activeSockets = <WebSocket>[];

    server.listen(
      /// Xử lý upgrade WS qua loopback cho cả nhánh `AUTHENTICATED` lẫn từ chối `1008`.
      /// Input
      /// Param: request — request upgrade từ `WebSocketDeviceRealtimeClient`.
      (request) async {
        capturedPaths.add(request.uri.toString());
        final ws = await WebSocketTransformer.upgrade(request);
        activeSockets.add(ws);
        ws.listen(
          /// Kiểm tra ticket frame đầu tiên và phản hồi đúng kịch bản positive/negative.
          /// Input
          /// Param: message — dữ liệu frame đầu tiên từ client.
          (message) {
            receivedTickets.add(message.toString());
            if (rejectTicket) {
              unawaited(ws.close(1008, 'AUTH_INVALID'));
              return;
            }
            ws.add('AUTHENTICATED');
            ws.add(
              jsonEncode({
                'eventId': '00000000-0000-4000-8000-000000000401',
                'type': 'device.presence.changed',
                'workspaceId': _workspaceId,
                'resourceId': _deviceId,
                'revision': 42,
                'occurredAt': '2026-11-27T05:15:00Z',
                'data': {
                  'transitionId': '00000000-0000-4000-8000-000000000402',
                  'from': 'OFFLINE',
                  'to': 'ONLINE',
                  'reason': 'NORMAL',
                  'lastSeen': '2026-11-27T05:15:00Z',
                  'maintenanceJobId': null,
                },
              }),
            );
          },
        );
      },
    );

    final client = WebSocketDeviceRealtimeClient(
      Uri.parse('https://127.0.0.1:${server.port}'),
      createClient: () => _PlainLoopbackClient(server.port),
    );

    // Nhánh positive: AUTHENTICATED + frame presence hợp lệ qua adapter thật.
    final handle = client.connect(
      ticket: _ticketHex,
      workspaceId: _workspaceId,
      contextGeneration: 21,
    );
    final events = await handle.events.take(2).toList();
    expect(events[0], isA<AppRealtimeAuthenticatedEvent>());
    expect(
      events[1],
      isA<AppRealtimeFrameEvent>().having(
        /// Kiểm tra frame presence parse đúng workspace và revision.
        (e) => e.frame.revision,
        'revision',
        42,
      ),
    );
    expect(capturedPaths.single, '/api/v1/realtime');
    expect(receivedTickets.single, _ticketHex);
    await handle.close();

    // Nhánh negative: server đóng 1008 trước AUTHENTICATED -> đóng ở trạng thái failed.
    rejectTicket = true;
    final rejectedHandle = client.connect(
      ticket: _ticketHex,
      workspaceId: _workspaceId,
      contextGeneration: 22,
    );
    final closedEvent = await rejectedHandle.events.first;
    expect(
      closedEvent,
      isA<AppRealtimeClosedEvent>().having(
        /// Đóng kết nối trước `AUTHENTICATED` phải đặt `failed == true`.
        (e) => e.failed,
        'failed',
        isTrue,
      ),
    );

    for (final ws in activeSockets) {
      await ws.close();
    }
  });

  test('PR29-005: post-AUTHENTICATED policy close 1008 sets failed and surfaces closeCode=1008 while 1000 does not', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    var closeCodeToSend = 1008;
    final activeSockets = <WebSocket>[];

    server.listen(
      /// Mô phỏng server đóng kết nối sau `AUTHENTICATED` bằng mã 1008 hoặc 1000.
      /// Input
      /// Param: request — request nâng cấp WebSocket qua loopback.
      (request) async {
        final ws = await WebSocketTransformer.upgrade(request);
        activeSockets.add(ws);
        ws.listen(
          /// Gửi `"AUTHENTICATED"` rồi chủ động đóng kết nối theo mã cấu hình.
          /// Input
          /// Param: _ — frame ticket đầu tiên từ client.
          (_) {
            ws.add('AUTHENTICATED');
            unawaited(
              Future<void>.delayed(
                const Duration(milliseconds: 20),

                /// Đóng socket sau khi đã phát `"AUTHENTICATED"` để kiểm tra post-auth close code.
                () => ws.close(closeCodeToSend, 'POLICY_CHECK'),
              ),
            );
          },
        );
      },
    );

    final client = WebSocketDeviceRealtimeClient(
      Uri.parse('https://127.0.0.1:${server.port}'),
      createClient: () => _PlainLoopbackClient(server.port),
    );

    // 1) Đóng 1008 sau AUTHENTICATED -> failed=true, closeCode=1008, isPolicyClose=true.
    final policyHandle = client.connect(
      ticket: _ticketHex,
      workspaceId: _workspaceId,
      contextGeneration: 31,
    );
    final policyEvents = await policyHandle.events.take(2).toList();
    expect(policyEvents[0], isA<AppRealtimeAuthenticatedEvent>());
    expect(
      policyEvents[1],
      isA<AppRealtimeClosedEvent>()
          .having(
            /// Kiểm tra đóng chính sách 1008 phải đánh dấu failed=true.
            (e) => e.failed,
            'failed',
            isTrue,
          )
          .having(
            /// Kiểm tra giữ nguyên closeCode=1008 cho repository kiểm chứng lại.
            (e) => e.closeCode,
            'closeCode',
            1008,
          )
          .having(
            /// Kiểm tra cờ helper isPolicyClose=true đối với mã 1008.
            (e) => e.isPolicyClose,
            'isPolicyClose',
            isTrue,
          ),
    );

    // 2) Đóng bình thường 1000 sau AUTHENTICATED -> failed=false, closeCode=1000, isPolicyClose=false.
    closeCodeToSend = 1000;
    final normalHandle = client.connect(
      ticket: _ticketHex,
      workspaceId: _workspaceId,
      contextGeneration: 32,
    );
    final normalEvents = await normalHandle.events.take(2).toList();
    expect(normalEvents[0], isA<AppRealtimeAuthenticatedEvent>());
    expect(
      normalEvents[1],
      isA<AppRealtimeClosedEvent>()
          .having(
            /// Đóng 1000 sau xác thực là ngắt kết nối bình thường.
            (e) => e.failed,
            'failed',
            isFalse,
          )
          .having(
            /// Giữ nguyên mã đóng 1000 từ server.
            (e) => e.closeCode,
            'closeCode',
            1000,
          )
          .having(
            /// Không gắn cờ policy close cho mã 1000.
            (e) => e.isPolicyClose,
            'isPolicyClose',
            isFalse,
          ),
    );

    for (final ws in activeSockets) {
      await ws.close();
    }
  });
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

/// `HttpClient` giả không mở socket mạng, chỉ ghi lại method/URI và state chống redirect khi nâng cấp WS.
final class _CaptureUpgradeHttpClient implements HttpClient {
  /// Tạo bản ghi lưu các lời gọi upgrade và callback proxy để assert trong test.
  _CaptureUpgradeHttpClient();

  final capturedCalls =
      <({String method, Uri url, _CaptureUpgradeRequest request})>[];
  String Function(Uri url)? _findProxy;
  Duration? _connectionTimeout;

  /// Gán hàm resolve proxy trên client giả nhằm kiểm tra adapter đã vô hiệu hóa proxy trước handshake.
  /// Input
  /// Param: f — callback resolve proxy (phải là `null` ở adapter thật).
  @override
  set findProxy(String Function(Uri url)? f) => _findProxy = f;

  /// Output: thời gian chờ kết nối hiện tại của client giả.
  @override
  Duration? get connectionTimeout => _connectionTimeout;

  /// Gán thời gian chờ kết nối trước khi mở request nâng cấp WebSocket.
  /// Input
  /// Param: value — khoảng timeout do adapter cấu hình.
  @override
  set connectionTimeout(Duration? value) => _connectionTimeout = value;

  /// Ghi nhận method/URI upgrade mà không mở socket mạng thật, trả về request giả để adapter hardening redirect.
  /// Input
  /// Param: method — phương thức HTTP gửi tới endpoint realtime.
  /// Param: url — URI đã chuyển sang `https://` kèm effective port.
  /// Output: `_CaptureUpgradeRequest` cho phép adapter gán `followRedirects` và `maxRedirects`.
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    // Khẳng định proxy luôn tắt trước khi adapter mở upgrade request.
    assert(_findProxy == null);
    final req = _CaptureUpgradeRequest(url);
    capturedCalls.add((method: method, url: url, request: req));
    return req;
  }

  /// Đóng client giả không tạo kết nối mạng.
  /// Input
  /// Param: force — cờ buộc đóng tức thì.
  @override
  void close({bool force = false}) {}

  /// Bỏ qua các member `HttpClient` khác không tham gia đường dẫn `openUrl` trong test capture.
  /// Input
  /// Param: invocation — thông tin lời gọi phương thức/getter/setter dự phòng.
  /// Output: luôn trả `null` vì không có I/O nền.
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Request giả dùng trong test capture để kiểm tra `followRedirects`/`maxRedirects` mà không chạm socket thật.
final class _CaptureUpgradeRequest implements HttpClientRequest {
  /// Khởi tạo request giả gắn với `uri` nâng cấp vừa bị chặn trước khi nối mạng.
  /// Input
  /// Param: uri — URI đầy đủ truyền vào `openUrl`.
  _CaptureUpgradeRequest(this.uri);

  @override
  final Uri uri;

  @override
  bool followRedirects = true;

  @override
  int maxRedirects = 5;

  final _headers = _CaptureHttpHeaders();

  /// Output: bộ header tối thiểu để `WebSocket.connect` ghi các header bắt tay RFC 6455.
  @override
  HttpHeaders get headers => _headers;

  /// Chặn bước gửi request ra mạng bằng `SocketException` cố định ngay sau khi đã ghi nhận header/cấu hình redirect.
  /// Output: `Future` lỗi với `SocketException('CAPTURE_ONLY_NO_NETWORK')`.
  @override
  Future<HttpClientResponse> close() =>
      Future.error(const SocketException('CAPTURE_ONLY_NO_NETWORK'));

  /// Bỏ qua các member `HttpClientRequest` không dùng tới trong test capture không mở mạng.
  /// Input
  /// Param: invocation — thông tin lời gọi dự phòng.
  /// Output: luôn trả `null`.
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Bộ header giả tối thiểu phục vụ `WebSocket.connect` gắn handshake header trong test không mở mạng.
final class _CaptureHttpHeaders implements HttpHeaders {
  /// Ghi đè giá trị header handshake trong RAM mà không truyền qua socket.
  /// Input
  /// Param: name — tên HTTP header.
  /// Param: value — giá trị header.
  /// Param: preserveHeaderCase — giữ nguyên hoa/thường tên header nếu cần.
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  /// Thêm giá trị header handshake trong RAM phục vụ quá trình chuẩn bị `WebSocket.connect`.
  /// Input
  /// Param: name — tên HTTP header.
  /// Param: value — giá trị header.
  /// Param: preserveHeaderCase — giữ nguyên hoa/thường tên header nếu cần.
  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {}

  /// Bỏ qua các member `HttpHeaders` không dùng trong test capture.
  /// Input
  /// Param: invocation — thông tin lời gọi dự phòng.
  /// Output: luôn trả `null`.
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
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
