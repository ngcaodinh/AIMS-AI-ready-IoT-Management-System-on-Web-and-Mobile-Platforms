import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../../lib/features/batch3/data/batch3_capability_gates.dart';
import '../../lib/features/batch3/data/batch3_http_transport.dart';
import '../../lib/features/notifications/data/http_notifications_repository.dart';
import '../../lib/features/notifications/data/notification_models.dart';
import '../../lib/features/notifications/presentation/notifications_inbox_controller.dart';
import '../../lib/features/notifications/presentation/push_deep_link_coordinator.dart';
import '../../lib/features/push/data/http_push_repository.dart';
import '../../lib/features/push/data/push_installation_store.dart';
import '../../lib/features/push/data/push_models.dart';
import '../../lib/features/push/data/push_platform_adapter.dart';
import '../../lib/features/push/presentation/push_installation_coordinator.dart';

final class _MemoryPushStore implements PushInstallationStore {
  PushInstallationRecord? record;
  bool failNextWrite = false;

  @override
  Future<void> deleteRecord() async {
    record = null;
  }

  @override
  Future<PushInstallationRecord?> readRecord() async => record;

  @override
  Future<void> writeRecord(PushInstallationRecord value) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('STORAGE_ERROR');
    }
    record = value;
  }
}

final class _FakePushPlatform implements PushPlatformAdapter {
  _FakePushPlatform({
    this.permissionStatus = PushPermissionStatus.notDetermined,
    this.fcmToken,
  });

  @override
  String get appVersion => '0.1.0+1';

  bool sdkAvailable = true;
  PushPermissionStatus permissionStatus;
  bool channelEnabled = true;
  String? fcmToken;
  int requestCalls = 0;

  @override
  Future<bool> openAppNotificationSettings() async => true;

  @override
  Future<PushPlatformStatusSnapshot> readStatus() async =>
      PushPlatformStatusSnapshot(
        sdkAvailable: sdkAvailable,
        permissionStatus: permissionStatus,
        channelEnabled: channelEnabled,
        fcmToken: fcmToken,
      );

  @override
  Future<PushPlatformStatusSnapshot> requestPermission() async {
    requestCalls++;
    return readStatus();
  }

  @override
  Future<String?> rotateTokenAfterInvalidation() async {
    fcmToken = 'fcm-token-rotated-v2';
    return fcmToken;
  }
}

