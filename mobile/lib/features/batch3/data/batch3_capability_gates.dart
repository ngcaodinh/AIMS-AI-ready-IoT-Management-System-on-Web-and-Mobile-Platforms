/// Trạng thái sẵn sàng của một năng lực Batch 3 theo cổng hợp đồng và backend hiện hành.
enum Batch3CapabilityStatus { ready, blockedDependency }

/// Định danh các năng lực Batch 3 có phụ thuộc endpoint backend trên nhánh hiện tại.
enum Batch3CapabilityId {
  getProfile,
  patchProfilePreferences,
  workspacePushPreference,
  adminPushDiagnostics,
  pushInstallations,
  pushTest,
  notificationsInbox,
  workspaceEvents,
  workspaceEventMutations,
  workspaceSettingsPatch,
  ruleDryRun,
  rulePublish,
  ruleLifecycle,
  ruleExecutions,
  adminAuditLogs,
}

/// Mô tả một năng lực bị chặn do backend hoặc hợp đồng chưa mở route trên base sạch.
final class Batch3BlockedCapability {
  /// Khởi tạo thông tin gate trung thực để UI và repository không giả lập thành công.
  /// Input
  /// Param: capability — mã năng lực nghiệp vụ cần kiểm tra cổng.
  /// Param: status — trạng thái cổng hiện hành (mặc định `blockedDependency`).
  /// Param: endpoint — phương thức và đường dẫn REST theo hợp đồng đã chốt.
  /// Param: dependencyRef — tham chiếu tính năng/session phụ trách dependency.
  /// Param: reason — giải thích tiếng Việt hiển thị cho người dùng khi chưa khả dụng.
  const Batch3BlockedCapability({
    required this.capability,
    required this.status,
    required this.endpoint,
    required this.dependencyRef,
    required this.reason,
  });

  final Batch3CapabilityId capability;
  final Batch3CapabilityStatus status;
  final String endpoint;
  final String dependencyRef;
  final String reason;

  /// Output: true khi năng lực đã mở trên server và được phép gọi trực tiếp.
  bool get isReady => status == Batch3CapabilityStatus.ready;
}

/// Bảng cổng năng lực Batch 3 trên base sạch `1c389aa1`; chỉ mở khi endpoint thật sẵn sàng.
final class Batch3CapabilityRegistry {
  /// Tạo registry từ trạng thái từng route, mặc định giữ đúng trạng thái `origin/dev`.
  /// Input
  /// Param: readyCapabilities — tập các năng lực đã được mở trên server đích (ngoài `getProfile`).
  const Batch3CapabilityRegistry({
    this.readyCapabilities = const {
      Batch3CapabilityId.getProfile,
      Batch3CapabilityId.adminAuditLogs,
    },
  });

  /// Bảng cổng mặc định khớp chính xác các route Batch 3 đã mount trên `auth_router(state)` của `origin/dev`:
  /// - Sẵn sàng: `getProfile`, `patchProfilePreferences`, `workspacePushPreference`, `notificationsInbox`, `workspaceEvents` (reads), `adminPushDiagnostics`, `pushInstallations`, `pushTest` (nếu thiếu vault/fixture phía deployment sẽ trả `503 PUSH_UNAVAILABLE` trung thực).
  /// - Vẫn chặn (`blockedDependency`): `workspaceEventMutations` (038 ACK/Resolve), `workspaceSettingsPatch` (065), `ruleDryRun` (029), `ruleLifecycle` (030), `ruleExecutions` (035).
  static const Batch3CapabilityRegistry batch3ProviderDefaults =
      Batch3CapabilityRegistry(
        readyCapabilities: {
          Batch3CapabilityId.getProfile,
          Batch3CapabilityId.patchProfilePreferences,
          Batch3CapabilityId.workspacePushPreference,
          Batch3CapabilityId.adminPushDiagnostics,
          Batch3CapabilityId.pushInstallations,
          Batch3CapabilityId.pushTest,
          Batch3CapabilityId.notificationsInbox,
          Batch3CapabilityId.workspaceEvents,
          Batch3CapabilityId.adminAuditLogs,
        },
      );

