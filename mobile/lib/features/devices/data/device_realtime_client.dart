import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../../../core/validation/uuid_validation.dart';
import 'device_detail_snapshot.dart';

/// Phản hồi cấp ticket realtime dùng một lần từ `POST /api/v1/realtime/tickets`.
final class RealtimeTicketResponse {
  /// Khởi tạo đối tượng ticket ngắn hạn chỉ giữ trong RAM tới khi gửi frame đầu tiên.
  /// Input
  /// Param: ticket — chuỗi hex 64 ký tự từ máy chủ, không ghi log hay lưu disk.
  /// Param: expiresAt — mốc hết hạn UTC (tối đa 30 giây theo clock server).
  const RealtimeTicketResponse({required this.ticket, required this.expiresAt});

  final String ticket;
  final DateTime expiresAt;

  /// Kiểm tra cấu trúc `RealtimeTicketResponse` (`additionalProperties: false`).
  /// Input
  /// Param: value — JSON từ response 201 `POST /api/v1/realtime/tickets`.
  /// Output: đối tượng bất biến chứa ticket và thời điểm hết hạn.
  /// Errors: FormatException cố định khi thiếu/dư trường hoặc ticket không phải 64 hex thường.
  factory RealtimeTicketResponse.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        value.length != 2 ||
        !value.containsKey('ticket') ||
        !value.containsKey('expiresAt')) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    final ticket = value['ticket'];
    final expiresAt = value['expiresAt'];
    if (ticket is! String) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    final match = _ticketHexPattern.firstMatch(ticket);
    if (match == null || match.end != ticket.length) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    return RealtimeTicketResponse(
      ticket: ticket,
      expiresAt: _parseStrictUtc(expiresAt),
    );
  }
}

/// Trạng thái kết nối WebSocket theo ngữ cảnh workspace hiện hành.
enum RealtimeConnectionPhase {
  disconnected,
  connecting,
  authenticated,
  failed;

  /// Output: nhãn tiếng Việt mô tả trung thực trạng thái kênh realtime.
  String get label => switch (this) {
    disconnected => 'Realtime chưa kết nối',
    connecting => 'Đang xác thực realtime',
    authenticated => 'Realtime đã xác thực',
    failed => 'Mất kết nối realtime',
  };
}

/// Khung sự kiện realtime chuẩn hóa theo `contracts/schemas/device/device-presence-event.v1.json`.
final class RealtimeEventFrame {
  /// Khởi tạo bản ghi sự kiện đã kiểm workspace/resource scope.
  /// Input
  /// Param: eventId — UUID duy nhất của lần chuyển trạng thái từ outbox.
  /// Param: type — tên loại sự kiện (`device.presence.changed`).
  /// Param: workspaceId — UUID workspace phát sự kiện.
  /// Param: resourceId — UUID thiết bị gắn với sự kiện.
  /// Param: revision — số revision dương của presence stream.
  /// Param: occurredAt — thời điểm phát sinh sự kiện (UTC).
  /// Param: connectivityTo — trạng thái kết nối đích nếu có trong payload.
  /// Param: lastSeen — thời điểm lastSeen mới nếu có.
  const RealtimeEventFrame({
    required this.eventId,
    required this.type,
    required this.workspaceId,
    required this.resourceId,
    required this.revision,
    required this.occurredAt,
    this.connectivityTo,
    this.lastSeen,
  });

  final String eventId;
  final String type;
  final String workspaceId;
  final String resourceId;
  final int revision;
  final DateTime occurredAt;
  final DeviceConnectivity? connectivityTo;
  final DateTime? lastSeen;

