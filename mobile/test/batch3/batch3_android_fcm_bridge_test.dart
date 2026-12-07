import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../lib/features/batch3/data/batch3_capability_gates.dart';
import '../../lib/features/batch3/data/batch3_http_transport.dart';
import '../../lib/features/notifications/data/http_notifications_repository.dart';
import '../../lib/features/notifications/presentation/push_deep_link_coordinator.dart';
import '../../lib/features/push/data/android_push_platform_adapter.dart';
import '../../lib/features/push/data/http_push_repository.dart';
import '../../lib/features/push/data/push_installation_store.dart';
import '../../lib/features/push/data/push_models.dart';
import '../../lib/features/push/presentation/push_installation_coordinator.dart';

final class _MemoryPushStore implements PushInstallationStore {
  PushInstallationRecord? record;

  /// Xóa record lưu trong RAM phục vụ test.
  @override
  Future<void> deleteRecord() async {
    record = null;
  }

  /// Đọc record hiện tại từ RAM phục vụ test.
  @override
  Future<PushInstallationRecord?> readRecord() async => record;

  /// Lưu record vào RAM phục vụ test.
  @override
  Future<void> writeRecord(PushInstallationRecord value) async {
    record = value;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(AndroidPushPlatformAdapter.channelName);
  const accountA = '11111111-1111-4111-8111-111111111111';
  const workspaceA = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  const serverInstallId = '33333333-3333-4333-8333-333333333333';
  const notifA = '44444444-4444-4444-8444-444444444444';

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  group('AndroidPushPlatformAdapter contracts & security guards', () {
    test(
      'fails closed when Firebase config is absent or plugin is missing',
      () async {
        // Trường hợp 1: plugin chưa gắn (MissingPluginException) -> fail closed, không crash.
        var sessionActive = true;
        final missingAdapter = AndroidPushPlatformAdapter(
          canAccessToken: () => sessionActive,
          channel: channel,
          isAndroidPlatform: true,
        );
        addTearDown(missingAdapter.dispose);

        final missingSnap = await missingAdapter.readStatus();
        expect(missingSnap.sdkAvailable, isFalse);
        expect(missingSnap.fcmToken, isNull);
        expect(await missingAdapter.rotateTokenAfterInvalidation(), isNull);
        expect(await missingAdapter.openAppNotificationSettings(), isFalse);

        // Trường hợp 2: native báo configPresent=false (ngay cả nếu token rò rỉ thử) -> Dart khóa token.
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'readStatus') {
                return <Object?, Object?>{
                  'sdkAvailable': true,
                  'configPresent': false,
                  'permissionStatus': 'GRANTED',
                  'channelEnabled': true,
                  'appVersion': '0.1.0+1',
                  'fcmToken': 'must-never-be-disclosed-without-config',
                };
              }
              return null;
            });

        final configlessSnap = await missingAdapter.readStatus();
        expect(configlessSnap.sdkAvailable, isFalse);
        expect(configlessSnap.fcmToken, isNull);
      },
    );

    test('enforces session and OS permission guards before requesting or disclosing tokens', () async {
      var sessionActive = false;
      var nativePermission = 'GRANTED';
      final nativeCalls = <MethodCall>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            nativeCalls.add(call);
            if (call.method == 'readStatus' ||
                call.method == 'requestPermission') {
              return <Object?, Object?>{
                'sdkAvailable': true,
                'configPresent': true,
                'permissionStatus': nativePermission,
                'channelEnabled': true,
                'appVersion': '0.1.0+9',
                // Giả lập native lỡ trả token để kiểm phòng thủ lớp hai phía Dart.
                'fcmToken': 'secret-fcm-token-value',
              };
            }
            if (call.method == 'rotateTokenAfterInvalidation') {
              return 'rotated-fcm-token-v2';
            }
            return null;
          });

      final adapter = AndroidPushPlatformAdapter(
        canAccessToken: () => sessionActive,
        channel: channel,
        isAndroidPlatform: true,
      );
      addTearDown(adapter.dispose);

      final receivedTokens = <String>[];
      final sub = adapter.tokenRefreshes.listen(receivedTokens.add);
      addTearDown(sub.cancel);

      // 1) Phiên chưa full: allowTokenFetch=false, token không lộ và rotate bị chặn trước khi gọi native.
      final signedOutSnap = await adapter.readStatus();
      expect(signedOutSnap.fcmToken, isNull);
      expect((nativeCalls.last.arguments as Map)['allowTokenFetch'], isFalse);
      expect(await adapter.rotateTokenAfterInvalidation(), isNull);
      expect(
        nativeCalls.where((c) => c.method == 'rotateTokenAfterInvalidation'),
        isEmpty,
      );

