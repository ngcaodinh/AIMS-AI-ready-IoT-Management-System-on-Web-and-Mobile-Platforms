import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../batch3/data/batch3_http_transport.dart';
import '../data/sync_fencing_models.dart';

/// Tác vụ đồng bộ một panel/resource cụ thể trong chu kỳ resume (`FEAT-TN-042` §8.2–8.3).
typedef ScopedPanelSyncTask = Future<void> Function(bool Function() isCurrent);

/// Bộ điều phối resume & offline fencing (`FEAT-TN-042` / `043`) bảo đảm single-flight, budget 0/1/3s (<=30s) và zero auto-POST.
final class ResumeSyncCoordinator extends ChangeNotifier {
  /// Khởi tạo coordinator với cache chỉ đọc, clock đơn điệu và hàm chờ có thể giả lập trong unit test.
  /// Input
  /// Param: readCache — cache RAM 15 phút dùng che khi background và purge khi revoke/logout.
  /// Param: waitDelay — hàm chờ backoff (mặc định `Future.delayed`), test có thể chạy tức thì.
  /// Param: elapsed — clock đơn điệu kiểm soát overall cycle budget 30 giây (`FEAT-TN-042` §8.4).
  /// Param: nowUtc — clock UTC ghi `lastSyncedAtUtc` khi snapshot thành công.
  ResumeSyncCoordinator({
    required ScopedReadOnlyCache readCache,
    Future<void> Function(Duration delay)? waitDelay,
    Duration Function()? elapsed,
    DateTime Function()? nowUtc,
  }) : _readCache = readCache,
       _customWaitDelay = waitDelay,
       _elapsed = elapsed ?? _createMonotonicClock(),
       _nowUtc = nowUtc ?? (() => DateTime.now().toUtc());

  // Ngân sách retry thiết kế G1: tối đa 3 attempts tại 0s, 1s, 3s; tổng chu kỳ <= 30s (`FEAT-TN-042` §8.4).
  static const List<Duration> retryDelays = [
    Duration.zero,
    Duration(seconds: 1),
    Duration(seconds: 3),
  ];
  static const Duration maxCycleBudget = Duration(seconds: 30);

  final ScopedReadOnlyCache _readCache;
  final Future<void> Function(Duration delay)? _customWaitDelay;
  final Duration Function() _elapsed;
  final DateTime Function() _nowUtc;
  final List<({Timer timer, Completer<void> completer})> _pendingDelays = [];

  /// Chờ backoff có thể hủy ngay khi coordinator bị `enterBackground` hoặc `dispose`.
  Future<void> _waitDelay(Duration delay) {
    final custom = _customWaitDelay;
    if (custom != null) return custom(delay);
    if (_disposed || delay <= Duration.zero) return Future<void>.value();
    final completer = Completer<void>();
    late final ({Timer timer, Completer<void> completer}) entry;
    final timer = Timer(delay, () {
      _pendingDelays.remove(entry);
      if (!completer.isCompleted) completer.complete();
    });
    entry = (timer: timer, completer: completer);
    _pendingDelays.add(entry);
    return completer.future;
  }

  /// Hủy mọi Timer backoff đang chờ khi chuyển trạng thái nền hoặc hủy coordinator.
  void _cancelPendingDelays() {
    for (final entry in List.of(_pendingDelays)) {
      entry.timer.cancel();
      if (!entry.completer.isCompleted) {
        entry.completer.complete();
      }
    }
    _pendingDelays.clear();
  }

  static Duration Function() _createMonotonicClock() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  int _syncEpoch = 0;
  int _sessionGeneration = 0;
  int _contextGeneration = 0;
  String? _accountId;
  String? _workspaceId;
  bool _disposed = false;
  Future<SyncEpochSnapshot>? _inFlightSync;
  int? _inFlightEpoch;

  SyncEpochSnapshot _snapshot = const SyncEpochSnapshot(
    syncEpoch: 0,
    sessionGeneration: 0,
    contextGeneration: 0,
    phase: AppSyncPhase.syncing,
    realtimeConnected: false,
    statusMessage: 'Đang chờ xác thực phiên.',
  );

  /// Output: snapshot trạng thái đồng bộ hiện hành (UI render thuần từ object bất biến này).
  SyncEpochSnapshot get snapshot => _snapshot;

  /// Output: số epoch đồng bộ đơn điệu hiện tại.
  int get syncEpoch => _syncEpoch;