  /// Parse frame JSON bất kỳ từ server; từ chối frame sai cấu trúc, dư field hoặc thiếu UTC `Z`.
  /// Input
  /// Param: value — payload JSON decode từ text frame WebSocket.
  /// Output: `RealtimeEventFrame` hợp lệ.
  /// Errors: FormatException cố định nếu vi phạm schema envelope v1.
  factory RealtimeEventFrame.fromJson(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    const allowedTop = {
      'eventId',
      'type',
      'workspaceId',
      'resourceId',
      'revision',
      'occurredAt',
      'data',
    };
    if (value.length != allowedTop.length ||
        !allowedTop.every(value.containsKey)) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    final eventId = value['eventId'];
    final type = value['type'];
    final workspaceId = value['workspaceId'];
    final resourceId = value['resourceId'];
    final revision = value['revision'];
    final data = value['data'];
    if (!_strictUuid(eventId) ||
        type != 'device.presence.changed' ||
        !_strictUuid(workspaceId) ||
        !_strictUuid(resourceId) ||
        revision is! int ||
        revision < 1 ||
        data is! Map<String, dynamic>) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    const allowedData = {
      'transitionId',
      'from',
      'to',
      'reason',
      'lastSeen',
      'maintenanceJobId',
    };
    if (data.length != allowedData.length ||
        !allowedData.every(data.containsKey)) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    final transitionId = data['transitionId'];
    final from = data['from'];
    final to = data['to'];
    final reason = data['reason'];
    final maintenanceJobId = data['maintenanceJobId'];
    if (!_strictUuid(transitionId) ||
        !const {'UNKNOWN', 'ONLINE', 'OFFLINE'}.contains(from) ||
        !const {'ONLINE', 'OFFLINE'}.contains(to) ||
        from == to ||
        !const {'NORMAL', 'OTA_MAINTENANCE'}.contains(reason) ||
        (maintenanceJobId != null && !_strictUuid(maintenanceJobId))) {
      throw const FormatException('PROTOCOL_ERROR');
    }
    return RealtimeEventFrame(
      eventId: eventId as String,
      type: type as String,
      workspaceId: workspaceId as String,
      resourceId: resourceId as String,
      revision: revision,
      occurredAt: _parseStrictUtc(value['occurredAt']),
      connectivityTo: DeviceConnectivity.fromWire(to),
      lastSeen: _parseStrictUtc(data['lastSeen']),
    );
  }
}

/// Capability đọc chi tiết thiết bị theo UUID và xin ticket WebSocket đã scope workspace.
abstract interface class AppDeviceApi {
  /// Gọi `GET /api/v1/devices/{id}` kèm `X-Workspace-Id` và bearer từ repository.
  /// Input
  /// Param: token — bearer thuộc phiên hiện hành.
  /// Param: workspaceId — UUID workspace đang chọn.
  /// Param: deviceId — UUID thiết bị cần đọc chi tiết.
  /// Output: `DeviceDetailSnapshot` bất biến, không chứa secret.
  Future<DeviceDetailSnapshot> getDeviceDetail(
    String token,
    String workspaceId,
    String deviceId,
  );

  /// Xin ticket single-use 30 giây từ `POST /api/v1/realtime/tickets` (body rỗng).
  /// Input
  /// Param: token — bearer thuộc phiên hiện hành.
  /// Param: workspaceId — UUID workspace đích.
  /// Output: ticket hex 64 ký tự dùng đúng một lần.
  Future<RealtimeTicketResponse> createRealtimeTicket(
    String token,
    String workspaceId,
  );
}

/// Sự kiện vòng đời từ một kết nối WebSocket đã gắn chặt `contextGeneration` và `workspaceId`.
sealed class AppRealtimeSocketEvent {
  /// Khởi tạo sự kiện gắn định danh ngữ cảnh để tầng repository lọc stale generation.
  /// Input
  /// Param: workspaceId — UUID workspace mà kết nối này thuộc về.
  /// Param: contextGeneration — thế hệ ngữ cảnh lúc mở kết nối.
  const AppRealtimeSocketEvent({
    required this.workspaceId,
    required this.contextGeneration,
  });

  final String workspaceId;
  final int contextGeneration;
}

/// Thông báo socket đã hoàn tất first-frame ticket và nhận `"AUTHENTICATED"` từ server.
final class AppRealtimeAuthenticatedEvent extends AppRealtimeSocketEvent {
  /// Tạo sự kiện đã xác thực cho đúng generation.
  const AppRealtimeAuthenticatedEvent({
    required super.workspaceId,
    required super.contextGeneration,
  });
}

