import 'dart:io';

import 'package:flutter/material.dart';

import 'features/auth/data/app_auth_api.dart';
import 'features/auth/data/app_auth_tls_configuration.dart';
import 'features/auth/data/app_session_repository.dart';
import 'features/auth/data/session_token_store.dart';
import 'features/auth/presentation/app_auth_application.dart';
import 'features/auth/presentation/app_auth_coordinator.dart';
import 'features/auth/data/app_session_state.dart';
import 'features/batch3/data/batch3_http_transport.dart';
import 'features/batch3/presentation/batch3_host_scope.dart';
import 'features/devices/data/device_realtime_client.dart';
import 'ui/nexa_auth_theme.dart';

/// Khởi tạo binding trước secure storage; main dùng API thật, không chạy preview/mock.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MainApp());
}

class MainApp extends StatefulWidget {
  /**
   * Chốt public config khi build để main dùng API thật; không đọc process environment hoặc file env.
   * Input
   * Param: key — định danh widget lifetime do Flutter sở hữu.
   * Param: apiOrigin — HTTPS origin; mặc định dart-define AUTH_API_BASE_URL.
   * Param: labCertificate — public DER Base64 của lab debug, mặc định AUTH_LAB_CA_CERT; không credential.
   */
  const MainApp({
    super.key,
    this.apiOrigin = const String.fromEnvironment('AUTH_API_BASE_URL'),
    this.labCertificate = const String.fromEnvironment('AUTH_LAB_CA_CERT'),
  });
  final String apiOrigin;
  final String labCertificate;

  /// Output: composition giữ một repository/store suốt lifetime.
  @override
  State<MainApp> createState() => _MainAppState();
}

class _MainAppState extends State<MainApp> {
  AppAuthCoordinator? _coordinator;
  AppSessionRepository? _sessionRepository;
  Uri? _configuredUri;
  HttpClient Function()? _configuredClientFactory;

  /// Kiểm origin/trust trước repository và storage; lỗi cấu hình không dùng fallback mock hoặc HTTP.
  @override
  void initState() {
    super.initState();
    try {
      final uri = Uri.tryParse(widget.apiOrigin);
      if (uri == null) return;
      final createClient = createAuthHttpClientFactory(
        uri,
        labCertificate: widget.labCertificate,
      );
      final api = HttpAppAuthApi(uri, createClient: createClient);
      final realtimeClient = WebSocketDeviceRealtimeClient(
        uri,
        createClient: createClient,
      );
      final session = AppSessionRepository(
        api: api,
        workspaceApi: api,
        passwordApi: api,
        deviceApi: api,
        realtimeClient: realtimeClient,
        tokenStore: const SecureSessionTokenStore(),
      );
      _configuredUri = uri;
      _configuredClientFactory = createClient;
      _sessionRepository = session;
      _coordinator = AppAuthCoordinator(repository: session);
    } on ArgumentError catch (_) {
      // Không đưa URL/cấu hình/exception vào UI; thiếu/sai origin luôn khóa trước storage/network.
      _coordinator = null;
      _sessionRepository = null;
    }
  }

  /// Dựng hub Batch 3 gắn chặt với bearer trong `AppSessionRepository` và state hiện hành.
  /// Input
  /// Param: state — trạng thái phiên full hiện tại.
  /// Param: close — callback quay lại màn tóm tắt workspace.
  /// Output: `Batch3HostScope` cô lập theo `state.generation`.
  Widget _batch3Builder(AppSessionState state, VoidCallback close) {
    final session = _sessionRepository!;
    final uri = _configuredUri!;
    final createClient = _configuredClientFactory!;
    return Batch3HostScope(
      key: ValueKey('batch3:${state.generation}'),
      sessionState: state,
      transport:
          /// Chuyển tiếp request Batch 3 vào repository giữ bearer bí mật.
          (request, {isCurrent}) => session.executeBatch3Request(
            (token, req, {isCurrent}) => HttpBatch3Client(
              baseUri: uri,
              tokenProvider: () => token,
              createClient: createClient,
            ).send(req, isCurrent: isCurrent),
            request,
            isCurrent: isCurrent,
          ),
      onClose: close,
    );
  }

  /// Hiển thị App thật hoặc blocking config page; host chịu dispose/drain coordinator khi bị gỡ.
  /// Input
  /// Param: context — theme/constraints của root, không auth authority.
  @override
  Widget build(BuildContext context) {
    final coordinator = _coordinator;
    if (coordinator != null)
      return AppAuthApplication(
        coordinator: coordinator,
        batch3Builder: _batch3Builder,
      );
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: nexaAuthTheme(Brightness.light),
      darkTheme: nexaAuthTheme(Brightness.dark),
      home: const AuthStatusScreen(
        key: ValueKey('app-configuration'),
        title: 'Ứng dụng chưa sẵn sàng',
        description: 'Chưa thể kết nối máy chủ. Liên hệ quản trị viên để cấu hình ứng dụng.',
        error: true,
      ),
    );
  }
}
