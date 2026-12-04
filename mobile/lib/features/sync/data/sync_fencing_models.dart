/// Trạng thái đồng bộ tổng thể của luồng `FEAT-TN-042` / `043` trên Android.
enum AppSyncPhase {
  syncing,
  ready,
  partialSync,
  offline,
  authRequired,
  noWorkspace,
}

/// Khóa phân vùng bộ nhớ đệm theo đúng `(accountId, workspaceId, resourceKey)`.
typedef ScopedCacheKey = ({
  String accountId,
  String workspaceId,
  String resourceKey,
});

/// Bản ghi cache đọc-chỉ với TTL đơn điệu 15 phút và mốc `lastSyncedAt` riêng biệt.
final class StaleCacheSnapshot<T> {
  /// Giữ payload allowlisted đã kiểm, thời điểm đọc thành công từ server và trạng thái hết hạn.
  /// Input
  /// Param: value — dữ liệu projection đã lọc trường nhạy cảm.
  /// Param: lastSyncedAtUtc — thời điểm HTTP GET thành công theo UTC (không phải `observedAt`).
  /// Param: expired — true nếu đã vượt 15 phút đơn điệu (chỉ dùng hiển thị nhãn stale/unavailable).
  const StaleCacheSnapshot({
    required this.value,
    required this.lastSyncedAtUtc,
    required this.expired,
  });

  final T value;
  final String lastSyncedAtUtc;
  final bool expired;
}

/// Cache đọc-chỉ trong RAM cho Batch 3 (`FEAT-TN-042` / `043`), TTL 15 phút đơn điệu, che khi background.
final class ScopedReadOnlyCache {
  /// Khởi tạo cache với đồng hồ đơn điệu và đồng hồ UTC hiển thị có thể tiêm khi kiểm thử.
  /// Input
  /// Param: elapsed — clock đơn điệu (mặc định `Stopwatch`) không bị lùi bởi chỉnh giờ máy.
  /// Param: nowUtc — hàm trả mốc UTC lúc lưu snapshot.
  ScopedReadOnlyCache({
    Duration Function()? elapsed,
    DateTime Function()? nowUtc,
  }) : _elapsed = elapsed ?? _createMonotonicClock(),
       _nowUtc = nowUtc ?? (() => DateTime.now().toUtc());

  static const Duration ttl = Duration(minutes: 15);
  static const int maxEntries = 64;

  final Duration Function() _elapsed;
  final DateTime Function() _nowUtc;

  final Map<
    ScopedCacheKey,
    ({Object value, Duration storedAt, String lastSyncedAtUtc})
  >
  _entries = {};

  // Tập các cặp (accountId, workspaceId) đã được server xác thực trong phiên foreground hiện hành.
  final Set<(String, String)> _foregroundVerifiedWorkspaces = {};
  bool _concealedUntilReauth = false;