void main() {
  const accountA = '11111111-1111-4111-8111-111111111111';
  const accountB = '22222222-2222-4222-8222-222222222222';
  const workspaceA = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  const workspaceB = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
  const serverInstallId = '33333333-3333-4333-8333-333333333333';
  const notifB = '44444444-4444-4444-8444-444444444444';
  const eventB = '55555555-5555-4555-8555-555555555555';

  group('FEAT-TN-045/048 PushInstallationCoordinator & Diagnostics', () {
    test('handles rationale -> OS GRANTED -> 201 proof -> token rotate -> logout preserves proof -> account B rebinds', () async {
      final store = _MemoryPushStore();
      final platform = _FakePushPlatform(
        permissionStatus: PushPermissionStatus.granted,
        fcmToken: 'fcm-token-t1',
      );
      final requests = <Batch3HttpRequest>[];
      final repo = HttpPushRepository(
        capabilities: const Batch3CapabilityRegistry(
          readyCapabilities: {
            Batch3CapabilityId.pushInstallations,
            Batch3CapabilityId.pushTest,
            Batch3CapabilityId.adminPushDiagnostics,
          },
        ),
        transport: (request, {isCurrent}) async {
          requests.add(request);
          if (request.method == 'POST' &&
              request.pathSegments.join('/') == 'me/push-installations') {
            final isFirst = request.installationProof == null;
            return Batch3HttpResponse(
              status: isFirst ? 201 : 200,
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'id': serverInstallId,
                    'installationId': request.body!['installationId'],
                    'platform': 'ANDROID',
                    'permissionStatus': 'GRANTED',
                    'enabled': true,
                    'appVersion': '0.1.0+1',
                    'lastAcceptedSequence':
                        request.body!['installationSequence'],
                    'lastRegisteredAt': '2026-12-04T01:00:00Z',
                    'updatedAt': '2026-12-04T01:00:00Z',
                    if (isFirst) 'installationProof': 'proof-32-byte-secret',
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
                    'permissionStatus': 'GRANTED',
                    'enabled': true,
                    'appVersion': '0.1.0+1',
                    'lastAcceptedSequence':
                        request.body!['installationSequence'],
                    'lastRegisteredAt': '2026-12-04T01:00:00Z',
                    'updatedAt': '2026-12-04T01:01:00Z',
                  }),
                ),
              ),
            );
          }
          if (request.method == 'DELETE') {
            return Batch3HttpResponse(status: 204, bytes: Uint8List(0));
          }
          throw StateError('Unexpected request');
        },
      );

      final coord = PushInstallationCoordinator(
        repository: repo,
        store: store,
        platform: platform,
        accountId: accountA,
        sessionGeneration: 1,
        workspaceId: workspaceA,
        isWorkspaceAdmin: true,
        contextGeneration: 1,
        uuidGenerator: () => '66666666-6666-4666-8666-666666666666',
      );
      addTearDown(coord.dispose);

      coord.beginOptInExplanation();
      expect(coord.showRationalePrompt, isTrue);
      await coord.confirmAndRequestOsPermission();
      expect(platform.requestCalls, 1);
      expect(coord.isServerInstallationEnabled, isTrue);
      expect(store.record?.installationProof, 'proof-32-byte-secret');
      expect(store.record?.toString(), isNot(contains('proof-32-byte-secret')));

      // Token refresh T1 -> T2 dùng PATCH với proof & sequence=2.
      await coord.onTokenRefreshed('fcm-token-t2');
      expect(requests.last.method, 'PATCH');
      expect(requests.last.installationProof, 'proof-32-byte-secret');
      expect(requests.last.body!['token'], 'fcm-token-t2');
      expect(requests.last.body!['installationSequence'], 2);

      // Logout A: DELETE binding A nhưng giữ lại installationId & proof cho B rebind.
      await coord.handleLogout();
      expect(requests.last.method, 'DELETE');
      expect(store.record?.installationProof, 'proof-32-byte-secret');
      expect(store.record?.boundAccountId, isNull);

      // B login trên cùng cài đặt: rebind bằng POST với X-Installation-Proof (sequence=3).
      coord.updateContext(
        accountId: accountB,
        sessionGeneration: 2,
        workspaceId: workspaceB,
        isWorkspaceAdmin: false,
        contextGeneration: 2,
      );
      await coord.syncOnResume();
      final rebindReq = requests.last;
      expect(rebindReq.method, 'POST');
      expect(rebindReq.installationProof, 'proof-32-byte-secret');
      expect(rebindReq.body!['installationSequence'], 3);
      expect(store.record?.boundAccountId, accountB);
    });

    test('triggers REGISTRATION_RECOVERY_REQUIRED on lost 201 response and rotates installationId on recovery', () async {
      final store = _MemoryPushStore();
      final platform = _FakePushPlatform(
        permissionStatus: PushPermissionStatus.granted,
        fcmToken: 'fcm-token-t1',
      );
      var counter = 0;
      var failFirstPost = true;
      final repo = HttpPushRepository(
        capabilities: const Batch3CapabilityRegistry(
          readyCapabilities: {Batch3CapabilityId.pushInstallations},
        ),
        transport: (request, {isCurrent}) async {
          if (failFirstPost) {
            failFirstPost = false;
            throw const Batch3ApiException(
              code: 'NETWORK_UNAVAILABLE',
              outcomeUnknown: true,
            );
          }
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
                  'lastRegisteredAt': '2026-12-04T01:00:00Z',
                  'updatedAt': '2026-12-04T01:00:00Z',
                  'installationProof': 'new-proof-after-recovery',
                }),
              ),
            ),
          );
        },
      );

      final coord = PushInstallationCoordinator(
        repository: repo,
        store: store,
        platform: platform,
        accountId: accountA,
        sessionGeneration: 1,
        uuidGenerator: () => counter++ == 0
            ? '66666666-6666-4666-8666-666666666666'
            : '77777777-7777-4777-8777-777777777777',
      );
      addTearDown(coord.dispose);

      await coord.syncOnResume();
      expect(
        coord.healthState,
        PushClientHealthState.registrationRecoveryRequired,
      );

      await coord.recoverWithNewInstallation();
      expect(
        store.record?.installationId,
        '77777777-7777-4777-8777-777777777777',
      );
      expect(store.record?.installationProof, 'new-proof-after-recovery');
      expect(coord.healthState, PushClientHealthState.ready);
    });

    test('parses Admin PushDeliveriesPageDto redacted items and enforces push-test 429 Retry-After', () async {
      final store = _MemoryPushStore()
        ..record = const PushInstallationRecord(
          installationId: '66666666-6666-4666-8666-666666666666',
          installationSequence: 1,
          installationProof: 'proof',
        );
      final platform = _FakePushPlatform(
        permissionStatus: PushPermissionStatus.granted,
        fcmToken: 'tok',
      );
      final repo = HttpPushRepository(
        capabilities: const Batch3CapabilityRegistry(
          readyCapabilities: {
            Batch3CapabilityId.pushTest,
            Batch3CapabilityId.adminPushDiagnostics,
          },
        ),
        transport: (request, {isCurrent}) async {
          if (request.pathSegments.join('/') == 'me/push-test') {
            throw const Batch3ApiException(
              code: 'RATE_LIMITED',
              message: 'Quá giới hạn 1 lần/phút',
              status: 429,
              retryAfterSeconds: 42,
            );
          }
          return Batch3HttpResponse(
            status: 200,
            bytes: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'items': [
                    {
                      'deliveryId': '88888888-8888-4888-8888-888888888888',
                      'workspaceId': workspaceA,
                      'createdAt': '2026-12-04T01:00:00Z',
                      'status': 'SUPPRESSED',
                      'reasonCode': 'SUPPRESSED_PREFERENCE',
                      'attemptCount': 0,
                      'expiresAt': '2026-12-04T02:00:00Z',
                      'updatedAt': '2026-12-04T01:00:01Z',
                      'revision': 1,
                      'attempts': <Object?>[],
                    },
                  ],
                  'nextCursor': null,
                }),
              ),
            ),
          );
        },
      );

      final coord = PushInstallationCoordinator(
        repository: repo,
        store: store,
        platform: platform,
        accountId: accountA,
        sessionGeneration: 1,
        workspaceId: workspaceA,
        isWorkspaceAdmin: true,
        contextGeneration: 1,
      );
      addTearDown(coord.dispose);

      await coord.syncOnResume();
      await coord.sendPushTest();
      expect(coord.pushTestRetryAfterSeconds, 42);

      await coord.loadAdminDiagnostics();
      expect(coord.diagnostics.length, 1);
      expect(coord.diagnostics.single.status, PushDeliveryStatus.suppressed);
      expect(
        describeSafePushReason(coord.diagnostics.single.reasonCode),
        contains('workspace'),
      );
    });
  });

  test(
    'discards late push diagnostics after a filter change or Admin removal',
    /// Điều khiển thứ tự phản hồi để xác nhận chỉ bộ lọc và quyền hiện tại được dùng.
    () async {
      final responses = <Completer<Batch3HttpResponse>>[];
      final coordinator = PushInstallationCoordinator(
        repository: HttpPushRepository(
          capabilities: Batch3CapabilityRegistry.batch3ProviderDefaults,
          /// Tạm giữ phản hồi chẩn đoán để mô phỏng máy chủ trả về sai thứ tự.
          transport: (_, {isCurrent}) {
            final response = Completer<Batch3HttpResponse>();
            responses.add(response);
            return response.future;
          },
        ),
        store: _MemoryPushStore(),
        platform: _FakePushPlatform(),
        accountId: accountA,
        sessionGeneration: 1,
        workspaceId: workspaceA,
        isWorkspaceAdmin: true,
        contextGeneration: 1,
      );
      addTearDown(coordinator.dispose);
      final previous = coordinator.loadAdminDiagnostics();
      final filtered = coordinator.loadAdminDiagnostics(
        status: PushDeliveryStatus.suppressed,
        updateFilter: true,
      );
      responses.first.completeError(StateError('previous filter failed'));
      await previous;
      expect(coordinator.diagnosticsLoading, isTrue);
      expect(coordinator.diagnosticsMessage, 'Đang tải nhật ký chẩn đoán push...');

      coordinator.updateContext(
        accountId: accountA,
        sessionGeneration: 1,
        workspaceId: workspaceA,
        isWorkspaceAdmin: false,
        contextGeneration: 1,
      );
      responses.last.completeError(StateError('superseded Admin read failed'));
      await filtered;
      expect(coordinator.diagnostics, isEmpty);
      expect(coordinator.diagnosticsLoading, isFalse);
      expect(coordinator.diagnosticsMessage, isNull);
    },
  );

  group('FEAT-TN-046/047/038 PushDeepLinkCoordinator & Inbox', () {
    test('strictly rejects forged FCM payload and receipt never navigates or marks read', () async {
      final repo = HttpNotificationsRepository(
        capabilities: const Batch3CapabilityRegistry(
          readyCapabilities: {
            Batch3CapabilityId.notificationsInbox,
            Batch3CapabilityId.workspaceEvents,
            Batch3CapabilityId.workspaceEventMutations,
          },
        ),
        transport: (_, {isCurrent}) async =>
            throw StateError('MUST_NOT_FETCH_ON_FORGED_OR_RECEIPT'),
      );
      final coordinator = PushDeepLinkCoordinator(
        repository: repo,
        verifyTargetAccessible: (_, _, _) async {},
        hasActiveMembership: (_) async => true,
        switchWorkspace: (_) async => true,
      );
      addTearDown(coordinator.dispose);

      // Receipt không tap chỉ dedupe foreground banner, không navigate.
      expect(
        coordinator.onMessageReceived({
          'schemaVersion': '1',
          'notificationId': notifB,
          'workspaceId': workspaceB,
          'routeType': 'EVENT',
        }),
        isTrue,
      );
      expect(
        coordinator.onMessageReceived({
          'schemaVersion': '1',
          'notificationId': notifB,
          'workspaceId': workspaceB,
          'routeType': 'EVENT',
        }),
        isFalse,
      );
      expect(coordinator.phase, DeepLinkPhase.idle);

      // Forged payload có action / routeType COMMAND bị từ chối về inbox an toàn.
      await coordinator.onNotificationTapped({
        'schemaVersion': '1',
        'notificationId': notifB,
        'workspaceId': workspaceB,
        'routeType': 'COMMAND',
        'action': 'fan_on',
      });
      expect(coordinator.phase, DeepLinkPhase.rejectedToInbox);
    });

    test('cold start holds memory hint until login, preflights B without mutating A, switches B, and marks read ONLY after first frame', () async {
      final requests = <Batch3HttpRequest>[];
      var activeWs = workspaceA;
      final repo = HttpNotificationsRepository(
        capabilities: const Batch3CapabilityRegistry(
          readyCapabilities: {
            Batch3CapabilityId.notificationsInbox,
            Batch3CapabilityId.workspaceEvents,
            Batch3CapabilityId.workspaceEventMutations,
          },
        ),
        transport: (request, {isCurrent}) async {
          requests.add(request);
          if (request.pathSegments.join('/') == 'notifications/$notifB') {
            return Batch3HttpResponse(
              status: 200,
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'schemaVersion': 1,
                    'notificationId': notifB,
                    'kind': 'EVENT',
                    'eventId': eventB,
                    'workspaceId': workspaceB,
                    'recipientId': accountA,
                    'text': 'Cảnh báo nhiệt độ',
                    'target': {'type': 'EVENT', 'id': eventB},
                    'createdAt': '2026-12-04T01:00:00Z',
                    'readAt': null,
                    'revision': 1,
                    'updatedAt': '2026-12-04T01:00:00Z',
                  }),
                ),
              ),
            );
          }
          if (request.pathSegments.join('/') == 'notifications/$notifB/read') {
            expect(request.body, isNull);
            expect(request.ifMatchRevision, isNull);
            expect(request.idempotencyKey, isNull);
            return Batch3HttpResponse(
              status: 200,
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'schemaVersion': 1,
                    'notificationId': notifB,
                    'kind': 'EVENT',
                    'eventId': eventB,
                    'workspaceId': workspaceB,
                    'recipientId': accountA,
                    'text': 'Cảnh báo nhiệt độ',
                    'target': {'type': 'EVENT', 'id': eventB},
                    'createdAt': '2026-12-04T01:00:00Z',
                    'readAt': '2026-12-04T01:02:00Z',
                    'revision': 2,
                    'updatedAt': '2026-12-04T01:02:00Z',
                  }),
                ),
              ),
            );
          }
          if (request.pathSegments.join('/') == 'events/$eventB') {
            return Batch3HttpResponse(
              status: 200,
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'schemaVersion': 1,
                    'eventType': 'THRESHOLD_BREACH',
                    'workspaceId': workspaceB,
                    'eventId': eventB,
                    'episodeKey': 'ep-1',
                    'payloadHash': 'hash-1',
                    'severity': 'CRITICAL',
                    'state': 'OPEN',
                    'ruleId': '99999999-9999-4999-8999-999999999999',
                    'deviceId': null,
                    'createdAt': '2026-12-04T01:00:00Z',
                    'acknowledgedAt': null,
                    'acknowledgedBy': null,
                    'resolvedAt': null,
                    'resolvedBy': null,
                    'resolutionReason': null,
                    'revision': 1,
                    'updatedAt': '2026-12-04T01:00:00Z',
                  }),
                ),
              ),
            );
          }
          throw StateError('Unexpected request: ${request.pathSegments}');
        },
      );

      final coordinator = PushDeepLinkCoordinator(
        repository: repo,
        verifyTargetAccessible: (wid, target, isCurrent) async {
          await repo.getEvent(wid, target.id, isCurrent: isCurrent);
        },
        hasActiveMembership: (wid) async => wid == workspaceB,
        switchWorkspace: (wid) async {
          activeWs = wid;
          return true;
        },
      );
      addTearDown(coordinator.dispose);

      // 1) Cold start logged-out tap -> authPending, ZERO HTTP request trước login.
      await coordinator.onNotificationTapped({
        'schemaVersion': '1',
        'notificationId': notifB,
        'workspaceId': workspaceB,
        'routeType': 'EVENT',
      });
      expect(coordinator.phase, DeepLinkPhase.authPending);
      expect(coordinator.openedNotification, isNull);
      expect(requests, isEmpty);

      // 2) Login thành công trên workspace A -> preflight B -> switch B -> tải event B -> detailReady (readAt vẫn null!).
      coordinator.updateAuthAndWorkspace(
        accountId: accountA,
        sessionGeneration: 1,
        activeWorkspaceId: workspaceA,
        contextGeneration: 1,
      );
      await coordinator.resumePendingIfAuthenticated();
      expect(activeWs, workspaceB);
      expect(coordinator.phase, DeepLinkPhase.detailReady);
      expect(coordinator.openedNotification?.readAt, isNull);
      expect(requests.any((r) => r.pathSegments.last == 'read'), isFalse);

      // 3) Chỉ sau khi frame đầu hiển thị ở foreground mới gọi POST /read.
      await coordinator.confirmFirstFrameRendered(
        coordinator.navigationGeneration,
      );
      expect(coordinator.openedNotification?.isRead, isTrue);
      expect(requests.where((r) => r.pathSegments.last == 'read').length, 1);
    });

    test('keeps inbox and event loading state scoped to the latest request',
        /// Giả lập phản hồi cũ đến sau chuyển workspace và sau khi tải lại.
        () async {
      final responses = <Completer<Batch3HttpResponse>>[];
      final repo = HttpNotificationsRepository(
        capabilities: Batch3CapabilityRegistry.batch3ProviderDefaults,
        /// Giữ từng phản hồi để kiểm tra thứ tự hoàn tất độc lập với thứ tự gửi.
        transport: (_, {isCurrent}) {
          final response = Completer<Batch3HttpResponse>();
          responses.add(response);
          return response.future;
        },
      );
      final inbox = NotificationsInboxController(
        repository: repo,
        accountId: accountA,
        workspaceId: workspaceA,
      );
      addTearDown(inbox.dispose);
      final emptyPage = Batch3HttpResponse(
        status: 200,
        bytes: Uint8List.fromList(utf8.encode('{"items":[],"nextCursor":null}')),
      );

      final oldInbox = inbox.loadNotifications();
      final oldEvents = inbox.loadEvents();
      inbox.updateScope(
        accountId: accountA,
        workspaceId: workspaceB,
        sessionGeneration: 0,
        contextGeneration: 1,
      );
      final newInbox = inbox.loadNotifications();
      final newEvents = inbox.loadEvents();
      responses[0].completeError(StateError('old inbox transport failed'));
      responses[1].complete(emptyPage);
      await oldInbox;
      await oldEvents;
      expect(inbox.loadingNotifications, isTrue);
      expect(inbox.loadingEvents, isTrue);
      expect(inbox.notificationsMessage, 'Đang tải hộp thư thông báo...');
      expect(inbox.eventsMessage, 'Đang tải danh sách sự kiện...');

      final refreshedInbox = inbox.loadNotifications();
      responses[4].complete(emptyPage);
      await refreshedInbox;
      responses[2].completeError(StateError('superseded inbox transport failed'));
      responses[3].complete(emptyPage);
      await newInbox;
      await newEvents;
      expect(inbox.loadingNotifications, isFalse);
      expect(inbox.loadingEvents, isFalse);
      expect(inbox.notificationsMessage, 'Chưa có thông báo nào trong workspace này.');
      expect(inbox.eventsMessage, 'Chưa có sự kiện nào trong workspace này.');

      final resumeRead = inbox.loadNotifications(reportFailure: true);
      const failure = Batch3ApiException(
        code: 'SERVICE_UNAVAILABLE',
        message: 'Hộp thư tạm thời không khả dụng.',
        status: 503,
      );
      final expectedFailure = expectLater(resumeRead, throwsA(same(failure)));
      responses.last.completeError(failure);
      await expectedFailure;
      expect(inbox.loadingNotifications, isFalse);
      expect(inbox.notificationsMessage, failure.message);
    });

    test('resolveEvent rejects >500 Unicode code points locally and accepts valid ACK/Resolve', () async {
      final repo = HttpNotificationsRepository(
        capabilities: const Batch3CapabilityRegistry(
          readyCapabilities: {
            Batch3CapabilityId.notificationsInbox,
            Batch3CapabilityId.workspaceEvents,
            Batch3CapabilityId.workspaceEventMutations,
          },
        ),
        transport: (request, {isCurrent}) async => Batch3HttpResponse(
          status: 200,
          bytes: Uint8List.fromList(
            utf8.encode(
              jsonEncode({
                'schemaVersion': 1,
                'eventId': eventB,
                'state': 'ACKNOWLEDGED',
                'acknowledgedAt': '2026-12-04T01:05:00Z',
                'acknowledgedBy': accountA,
                'resolvedAt': null,
                'resolvedBy': null,
                'resolutionReason': null,
                'revision': 2,
                'updatedAt': '2026-12-04T01:05:00Z',
                'correlationId': 'corr-1',
                'idempotent': false,
              }),
            ),
          ),
        ),
      );
      expect(
        () => repo.resolveEvent(workspaceB, eventB, 'a' * 501),
        throwsA(
          isA<Batch3ApiException>().having(
            (e) => e.code,
            'code',
            'EVENT_REASON_INVALID',
          ),
        ),
      );
      final acked = await repo.ackEvent(workspaceB, eventB);
      expect(acked.state, EventLifecycleState.acknowledged);

      // Inbox controller clears list on workspace switch.
      final inboxCtrl = NotificationsInboxController(
        repository: repo,
        accountId: accountA,
        workspaceId: workspaceA,
      );
      addTearDown(inboxCtrl.dispose);
      inboxCtrl.updateScope(
        accountId: accountA,
        workspaceId: workspaceB,
        sessionGeneration: 1,
        contextGeneration: 2,
      );
      expect(inboxCtrl.events, isEmpty);
    });
  });
}
