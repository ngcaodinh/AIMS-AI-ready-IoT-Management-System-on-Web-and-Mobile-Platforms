import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'push_models.dart';
import 'push_platform_adapter.dart';

/// Triển khai `PushPlatformMessagingPort` qua MethodChannel `dev.nexa.nexa_iot/push` cho Android FCM SDK.
/// Mọi yêu cầu đọc, cấp mới hoặc chuyển tiếp token đều phải vượt qua cổng phiên và quyền OS;
/// fail closed (`sdkAvailable=false`, `fcmToken=null`) khi thiếu cấu hình Firebase hoặc chạy ngoài Android.
final class AndroidPushPlatformAdapter implements PushPlatformMessagingPort {
  /// Khởi tạo adapter gắn cổng phiên và kênh giao tiếp native Android.
  /// Input
  /// Param: canAccessToken — hàm kiểm tra phiên hiện tại đang ở trạng thái full hợp lệ, không đang logout.
  /// Param: appVersion — phiên bản mặc định trước khi native trả version từ `PackageInfo`.
  /// Param: channel — MethodChannel tùy chọn phục vụ kiểm thử đơn vị (mặc định `dev.nexa.nexa_iot/push`).
  /// Param: isAndroidPlatform — ghi đè nhận diện Android trong kiểm thử đơn vị.
  AndroidPushPlatformAdapter({
    required bool Function() canAccessToken,
    String appVersion = '0.1.0+1',
    MethodChannel? channel,
    bool? isAndroidPlatform,
  }) : _canAccessToken = canAccessToken,
       _appVersion = appVersion,
       _channel = channel ?? const MethodChannel(channelName),
       _isAndroidPlatform = isAndroidPlatform {
    if (_isSupportedAndroid) {
      _channel.setMethodCallHandler(_handleNativeCall);
    }
  }

  /// Tên kênh giao tiếp khớp `NexaPushBridge.kt` trên Android.
  static const String channelName = 'dev.nexa.nexa_iot/push';

  final bool Function() _canAccessToken;
  final MethodChannel _channel;
  final bool? _isAndroidPlatform;

  final StreamController<String> _tokenRefreshController =
      StreamController<String>.broadcast();
  final StreamController<Map<Object?, Object?>> _foregroundMessageController =
      StreamController<Map<Object?, Object?>>.broadcast();
  final StreamController<Map<Object?, Object?>> _tapController =
      StreamController<Map<Object?, Object?>>.broadcast();

  String _appVersion;
  bool _disposed = false;
  bool _lastSdkAvailable = false;
  PushPermissionStatus _lastPermissionStatus =
      PushPermissionStatus.notDetermined;
  Map<Object?, Object?>? _pendingTapData;

  bool get _isSupportedAndroid =>
      _isAndroidPlatform ??
      (!kIsWeb && defaultTargetPlatform == TargetPlatform.android);

  /// Output: phiên bản ứng dụng đọc từ Android `PackageInfo` hoặc giá trị mặc định.
  @override
  String get appVersion => _appVersion;

  /// Output: luồng token mới từ `onNewToken` sau khi đã qua cổng phiên và quyền OS.
  @override
  Stream<String> get tokenRefreshes => _tokenRefreshController.stream;

  /// Output: luồng data payload nhận khi app đang ở foreground.
  @override
  Stream<Map<Object?, Object?>> get foregroundMessages =>
      _foregroundMessageController.stream;

  /// Output: luồng data payload khi người dùng chạm thông báo Android.
  @override
  Stream<Map<Object?, Object?>> get notificationTaps => _tapController.stream;

  /// Đọc trạng thái OS permission, NotificationChannel, cấu hình Firebase và token FCM (chỉ khi đủ cổng phiên + quyền).
  /// Output: `PushPlatformStatusSnapshot` fail-closed nếu thiếu cấu hình, không phải Android hoặc có lỗi plugin.
  @override
  Future<PushPlatformStatusSnapshot> readStatus() =>
      _invokeStatusMethod('readStatus');