  /// Output: `true` nếu có thể cho phép người dùng thực hiện mutation theo workspace lên server.
  bool get canMutate => !_snapshot.mutationsLocked;

  /// Output: `true` nếu phiên full đã xác thực và trực tuyến cho mutation toàn cục `/me/preferences` (dùng được cả khi `noWorkspace`, `RC-PREF-001`).
  bool get canMutateGlobalProfile =>
      _snapshot.phase == AppSyncPhase.ready ||
      _snapshot.phase == AppSyncPhase.partialSync ||
      _snapshot.phase == AppSyncPhase.noWorkspace;

  /// Khóa control và che dữ liệu nhạy cảm ngay khi App rời foreground (`AT-WF-042-02`).
  void enterBackground() {
    if (_disposed) return;
    _syncEpoch++;
    _inFlightSync = null;
    _inFlightEpoch = null;
    _cancelPendingDelays();
    _readCache.concealForBackground();
    _publish(
      SyncEpochSnapshot(
        syncEpoch: _syncEpoch,
        sessionGeneration: _sessionGeneration,
        contextGeneration: _contextGeneration,
        phase: AppSyncPhase.syncing,
        realtimeConnected: false,
        lastSyncedAtUtc: _snapshot.lastSyncedAtUtc,
        statusMessage: 'Ứng dụng tạm ẩn; đang khóa thao tác điều khiển.',
      ),
    );
  }

  /// Chuyển sang `OFFLINE` ngay lập tức, khóa mọi mutation nhưng cho phép xem cache hợp lệ nếu cùng foreground.
  /// Input
  /// Param: accountId — UUID tài khoản hiện hành.
  /// Param: workspaceId — UUID workspace đang chọn (có thể đã chuyển trong foreground offline).
  /// Param: contextGeneration — thế hệ workspace mới nhất.
  void enterOffline({
    required String accountId,
    required String? workspaceId,
    required int sessionGeneration,
    required int contextGeneration,
    String? lastSyncedAtUtc,
  }) {
    if (_disposed) return;
    _syncEpoch++;
    _accountId = accountId;
    _workspaceId = workspaceId;
    _sessionGeneration = sessionGeneration;
    _contextGeneration = contextGeneration;
    _inFlightSync = null;
    _inFlightEpoch = null;
    final canViewCache =
        workspaceId != null &&
        _readCache.canReadOfflineInSameForeground(accountId, workspaceId);
    _publish(
      SyncEpochSnapshot(
        syncEpoch: _syncEpoch,
        sessionGeneration: sessionGeneration,
        contextGeneration: contextGeneration,
        phase: AppSyncPhase.offline,
        realtimeConnected: false,
        lastSyncedAtUtc: lastSyncedAtUtc ?? _snapshot.lastSyncedAtUtc,
        statusMessage: canViewCache
            ? 'Ngoại tuyến: chỉ hiển thị dữ liệu cũ (chế độ đọc); đã khóa lệnh và lưu cấu hình.'
            : 'Ngoại tuyến: chưa có bản sao đã xác thực cho ngữ cảnh này; đã khóa thao tác.',
      ),
    );
  }

  /// Xử lý khi Membership workspace bị thu hồi hoặc tài khoản logout/chuyển đổi (`AT-WF-042-02`, `043-03`).
  void handleScopeRevoked({
    required String accountId,
    required String revokedWorkspaceId,
    required int sessionGeneration,
    required int newContextGeneration,
  }) {
    if (_disposed) return;
    _syncEpoch++;
    _inFlightSync = null;
    _inFlightEpoch = null;
    _readCache.purgeWorkspace(accountId, revokedWorkspaceId);
    _sessionGeneration = sessionGeneration;
    _contextGeneration = newContextGeneration;
    _workspaceId = null;
    _publish(
      SyncEpochSnapshot(
        syncEpoch: _syncEpoch,
        sessionGeneration: sessionGeneration,
        contextGeneration: newContextGeneration,
        phase: AppSyncPhase.noWorkspace,
        realtimeConnected: false,
        statusMessage: 'Quyền truy cập workspace đã bị thu hồi hoặc không còn hiệu lực. Đã xóa dữ liệu cục bộ của workspace.',
      ),
    );
  }

