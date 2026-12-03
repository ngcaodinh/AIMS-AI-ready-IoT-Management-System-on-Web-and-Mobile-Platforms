import 'package:flutter_test/flutter_test.dart';

import '../../lib/features/batch3/data/batch3_http_transport.dart';
import '../../lib/features/sync/data/ambiguous_intent_tracker.dart';
import '../../lib/features/sync/data/sync_fencing_models.dart';
import '../../lib/features/sync/presentation/resume_sync_coordinator.dart';

final class _MemoryIntentStore implements AmbiguousIntentStore {
  List<AmbiguousIntentDescriptor> _stored = const [];
  bool failNextWrite = false;

  @override
  Future<void> clearAll() async {
    _stored = const [];
  }

  @override
  Future<List<AmbiguousIntentDescriptor>> readAll() async => _stored;

  @override
  Future<void> writeAll(List<AmbiguousIntentDescriptor> items) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('STORAGE_WRITE_ERROR');
    }
    _stored = List<AmbiguousIntentDescriptor>.unmodifiable(items);
  }
}

void main() {
  const accountU = '11111111-1111-4111-8111-111111111111';
  const accountV = '22222222-2222-4222-8222-222222222222';
  const workspaceA = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
  const workspaceB = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';

  group('FEAT-TN-042/043 ScopedReadOnlyCache', () {
    test('conceals on background, enforces 15m monotonic TTL, and partitions offline foreground switch', () {
      var elapsed = Duration.zero;
      final cache = ScopedReadOnlyCache(
        elapsed: () => elapsed,
        nowUtc: () => DateTime.utc(2026, 12, 4, 1, 0),
      );
      const keyA = (
        accountId: accountU,
        workspaceId: workspaceA,
        resourceKey: 'fan',
      );
      const keyB = (
        accountId: accountU,
        workspaceId: workspaceB,
        resourceKey: 'fan',
      );

      cache.markWorkspaceVerifiedInForeground(accountU, workspaceA);
      cache.put(keyA, {'online': true});
      cache.put(keyB, {'online': false});

      // Trong cùng foreground: A đã xác thực nên đọc được; B chưa xác thực trong foreground không đọc được khi offline.
      expect(cache.get<Map<String, Object?>>(keyA), isNotNull);
      expect(
        cache.get<Map<String, Object?>>(keyB, requireForegroundVerified: true),
        isNull,
      );

      // Đọc không gia hạn TTL 15 phút.
      elapsed += const Duration(minutes: 14);
      expect(cache.get<Map<String, Object?>>(keyA), isNotNull);
      elapsed += const Duration(minutes: 1);
      expect(cache.get<Map<String, Object?>>(keyA), isNull);

      // Vào background che cache tới khi re-auth xong.
      cache.markWorkspaceVerifiedInForeground(accountU, workspaceA);
      cache.put(keyA, {'online': true});
      cache.concealForBackground();
      expect(cache.get<Map<String, Object?>>(keyA), isNull);

      cache.revealAfterReauth(accountU, workspaceId: workspaceA);
      expect(cache.get<Map<String, Object?>>(keyA), isNotNull);

      // Logout U xóa toàn bộ cache U.
      cache.purgeAccount(accountU);
      expect(cache.get<Map<String, Object?>>(keyA), isNull);
    });
  });

  group('FEAT-TN-042/043 ResumeSyncCoordinator & ActionReadinessGate', () {
    test('locks controls immediately on resume, runs single-flight, and keeps control locked on WS outage', () async {
      final cache = ScopedReadOnlyCache();
      final coordinator = ResumeSyncCoordinator(
        readCache: cache,
        waitDelay: (_) async {},
      );
      addTearDown(coordinator.dispose);

      var authCalls = 0;
      final f1 = coordinator.synchronize(
        accountId: accountU,
        workspaceId: workspaceA,
        sessionGeneration: 1,
        contextGeneration: 1,
        verifySessionAndMembership: (_) async {
          authCalls++;
          return true;
        },
        panelTasks: {'inbox': (_) async {}},
        connectRealtime: (_) async => false, // WS lỗi sau REST snapshot
        forceNewEpoch: false,
      );
      expect(coordinator.snapshot.phase, AppSyncPhase.syncing);
      expect(coordinator.canMutate, isFalse);

      final f2 = coordinator.synchronize(
        accountId: accountU,
        workspaceId: workspaceA,
        sessionGeneration: 1,
        contextGeneration: 1,
        verifySessionAndMembership: (_) async {
          authCalls++;
          return true;
        },
        forceNewEpoch: false,
      );
      expect(identical(f1, f2), isTrue);

      final snap = await f1;
      expect(authCalls, 1);
      expect(snap.phase, AppSyncPhase.ready);
      expect(snap.realtimeConnected, isFalse);

      // WS lỗi -> ActionReadinessGate vẫn khóa điều khiển dù REST snapshot ready.
      expect(
        ActionReadinessGate.canPerformAction(
          syncPhase: snap.phase,
          workspaceOperational: true,
          realtimeAcked: snap.realtimeConnected,
          targetSyncedAfterAck: true,
          invalidationPending: false,
          targetPanelFailed: false,
          isTargetOnline: true,
          isTargetFresh: true,
        ),
        isFalse,
      );
    });

    test('retries transient 503 up to 3 attempts and stops immediately on 401 session revoked', () async {
      final cache = ScopedReadOnlyCache();
      final coordinator = ResumeSyncCoordinator(
        readCache: cache,
        waitDelay: (_) async {},
      );
      addTearDown(coordinator.dispose);

      var attempts = 0;
      final recovered = await coordinator.synchronize(
        accountId: accountU,
        workspaceId: workspaceA,
        sessionGeneration: 1,
        contextGeneration: 1,
        verifySessionAndMembership: (_) async {
          attempts++;
          if (attempts < 3) {
            throw const Batch3ApiException(
              code: 'SERVICE_UNAVAILABLE',
              status: 503,
            );
          }
          return true;
        },
      );
      expect(attempts, 3);
      expect(recovered.phase, AppSyncPhase.ready);

      var revokedAttempts = 0;
      final authRequired = await coordinator.synchronize(
        accountId: accountU,
        workspaceId: workspaceA,
        sessionGeneration: 1,
        contextGeneration: 1,
        verifySessionAndMembership: (_) async {
          revokedAttempts++;
          throw const Batch3ApiException(code: 'SESSION_REVOKED', status: 401);
        },
      );
      expect(revokedAttempts, 1);
      expect(authRequired.phase, AppSyncPhase.authRequired);
    });
  });

  group('FEAT-TN-043 AmbiguousIntentTracker', () {
    test('records read-only descriptor before POST, enforces monotonic revision, and isolates accounts on restore', () async {
      final store = _MemoryIntentStore();
      var now = DateTime.utc(2026, 12, 4, 1, 0);
      final tracker = AmbiguousIntentTracker(store: store, nowUtc: () => now);

      await tracker.recordBeforePost(
        AmbiguousIntentDescriptor(
          accountId: accountU,
          workspaceId: workspaceA,
          targetId: '33333333-3333-4333-8333-333333333333',
          kind: AmbiguousIntentKind.command,
          idempotencyKey: 'cmd_key_1234567890',
          bodyHash: 'abc',
          submittedAtUtc: now,
        ),
      );
      expect(
        tracker.itemsForScope(accountU, workspaceA).single.uiState,
        AmbiguousIntentState.submissionUncertain,
      );

      // Reconcile terminal SUCCEEDED rev 2; response cũ rev 1 không được hạ trạng thái.
      await tracker.reconcile(
        accountId: accountU,
        workspaceId: workspaceA,
        idempotencyKey: 'cmd_key_1234567890',
        serverOperationId: '44444444-4444-4444-8444-444444444444',
        serverState: 'SUCCEEDED',
        revision: 2,
      );
      await tracker.reconcile(
        accountId: accountU,
        workspaceId: workspaceA,
        idempotencyKey: 'cmd_key_1234567890',
        serverState: 'PENDING',
        revision: 1,
      );
      expect(
        tracker.itemsForScope(accountU, workspaceA).single.serverState,
        'SUCCEEDED',
      );

      // Account V restore trên cùng máy không thấy descriptor của U.
      await tracker.restoreAndPrune(accountV);
      expect(tracker.itemsForScope(accountU, workspaceA), isEmpty);
      expect(tracker.itemsForScope(accountV, workspaceA), isEmpty);
    });
  });
}