  /// Mở hộp thoại xin quyền `POST_NOTIFICATIONS` trên Android 13+ (sau bước giải thích) và đọc snapshot mới.
  /// Output: `PushPlatformStatusSnapshot` với token chỉ được tiết lộ khi phiên hợp lệ và quyền `GRANTED`.
  @override
  Future<PushPlatformStatusSnapshot> requestPermission() =>
      _invokeStatusMethod('requestPermission');

  /// Thu hồi token FCM cũ (`deleteToken`) và xin token mới (`getToken`) khi phục hồi mất proof.
  /// Output: token mới hoặc `null` nếu cổng phiên đóng, thiếu cấu hình, chưa cấp quyền hoặc lỗi SDK.
  @override
  Future<String?> rotateTokenAfterInvalidation() async {
    if (_disposed || !_isSupportedAndroid || !_canAccessToken()) {
      return null;
    }
    try {
      final rotated = await _channel.invokeMethod<String>(
        'rotateTokenAfterInvalidation',
        const {'allowTokenFetch': true},
      );
      if (_disposed ||
          !_canAccessToken() ||
          rotated == null ||
          rotated.trim().isEmpty) {
        return null;
      }
      return rotated.trim();
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Mở màn hình Cài đặt thông báo của ứng dụng trong OS Settings.
  /// Output: `true` nếu mở được Activity Settings, `false` nếu thất bại hoặc không chạy trên Android.
  @override
  Future<bool> openAppNotificationSettings() async {
    if (_disposed || !_isSupportedAndroid) return false;
    try {
      final opened = await _channel.invokeMethod<bool>(
        'openAppNotificationSettings',
      );
      return opened ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Đọc và xóa dữ liệu tap thông báo khởi động nguội đang chờ (chỉ trả tối đa 1 lần).
  /// Output: bản đồ `data` thô chưa gán quyền hoặc `null` nếu không có tap chờ.
  @override
  Future<Map<Object?, Object?>?> consumePendingNotificationTap() async {
    if (_disposed) return null;
    final inMemory = _pendingTapData;
    if (inMemory != null) {
      _pendingTapData = null;
      return inMemory;
    }
    if (!_isSupportedAndroid) return null;
    try {
      final nativeTap = await _channel.invokeMapMethod<Object?, Object?>(
        'consumeInitialNotificationTap',
      );
      if (_disposed || nativeTap == null || nativeTap.isEmpty) {
        return null;
      }
      return Map<Object?, Object?>.unmodifiable(nativeTap);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// Tắt FCM auto-init phía native và xóa tap chờ trong RAM khi logout hoặc thu hồi phiên.
  @override
  Future<void> revokeSessionPushState() async {
    _pendingTapData = null;
    _lastPermissionStatus = PushPermissionStatus.notDetermined;
    if (_disposed || !_isSupportedAndroid) return;
    try {
      await _channel.invokeMethod<void>('revokeSessionPushState');
    } on MissingPluginException {
      // Bỏ qua khi chạy trên môi trường test không gắn host native.
    } on PlatformException {
      // Không chặn luồng logout cục bộ nếu bridge native lỗi tạm thời.
    }
  }

  /// Gọi method đọc hoặc xin quyền trên native và áp dụng kiểm tra phòng thủ nhiều lớp phía Dart.
  /// Input
  /// Param: method — `readStatus` hoặc `requestPermission`.
  /// Output: snapshot trạng thái an toàn; luôn ép `sdkAvailable=false` và `fcmToken=null` nếu fail closed.
  Future<PushPlatformStatusSnapshot> _invokeStatusMethod(String method) async {
    if (_disposed || !_isSupportedAndroid) {
      return _unavailableSnapshot();
    }
    final allowTokenFetch = _canAccessToken();
    try {
      final raw = await _channel.invokeMapMethod<Object?, Object?>(method, {
        'allowTokenFetch': allowTokenFetch,
      });
      if (_disposed || raw == null) {
        return _unavailableSnapshot();
      }
      final parsed = _parseSnapshot(raw, allowTokenFetch: allowTokenFetch);
      _lastSdkAvailable = parsed.sdkAvailable;
      _lastPermissionStatus = parsed.permissionStatus;
      return parsed;
    } on MissingPluginException {
      return _unavailableSnapshot();
    } on PlatformException {
      return _unavailableSnapshot();
    }
  }

  /// Giải mã snapshot từ native và khóa không tiết lộ `fcmToken` khi thiếu cấu hình, phiên hoặc quyền OS.
  /// Input
  /// Param: raw — map kết quả từ `MethodChannel`.
  /// Param: allowTokenFetch — cờ phiên hợp lệ tại thời điểm gọi.
  /// Output: `PushPlatformStatusSnapshot` đã được kiểm tra tính nhất quán.
  PushPlatformStatusSnapshot _parseSnapshot(
    Map<Object?, Object?> raw, {
    required bool allowTokenFetch,
  }) {
    final version = raw['appVersion'];
    if (version is String && version.trim().isNotEmpty) {
      _appVersion = version.trim();
    }
    final configPresent = raw['configPresent'] == true;
    final sdkAvailable = configPresent && raw['sdkAvailable'] == true;
    final channelEnabled = raw['channelEnabled'] == true;

    PushPermissionStatus permission;
    try {
      permission = PushPermissionStatus.fromWire(raw['permissionStatus']);
    } on FormatException {
      permission = PushPermissionStatus.notDetermined;
    }

    final rawToken = raw['fcmToken'];
    // Phòng thủ lớp hai: dù native trả token vẫn chỉ giữ lại khi còn phiên full, có config và quyền GRANTED.
    final canExposeToken =
        allowTokenFetch &&
        _canAccessToken() &&
        sdkAvailable &&
        permission == PushPermissionStatus.granted &&
        rawToken is String &&
        rawToken.trim().isNotEmpty;

    return PushPlatformStatusSnapshot(
      sdkAvailable: sdkAvailable,
      permissionStatus: permission,
      channelEnabled: channelEnabled,
      fcmToken: canExposeToken ? rawToken.trim() : null,
    );
  }

  /// Tiếp nhận callback bất đồng bộ từ `NexaPushBridge.kt` (`onTokenRefreshed`, `onForegroundMessage`, `onNotificationTapped`).
  /// Input
  /// Param: call — lời gọi từ native Android.
  Future<void> _handleNativeCall(MethodCall call) async {
    if (_disposed) return;
    switch (call.method) {
      case 'onTokenRefreshed':
        // Không nhận hoặc phát token refresh khi phiên không hợp lệ, thiếu SDK/config hoặc chưa cấp quyền OS.
        if (!_canAccessToken() ||
            !_lastSdkAvailable ||
            _lastPermissionStatus != PushPermissionStatus.granted) {
          return;
        }
        final args = call.arguments;
        if (args is Map<Object?, Object?>) {
          final token = args['token'];
          if (token is String && token.trim().isNotEmpty) {
            _tokenRefreshController.add(token.trim());
          }
        }
      case 'onForegroundMessage':
        final args = call.arguments;
        if (args is Map<Object?, Object?> && args.isNotEmpty) {
          _foregroundMessageController.add(
            Map<Object?, Object?>.unmodifiable(args),
          );
        }
      case 'onNotificationTapped':
        final args = call.arguments;
        if (args is Map<Object?, Object?> && args.isNotEmpty) {
          final frozen = Map<Object?, Object?>.unmodifiable(args);
          if (_tapController.hasListener) {
            _tapController.add(frozen);
          } else {
            // Giữ tối đa 1 pending tap trong RAM nếu màn Batch3 chưa mở (`OQ-DEEPLINK-003`).
            _pendingTapData = frozen;
          }
        }
    }
  }

  /// Tạo snapshot mặc định fail-closed khi chưa có SDK hoặc cấu hình Firebase.
  PushPlatformStatusSnapshot _unavailableSnapshot() =>
      const PushPlatformStatusSnapshot(
        sdkAvailable: false,
        permissionStatus: PushPermissionStatus.notDetermined,
        channelEnabled: false,
        fcmToken: null,
      );

  /// Giải phóng handler MethodChannel và các StreamController khi host đóng.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _pendingTapData = null;
    if (_isSupportedAndroid) {
      _channel.setMethodCallHandler(null);
    }
    await _tokenRefreshController.close();
    await _foregroundMessageController.close();
    await _tapController.close();
  }
}