  /// Thực thi chu kỳ resume/reconnect một chiều: `SYNCING` -> auth/membership -> scoped snapshots -> WS ACK -> `READY`/`PARTIAL_SYNC`.
  /// Nếu callback resume gọi trùng trong cùng epoch đang chạy, dùng single-flight trả cùng Future (`RC-RESUME-004`).
  /// Input
  /// Param: accountId — UUID tài khoản đang kiểm tra.
  /// Param: workspaceId — UUID workspace đang chọn (null nếu chỉ xác thực toàn cục).
  /// Param: sessionGeneration — thế hệ phiên hiện hành.
  /// Param: contextGeneration — thế hệ workspace hiện hành.
  /// Param: verifySessionAndMembership — bước 1 bắt buộc gọi `GET /me` và kiểm Membership ACTIVE.
  /// Param: panelTasks — danh sách các panel read-only cần đồng bộ sau auth (chỉ đọc, zero command POST).
  /// Param: connectRealtime — bước kết nối ticket + WS subscribe ACK + refetch sau ACK (tùy chọn).
  /// Param: forceNewEpoch — true khi chuyển scope/mạng phục hồi hoặc resume thật sau background.
  Future<SyncEpochSnapshot> synchronize({
    required String accountId,
    required String? workspaceId,
    required int sessionGeneration,
    required int contextGeneration,
    required Future<bool> Function(bool Function() isCurrent)
    verifySessionAndMembership,
    Map<String, ScopedPanelSyncTask> panelTasks = const {},
    Future<bool> Function(bool Function() isCurrent)? connectRealtime,
    bool forceNewEpoch = true,
  }) {
    if (_disposed) return Future.value(_snapshot);

    // Nếu cùng ngữ cảnh và đã có sync đang chạy ở epoch hiện tại, dùng single-flight tránh mở 2 socket/2 chu kỳ.
    if (!forceNewEpoch &&
        _inFlightSync != null &&
        _inFlightEpoch == _syncEpoch &&
        _accountId == accountId &&
        _workspaceId == workspaceId &&
        _sessionGeneration == sessionGeneration &&
        _contextGeneration == contextGeneration) {
      return _inFlightSync!;
    }

    final targetEpoch = ++_syncEpoch;
    _accountId = accountId;
    _workspaceId = workspaceId;
    _sessionGeneration = sessionGeneration;
    _contextGeneration = contextGeneration;
    _inFlightEpoch = targetEpoch;

    // Khóa control ngay lập tức trước khi thực hiện bất kỳ I/O mạng nào (`UT-RESUME-001`).
    _publish(
      SyncEpochSnapshot(
        syncEpoch: targetEpoch,
        sessionGeneration: sessionGeneration,
        contextGeneration: contextGeneration,
        phase: AppSyncPhase.syncing,
        realtimeConnected: false,
        lastSyncedAtUtc: _snapshot.lastSyncedAtUtc,
        statusMessage: 'Đang đồng bộ phiên, quyền và dữ liệu mới nhất...',
      ),
    );

    final future = _runSyncCycle(
      targetEpoch: targetEpoch,
      accountId: accountId,
      workspaceId: workspaceId,
      sessionGeneration: sessionGeneration,
      contextGeneration: contextGeneration,
      verifySessionAndMembership: verifySessionAndMembership,
      panelTasks: panelTasks,
      connectRealtime: connectRealtime,
    );
    _inFlightSync = future;
    return future;
  }