  /// Profile tích hợp lab Batch 2B; deployment thường giữ nguyên các cổng trước.
  static const batch2bLab = Batch3CapabilityRegistry(
    readyCapabilities: {
      Batch3CapabilityId.getProfile,
      Batch3CapabilityId.patchProfilePreferences,
      Batch3CapabilityId.workspacePushPreference,
      Batch3CapabilityId.adminPushDiagnostics,
      Batch3CapabilityId.pushInstallations,
      Batch3CapabilityId.pushTest,
      Batch3CapabilityId.notificationsInbox,
      Batch3CapabilityId.workspaceEvents,
      Batch3CapabilityId.workspaceEventMutations,
      Batch3CapabilityId.ruleDryRun,
      Batch3CapabilityId.rulePublish,
      Batch3CapabilityId.ruleLifecycle,
      Batch3CapabilityId.ruleExecutions,
      Batch3CapabilityId.adminAuditLogs,
    },
  );

  final Set<Batch3CapabilityId> readyCapabilities;

  /// Tạo bản sao registry cập nhật trạng thái sẵn sàng cho một năng lực sau khi đối soát runtime.
  /// Input
  /// Param: capability — mã năng lực cần bật/tắt theo phản hồi thực tế của server.
  /// Param: ready — true khi endpoint xác nhận khả dụng ở runtime; false để đóng gate.
  /// Output: `Batch3CapabilityRegistry` bất biến mới.
  Batch3CapabilityRegistry withCapability(
    Batch3CapabilityId capability, {
    required bool ready,
  }) {
    final next = Set<Batch3CapabilityId>.of(readyCapabilities);
    if (ready) {
      next.add(capability);
    } else {
      next.remove(capability);
    }
    return Batch3CapabilityRegistry(readyCapabilities: Set.unmodifiable(next));
  }