/// Thông báo nhận được frame sự kiện đã parse hợp lệ từ server.
final class AppRealtimeFrameEvent extends AppRealtimeSocketEvent {
  /// Tạo sự kiện mang frame đã kiểm cấu trúc.
  /// Input
  /// Param: frame — sự kiện hợp lệ đã kiểm schema.
  const AppRealtimeFrameEvent({
    required super.workspaceId,
    required super.contextGeneration,
    required this.frame,
  });

  final RealtimeEventFrame frame;
}

/// Thông báo socket đã đóng hoặc xác thực thất bại.
final class AppRealtimeClosedEvent extends AppRealtimeSocketEvent {
  /// Tạo sự kiện đóng kết nối.
  /// Input
  /// Param: failed — true nếu đóng bất thường, lỗi transport hoặc đóng do chính sách (`1008`).
  /// Param: closeCode — mã đóng WebSocket do peer gửi (ví dụ `1008` policy violation) nếu có.
  const AppRealtimeClosedEvent({
    required super.workspaceId,
    required super.contextGeneration,
    required this.failed,
    this.closeCode,
  });

  final bool failed;
  final int? closeCode;

  /// Output: true khi máy chủ đóng socket với mã chính sách/thu hồi phiên `1008`.
  bool get isPolicyClose => closeCode == 1008;
}

/// Handle điều khiển một kết nối WebSocket duy nhất; đóng là idempotent.
abstract interface class AppRealtimeHandle {
  /// Output: stream sự kiện thuộc đúng kết nối này.
  Stream<AppRealtimeSocketEvent> get events;

  /// Đóng kết nối WebSocket ngay lập tức khi đổi workspace, suspend hoặc logout.
  Future<void> close();
}

/// Client trừu tượng mở kết nối WebSocket qua first-frame ticket mà không đưa ticket vào URL.
abstract interface class AppDeviceRealtimeClient {
  /// Mở kết nối `wss://.../api/v1/realtime` và gửi `ticket` ở text frame đầu tiên.
  /// Input
  /// Param: ticket — ticket 64 hex từ `POST /api/v1/realtime/tickets`.
  /// Param: workspaceId — UUID workspace đích gắn với kết nối.
  /// Param: contextGeneration — `contextGeneration` hiện hành để chặn callback muộn.
  /// Output: handle quản lý vòng đời socket và stream sự kiện.
  AppRealtimeHandle connect({
    required String ticket,
    required String workspaceId,
    required int contextGeneration,
  });
}

/// Cài đặt WebSocket thật dùng chung `HttpClient` TLS factory (`AUTH_LAB_CA_CERT` / SDK roots).
final class WebSocketDeviceRealtimeClient implements AppDeviceRealtimeClient {
  /// Khởi tạo client với HTTPS origin cố định và factory TLS dùng chung với `HttpAppAuthApi`.
  /// Input
  /// Param: baseUri — HTTPS origin-only đã được kiểm ở bootstrap.
  /// Param: createClient — factory tạo `HttpClient` riêng mỗi lần nâng cấp WebSocket.
  /// Param: handshakeTimeout — thời gian tối đa chờ upgrade + `"AUTHENTICATED"` (mặc định 5 giây).
  WebSocketDeviceRealtimeClient(
    Uri baseUri, {
    HttpClient Function()? createClient,
    Duration handshakeTimeout = const Duration(seconds: 5),
  }) : _wsUri = _buildWsUri(baseUri),
       _createClient = createClient ?? HttpClient.new,
       _handshakeTimeout = handshakeTimeout;

  final Uri _wsUri;
  final HttpClient Function() _createClient;
  final Duration _handshakeTimeout;

