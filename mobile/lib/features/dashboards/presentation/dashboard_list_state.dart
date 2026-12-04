import '../data/dashboard_list_item.dart';

/// Các trạng thái hiển thị của màn danh sách dashboard cá nhân theo FEAT-TN-020/021.
enum DashboardListPhase {
  loading,
  ready,
  loadingMore,
  offline,
  authRequired,
  permissionDenied,
  staleCursor,
  error,
}

/// Snapshot trình bày bất biến cho danh sách dashboard, không chứa bearer token hay cursor thô.
final class DashboardListState {
  /// Chụp danh sách mục và ngữ cảnh workspace hiện hành cho một frame hiển thị.
  /// Input
  /// Param: generation — thế hệ context để loại bỏ callback từ workspace/session cũ.
  /// Param: workspaceId — UUID workspace đang chọn.
  /// Param: workspaceName — tên workspace hiển thị trên tiêu đề.
  /// Param: phase — trạng thái tải/lỗi/offline hiện tại.
  /// Param: items — danh sách dashboard đã kiểm kiểu.
  /// Param: hasMore — còn trang kế tiếp do repository nắm giữ cursor.
  /// Param: lastSyncedAt — mốc đồng bộ UTC gần nhất khi hiển thị chế độ offline.
  /// Param: statusMessage — thông điệp trạng thái tùy chọn đã khử thông tin nhạy cảm.
  DashboardListState({
    required this.generation,
    required this.workspaceId,
    required this.workspaceName,
    required this.phase,
    List<DashboardListItem> items = const [],
    this.hasMore = false,
    this.lastSyncedAt,
    this.statusMessage,
  }) : items = List.unmodifiable(items);

  final int generation;
  final String workspaceId;
  final String workspaceName;
  final DashboardListPhase phase;
  final List<DashboardListItem> items;
  final bool hasMore;
  final String? lastSyncedAt;
  final String? statusMessage;

  /// Output: chỉ coi là trống thật sau khi snapshot hoàn tất không còn trang sau.
  bool get isConfirmedEmpty =>
      phase == DashboardListPhase.ready && items.isEmpty && !hasMore;

  /// Output: các trạng thái cho phép người dùng chủ động bấm tải lại.
  bool get canRefresh => switch (phase) {
    DashboardListPhase.ready ||
    DashboardListPhase.offline ||
    DashboardListPhase.permissionDenied ||
    DashboardListPhase.staleCursor ||
    DashboardListPhase.error => true,
    _ => false,
  };
}
