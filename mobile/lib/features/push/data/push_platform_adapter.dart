import 'push_models.dart';

/// Trạng thái đọc trực tiếp từ lớp nền tảng Android (OS permission, channel, FCM SDK availability).
final class PushPlatformStatusSnapshot {
  /// Giữ các trạng thái thực tế của nền tảng Android tách biệt hoàn toàn với server preference.
  /// Input
  /// Param: sdkAvailable — true nếu thiết bị có FCM SDK/Play Services hoạt động.
  /// Param: permissionStatus — trạng thái quyền thông báo OS hiện hành.
  /// Param: channelEnabled — trạng thái NotificationChannel cảnh báo của app trên OS.
  /// Param: fcmToken — token FCM hiện hành nếu SDK cung cấp và đã có quyền; không ghi log.
  const PushPlatformStatusSnapshot({
    required this.sdkAvailable,
    required this.permissionStatus,
    required this.channelEnabled,
    this.fcmToken,
  });

  final bool sdkAvailable;
  final PushPermissionStatus permissionStatus;
  final bool channelEnabled;
  final String? fcmToken;

  /// Bảo vệ bí mật token: không bao giờ in giá trị `fcmToken` qua `toString()`.
  @override
  String toString() =>
      'PushPlatformStatusSnapshot(sdk=$sdkAvailable, permission=${permissionStatus.wireValue}, channel=$channelEnabled, hasToken=${fcmToken != null})';
}

/// Giao diện trừu tượng hóa OS permission và FCM SDK trên Android (`FEAT-TN-045` §8.5).
abstract interface class PushPlatformAdapter {
  /// Tên phiên bản ứng dụng dùng gửi cùng `PushInstallationUpsert`.
  String get appVersion;

  /// Đọc trạng thái quyền OS, NotificationChannel và token hiện tại mà KHÔNG bật hộp thoại xin quyền.
  Future<PushPlatformStatusSnapshot> readStatus();

  /// Yêu cầu quyền thông báo hệ điều hành (chỉ gọi sau khi người dùng đã xem giải thích và đồng ý).
  Future<PushPlatformStatusSnapshot> requestPermission();

  /// Vô hiệu token/instance hiện tại qua SDK khi phục hồi mất proof (`FEAT-TN-045` §8.4).
  Future<String?> rotateTokenAfterInvalidation();

  /// Mở trang cài đặt thông báo của ứng dụng trong OS Settings khi quyền đang `DENIED` hoặc channel bị tắt.
  Future<bool> openAppNotificationSettings();
}

/// Cổng mở rộng cho bridge native Android đẩy sự kiện token refresh, thông điệp foreground, tap và thu hồi phiên.
abstract interface class PushPlatformMessagingPort
    implements PushPlatformAdapter {
  /// Luồng token FCM mới đã qua cổng phiên/cấu hình tại lớp nền tảng.
  Stream<String> get tokenRefreshes;

  /// Luồng data map từ FCM nhận khi ứng dụng đang foreground để dedupe banner.
  Stream<Map<Object?, Object?>> get foregroundMessages;

  /// Luồng data map khi người dùng chạm thông báo ở warm/foreground.
  Stream<Map<Object?, Object?>> get notificationTaps;

  /// Lấy và xóa dữ liệu tap thông báo khởi động nguội (tối đa 1 lần trong RAM).
  Future<Map<Object?, Object?>?> consumePendingNotificationTap();

  /// Tắt FCM auto-init và xóa pending tap trong RAM khi logout hoặc thu hồi phiên.
  Future<void> revokeSessionPushState();
}

/// Adapter mặc định khi build chưa tích hợp Firebase FCM SDK/Google Services (`sdkAvailable=false`).
/// Không tự tạo token giả hoặc giả lập OS GRANTED (`FEAT-TN-045` §8.4–8.5).
final class UnavailablePushPlatformAdapter implements PushPlatformAdapter {
  /// Khởi tạo adapter báo rõ SDK chưa khả dụng ở môi trường hiện tại.
  /// Input
  /// Param: appVersion — phiên bản app hiển thị/gửi wire.
  /// Param: permissionStatus — trạng thái OS mặc định (mặc định `notDetermined`).
  const UnavailablePushPlatformAdapter({
    this.appVersion = '0.1.0+1',
    this.permissionStatus = PushPermissionStatus.notDetermined,
  });

  @override
  final String appVersion;

  final PushPermissionStatus permissionStatus;

  /// Trả trạng thái `sdkAvailable=false` và `fcmToken=null` để UI không giả đã sẵn sàng nhận FCM.
  @override
  Future<PushPlatformStatusSnapshot> readStatus() async =>
      PushPlatformStatusSnapshot(
        sdkAvailable: false,
        permissionStatus: permissionStatus,
        channelEnabled: false,
        fcmToken: null,
      );

  /// Không tự bịa OS GRANTED khi chưa có plugin FCM/permission native.
  @override
  Future<PushPlatformStatusSnapshot> requestPermission() => readStatus();

  /// Trả null vì không có SDK thật để cấp token mới.
  @override
  Future<String?> rotateTokenAfterInvalidation() async => null;

  /// Trả false vì chưa có bridge Settings native gắn kèm.
  @override
  Future<bool> openAppNotificationSettings() async => false;
}
