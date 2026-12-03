/// Mục tóm tắt một dashboard thuộc chính owner trong `GET /api/v1/dashboards` (schema v0.1.2).
final class DashboardListItem {
  /// Tạo bản ghi bất biến khớp `DashboardListItem` của contract `dashboard.v1.json`.
  /// Input
  /// Param: id — UUID dashboard.
  /// Param: workspaceId — UUID workspace sở hữu.
  /// Param: ownerId — UUID owner cá nhân; quyền vẫn phải kiểm lại ở server mỗi request.
  /// Param: name — tên plain text 1..100 ký tự.
  /// Param: schemaVersion — phiên bản cấu hình (v1).
  /// Param: revision — số revision hiện tại.
  /// Param: createdAt — thời điểm tạo UTC.
  /// Param: updatedAt — thời điểm cập nhật gần nhất UTC.
  const DashboardListItem({
    required this.id,
    required this.workspaceId,
    required this.ownerId,
    required this.name,
    required this.schemaVersion,
    required this.revision,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String workspaceId;
  final String ownerId;
  final String name;
  final int schemaVersion;
  final int revision;
  final String createdAt;
  final String updatedAt;
}

/// Trang phân trang danh sách dashboard dùng chung cấu trúc `{items, nextCursor}` của API.
final class DashboardListPage {
  /// Giữ danh sách bất biến và cursor opaque để tải trang tiếp theo.
  /// Input
  /// Param: items — danh sách dashboard đã kiểm kiểu.
  /// Param: nextCursor — cursor trang kế tiếp, null nếu hết danh sách.
  DashboardListPage({required List<DashboardListItem> items, this.nextCursor})
    : items = List.unmodifiable(items);

  final List<DashboardListItem> items;
  final String? nextCursor;
}
