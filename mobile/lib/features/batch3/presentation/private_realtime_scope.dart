import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../devices/data/device_realtime_client.dart';
import '../../devices/data/realtime_subscription_controller.dart';

/// Kết nối websocket với danh sách ID mà API scoped đã trả về cho màn hình.
final class PrivateRealtimeScope extends StatefulWidget {
  /// Gắn việc đăng ký riêng, tải lại snapshot và xóa dữ liệu khi mất quyền.
  const PrivateRealtimeScope({
    super.key,
    required this.workspaceId,
    required this.contextGeneration,
    required this.client,
    required this.createTicket,
    required this.changes,
    required this.resources,
    required this.refresh,
    required this.clearAccess,
    required this.child,
    this.enabled = true,
  });

  final String workspaceId;
  final int contextGeneration;
  final AppDeviceRealtimeClient client;
  final Future<RealtimeTicketResponse> Function(String) createTicket;
  final Listenable changes;
  final List<RealtimeResourceRef> Function() resources;
  final Future<void> Function() refresh;
  final VoidCallback clearAccess;
  final Widget child;
  final bool enabled;

  /// Tạo trạng thái quản lý ticket, ACK và vòng đời kết nối theo scope.
  @override
  State<PrivateRealtimeScope> createState() => _PrivateRealtimeScopeState();
}

final class _PrivateRealtimeScopeState extends State<PrivateRealtimeScope>
    with WidgetsBindingObserver {
  RealtimeSubscriptionController? _socket;
  CoalescedPostAckSync? _sync;
  bool _foreground = true;

  /// Theo dõi tài nguyên và chỉ mở socket nếu có ID được đọc hợp lệ.
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _foreground =
        WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    widget.changes.addListener(_updateResources);
    _updateResources();
  }

  /// Gắn lại listener khi composition đổi controller.
  @override
  void didUpdateWidget(PrivateRealtimeScope oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.changes != widget.changes) {
      oldWidget.changes.removeListener(_updateResources);
      widget.changes.addListener(_updateResources);
    }
    if (oldWidget.workspaceId != widget.workspaceId ||
        oldWidget.contextGeneration != widget.contextGeneration) {
      _close();
    }
    _updateResources();
  }

  /// Nhận ID từ snapshot, giới hạn theo số subscription mà server hỗ trợ.
  void _updateResources() {
    if (!_foreground || !widget.enabled) {
      _close();
      return;
    }
    final resources = widget
        .resources()
        .take(realtimeMaxResourcesPerSocket)
        .toList();
    if (resources.isEmpty) {
      _close();
      return;
    }
    final socket = _socket;
    if (socket != null) {
      socket.setResources(resources);
      return;
    }
    final sync = CoalescedPostAckSync(
      runFetch: () => widget.refresh(),
      onPhaseChanged: (_) {},
    );
    final connection = RealtimeSubscriptionController(
      workspaceId: widget.workspaceId,
      contextGeneration: widget.contextGeneration,
      createTicket: widget.createTicket,
      realtimeClient: widget.client,
      initialResources: resources,
      onSubscribed: (_, initial, __) {
        if (initial) sync.requestSync();
      },
      onInvalidation: (event) {
        if (event is AppRealtimeInvalidationEvent &&
            event.message is RealtimePrivateInvalidationMessage) {
          sync.requestSync();
        }
      },
      onDisconnected: ({required failed, closeCode, errorCode}) {
        if (errorCode == 'RESOURCE_NOT_FOUND') _denyAccess();
      },
      onPolicyClose: (_) => _denyAccess(),
    );
    _sync = sync;
    _socket = connection;
    connection.start();
  }

  /// Dừng socket và loại bỏ dữ liệu scoped khi kiểm tra quyền thất bại.
  void _denyAccess() {
    _close();
    widget.clearAccess();
  }

  /// Ticket và ACK của socket trước không được dùng lại khi ra nền.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) {
      _close();
    } else {
      _updateResources();
      if (_socket == null && widget.enabled) unawaited(widget.refresh());
    }
  }

  /// Hủy cả refetch đang chờ và subscription thuộc vòng đời trước.
  void _close() {
    final socket = _socket;
    _socket = null;
    _sync?.dispose();
    _sync = null;
    unawaited(socket?.dispose());
  }

  /// Gỡ mọi observer và đóng kết nối khi màn hình rời scope.
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.changes.removeListener(_updateResources);
    _close();
    super.dispose();
  }

  /// Dùng bố cục của màn hình gốc; scope chỉ quản lý kết nối.
  @override
  Widget build(BuildContext context) => widget.child;
}