  /// Xây dựng URI `wss://.../api/v1/realtime` sạch, không query hoặc fragment để không lộ ticket.
  /// Input
  /// Param: baseUri — HTTPS origin đã xác thực ở startup.
  /// Output: URI WebSocket thuần path `/api/v1/realtime` kèm effective port (mặc định 443 nếu bỏ trống).
  static Uri _buildWsUri(Uri baseUri) {
    final effectivePort = baseUri.hasPort ? baseUri.port : 443;
    if (baseUri.scheme != 'https' ||
        !baseUri.hasAuthority ||
        baseUri.host.isEmpty ||
        baseUri.userInfo.isNotEmpty ||
        baseUri.hasQuery ||
        baseUri.hasFragment ||
        (baseUri.path.isNotEmpty && baseUri.path != '/') ||
        effectivePort < 1 ||
        effectivePort > 65535) {
      throw ArgumentError('INVALID_AUTH_API_ORIGIN');
    }
    // Đặt port tường minh vào URI wss vì Uri Dart trả port=0 cho scheme wss khi không ghi port.
    return baseUri.replace(
      scheme: 'wss',
      port: effectivePort,
      path: '/api/v1/realtime',
      query: null,
      fragment: null,
    );
  }

  /// Mở socket mới với TLS context riêng và giao thức first-frame ticket.
  /// Input
  /// Param: ticket — capability 64 hex giữ trong RAM.
  /// Param: workspaceId — UUID workspace hiện hành.
  /// Param: contextGeneration — thế hệ ngữ cảnh lúc khởi tạo kết nối.
  /// Output: `_ManagedWebSocketHandle` tự động đóng nếu quá hạn handshake hoặc bị thu hồi.
  @override
  AppRealtimeHandle connect({
    required String ticket,
    required String workspaceId,
    required int contextGeneration,
  }) => _ManagedWebSocketHandle(
    wsUri: _wsUri,
    createClient: _createClient,
    handshakeTimeout: _handshakeTimeout,
    ticket: ticket,
    workspaceId: workspaceId,
    contextGeneration: contextGeneration,
  );
}

/// Quản lý vòng đời bất đồng bộ của một WebSocket thật, bảo đảm đóng sạch và không rò ticket.
final class _ManagedWebSocketHandle implements AppRealtimeHandle {
  /// Bắt đầu nâng cấp và gửi ticket trong frame đầu tiên mà không ghi log ticket.
  _ManagedWebSocketHandle({
    required Uri wsUri,
    required HttpClient Function() createClient,
    required Duration handshakeTimeout,
    required String ticket,
    required this.workspaceId,
    required this.contextGeneration,
  }) {
    unawaited(_run(wsUri, createClient, handshakeTimeout, ticket));
  }

  final String workspaceId;
  final int contextGeneration;
  final _controller = StreamController<AppRealtimeSocketEvent>.broadcast();
  HttpClient? _client;
  WebSocket? _socket;
  StreamSubscription<dynamic>? _subscription;
  Timer? _authTimer;
  bool _closed = false;
  bool _authenticated = false;

  /// Output: stream sự kiện đã gắn đúng `workspaceId` và `contextGeneration`.
  @override
  Stream<AppRealtimeSocketEvent> get events => _controller.stream;