  static Duration Function() _createMonotonicClock() {
    final watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  /// Output: true nếu App vừa qua background/cold-start và đang che toàn bộ cache cho tới khi re-auth xong.
  bool get isConcealedUntilReauth => _concealedUntilReauth;

  /// Đánh dấu một workspace đã được kiểm Membership ACTIVE trong phiên foreground hiện tại.
  /// Input
  /// Param: accountId — UUID tài khoản đã xác thực.
  /// Param: workspaceId — UUID workspace vừa recheck thành công.
  void markWorkspaceVerifiedInForeground(String accountId, String workspaceId) {
    _concealedUntilReauth = false;
    _foregroundVerifiedWorkspaces.add((accountId, workspaceId));
  }

  /// Kiểm tra trong cùng phiên foreground hiện tại, có được phép đọc cache offline của workspace này không.
  /// Input
  /// Param: accountId — UUID tài khoản hiện tại.
  /// Param: workspaceId — UUID workspace cần chuyển sang khi mất mạng (`RC-OFFLINE-005`).
  /// Output: true chỉ khi không bị che bởi background và workspace từng được xác thực trong foreground này.
  bool canReadOfflineInSameForeground(String accountId, String workspaceId) =>
      !_concealedUntilReauth &&
      _foregroundVerifiedWorkspaces.contains((accountId, workspaceId));

  /// Che dữ liệu nhạy cảm khi App vào background (`AT-WF-042-02`) cho tới khi online re-auth thành công.
  void concealForBackground() {
    _concealedUntilReauth = true;
    _foregroundVerifiedWorkspaces.clear();
  }

  /// Mở lại quyền đọc cache sau khi re-auth `GET /me` và Membership ACTIVE thành công.
  /// Input
  /// Param: accountId — UUID tài khoản hiện hành.
  /// Param: workspaceId — UUID workspace vừa xác thực (có thể null nếu đang ở picker).
  void revealAfterReauth(String accountId, {String? workspaceId}) {
    _concealedUntilReauth = false;
    if (workspaceId != null) {
      _foregroundVerifiedWorkspaces.add((accountId, workspaceId));
    }
  }

  /// Lưu projection allowlisted sau một lần `GET` thành công; dọn mục hết hạn trước khi ghi.
  /// Input
  /// Param: key — bộ ba phân vùng `(accountId, workspaceId, resourceKey)`.
  /// Param: value — projection sạch không chứa token/proof/device secret.
  void put(ScopedCacheKey key, Object value) {
    final now = _elapsed();
    _entries.removeWhere((_, item) => now - item.storedAt >= ttl);
    if (_entries.length >= maxEntries && !_entries.containsKey(key)) {
      _entries.remove(_entries.keys.first);
    }
    _entries[key] = (
      value: value,
      storedAt: now,
      lastSyncedAtUtc: _nowUtc().toUtc().toIso8601String(),
    );
  }

  /// Đọc snapshot còn hạn 15 phút nếu không bị che và đúng phân vùng `(accountId, workspaceId)`.
  /// Việc đọc lại tuyệt đối KHÔNG gia hạn TTL (`RC-OFFLINE-004`).
  /// Input
  /// Param: key — khóa phân vùng cần đọc.
  /// Param: requireForegroundVerified — true khi đang ở chế độ offline switch (`RC-OFFLINE-005`).
  /// Output: `StaleCacheSnapshot<T>` hoặc null nếu không có/đã hết hạn/bị che.
  StaleCacheSnapshot<T>? get<T>(
    ScopedCacheKey key, {
    bool requireForegroundVerified = false,
  }) {
    if (_concealedUntilReauth) return null;
    if (requireForegroundVerified &&
        !_foregroundVerifiedWorkspaces.contains((
          key.accountId,
          key.workspaceId,
        ))) {
      return null;
    }
    final entry = _entries[key];
    if (entry == null) return null;
    if (_elapsed() - entry.storedAt >= ttl) {
      // Hết hạn 15 phút đơn điệu: xóa khỏi cache, không tự gia hạn dù user render nhiều lần.
      _entries.remove(key);
      return null;
    }
    return StaleCacheSnapshot<T>(
      value: entry.value as T,
      lastSyncedAtUtc: entry.lastSyncedAtUtc,
      expired: false,
    );
  }

  /// Xóa toàn bộ cache và quyền xem offline của một workspace khi bị revoke hoặc không còn quyền.
  /// Input
  /// Param: accountId — UUID tài khoản.
  /// Param: workspaceId — UUID workspace bị thu hồi.
  void purgeWorkspace(String accountId, String workspaceId) {
    _entries.removeWhere(
      (key, _) => key.accountId == accountId && key.workspaceId == workspaceId,
    );
    _foregroundVerifiedWorkspaces.remove((accountId, workspaceId));
  }

  /// Xóa sạch dữ liệu của một tài khoản khi logout hoặc chuyển tài khoản (`AT-WF-043-03`).
  /// Input
  /// Param: accountId — UUID tài khoản vừa đăng xuất.
  void purgeAccount(String accountId) {
    _entries.removeWhere((key, _) => key.accountId == accountId);
    _foregroundVerifiedWorkspaces.removeWhere((entry) => entry.$1 == accountId);
  }

  /// Xóa toàn bộ cache trong RAM.
  void clearAll() {
    _entries.clear();
    _foregroundVerifiedWorkspaces.clear();
  }
}

/// Đánh giá điều kiện mở khóa một hành động điều khiển/RunNow cụ thể (`FEAT-TN-042 §8.3`).
final class ActionReadinessGate {
  /// Tính xem nút điều khiển hoặc RunNow có đủ điều kiện mở hay vẫn phải khóa.
  /// Input
  /// Param: syncPhase — trạng thái đồng bộ hiện tại của màn hình.
  /// Param: workspaceOperational — workspace và membership đều ACTIVE.
  /// Param: realtimeAcked — WebSocket đã nhận subscribe ACK hợp lệ cho thế hệ hiện hành.
  /// Param: targetSyncedAfterAck — dữ liệu đích đã được refetch sau khi ACK hoàn tất.
  /// Param: invalidationPending — còn sự kiện invalidation chờ refetch lại hay không.
  /// Param: targetPanelFailed — panel chứa tài nguyên đích đang lỗi riêng hay không.
  /// Param: isTargetOnline — thiết bị đích thực sự ONLINE từ snapshot mới (không từ cache cũ).
  /// Param: isTargetFresh — dữ liệu telemetry/clock còn trong ngưỡng tươi hiện tại.
  /// Output: true chỉ khi mọi điều kiện an toàn đều đạt; lỗi panel không liên quan không chặn nút đã đủ guard.
  static bool canPerformAction({
    required AppSyncPhase syncPhase,
    required bool workspaceOperational,
    required bool realtimeAcked,
    required bool targetSyncedAfterAck,
    required bool invalidationPending,
    required bool targetPanelFailed,
    required bool isTargetOnline,
    required bool isTargetFresh,
  }) {
    if (syncPhase != AppSyncPhase.ready &&
        syncPhase != AppSyncPhase.partialSync) {
      return false;
    }
    return workspaceOperational &&
        realtimeAcked &&
        targetSyncedAfterAck &&
        !invalidationPending &&
        !targetPanelFailed &&
        isTargetOnline &&
        isTargetFresh;
  }
}

/// Snapshot trạng thái đồng bộ của màn hình sau resume hoặc chuyển ngữ cảnh.
final class SyncEpochSnapshot {
  /// Khởi tạo snapshot bất biến theo từng `syncEpoch` và `contextGeneration`.
  /// Input
  /// Param: syncEpoch — số thứ tự chu kỳ đồng bộ tăng đơn điệu.
  /// Param: sessionGeneration — thế hệ phiên đăng nhập hiện hành.
  /// Param: contextGeneration — thế hệ workspace hiện hành.
  /// Param: phase — trạng thái tổng thể (`syncing`, `ready`, `partialSync`, `offline`, ...).
  /// Param: realtimeConnected — true nếu ticket + WS subscribe ACK còn sống.
  /// Param: lastSyncedAtUtc — thời điểm lần sync REST thành công gần nhất (nếu có).
  /// Param: panelErrors — bản đồ tên panel lỗi -> thông báo an toàn cho trạng thái `partialSync`.
  /// Param: statusMessage — mô tả trạng thái hiển thị cho người dùng.
  const SyncEpochSnapshot({
    required this.syncEpoch,
    required this.sessionGeneration,
    required this.contextGeneration,
    required this.phase,
    required this.realtimeConnected,
    this.lastSyncedAtUtc,
    this.panelErrors = const {},
    this.statusMessage,
  });

  final int syncEpoch;
  final int sessionGeneration;
  final int contextGeneration;
  final AppSyncPhase phase;
  final bool realtimeConnected;
  final String? lastSyncedAtUtc;
  final Map<String, String> panelErrors;
  final String? statusMessage;

  /// Output: true khi toàn bộ mọi mutation gửi server (command, RunNow, save config) đều bị chặn.
  bool get mutationsLocked =>
      phase != AppSyncPhase.ready && phase != AppSyncPhase.partialSync;
}