  /// Thực thi chi tiết chu kỳ sync dưới deadline đơn điệu 30 giây và epoch fence.
  Future<SyncEpochSnapshot> _runSyncCycle({
    required int targetEpoch,
    required String accountId,
    required String? workspaceId,
    required int sessionGeneration,
    required int contextGeneration,
    required Future<bool> Function(bool Function() isCurrent)
    verifySessionAndMembership,
    required Map<String, ScopedPanelSyncTask> panelTasks,
    required Future<bool> Function(bool Function() isCurrent)? connectRealtime,
  }) async {
    bool isCurrent() =>
        !_disposed &&
        _syncEpoch == targetEpoch &&
        _accountId == accountId &&
        _sessionGeneration == sessionGeneration &&
        _contextGeneration == contextGeneration;

    final cycleStartedAt = _elapsed();

    try {
      // 1) Xác thực phiên & membership với retry có giới hạn cho lỗi mạng/503 tạm thời.
      late bool membershipValid;
      try {
        membershipValid = await _runWithRetryBudget(
          () => verifySessionAndMembership(isCurrent),
          isCurrent: isCurrent,
          cycleStartedAt: cycleStartedAt,
        );
      } on Batch3ApiException catch (e) {
        if (!isCurrent()) return _snapshot;
        if (e.isSessionInvalid) {
          _readCache.purgeAccount(accountId);
          return _publishAndClearFlight(
            targetEpoch,
            SyncEpochSnapshot(
              syncEpoch: targetEpoch,
              sessionGeneration: sessionGeneration,
              contextGeneration: contextGeneration,
              phase: AppSyncPhase.authRequired,
              realtimeConnected: false,
              statusMessage: e.message,
            ),
          );
        }
        if (e.status == 403 || e.status == 404) {
          if (workspaceId != null) {
            _readCache.purgeWorkspace(accountId, workspaceId);
          }
          return _publishAndClearFlight(
            targetEpoch,
            SyncEpochSnapshot(
              syncEpoch: targetEpoch,
              sessionGeneration: sessionGeneration,
              contextGeneration: contextGeneration,
              phase: AppSyncPhase.noWorkspace,
              realtimeConnected: false,
              statusMessage: e.message,
            ),
          );
        }
        // Mất mạng/503 sau budget: giữ chế độ OFFLINE, không xóa credential.
        return _publishAndClearFlight(
          targetEpoch,
          SyncEpochSnapshot(
            syncEpoch: targetEpoch,
            sessionGeneration: sessionGeneration,
            contextGeneration: contextGeneration,
            phase: AppSyncPhase.offline,
            realtimeConnected: false,
            lastSyncedAtUtc: _snapshot.lastSyncedAtUtc,
            statusMessage: 'Không thể đồng bộ máy chủ. Hiển thị dữ liệu cũ (chế độ đọc) nếu còn hiệu lực.',
          ),
        );
      }

      if (!isCurrent()) return _snapshot;
      if (!membershipValid) {
        if (workspaceId != null) {
          _readCache.purgeWorkspace(accountId, workspaceId);
        }
        return _publishAndClearFlight(
          targetEpoch,
          SyncEpochSnapshot(
            syncEpoch: targetEpoch,
            sessionGeneration: sessionGeneration,
            contextGeneration: contextGeneration,
            phase: AppSyncPhase.noWorkspace,
            realtimeConnected: false,
            statusMessage:
                'Workspace hiện tại không còn quyền truy cập ACTIVE.',
          ),
        );
      }

      // Auth & Membership hợp lệ: mở quyền đọc cache cho đúng workspace trong foreground này.
      _readCache.revealAfterReauth(accountId, workspaceId: workspaceId);

      if (workspaceId == null) {
        return _publishAndClearFlight(
          targetEpoch,
          SyncEpochSnapshot(
            syncEpoch: targetEpoch,
            sessionGeneration: sessionGeneration,
            contextGeneration: contextGeneration,
            phase: AppSyncPhase.noWorkspace,
            realtimeConnected: false,
            lastSyncedAtUtc: _nowUtc().toUtc().toIso8601String(),
          ),
        );
      }

      // 2) Đồng bộ từng panel độc lập (mỗi panel có lỗi riêng không làm hỏng panel khác).
      final panelErrors = <String, String>{};
      await Future.wait([
        for (final entry in panelTasks.entries)
          _runWithRetryBudget(
            () => entry.value(isCurrent),
            isCurrent: isCurrent,
            cycleStartedAt: cycleStartedAt,
          ).catchError((Object error) {
            if (!isCurrent()) return;
            panelErrors[entry.key] = error is Batch3ApiException
                ? error.message
                : 'Không thể đồng bộ dữ liệu ${entry.key}.';
          }),
      ]);
      if (!isCurrent()) return _snapshot;

      // 3) Xin ticket WS mới & chờ subscribe ACK (nếu WS lỗi vẫn cho xem REST nhưng realtimeConnected=false).
      var realtimeConnected = false;
      if (connectRealtime != null) {
        try {
          realtimeConnected = await connectRealtime(isCurrent);
        } catch (_) {
          realtimeConnected = false;
        }
      }
      if (!isCurrent()) return _snapshot;

      final syncedAt = _nowUtc().toUtc().toIso8601String();
      final finalPhase = panelErrors.isEmpty
          ? AppSyncPhase.ready
          : AppSyncPhase.partialSync;
      final statusMsg = panelErrors.isNotEmpty
          ? 'Đồng bộ một phần: một số mục chưa tải được.'
          : (connectRealtime != null && !realtimeConnected
                ? 'Đã tải dữ liệu mới nhất, nhưng kênh realtime đang mất kết nối (chỉ đọc).'
                : 'Đã đồng bộ dữ liệu mới nhất.');

      return _publishAndClearFlight(
        targetEpoch,
        SyncEpochSnapshot(
          syncEpoch: targetEpoch,
          sessionGeneration: sessionGeneration,
          contextGeneration: contextGeneration,
          phase: finalPhase,
          realtimeConnected: realtimeConnected,
          lastSyncedAtUtc: syncedAt,
          panelErrors: Map<String, String>.unmodifiable(panelErrors),
          statusMessage: statusMsg,
        ),
      );
    } catch (_) {
      if (!isCurrent()) return _snapshot;
      return _publishAndClearFlight(
        targetEpoch,
        SyncEpochSnapshot(
          syncEpoch: targetEpoch,
          sessionGeneration: sessionGeneration,
          contextGeneration: contextGeneration,
          phase: AppSyncPhase.offline,
          realtimeConnected: false,
          lastSyncedAtUtc: _snapshot.lastSyncedAtUtc,
          statusMessage: 'Đồng bộ thất bại ngoài dự kiến; đã khóa thao tác.',
        ),
      );
    }
  }