  // Danh sách mô tả BLOCKED_DEPENDENCY mặc định khớp với Web 497 và Backend 483/503.
  static const Map<Batch3CapabilityId, Batch3BlockedCapability> _descriptors = {
    Batch3CapabilityId.getProfile: Batch3BlockedCapability(
      capability: Batch3CapabilityId.getProfile,
      status: Batch3CapabilityStatus.ready,
      endpoint: 'GET /api/v1/me',
      dependencyRef: 'FEAT-TN-001/041 auth profile endpoint',
      reason: 'Endpoint GET /api/v1/me đã sẵn sàng trên base hiện tại.',
    ),
    Batch3CapabilityId.patchProfilePreferences: Batch3BlockedCapability(
      capability: Batch3CapabilityId.patchProfilePreferences,
      status: Batch3CapabilityStatus.blockedDependency,
      endpoint: 'PATCH /api/v1/me/preferences',
      dependencyRef: 'FEAT-TN-041 backend profile preferences endpoint (503)',
      reason: 'Máy chủ chưa mở PATCH /api/v1/me/preferences; chưa thể lưu múi giờ mới lên server (chỉ xem trước nhãn cục bộ từ GET /me).',
    ),
    Batch3CapabilityId.workspacePushPreference: Batch3BlockedCapability(
      capability: Batch3CapabilityId.workspacePushPreference,
      status: Batch3CapabilityStatus.blockedDependency,
      endpoint: 'GET/PATCH /api/v1/me/workspace-notification-preferences',
      dependencyRef:
          'FEAT-TN-048 backend workspace push preference endpoint (503)',
      reason: 'Máy chủ chưa mở /api/v1/me/workspace-notification-preferences; không tự suy hoặc lưu giả lập cài đặt push của workspace.',
    ),
    Batch3CapabilityId.adminPushDiagnostics: Batch3BlockedCapability(
      capability: Batch3CapabilityId.adminPushDiagnostics,
      status: Batch3CapabilityStatus.blockedDependency,
      endpoint: 'GET /api/v1/push-deliveries',
      dependencyRef:
          'FEAT-TN-048/046 backend Admin push diagnostic endpoint (503)',
      reason: 'Máy chủ chưa mở GET /api/v1/push-deliveries; chưa thể tải danh sách chẩn đoán gửi push của workspace.',
    ),
    Batch3CapabilityId.pushInstallations: Batch3BlockedCapability(
      capability: Batch3CapabilityId.pushInstallations,
      status: Batch3CapabilityStatus.blockedDependency,
      endpoint: 'POST/PATCH/DELETE /api/v1/me/push-installations',
      dependencyRef:
          'FEAT-TN-045 backend push installation binding endpoint (503)',
      reason: 'Máy chủ chưa mở /api/v1/me/push-installations; chỉ đồng bộ quyền OS cục bộ và giữ trạng thái chờ đăng ký.',
    ),
    Batch3CapabilityId.pushTest: Batch3BlockedCapability(
      capability: Batch3CapabilityId.pushTest,
      status: Batch3CapabilityStatus.blockedDependency,
      endpoint: 'POST /api/v1/me/push-test',
      dependencyRef:
          'FEAT-TN-048/ADR-002 DEC-04 backend push-test endpoint (503)',
      reason: 'Máy chủ chưa mở POST /api/v1/me/push-test; chưa thể phát thông báo kiểm thử đầu-cuối.',
    ),
    Batch3CapabilityId.notificationsInbox: Batch3BlockedCapability(
      capability: Batch3CapabilityId.notificationsInbox,
      status: Batch3CapabilityStatus.blockedDependency,
      endpoint: 'GET/POST /api/v1/notifications',
      dependencyRef:
          'FEAT-TN-037/038/047 backend personal notifications endpoint (503)',
      reason: 'Máy chủ chưa mở /api/v1/notifications; chưa thể đọc hộp thư thật hoặc xác nhận readAt.',
    ),
    Batch3CapabilityId.workspaceEvents: Batch3BlockedCapability(
      capability: Batch3CapabilityId.workspaceEvents,
      status: Batch3CapabilityStatus.blockedDependency,
      endpoint: 'GET /api/v1/events',
      dependencyRef:
          'FEAT-TN-037/038/047 backend workspace events read projection',
      reason:
          'Máy chủ chưa mở GET /api/v1/events; chưa thể tải danh sách sự kiện.',
    ),
    Batch3CapabilityId.workspaceEventMutations: Batch3BlockedCapability(
      capability: Batch3CapabilityId.workspaceEventMutations,
      status: Batch3CapabilityStatus.blockedDependency,
      endpoint: 'POST /api/v1/events/{id}/ack|resolve',
      dependencyRef:
          'FEAT-TN-038 backend workspace events ACK/resolve mutations',
      reason: 'Máy chủ chưa mở POST /api/v1/events/{id}/ack|resolve; hiện chỉ xem sự kiện ở chế độ đọc.',
    ),
    Batch3CapabilityId.workspaceSettingsPatch: Batch3BlockedCapability(
      capability: Batch3CapabilityId.workspaceSettingsPatch,
      status: Batch3CapabilityStatus.blockedDependency,
      endpoint: 'PATCH /api/v1/workspaces/{id}',
      dependencyRef: 'FEAT-TN-065 backend workspace metadata CAS endpoint',
      reason: 'Máy chủ chưa mở PATCH /api/v1/workspaces/{id}; hiện chỉ xem chi tiết workspace từ GET /workspaces/{id}.',
    ),
    Batch3CapabilityId.ruleDryRun: Batch3BlockedCapability(
      capability: Batch3CapabilityId.ruleDryRun,
      status: Batch3CapabilityStatus.blockedDependency,
      endpoint: 'POST /api/v1/rules/{id}/dry-run',
      dependencyRef: 'FEAT-TN-029 rule-dry-run.v1.md candidate',
      reason: 'Route dry-run của Rule đang ở trạng thái candidate và chưa được mount trên backend; không giả lập kết quả SIMULATION.',
    ),
    Batch3CapabilityId.rulePublish: Batch3BlockedCapability(
      capability: Batch3CapabilityId.rulePublish,
      status: Batch3CapabilityStatus.blockedDependency,
      endpoint: 'POST /api/v1/rules/{id}/publish',
      dependencyRef:
          'FEAT-TN-030 rule-publication-candidate.md (activate=false)',
      reason: 'Endpoint publish bất hoạt (POST /rules/{id}/publish với If-Match và {activate:false}) chưa được xác nhận sẵn sàng trên runtime hiện tại.',
    ),
    Batch3CapabilityId.ruleLifecycle: Batch3BlockedCapability(
      capability: Batch3CapabilityId.ruleLifecycle,
      status: Batch3CapabilityStatus.blockedDependency,
      endpoint: 'POST /api/v1/rules/{id}/publish(activate)|enable|disable|archive|run',
      dependencyRef: 'FEAT-TN-030 runtime 028/031-038 & broker proof',
      reason: 'Kích hoạt, bật/tắt/lưu trữ và RunNow phụ thuộc runtime 028/031–038 chưa mở; không giả lập lệnh hoặc trạng thái kích hoạt.',
    ),
    Batch3CapabilityId.ruleExecutions: Batch3BlockedCapability(
      capability: Batch3CapabilityId.ruleExecutions,
      status: Batch3CapabilityStatus.blockedDependency,
      endpoint:
          'GET /api/v1/rules/{id}/executions & GET /api/v1/executions/{id}',
      dependencyRef:
          'FEAT-TN-035/044 rule execution history endpoints (028/031-038)',
      reason: 'Các route lịch sử thực thi Rule (FEAT-TN-035) phụ thuộc runtime 028/031–038 và chưa được mount; giữ consumer gate.',
    ),
    Batch3CapabilityId.adminAuditLogs: Batch3BlockedCapability(
      capability: Batch3CapabilityId.adminAuditLogs,
      status: Batch3CapabilityStatus.ready,
      endpoint: 'GET /api/v1/audit-logs',
      dependencyRef: 'FEAT-TN-040 Admin audit projection (workspace_reads)',
      reason: 'Endpoint GET /api/v1/audit-logs chỉ đọc cho Admin workspace đã sẵn sàng trên server.',
    ),
  };

