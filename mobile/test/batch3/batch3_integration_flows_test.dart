import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../lib/features/auth/data/app_auth_api.dart';
import '../../lib/features/auth/data/app_session_repository.dart';
import '../../lib/features/auth/data/app_session_state.dart';
import '../../lib/features/auth/presentation/app_auth_application.dart';
import '../../lib/features/auth/presentation/app_auth_coordinator.dart';
import '../../lib/features/batch3/data/batch3_capability_gates.dart';
import '../../lib/features/batch3/data/batch3_http_transport.dart';
import '../../lib/features/batch3/presentation/batch3_host_scope.dart';
import '../../lib/features/notifications/data/http_notifications_repository.dart';
import '../../lib/features/notifications/data/notification_models.dart';
import '../../lib/features/notifications/presentation/notifications_inbox_controller.dart';
import '../../lib/features/notifications/presentation/notifications_inbox_screen.dart';
import '../../lib/features/notifications/presentation/push_deep_link_coordinator.dart';
import '../../lib/features/preferences/data/http_preferences_repository.dart';
import '../../lib/features/preferences/presentation/preferences_controller.dart';
import '../../lib/features/push/data/android_push_platform_adapter.dart';
import '../../lib/features/push/data/http_push_repository.dart';
import '../../lib/features/push/data/push_installation_store.dart';
import '../../lib/features/push/data/push_models.dart';
import '../../lib/features/push/data/push_platform_adapter.dart';
import '../../lib/features/push/presentation/push_installation_coordinator.dart';
import '../../lib/features/push/presentation/push_settings_diagnostics_screen.dart';
import '../../lib/features/rules_parity/data/http_rule_parity_repository.dart';
import '../../lib/features/rules_parity/presentation/rule_execution_history_screen.dart';
import '../../lib/features/rules_parity/presentation/rule_parity_controller.dart';
import '../../lib/features/sync/data/ambiguous_intent_tracker.dart';
import '../../lib/ui/nexa_auth_theme.dart';
import '../auth/app_auth_api_test.dart' as wire;
import '../auth/app_session_repository_test.dart' as session;
import '../auth/session_token_store_test.dart' show storageChannel;
import '../contracts/workspace_access_detail_test.dart' as detail;

final class _MemoryPushStore implements PushInstallationStore {
  PushInstallationRecord? record;

  /// Xóa record lưu trong RAM cho test.
  @override
  Future<void> deleteRecord() async {
    record = null;
  }

  /// Đọc record hiện tại từ RAM cho test.
  @override
  Future<PushInstallationRecord?> readRecord() async => record;

  /// Ghi record mới vào RAM cho test.
  @override
  Future<void> writeRecord(PushInstallationRecord value) async {
    record = value;
  }
}

final class _MemoryIntentStore implements AmbiguousIntentStore {
  List<AmbiguousIntentDescriptor> _items = const [];

  /// Xóa toàn bộ intent tạm trong RAM cho test.
  @override
  Future<void> clearAll() async {
    _items = const [];
  }

  /// Đọc danh sách intent đang chờ đối soát trong RAM.
  @override
  Future<List<AmbiguousIntentDescriptor>> readAll() async => _items;

  /// Lưu danh sách intent mới trong RAM.
  @override
  Future<void> writeAll(List<AmbiguousIntentDescriptor> items) async {
    _items = List<AmbiguousIntentDescriptor>.unmodifiable(items);
  }
}