  /// Thực hiện upgrade TLS, gửi frame ticket đầu tiên và lắng nghe `AUTHENTICATED` + frame tiếp theo.
  /// Input
  /// Param: wsUri — đường dẫn `wss://.../api/v1/realtime`.
  /// Param: createClient — factory tạo `HttpClient` tách biệt khỏi pool mặc định.
  /// Param: handshakeTimeout — ngân sách tối đa chờ `"AUTHENTICATED"`.
  /// Param: ticket — chuỗi 64 hex gửi đúng một lần ở frame đầu.
  Future<void> _run(
    Uri wsUri,
    HttpClient Function() createClient,
    Duration handshakeTimeout,
    String ticket,
  ) async {
    try {
      if (_closed) return;
      final client = createClient();
      // Tắt proxy mặc định giống HTTP adapter để không rò ticket/handshake qua biến môi trường.
      client.findProxy = null;
      client.connectionTimeout = handshakeTimeout;
      _client = client;

      // Bọc HttpClient để tắt redirect trong quá trình nâng cấp WebSocket, giữ ticket tại origin gốc.
      final guardedClient = _NoRedirectHttpClient(
        inner: client,
        expectedWsUri: wsUri,
      );

      final socket = await WebSocket.connect(
        wsUri.toString(),
        customClient: guardedClient,
      ).timeout(handshakeTimeout);
      if (_closed) {
        await socket.close();
        client.close(force: true);
        return;
      }
      _socket = socket;

      // Đặt timer chặn trường hợp server im lặng quá 5s mà không trả `AUTHENTICATED`.
      _authTimer = Timer(
        handshakeTimeout,

        /// Đóng socket khi quá thời hạn chờ `"AUTHENTICATED"` từ server.
        () {
          if (!_authenticated && !_closed) {
            unawaited(_terminate(failed: true));
          }
        },
      );

      _subscription = socket.listen(
        _onMessage,

        /// Đánh dấu kết nối lỗi khi luồng WebSocket phát ngoại lệ transport.
        /// Input
        /// Param: error — lỗi từ luồng socket, không ghi ra UI.
        onError: (Object error) => unawaited(_terminate(failed: true)),

        /// Chuyển trạng thái sang đóng/lỗi và giữ nguyên mã đóng khi phía server ngắt kết nối.
        onDone: () {
          final code = socket.closeCode;
          unawaited(
            _terminate(
              // PR29-005: Sau AUTHENTICATED, mã đóng 1008 từ provider vẫn là đóng lỗi/chính sách.
              failed: !_authenticated || code == 1008,
              closeCode: code,
            ),
          );
        },
        cancelOnError: true,
      );

      // Giao thức bắt buộc: frame text đầu tiên là ticket thô 64 hex, không gửi trước hoặc qua URL.
      socket.add(ticket);
    } catch (_) {
      await _terminate(failed: true);
    }
  }

  /// Xử lý từng frame đến sau khi kiểm tra socket chưa bị đóng bởi switch/logout.
  /// Input
  /// Param: message — dữ liệu frame text/binary từ WebSocket.
  void _onMessage(dynamic message) {
    if (_closed || _controller.isClosed) return;
    if (message is! String) {
      unawaited(_terminate(failed: true));
      return;
    }
    if (!_authenticated) {
      if (message == 'AUTHENTICATED') {
        _authenticated = true;
        _authTimer?.cancel();
        _authTimer = null;
        _controller.add(
          AppRealtimeAuthenticatedEvent(
            workspaceId: workspaceId,
            contextGeneration: contextGeneration,
          ),
        );
      } else {
        // Không chấp nhận bất kỳ frame dữ liệu nào trước `"AUTHENTICATED"`.
        unawaited(_terminate(failed: true));
      }
      return;
    }

    try {
      final decoded = jsonDecode(message);
      final frame = RealtimeEventFrame.fromJson(decoded);
      // Bỏ qua ngay frame không thuộc workspace đã bind với kết nối này.
      if (frame.workspaceId.toLowerCase() != workspaceId.toLowerCase()) {
        return;
      }
      _controller.add(
        AppRealtimeFrameEvent(
          workspaceId: workspaceId,
          contextGeneration: contextGeneration,
          frame: frame,
        ),
      );
    } on FormatException {
      // Bỏ qua frame không đúng contract mà không làm sập app.
    }
  }

  /// Đóng socket an toàn theo yêu cầu đổi workspace/suspend/logout.
  @override
  Future<void> close() => _terminate(failed: false);

  /// Giải phóng timer, subscription, socket và stream controller đúng một lần.
  /// Input
  /// Param: failed — true nếu kết nối lỗi hoặc server đóng trước/sau xác thực bất thường.
  /// Param: closeCode — mã đóng WebSocket thu được từ peer trước khi đóng cục bộ (nếu có).
  Future<void> _terminate({required bool failed, int? closeCode}) async {
    if (_closed) return;
    _closed = true;
    _authTimer?.cancel();
    _authTimer = null;
    // Gọi cancel trực tiếp trên trường _subscription để thỏa rule tĩnh cancel_subscriptions.
    await _subscription?.cancel();
    _subscription = null;
    final socket = _socket;
    _socket = null;
    final observedCloseCode = closeCode ?? socket?.closeCode;
    try {
      await socket?.close();
    } catch (_) {
      // Bỏ qua lỗi transport khi đóng socket đã ngắt.
    }
    final client = _client;
    _client = null;
    client?.close(force: true);
    if (!_controller.isClosed) {
      _controller.add(
        AppRealtimeClosedEvent(
          workspaceId: workspaceId,
          contextGeneration: contextGeneration,
          failed: failed,
          closeCode: observedCloseCode,
        ),
      );
      await _controller.close();
    }
  }
}