  /// Kiểm tra một năng lực cụ thể có đang sẵn sàng để gọi HTTP thật hay không.
  /// Input
  /// Param: capability — mã năng lực cần kiểm tra.
  /// Output: true nếu năng lực nằm trong danh sách sẵn sàng của môi trường hiện tại.
  bool isReady(Batch3CapabilityId capability) =>
      readyCapabilities.contains(capability);

  /// Lấy mô tả trạng thái cổng của một năng lực (dùng để hiển thị lý do bị chặn lên UI).
  /// Input
  /// Param: capability — mã năng lực cần tra cứu.
  /// Output: `Batch3BlockedCapability` mang trạng thái ready hoặc blockedDependency.
  Batch3BlockedCapability describe(Batch3CapabilityId capability) {
    final base = _descriptors[capability]!;
    if (readyCapabilities.contains(capability)) {
      return Batch3BlockedCapability(
        capability: base.capability,
        status: Batch3CapabilityStatus.ready,
        endpoint: base.endpoint,
        dependencyRef: base.dependencyRef,
        reason: 'Sẵn sàng trên máy chủ.',
      );
    }
    return base;
  }

  /// Trả về toàn bộ các năng lực đang bị chặn để hiển thị trên màn hình chẩn đoán/tổng quan.
  /// Output: danh sách bất biến các năng lực có trạng thái `blockedDependency`.
  List<Batch3BlockedCapability> get blockedCapabilities => [
    for (final capability in Batch3CapabilityId.values)
      if (!isReady(capability)) describe(capability),
  ];
}