  /// Thử lại tối đa 3 lần (`0s`, `1s`, `3s`) trong trần tổng 30 giây cho các lỗi mạng/5xx/429.
  /// Tuyệt đối không retry 401/403/404/422/CURSOR_INVALID (`FEAT-TN-042` §8.4).
  Future<T> _runWithRetryBudget<T>(
    Future<T> Function() action, {
    required bool Function() isCurrent,
    required Duration cycleStartedAt,
  }) async {
    Object? lastError;
    for (var attempt = 0; attempt < retryDelays.length; attempt++) {
      if (!isCurrent()) {
        throw const Batch3ApiException(
          code: 'CONTEXT_CHANGED',
          message: 'Đã chuyển ngữ cảnh trong lúc đồng bộ.',
        );
      }
      final baseDelay = retryDelays[attempt];
      if (baseDelay > Duration.zero) {
        final remaining = maxCycleBudget - (_elapsed() - cycleStartedAt);
        if (remaining <= Duration.zero) break;
        final delay = baseDelay > remaining ? remaining : baseDelay;
        await _waitDelay(delay);
        if (!isCurrent()) {
          throw const Batch3ApiException(
            code: 'CONTEXT_CHANGED',
            message: 'Đã chuyển ngữ cảnh trong lúc chờ retry.',
          );
        }
      }
      try {
        return await action();
      } on Batch3ApiException catch (e) {
        lastError = e;
        if (!e.isTransientNetworkOrUnavailable && e.status != 429) {
          rethrow;
        }
        // Nếu 429 có Retry-After vượt quá ngân sách 30s còn lại, dừng sớm thay vì kẹt spinner (`RC-RESUME-012`).
        if (e.status == 429 && e.retryAfterSeconds != null) {
          final remaining = maxCycleBudget - (_elapsed() - cycleStartedAt);
          if (Duration(seconds: e.retryAfterSeconds!) >= remaining) {
            rethrow;
          }
          await _waitDelay(Duration(seconds: e.retryAfterSeconds!));
        }
      } catch (_) {
        // Không tự retry lỗi lập trình hoặc lỗi protocol không thuộc danh mục tạm thời.
        rethrow;
      }
    }
    if (lastError != null) {
      throw lastError;
    }
    throw const Batch3ApiException(
      code: 'NETWORK_UNAVAILABLE',
      message: 'Hết ngân sách thử lại đồng bộ.',
    );
  }

  SyncEpochSnapshot _publishAndClearFlight(
    int targetEpoch,
    SyncEpochSnapshot next,
  ) {
    if (_inFlightEpoch == targetEpoch) {
      _inFlightSync = null;
      _inFlightEpoch = null;
    }
    _publish(next);
    return next;
  }

  void _publish(SyncEpochSnapshot next) {
    if (_disposed) return;
    _snapshot = next;
    notifyListeners();
  }

  /// Hủy coordinator an toàn khi đóng app hoặc gỡ widget host.
  @override
  void dispose() {
    _disposed = true;
    _inFlightSync = null;
    _cancelPendingDelays();
    super.dispose();
  }
}