/// Wrapper quanh `HttpClient` để khóa nâng cấp WebSocket tại origin gốc và cấm mọi HTTP redirect.
final class _NoRedirectHttpClient implements HttpClient {
  /// Tạo lớp bảo vệ `HttpClient` cho quá trình nâng cấp WebSocket realtime.
  /// Input
  /// Param: inner — `HttpClient` nền do factory cung cấp.
  /// Param: expectedWsUri — URI `wss://.../api/v1/realtime` gốc đã xác thực.
  _NoRedirectHttpClient({required HttpClient inner, required Uri expectedWsUri})
    : _inner = inner,
      _expectedWsUri = expectedWsUri;

  final HttpClient _inner;
  final Uri _expectedWsUri;

  /// Trả về effective port của URI `https`/`wss` (443 khi bỏ trống port, giữ nguyên `:0` nếu tường minh).
  /// Input
  /// Param: uri — URI cần lấy cổng hiệu lực.
  /// Output: số cổng nguyên dương hoặc `0` nếu truyền `:0` tường minh.
  int _effectivePort(Uri uri) =>
      !uri.hasPort && (uri.scheme == 'https' || uri.scheme == 'wss')
      ? 443
      : uri.port;

  /// Kiểm tra URI mở kết nối vẫn đúng origin/path `wss`/`https` ban đầu.
  /// Input
  /// Param: uri — URI `HttpClient` chuẩn bị gọi.
  /// Errors: StateError nếu phát hiện đổi origin, cổng, query, userInfo hoặc path bất thường.
  void _assertSameOriginUri(Uri uri) {
    final schemeValid =
        (uri.scheme == 'https' && _expectedWsUri.scheme == 'wss') ||
        uri.scheme == _expectedWsUri.scheme;
    if (!schemeValid ||
        uri.host != _expectedWsUri.host ||
        _effectivePort(uri) != _effectivePort(_expectedWsUri) ||
        uri.path != _expectedWsUri.path ||
        uri.userInfo.isNotEmpty ||
        uri.query.isNotEmpty ||
        uri.fragment.isNotEmpty) {
      throw StateError('REDIRECT_OR_CROSS_ORIGIN_REJECTED');
    }
  }

  /// Cưỡng bức tắt redirect trên request nâng cấp WebSocket trước khi gửi header.
  /// Input
  /// Param: request — `HttpClientRequest` vừa tạo từ client nền.
  /// Output: chính `request` đã đặt `followRedirects = false` và `maxRedirects = 0`.
  HttpClientRequest _hardenRequest(HttpClientRequest request) {
    request.followRedirects = false;
    request.maxRedirects = 0;
    return request;
  }

  @override
  bool get autoUncompress => _inner.autoUncompress;

  @override
  set autoUncompress(bool value) => _inner.autoUncompress = value;

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;

  @override
  set connectionTimeout(Duration? value) => _inner.connectionTimeout = value;

  @override
  Duration get idleTimeout => _inner.idleTimeout;

  @override
  set idleTimeout(Duration value) => _inner.idleTimeout = value;

  @override
  int? get maxConnectionsPerHost => _inner.maxConnectionsPerHost;

  @override
  set maxConnectionsPerHost(int? value) => _inner.maxConnectionsPerHost = value;

  @override
  String? get userAgent => _inner.userAgent;

  @override
  set userAgent(String? value) => _inner.userAgent = value;

  @override
  set authenticate(
    Future<bool> Function(Uri url, String scheme, String? realm)? f,
  ) => _inner.authenticate = f;