Future<void> _settle(WidgetTester tester) => tester.pumpAndSettle(
  const Duration(milliseconds: 100),
  EnginePhase.sendSemanticsUpdate,
  const Duration(seconds: 2),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(AndroidPushPlatformAdapter.channelName);
  const digestChannel = MethodChannel('dev.nexa.nexa_iot/batch1');
  const secureStoragePluginChannel = MethodChannel(
    'plugins.it_nomads.com/flutter_secure_storage',
  );
  const accountA = '11111111-1111-4111-8111-111111111111';
  const workspaceA = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  const workspaceB = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
  const notifB = '44444444-4444-4444-8444-444444444444';
  const eventB = '55555555-5555-4555-8555-555555555555';
  const ruleB = '77777777-7777-4777-8777-777777777777';

  late Map<String, String> storedTokens;
  late Map<String, String> pluginStorage;

  setUp(() {
    storedTokens = {};
    pluginStorage = {};
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(storageChannel, (call) async {
      final args = Map<String, Object?>.from(call.arguments as Map);
      final key = args['key']! as String;
      if (call.method == 'read') return storedTokens[key];
      if (call.method == 'write') storedTokens[key] = args['value']! as String;
      if (call.method == 'delete') storedTokens.remove(key);
      return null;
    });
    messenger.setMockMethodCallHandler(secureStoragePluginChannel, (
      call,
    ) async {
      final args = call.arguments as Map<Object?, Object?>?;
      final key = args?['key'] as String?;
      if (call.method == 'read' && key != null) return pluginStorage[key];
      if (call.method == 'write' && key != null) {
        pluginStorage[key] = args!['value']! as String;
      }
      if (call.method == 'delete' && key != null) {
        pluginStorage.remove(key);
      }
      if (call.method == 'deleteAll') pluginStorage.clear();
      return null;
    });
    messenger.setMockMethodCallHandler(digestChannel, (call) async => '00');
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(storageChannel, null);
    messenger.setMockMethodCallHandler(secureStoragePluginChannel, null);
    messenger.setMockMethodCallHandler(digestChannel, null);
  });

  group('Batch3ProviderDefaults & truthful capability gating', () {
    test('marks live backend Batch 3 routes ready and keeps unmounted routes BLOCKED_DEPENDENCY', () {
      const registry = Batch3CapabilityRegistry.batch3ProviderDefaults;
      expect(registry.isReady(Batch3CapabilityId.getProfile), isTrue);
      expect(
        registry.isReady(Batch3CapabilityId.patchProfilePreferences),
        isTrue,
      );
      expect(
        registry.isReady(Batch3CapabilityId.workspacePushPreference),
        isTrue,
      );
      expect(registry.isReady(Batch3CapabilityId.adminPushDiagnostics), isTrue);
      expect(registry.isReady(Batch3CapabilityId.pushInstallations), isTrue);
      expect(registry.isReady(Batch3CapabilityId.pushTest), isTrue);
      expect(registry.isReady(Batch3CapabilityId.notificationsInbox), isTrue);
      expect(registry.isReady(Batch3CapabilityId.workspaceEvents), isTrue);

      // Các route chưa mount trong auth_router mặc định phải tiếp tục fail closed.
      expect(
        registry.isReady(Batch3CapabilityId.workspaceEventMutations),
        isFalse,
      );
      expect(registry.isReady(Batch3CapabilityId.ruleDryRun), isFalse);
      expect(registry.isReady(Batch3CapabilityId.ruleLifecycle), isFalse);
      expect(registry.isReady(Batch3CapabilityId.ruleExecutions), isFalse);
      expect(
        registry.isReady(Batch3CapabilityId.workspaceSettingsPatch),
        isFalse,
      );
      expect(
        registry.describe(Batch3CapabilityId.workspaceEventMutations).status,
        Batch3CapabilityStatus.blockedDependency,
      );
    });
  });

  group('Batch3HostScope, AppAuthApplication & cold/warm deep link integration', () {
    testWidgets(
      'allows global timezone preference access with 0 workspaces from WorkspaceSelectionScreen',
      (tester) async {
        final clients = <wire.RecordingClient>[
          wire.clientFor(body: wire.profileBody()),
          wire.clientFor(
            body: const {'items': <Object?>[], 'nextCursor': null},
          ),
        ];
        final api = HttpAppAuthApi(
          wire.origin,
          createClient: wire.RecordingFactory(clients).create,
        );
        final store = session.SessionStoreFake([])
          ..value = session.sessionToken;
        final coordinator = AppAuthCoordinator(
          repository: AppSessionRepository(
            api: api,
            workspaceApi: api,
            tokenStore: store,
            now: () => session.initialTime,
          ),
        );

        final batch3Requests = <Batch3HttpRequest>[];
        await tester.pumpWidget(
          AppAuthApplication(
            coordinator: coordinator,
            batch3HostBuilder:
                (
                  state,
                  pendingTap,
                  rejectedTap,
                  onConsumed,
                  onOpenRules,
                  close,
                ) => Batch3HostScope(
                  key: ValueKey(
                    'batch3:${state.sessionGeneration}:${state.profile?.userId}',
                  ),
                  sessionState: state,
                  capabilities: Batch3CapabilityRegistry.batch3ProviderDefaults,
                  transport: (req, {isCurrent}) async {
                    batch3Requests.add(req);
                    if (req.method == 'GET' &&
                        req.pathSegments.join('/') == 'me') {
                      return Batch3HttpResponse(
                        status: 200,
                        bytes: Uint8List.fromList(
                          utf8.encode(jsonEncode(wire.profileBody())),
                        ),
                      );
                    }
                    if (req.method == 'PATCH' &&
                        req.pathSegments.join('/') == 'me/preferences') {
                      return Batch3HttpResponse(
                        status: 200,
                        bytes: Uint8List.fromList(
                          utf8.encode(
                            jsonEncode({
                              'displayTimezone': 'Asia/Ho_Chi_Minh',
                              'preferencesRevision': 2,
                            }),
                          ),
                        ),
                      );
                    }
                    return Batch3HttpResponse(
                      status: 200,
                      bytes: Uint8List.fromList(
                        utf8.encode(
                          jsonEncode(<String, Object?>{
                            'items': <Object?>[],
                            'nextCursor': null,
                          }),
                        ),
                      ),
                    );
                  },
                  onProfileApplied: (tz, rev) =>
                      coordinator.updateLocalProfilePreference(
                        displayTimezone: tz,
                        preferencesRevision: rev,
                      ),
                  onClose: close,
                ),
          ),
        );
        await _settle(tester);

        final prefButton = find.byKey(const ValueKey('workspace-preferences'));
        expect(prefButton, findsOneWidget);
        await tester.ensureVisible(prefButton);
        await _settle(tester);
        await tester.tap(prefButton);
        await _settle(tester);

        expect(find.byType(Batch3HostScope), findsOneWidget);
        // Chọn múi giờ Asia/Ho_Chi_Minh trong Dropdown và lưu ngay cả khi có 0 workspace.
        final dropdown = find.byKey(const ValueKey('pref-timezone-dropdown'));
        await tester.ensureVisible(dropdown);
        await tester.tap(dropdown);
        await _settle(tester);
        await tester.tap(find.text('Asia/Ho_Chi_Minh').last);
        await _settle(tester);
        final saveBtn = find.byKey(const ValueKey('pref-save-timezone-btn'));
        await tester.ensureVisible(saveBtn);
        await tester.tap(saveBtn);
        await _settle(tester);

        expect(
          batch3Requests.any(
            (r) =>
                r.method == 'PATCH' &&
                r.pathSegments.join('/') == 'me/preferences' &&
                r.body?['displayTimezone'] == 'Asia/Ho_Chi_Minh',
          ),
          isTrue,
        );
        expect(
          coordinator.session.profile?.displayTimezone,
          'Asia/Ho_Chi_Minh',
        );
        expect(coordinator.session.profile?.preferencesRevision, 2);
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      },
    );

    testWidgets(
      'holds cold-start tap across login, switches workspace A->B cleanly, renders detail and posts /read after frame',
      (tester) async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'consumeInitialNotificationTap') {
                return <Object?, Object?>{
                  'schemaVersion': '1',
                  'notificationId': notifB,
                  'workspaceId': workspaceB,
                  'routeType': 'EVENT',
                };
              }
              if (call.method == 'readStatus') {
                return <Object?, Object?>{
                  'sdkAvailable': false,
                  'configPresent': false,
                  'permissionStatus': 'NOT_DETERMINED',
                  'channelEnabled': false,
                  'appVersion': '0.1.0+1',
                  'fcmToken': null,
                };
              }
              return null;
            });

        final clients = <wire.RecordingClient>[
          // 1. POST /auth/login
          wire.clientFor(body: wire.loginBody()),
          // 2. GET /me
          wire.clientFor(body: wire.profileBody()),
          // 3. GET /workspaces (bootstrap after login -> 2 workspaces A & B)
          wire.clientFor(
            body: {
              'items': [
                {
                  'id': workspaceA,
                  'name': 'Workspace A',
                  'status': 'ACTIVE',
                  'role': 'ADMIN',
                  'revision': 1,
                },
                {
                  'id': workspaceB,
                  'name': 'Workspace B',
                  'status': 'ACTIVE',
                  'role': 'USER',
                  'revision': 1,
                },
              ],
              'nextCursor': null,
            },
          ),
          // 4. GET /workspaces (hasActiveMembership paging check for B)
          wire.clientFor(
            body: {
              'items': [
                {
                  'id': workspaceB,
                  'name': 'Workspace B',
                  'status': 'ACTIVE',
                  'role': 'USER',
                  'revision': 1,
                },
              ],
              'nextCursor': null,
            },
          ),
          // 5. GET /workspaces/{B} during selectWorkspaceAcrossPages(B)
          wire.clientFor(
            body: {
              ...detail.detailBody(),
              'id': workspaceB,
              'name': 'Workspace B',
              'role': 'USER',
              'revision': 1,
            },
          ),
          // 6. GET /workspaces when Batch3HostScope._runSync checks active membership for B
          wire.clientFor(
            body: {
              'items': [
                {
                  'id': workspaceB,
                  'name': 'Workspace B',
                  'status': 'ACTIVE',
                  'role': 'USER',
                  'revision': 1,
                },
              ],
              'nextCursor': null,
            },
          ),
        ];

        final api = HttpAppAuthApi(
          wire.origin,
          createClient: wire.RecordingFactory(clients).create,
        );
        // Bắt đầu từ trạng thái chưa đăng nhập (tokenStore rỗng).
        final store = session.SessionStoreFake([]);
        final coordinator = AppAuthCoordinator(
          repository: AppSessionRepository(
            api: api,
            workspaceApi: api,
            tokenStore: store,
            now: () => session.initialTime,
          ),
        );

        final pushAdapter = AndroidPushPlatformAdapter(
          canAccessToken: () =>
              coordinator.session.phase == AppSessionPhase.full,
          channel: channel,
          isAndroidPlatform: true,
        );
        addTearDown(pushAdapter.dispose);

        final batch3Calls = <String>[];
        Completer<Batch3HttpResponse>? pendingProfileRecheck;
        await tester.pumpWidget(
          AppAuthApplication(
            coordinator: coordinator,
            pushPlatform: pushAdapter,
            batch3HostBuilder:
                (
                  state,
                  pendingTap,
                  rejectedTap,
                  onConsumed,
                  onOpenRules,
                  close,
                ) => Batch3HostScope(
                  key: ValueKey(
                    'batch3:${state.sessionGeneration}:${state.profile?.userId}',
                  ),
                  sessionState: state,
                  capabilities: Batch3CapabilityRegistry.batch3ProviderDefaults,
                  pushPlatform: pushAdapter,
                  hasActiveMembership:
                      coordinator.hasActiveWorkspaceAcrossPages,
                  switchWorkspace: coordinator.selectWorkspaceAcrossPages,
                  initialPushTap: pendingTap,
                  initialPushRejectedToInbox: rejectedTap,
                  onConsumedInitialPushTap: onConsumed,
                  transport: (req, {isCurrent}) async {
                    batch3Calls.add(
                      '${req.method}:${req.pathSegments.join('/')}',
                    );
                    final path = req.pathSegments.join('/');
                    if (req.method == 'GET' && path == 'me') {
                      if (pendingProfileRecheck case final pending?) {
                        return pending.future;
                      }
                      return Batch3HttpResponse(
                        status: 200,
                        bytes: Uint8List.fromList(
                          utf8.encode(jsonEncode(wire.profileBody())),
                        ),
                      );
                    }
                    if (req.method == 'GET' &&
                        path == 'notifications/$notifB') {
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
                              'text': 'Cảnh báo nhiệt độ cao khu B',
                              'target': {'type': 'EVENT', 'id': eventB},
                              'createdAt': '2026-12-06T11:50:00Z',
                              'readAt': null,
                              'revision': 1,
                              'updatedAt': '2026-12-06T11:50:00Z',
                            }),
                          ),
                        ),
                      );
                    }
                    if (req.method == 'GET' && path == 'events/$eventB') {
                      return Batch3HttpResponse(
                        status: 200,
                        bytes: Uint8List.fromList(
                          utf8.encode(
                            jsonEncode({
                              'schemaVersion': 1,
                              'eventType': 'TEMPERATURE_HIGH',
                              'workspaceId': workspaceB,
                              'eventId': eventB,
                              'episodeKey': 'ep-1',
                              'payloadHash': 'sha256-1',
                              'severity': 'WARNING',
                              'state': 'OPEN',
                              'ruleId': ruleB,
                              'deviceId': null,
                              'createdAt': '2026-12-06T11:50:00Z',
                              'acknowledgedAt': null,
                              'acknowledgedBy': null,
                              'resolvedAt': null,
                              'resolvedBy': null,
                              'resolutionReason': null,
                              'revision': 1,
                              'updatedAt': '2026-12-06T11:50:00Z',
                            }),
                          ),
                        ),
                      );
                    }
                    if (req.method == 'POST' &&
                        path == 'notifications/$notifB/read') {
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
                              'text': 'Cảnh báo nhiệt độ cao khu B',
                              'target': {'type': 'EVENT', 'id': eventB},
                              'createdAt': '2026-12-06T11:50:00Z',
                              'readAt': '2026-12-06T12:00:00Z',
                              'revision': 2,
                              'updatedAt': '2026-12-06T12:00:00Z',
                            }),
                          ),
                        ),
                      );
                    }
                    if (path.endsWith('push-preference')) {
                      return Batch3HttpResponse(
                        status: 200,
                        bytes: Uint8List.fromList(
                          utf8.encode(
                            jsonEncode({
                              'workspaceId': workspaceB,
                              'pushEnabled': true,
                              'updatedAt': '2026-12-06T12:00:00Z',
                            }),
                          ),
                        ),
                      );
                    }
                    return Batch3HttpResponse(
                      status: 200,
                      bytes: Uint8List.fromList(
                        utf8.encode(
                          jsonEncode(<String, Object?>{
                            'items': <Object?>[],
                            'nextCursor': null,
                          }),
                        ),
                      ),
                    );
                  },
                  onClose: close,
                ),
          ),
        );
        await _settle(tester);

        // Chưa đăng nhập: tuyệt đối không mở Batch3HostScope hoặc gọi endpoint bảo vệ.
        expect(find.byType(Batch3HostScope), findsNothing);
        expect(batch3Calls, isEmpty);

        // Thực hiện đăng nhập với email/password.
        await tester.enterText(
          find.byKey(const ValueKey('auth-email')),
          'synthetic@example.invalid',
        );
        await tester.enterText(
          find.byKey(const ValueKey('auth-password')),
          'ValidPassword123!',
        );
        final loginSubmit = find.byKey(const ValueKey('auth-submit'));
        await tester.ensureVisible(loginSubmit);
        await _settle(tester);
        await tester.tap(loginSubmit);
        await _settle(tester);

        // Sau login: Batch3HostScope mở tab Hộp thư, tự chuyển sang Workspace B và hiển thị chi tiết.
        expect(find.byType(Batch3HostScope), findsOneWidget);
        expect(coordinator.session.selectedWorkspace?.id, workspaceB);
        expect(
          find.textContaining('Cảnh báo nhiệt độ cao khu B'),
          findsOneWidget,
        );
        expect(batch3Calls.contains('GET:notifications/$notifB'), isTrue);
        expect(batch3Calls.contains('GET:events/$eventB'), isTrue);
        expect(batch3Calls.contains('POST:notifications/$notifB/read'), isTrue);

        // Nội dung đã tải phải được che ngay khi kiểm tra lại quyền sau resume.
        final recheck = Completer<Batch3HttpResponse>();
        pendingProfileRecheck = recheck;
        await tester.tap(find.byKey(const ValueKey('batch3-hub-refresh-sync')));
        await tester.pump();
        expect(find.textContaining('Cảnh báo nhiệt độ cao khu B'), findsNothing);
        recheck.completeError(
          const Batch3ApiException(code: 'PERMISSION_DENIED', status: 403),
        );
        await _settle(tester);
        expect(find.textContaining('Cảnh báo nhiệt độ cao khu B'), findsNothing);
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      },
    );

    testWidgets(
      'rejects forged warm-start tap cleanly to inbox without calling API',
      (tester) async {
        final notifRepo = HttpNotificationsRepository(
          capabilities: Batch3CapabilityRegistry.batch3ProviderDefaults,
          transport: (req, {isCurrent}) async {
            if (req.pathSegments.join('/') == 'notifications') {
              return Batch3HttpResponse(
                status: 200,
                bytes: Uint8List.fromList(
                  utf8.encode(
                    jsonEncode(<String, Object?>{
                      'items': <Object?>[],
                      'nextCursor': null,
                    }),
                  ),
                ),
              );
            }
            if (req.pathSegments.join('/') == 'events') {
              return Batch3HttpResponse(
                status: 200,
                bytes: Uint8List.fromList(
                  utf8.encode(
                    jsonEncode(<String, Object?>{
                      'items': <Object?>[],
                      'nextCursor': null,
                    }),
                  ),
                ),
              );
            }
            throw StateError('FORGED_TAP_MUST_NOT_FETCH_${req.pathSegments}');
          },
        );
        final deepLink = PushDeepLinkCoordinator(
          repository: notifRepo,
          verifyTargetAccessible: (_, _, _) async {},
          hasActiveMembership: (_) async => true,
          switchWorkspace: (_) async => true,
        );
        addTearDown(deepLink.dispose);

        await deepLink.onNotificationTapped({
          'schemaVersion': '1',
          'notificationId': notifB,
          'workspaceId': workspaceB,
          'routeType': 'COMMAND',
        });
        expect(deepLink.phase, DeepLinkPhase.rejectedToInbox);
        expect(deepLink.openedNotification, isNull);
      },
    );

    testWidgets(
      'supports foreground banner dedupe/dismiss, PushSettingsDiagnostics test status refresh, and RuleExecutionHistory GET reconciliation',
      (tester) async {
        var pushReadCalls = 0;
        final notifRepo = HttpNotificationsRepository(
          capabilities: Batch3CapabilityRegistry.batch3ProviderDefaults,
          transport: (req, {isCurrent}) async {
            if (req.method == 'POST' && req.pathSegments.last == 'read') {
              pushReadCalls++;
            }
            if (req.method == 'GET' &&
                req.pathSegments.join('/') == 'notifications') {
              return Batch3HttpResponse(
                status: 200,
                bytes: Uint8List.fromList(
                  utf8.encode(
                    jsonEncode({
                      'items': [
                        {
                          'schemaVersion': 1,
                          'notificationId': notifB,
                          'kind': 'EVENT',
                          'eventId': eventB,
                          'workspaceId': workspaceB,
                          'recipientId': accountA,
                          'text': 'Cảnh báo thiết bị A',
                          'target': {'type': 'EVENT', 'id': eventB},
                          'createdAt': '2026-12-06T11:50:00Z',
                          'readAt': null,
                          'revision': 1,
                          'updatedAt': '2026-12-06T11:50:00Z',
                        },
                      ],
                      'nextCursor': 'cursor-page-2',
                    }),
                  ),
                ),
              );
            }
            return Batch3HttpResponse(
              status: 200,
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode(<String, Object?>{
                    'items': <Object?>[],
                    'nextCursor': null,
                  }),
                ),
              ),
            );
          },
        );

        final inboxCtrl = NotificationsInboxController(
          repository: notifRepo,
          accountId: accountA,
          workspaceId: workspaceB,
        );
        addTearDown(inboxCtrl.dispose);
        await inboxCtrl.loadNotifications();

        final deepLink = PushDeepLinkCoordinator(
          repository: notifRepo,
          verifyTargetAccessible: (_, _, _) async {},
          hasActiveMembership: (_) async => true,
          switchWorkspace: (_) async => true,
        );
        addTearDown(deepLink.dispose);

        // Foreground message chỉ tạo 1 banner với id mới và khử trùng lặp id cũ.
        final first = deepLink.onMessageReceived({
          'schemaVersion': '1',
          'notificationId': notifB,
          'workspaceId': workspaceB,
          'routeType': 'EVENT',
        });
        final second = deepLink.onMessageReceived({
          'schemaVersion': '1',
          'notificationId': notifB,
          'workspaceId': workspaceB,
          'routeType': 'EVENT',
        });
        expect(first, isTrue);
        expect(second, isFalse);
        expect(deepLink.foregroundBannerHint?.notificationId, notifB);
        deepLink.dismissForegroundBanner();
        expect(deepLink.foregroundBannerHint, isNull);
        expect(pushReadCalls, 0);

        await tester.pumpWidget(
          MaterialApp(
            theme: nexaAuthTheme(Brightness.light),
            home: Scaffold(
              body: NotificationsInboxScreen(
                inboxController: inboxCtrl,
                deepLinkCoordinator: deepLink,
                displayTimezone: 'Asia/Ho_Chi_Minh',
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        // Nút phân trang xuất hiện khi nextCursor != null.
        expect(find.text('Tải thêm thông báo'), findsOneWidget);

        // Kiểm tra làm mới trạng thái test trong PushInstallationCoordinator + UI.
        final pushStore = _MemoryPushStore()
          ..record = const PushInstallationRecord(
            installationId: '66666666-6666-4666-8666-666666666666',
            installationSequence: 1,
            serverId: '33333333-3333-4333-8333-333333333333',
            installationProof: 'proof-secret',
            lastAcceptedSequence: 1,
            lastRegisteredToken: 'fcm-token-1',
            boundAccountId: accountA,
            lastRegisteredPermission: PushPermissionStatus.granted,
          );
        final pushRepo = HttpPushRepository(
          capabilities: Batch3CapabilityRegistry.batch3ProviderDefaults,
          transport: (req, {isCurrent}) async {
            if (req.method == 'POST' && req.pathSegments.last == 'push-test') {
              return Batch3HttpResponse(
                status: 202,
                bytes: Uint8List.fromList(
                  utf8.encode(
                    jsonEncode({'notificationId': notifB, 'status': 'PENDING'}),
                  ),
                ),
              );
            }
            return Batch3HttpResponse(
              status: 200,
              bytes: Uint8List.fromList(
                utf8.encode(
                  jsonEncode({
                    'workspaceId': workspaceB,
                    'pushEnabled': true,
                    'updatedAt': '2026-12-06T12:00:00Z',
                  }),
                ),
              ),
            );
          },
        );
        final prefRepo = HttpPreferencesRepository(
          capabilities: Batch3CapabilityRegistry.batch3ProviderDefaults,
          transport: (_, {isCurrent}) async => Batch3HttpResponse(
            status: 200,
            bytes: Uint8List.fromList(
              utf8.encode(
                jsonEncode({
                  'workspaceId': workspaceB,
                  'pushEnabled': true,
                  'minSeverity': 'WARNING',
                  'updatedAt': '2026-12-06T12:00:00Z',
                }),
              ),
            ),
          ),
        );
        final prefCtrl = PreferencesController(
          repository: prefRepo,
          accountId: accountA,
          sessionGeneration: 1,
          initialDisplayTimezone: 'Asia/Ho_Chi_Minh',
          initialPreferencesRevision: 1,
          workspaceId: workspaceB,
          isOnline: () => true,
          isProfileOnline: () => true,
        );
        addTearDown(prefCtrl.dispose);

        final pushCoord = PushInstallationCoordinator(
          repository: pushRepo,
          store: pushStore,
          platform: const UnavailablePushPlatformAdapter(),
          accountId: accountA,
          workspaceId: workspaceB,
          isOnline: () => true,
          fetchPushTestStatus: (_, _, _) async => const PushTestStatusDto(
            status: PushDeliveryStatus.accepted,
            reasonCode: null,
            attemptCount: 1,
            updatedAt: '2026-12-06T12:01:00Z',
          ),
        );
        addTearDown(pushCoord.dispose);
        await pushCoord.syncOnResume();
        await pushCoord.sendPushTest();
        expect(pushCoord.lastPushTestAdmission?.notificationId, notifB);

        await tester.pumpWidget(
          MaterialApp(
            theme: nexaAuthTheme(Brightness.light),
            home: Scaffold(
              body: PushSettingsDiagnosticsScreen(
                pushCoordinator: pushCoord,
                preferencesController: prefCtrl,
                workspaceName: 'Workspace B',
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final refreshTestBtn = find.byKey(
          const ValueKey('push-test-refresh-btn'),
        );
        await tester.scrollUntilVisible(
          refreshTestBtn,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(refreshTestBtn, findsOneWidget);
        await tester.tap(refreshTestBtn);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('push-test-server-projection')),
          findsOneWidget,
        );

        // Kiểm tra đối soát intent GET-only trên RuleExecutionHistoryScreen.
        final tracker = AmbiguousIntentTracker(
          store: _MemoryIntentStore(),
          nowUtc: () => DateTime.utc(2026, 12, 6, 12, 0),
        );
        await tracker.restoreAndPrune(accountA);
        await tracker.recordBeforePost(
          AmbiguousIntentDescriptor(
            accountId: accountA,
            workspaceId: workspaceB,
            kind: AmbiguousIntentKind.ruleRunNow,
            targetId: ruleB,
            idempotencyKey: 'req-run-now-1-1234567890',
            bodyHash: '0123456789abcdef',
            submittedAtUtc: DateTime.utc(2026, 12, 6, 11, 55),
          ),
        );
        final ruleRepo = HttpRuleParityRepository(
          capabilities: Batch3CapabilityRegistry.batch3ProviderDefaults,
          transport: (_, {isCurrent}) async => Batch3HttpResponse(
            status: 200,
            bytes: Uint8List.fromList(
              utf8.encode(jsonEncode(<String, Object?>{})),
            ),
          ),
        );
        final ruleCtrl = RuleParityController(
          repository: ruleRepo,
          accountId: accountA,
          workspaceId: workspaceB,
        );
        addTearDown(ruleCtrl.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: nexaAuthTheme(Brightness.light),
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setLocalState) => RuleExecutionHistoryScreen(
                  controller: ruleCtrl,
                  displayTimezone: 'Asia/Ho_Chi_Minh',
                  ambiguousIntents: tracker.itemsForScope(accountA, workspaceB),
                  onReconcileIntent: (desc) async {
                    await tracker.reconcile(
                      accountId: accountA,
                      workspaceId: workspaceB,
                      idempotencyKey: desc.idempotencyKey,
                      serverState: 'SUCCEEDED',
                      revision: 1,
                    );
                    setLocalState(() {});
                  },
                  onDismissReconciledIntent: (desc) async {
                    await tracker.dismissReconciled(
                      accountA,
                      workspaceB,
                      desc.idempotencyKey,
                    );
                    setLocalState(() {});
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final reconcileBtn = find.byKey(
          const ValueKey('intent-reconcile-req-run-now-1-1234567890'),
        );
        await tester.scrollUntilVisible(
          reconcileBtn,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(reconcileBtn, findsOneWidget);
        await tester.tap(reconcileBtn);
        await tester.pumpAndSettle();
        expect(find.textContaining('SUCCEEDED'), findsOneWidget);
      },
    );
  });
}
