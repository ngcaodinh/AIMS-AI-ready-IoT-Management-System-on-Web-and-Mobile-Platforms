import 'dart:async';

import 'package:flutter/material.dart';

import '../../auth/data/workspace_transport.dart';
import '../data/http_rule_repository.dart';
import 'rule_editor_controller.dart';
import 'rule_editor_screen.dart';
import 'rule_list_screen.dart';

/// Host gắn vòng đời `RuleEditorController` trong đúng cây auth và `contextGeneration` workspace hiện hành.
final class WorkspaceRulesFlow extends StatefulWidget {
  /// Khởi tạo luồng RuleDraft owner-only (`FEAT-TN-023-G` + `022` CAS), không mở WS `RULE`.
  /// Input
  /// Param: transport — `WorkspaceTransport` gắn bearer/scope trong repository.
  /// Param: accountId — UUID tài khoản đang đăng nhập dùng kiểm tra owner.
  /// Param: workspaceId — UUID workspace đang chọn.
  /// Param: workspaceName — tên hiển thị của workspace.
  /// Param: onClose — quay lại màn tóm tắt workspace khi người dùng thoát danh sách.
  /// Param: onSessionExpired — khóa protected state khi nhận 401/phiên hết hạn.
  /// Param: onToggleTheme — chuyển đổi theme sáng/tối tùy chọn.
  const WorkspaceRulesFlow({
    super.key,
    required this.transport,
    required this.accountId,
    required this.workspaceId,
    required this.workspaceName,
    required this.onClose,
    this.onSessionExpired,
    this.onToggleTheme,
  });

  final WorkspaceTransport transport;
  final String accountId;
  final String workspaceId;
  final String workspaceName;
  final VoidCallback onClose;
  final VoidCallback? onSessionExpired;
  final VoidCallback? onToggleTheme;

  /// Tạo state quản lý vòng đời controller theo scope hiện tại.
  @override
  State<WorkspaceRulesFlow> createState() => _WorkspaceRulesFlowState();
}

final class _WorkspaceRulesFlowState extends State<WorkspaceRulesFlow> {
  late final RuleEditorController _controller = RuleEditorController(
    repository: HttpRuleRepository(widget.transport, widget.accountId),
    workspaceId: widget.workspaceId,
    accountId: widget.accountId,
    onSessionExpired: widget.onSessionExpired,
  );

  /// Bắt đầu nạp danh sách Rule owner-only ngay khi vào scope đã xác nhận.
  @override
  void initState() {
    super.initState();
    unawaited(_controller.loadRules());
  }

  /// Dọn toàn bộ draft và tăng generation nếu `WorkspaceRulesFlow` rời cây widget.
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  /// Điều hướng back Android an toàn giữa trình soạn thảo, danh sách và workspace summary.
  void _handleBack() {
    if (_controller.inEditor) {
      _controller.backToList();
      return;
    }
    _controller.purgeForContextChange();
    widget.onClose();
  }

  /// Dựng màn danh sách hoặc màn soạn thảo theo `controller.inEditor` kèm `PopScope`.
  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final Widget screen = _controller.inEditor
            ? RuleEditorScreen(
                controller: _controller,
                workspaceName: widget.workspaceName,
                onToggleTheme: widget.onToggleTheme,
              )
            : RuleListScreen(
                controller: _controller,
                workspaceName: widget.workspaceName,
                onBack: _handleBack,
                onToggleTheme: widget.onToggleTheme,
              );
        return PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) _handleBack();
          },
          child: screen,
        );
      },
    );
  }
}