  @override
  set authenticateProxy(
    Future<bool> Function(String host, int port, String scheme, String? realm)?
    f,
  ) => _inner.authenticateProxy = f;

  @override
  set badCertificateCallback(
    bool Function(X509Certificate cert, String host, int port)? callback,
  ) => _inner.badCertificateCallback = callback;

  @override
  set connectionFactory(
    Future<ConnectionTask<Socket>> Function(
      Uri url,
      String? proxyHost,
      int? proxyPort,
    )?
    f,
  ) => _inner.connectionFactory = f;

  @override
  set findProxy(String Function(Uri url)? f) => _inner.findProxy = f;

  @override
  set keyLog(void Function(String line)? callback) => _inner.keyLog = callback;

  @override
  void addCredentials(
    Uri url,
    String realm,
    HttpClientCredentials credentials,
  ) => _inner.addCredentials(url, realm, credentials);

  @override
  void addProxyCredentials(
    String host,
    int port,
    String realm,
    HttpClientCredentials credentials,
  ) => _inner.addProxyCredentials(host, port, realm, credentials);

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  Future<HttpClientRequest> open(
    String method,
    String host,
    int port,
    String path,
  ) {
    if (method.toUpperCase() != 'GET') {
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');
    }
    final candidate = Uri(scheme: 'https', host: host, port: port, path: path);
    _assertSameOriginUri(candidate);
    return _inner.open(method, host, port, path).then(_hardenRequest);
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    if (method.toUpperCase() != 'GET') {
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');
    }
    _assertSameOriginUri(url);
    return _inner.openUrl(method, url).then(_hardenRequest);
  }

  @override
  Future<HttpClientRequest> get(String host, int port, String path) =>
      open('GET', host, port, path);

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('GET', url);

  @override
  Future<HttpClientRequest> post(String host, int port, String path) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> postUrl(Uri url) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> put(String host, int port, String path) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> putUrl(Uri url) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> delete(String host, int port, String path) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> deleteUrl(Uri url) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> patch(String host, int port, String path) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> patchUrl(Uri url) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> head(String host, int port, String path) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');

  @override
  Future<HttpClientRequest> headUrl(Uri url) =>
      throw UnsupportedError('ONLY_GET_WEBSOCKET_UPGRADE_ALLOWED');
}

final _ticketHexPattern = RegExp(r'^[0-9a-f]{64}$');
final _utcPattern = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d+)?Z$',
);

/// Kiểm tra UUID 36 ký tự chuẩn hợp đồng và không chứa ký tự xuống dòng.
/// Input
/// Param: value — giá trị chưa đáng tin.
/// Output: true khi hợp lệ.
bool _strictUuid(Object? value) =>
    value is String &&
    value.length == 36 &&
    !value.contains('\n') &&
    !value.contains('\r') &&
    isUuid(value);

/// Parse timestamp UTC kết thúc bằng `Z` và kiểm lịch chặt.
/// Input
/// Param: value — chuỗi timestamp từ frame JSON.
/// Output: `DateTime` UTC.
/// Errors: FormatException cố định nếu sai định dạng.
DateTime _parseStrictUtc(Object? value) {
  if (value is! String) throw const FormatException('PROTOCOL_ERROR');
  final match = _utcPattern.firstMatch(value);
  if (match == null || match.end != value.length) {
    throw const FormatException('PROTOCOL_ERROR');
  }
  final year = int.parse(match[1]!);
  final month = int.parse(match[2]!);
  final day = int.parse(match[3]!);
  if (month < 1 ||
      month > 12 ||
      day < 1 ||
      day > DateTime.utc(year, month + 1, 0).day ||
      int.parse(match[4]!) > 23 ||
      int.parse(match[5]!) > 59 ||
      int.parse(match[6]!) > 59) {
    throw const FormatException('PROTOCOL_ERROR');
  }
  final parsed = DateTime.tryParse(value);
  if (parsed == null) throw const FormatException('PROTOCOL_ERROR');
  return parsed.toUtc();
}
