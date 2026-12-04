typedef WorkspaceCacheKey = ({
  String account,
  String workspace,
  Object resource,
});

final class WorkspaceReadCache {
  /// Giữ dữ liệu chỉ đọc trong RAM với đồng hồ đơn điệu, có thể kiểm thử TTL.
  WorkspaceReadCache({Duration Function()? elapsed})
    : _elapsed = elapsed ?? _stopwatchClock();

  final Duration Function() _elapsed;
  final _entries =
      <
        WorkspaceCacheKey,
        ({Object value, Duration stored, DateTime syncedAt})
      >{};

  /// Lưu snapshot được server trả về; đọc cache không làm mới thời hạn.
  void put(WorkspaceCacheKey key, Object value) {
    final now = _elapsed();
    _entries.removeWhere(
      (_, entry) => now - entry.stored >= const Duration(minutes: 15),
    );
    _entries[key] = (
      value: value,
      stored: now,
      syncedAt: DateTime.now().toUtc(),
    );
  }

  /// Chỉ trả dữ liệu đúng partition và còn thời hạn 15 phút.
  ({T value, String syncedAt})? get<T>(WorkspaceCacheKey key) {
    final entry = _entries[key];
    if (entry == null) return null;
    if (_elapsed() - entry.stored >= const Duration(minutes: 15)) {
      _entries.remove(key);
      return null;
    }
    return (
      value: entry.value as T,
      syncedAt: entry.syncedAt.toIso8601String(),
    );
  }

  /// Dọn toàn bộ scope hoặc chỉ tài nguyên đang bị từ chối.
  void removeScope(String account, String workspace) => _entries.removeWhere(
    (key, _) => key.account == account && key.workspace == workspace,
  );

  /// Xóa snapshot riêng khi server không còn cho đọc.
  void remove(WorkspaceCacheKey key) => _entries.remove(key);

  /// Xóa mọi partition cũ khi kết thúc authority của tài khoản.
  void clear() => _entries.clear();
}

/// Tạo clock không thay đổi khi giờ hệ thống được cập nhật.
Duration Function() _stopwatchClock() {
  final watch = Stopwatch()..start();

  /// Lấy elapsed cho TTL không trượt của cache.
  return () => watch.elapsed;
}