      // Callback onNewToken khi chưa đăng nhập bị bỏ qua.
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            channel.codec.encodeMethodCall(
              const MethodCall('onTokenRefreshed', {'token': 'rogue-token-1'}),
            ),
            (_) {},
          );
      expect(receivedTokens, isEmpty);

      // 2) Phiên full nhưng OS permission DENIED: token vẫn bị khóa và onNewToken bị từ chối.
      sessionActive = true;
      nativePermission = 'DENIED';
      final deniedSnap = await adapter.readStatus();
      expect(deniedSnap.permissionStatus, PushPermissionStatus.denied);
      expect(deniedSnap.fcmToken, isNull);

      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            channel.codec.encodeMethodCall(
              const MethodCall('onTokenRefreshed', {'token': 'rogue-token-2'}),
            ),
            (_) {},
          );
      expect(receivedTokens, isEmpty);

      // 3) Đủ phiên full + config + OS GRANTED: cho phép đọc/xoay/lắng nghe token và redaction toString.
      nativePermission = 'GRANTED';
      final grantedSnap = await adapter.readStatus();
      expect(grantedSnap.sdkAvailable, isTrue);
      expect(grantedSnap.fcmToken, 'secret-fcm-token-value');
      expect(adapter.appVersion, '0.1.0+9');
      expect(grantedSnap.toString(), isNot(contains('secret-fcm-token-value')));

      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            channel.codec.encodeMethodCall(
              const MethodCall('onTokenRefreshed', {
                'token': 'fresh-fcm-token-v3',
              }),
            ),
            (_) {},
          );
      await Future<void>.delayed(Duration.zero);
      expect(receivedTokens, ['fresh-fcm-token-v3']);
    });

    test('fences mid-flight token rotation when session ends before native response', () async {
      var sessionActive = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'rotateTokenAfterInvalidation') {
              // Giả lập user logout trong khi deleteToken/getToken đang chờ Play Services.
              sessionActive = false;
              return 'late-fcm-token-must-be-dropped';
            }
            return null;
          });

      final adapter = AndroidPushPlatformAdapter(
        canAccessToken: () => sessionActive,
        channel: channel,
        isAndroidPlatform: true,
      );
      addTearDown(adapter.dispose);

      final rotated = await adapter.rotateTokenAfterInvalidation();
      expect(rotated, isNull);
    });

    test('handles token refresh, logout revocation, and clears pending tap hints across account switch', () async {
      var sessionActive = true;
      var revokeCalls = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            switch (call.method) {
              case 'readStatus':
                return <Object?, Object?>{
                  'sdkAvailable': true,
                  'configPresent': true,
                  'permissionStatus': 'GRANTED',
                  'channelEnabled': true,
                  'appVersion': '0.1.0+1',
                  'fcmToken': 'fcm-token-t1',
                };
              case 'revokeSessionPushState':
                revokeCalls++;
                return null;
              case 'consumeInitialNotificationTap':
                return null;
              default:
                return null;
            }
          });

      final adapter = AndroidPushPlatformAdapter(
        canAccessToken: () => sessionActive,
        channel: channel,
        isAndroidPlatform: true,
      );
      addTearDown(adapter.dispose);

      // Mô phỏng tap khi chưa mở Batch3HostScope -> lưu tạm 1 pending tap trong RAM.
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            channel.codec.encodeMethodCall(
              const MethodCall('onNotificationTapped', {
                'schemaVersion': '1',
                'notificationId': notifA,
                'workspaceId': workspaceA,
                'routeType': 'EVENT',
              }),
            ),
            (_) {},
          );

      final store = _MemoryPushStore();
      final requests = <Batch3HttpRequest>[];
      final repo = HttpPushRepository(
        capabilities: const Batch3CapabilityRegistry(
          readyCapabilities: {Batch3CapabilityId.pushInstallations},
        ),
        transport: (request, {isCurrent}) async {
          requests.add(request);
          if (request.method == 'POST') {
            return Batch3HttpResponse(
              status: 201,
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'id': serverInstallId,
                    'installationId': request.body!['installationId'],
                    'platform': 'ANDROID',
                    'permissionStatus': 'GRANTED',
                    'enabled': true,
                    'appVersion': '0.1.0+1',
                    'lastAcceptedSequence': 1,
                    'lastRegisteredAt': '2026-12-04T02:00:00Z',
                    'updatedAt': '2026-12-04T02:00:00Z',
                    'installationProof': 'proof-secret-32b',
                  }),
                ),
              ),
            );
          }
          if (request.method == 'PATCH') {
            return Batch3HttpResponse(
              status: 200,
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'id': serverInstallId,
                    'installationId': store.record!.installationId,
                    'platform': 'ANDROID',
                    'permissionStatus':
                        request.body!['permissionStatus'] ?? 'GRANTED',
                    'enabled':
                        (request.body!['permissionStatus'] ?? 'GRANTED') ==
                        'GRANTED',
                    'appVersion': '0.1.0+1',
                    'lastAcceptedSequence':
                        request.body!['installationSequence'],
                    'lastRegisteredAt': '2026-12-04T02:00:00Z',
                    'updatedAt': '2026-12-04T02:01:00Z',
                  }),
                ),
              ),
            );
          }
          return Batch3HttpResponse(status: 204, bytes: Uint8List(0));
        },
      );

      final coord = PushInstallationCoordinator(
        repository: repo,
        store: store,
        platform: adapter,
        accountId: accountA,
        sessionGeneration: 1,
        workspaceId: workspaceA,
        uuidGenerator: () => '66666666-6666-4666-8666-666666666666',
      );
      addTearDown(coord.dispose);

      await coord.syncOnResume();
      expect(coord.healthState, PushClientHealthState.ready);
      expect(store.record?.lastRegisteredToken, 'fcm-token-t1');
      expect(store.record?.toString(), isNot(contains('proof-secret-32b')));
      expect(store.record?.toString(), isNot(contains('fcm-token-t1')));

      // Khi native đẩy token mới qua MethodChannel, coordinator tự PATCH.
      final sub = adapter.tokenRefreshes.listen(
        (token) => coord.onTokenRefreshed(token),
      );
      addTearDown(sub.cancel);
      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            channel.codec.encodeMethodCall(
              const MethodCall('onTokenRefreshed', {'token': 'fcm-token-t2'}),
            ),
            (_) {},
          );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(requests.last.method, 'PATCH');
      expect(requests.last.body!['token'], 'fcm-token-t2');
      expect(store.record?.lastRegisteredToken, 'fcm-token-t2');

      // Logout thu hồi binding server, gọi native revokeSessionPushState, xóa pending tap cũ, giữ proof.
      await coord.handleLogout();
      sessionActive = false;
      expect(revokeCalls, 1);
      expect(requests.last.method, 'DELETE');
      expect(store.record?.installationProof, 'proof-secret-32b');
      expect(store.record?.boundAccountId, isNull);
      expect(await adapter.consumePendingNotificationTap(), isNull);
    });

    test('syncs OS DENIED after app restart when lastRegisteredPermission was GRANTED and rejects forged native tap', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'readStatus') {
              return <Object?, Object?>{
                'sdkAvailable': true,
                'configPresent': true,
                'permissionStatus': 'DENIED',
                'channelEnabled': false,
                'appVersion': '0.1.0+1',
                'fcmToken': null,
              };
            }
            return null;
          });

      final adapter = AndroidPushPlatformAdapter(
        canAccessToken: () => true,
        channel: channel,
        isAndroidPlatform: true,
      );
      addTearDown(adapter.dispose);

      final store = _MemoryPushStore()
        ..record = const PushInstallationRecord(
          installationId: '66666666-6666-4666-8666-666666666666',
          installationSequence: 1,
          serverId: serverInstallId,
          installationProof: 'proof-secret-32b',
          lastAcceptedSequence: 1,
          lastRegisteredToken: 'fcm-token-t1',
          boundAccountId: accountA,
          lastRegisteredPermission: PushPermissionStatus.granted,
        );
      final requests = <Batch3HttpRequest>[];
      final pushRepo = HttpPushRepository(
        capabilities: const Batch3CapabilityRegistry(
          readyCapabilities: {Batch3CapabilityId.pushInstallations},
        ),
        transport: (request, {isCurrent}) async {
          requests.add(request);
          return Batch3HttpResponse(
            status: 200,
            bytes: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'id': serverInstallId,
                  'installationId': store.record!.installationId,
                  'platform': 'ANDROID',
                  'permissionStatus': 'DENIED',
                  'enabled': false,
                  'appVersion': '0.1.0+1',
                  'lastAcceptedSequence': 2,
                  'lastRegisteredAt': '2026-12-04T02:00:00Z',
                  'updatedAt': '2026-12-04T02:05:00Z',
                }),
              ),
            ),
          );
        },
      );
      final coord = PushInstallationCoordinator(
        repository: pushRepo,
        store: store,
        platform: adapter,
        accountId: accountA,
        sessionGeneration: 1,
      );
      addTearDown(coord.dispose);

      await coord.syncOnResume();
      expect(requests.single.method, 'PATCH');
      expect(requests.single.body!['permissionStatus'], 'DENIED');
      expect(
        store.record?.lastRegisteredPermission,
        PushPermissionStatus.denied,
      );

      // Tap giả mạo có thêm key action từ native vẫn bị PushDeepLinkCoordinator từ chối an toàn.
      final notifRepo = HttpNotificationsRepository(
        capabilities: const Batch3CapabilityRegistry(
          readyCapabilities: {Batch3CapabilityId.notificationsInbox},
        ),
        transport: (_, {isCurrent}) async =>
            throw StateError('MUST_NOT_CALL_API_ON_FORGED_TAP'),
      );
      final deepLink = PushDeepLinkCoordinator(
        repository: notifRepo,
        verifyTargetAccessible: (_, _, _) async {},
        hasActiveMembership: (_) async => true,
        switchWorkspace: (_) async => true,
      );
      addTearDown(deepLink.dispose);
      final tapSub = adapter.notificationTaps.listen(
        (data) => deepLink.onNotificationTapped(data),
      );
      addTearDown(tapSub.cancel);

      await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
            channel.name,
            channel.codec.encodeMethodCall(
              const MethodCall('onNotificationTapped', {
                'schemaVersion': '1',
                'notificationId': notifA,
                'workspaceId': workspaceA,
                'routeType': 'EVENT',
                'action': 'fan_on',
              }),
            ),
            (_) {},
          );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(deepLink.phase, DeepLinkPhase.rejectedToInbox);
    });
  });
}
