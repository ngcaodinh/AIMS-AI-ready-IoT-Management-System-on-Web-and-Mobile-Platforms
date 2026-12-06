import 'dart:async';

import 'package:flutter/material.dart';

import '../../auth/data/workspace_transport.dart';
import '../../rules_parity/data/rule_parity_models.dart';
import '../../rules_parity/presentation/rule_execution_history_screen.dart';
import '../../rules_parity/presentation/rule_parity_controller.dart';
import '../data/http_rule_repository.dart';
import 'rule_editor_controller.dart';
import 'rule_editor_screen.dart';
import 'rule_list_screen.dart';

/// Host gắn vòng đời `RuleEditorController` trong đúng cây auth và `contextGeneration` workspace hiện hành.
final class WorkspaceRulesFlow extends StatefulWidget {
  /// Khởi tạo luồng RuleDraft owner-only (`FEAT-TN-023-G` + `022` CAS), tùy chọn nối `RuleParityController` (`029`/`030`) và WS `RULE`.
  /// Input
  /// Param: transport — `WorkspaceTransport` gắn bearer/scope trong repository.
  /// Param: accountId — UUID tài khoản đang đăng nhập dùng kiểm tra owner.
  /// Param: workspaceId — UUID workspace đang chọn.
  /// Param: workspaceName — tên hiển thị của workspace.
  /// Param: onClose — quay lại màn tóm tắt workspace khi người dùng thoát danh sách.
  /// Param: onSessionExpired — khóa protected state khi nhận 401/phiên hết hạn.
  /// Param: onToggleTheme — chuyển đổi theme sáng/tối tùy chọn.
  /// Param: parityController — controller `029`/`030`/`035` tùy chọn (khi null, giữ UI editor thuần túy).
  /// Param: displayTimezone — múi giờ IANA hiển thị nhãn trên màn parity/history.
  /// Param: isWorkspaceAdmin — true khi user là ADMIN để bật tra cứu thiết bị theo exact `serial`.
  /// Param: ruleRealtimeStream — luồng khung WS `config.updated` (`resourceType == RULE`) tùy chọn; bỏ qua khung không hợp lệ.
  const WorkspaceRulesFlow({
    super.key,
    required this.transport,
    required this.accountId,
    required this.workspaceId,
    required this.workspaceName,
    required this.onClose,
    this.onSessionExpired,
    this.onToggleTheme,
    this.parityController,
    this.displayTimezone = 'Asia/Ho_Chi_Minh',
    this.isWorkspaceAdmin = false,
    this.ruleRealtimeStream,
  });

  final WorkspaceTransport transport;
  final String accountId;
  final String workspaceId;
  final String workspaceName;
  final VoidCallback onClose;
  final VoidCallback? onSessionExpired;
  final VoidCallback? onToggleTheme;
  final RuleParityController? parityController;
  final String displayTimezone;
  final bool isWorkspaceAdmin;
  final Stream<Object?>? ruleRealtimeStream;

  /// Tạo state quản lý vòng đời controller theo scope hiện tại.
  @override
  State<WorkspaceRulesFlow> createState() => _WorkspaceRulesFlowState();
}

final class _WorkspaceRulesFlowState extends State<WorkspaceRulesFlow> {
  late final HttpRuleRepository _repository = HttpRuleRepository(
    widget.transport,
    widget.accountId,
  );
  late final RuleEditorController _controller = RuleEditorController(
    repository: _repository,
    workspaceId: widget.workspaceId,
    accountId: widget.accountId,
    onSessionExpired: widget.onSessionExpired,
    lookupDeviceIdsBySerial: widget.isWorkspaceAdmin
        ? (serial) =>
              _repository.lookupDeviceIdsBySerial(widget.workspaceId, serial)
        : null,
  );

  bool _showParityPanel = false;
  int _lastObservedEditGen = 0;
  String? _realtimeBannerMessage;
  StreamSubscription<Object?>? _ruleWsSubscription;

  /// Bắt đầu nạp danh sách Rule owner-only và gắn lắng nghe WS `RULE` tùy chọn ngay khi vào scope.
  @override
  void initState() {
    super.initState();
    _lastObservedEditGen = _controller.editor.editGeneration;
    _controller.addListener(_handleEditorStateChange);
    _subscribeRuleRealtime(widget.ruleRealtimeStream);
    unawaited(_controller.loadRules());
  }

  /// Cập nhật subscription WS `RULE` khi host truyền stream mới.
  @override
  void didUpdateWidget(WorkspaceRulesFlow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ruleRealtimeStream != widget.ruleRealtimeStream) {
      unawaited(_ruleWsSubscription?.cancel());
      _subscribeRuleRealtime(widget.ruleRealtimeStream);
    }
  }

  /// Đăng ký lắng nghe khung invalidation `config.updated` cho `RULE`, bảo toàn bản nháp khi đang sửa.
  void _subscribeRuleRealtime(Stream<Object?>? stream) {
    if (stream == null) return;
    _ruleWsSubscription = stream.listen((raw) {
      if (!mounted) return;
      final RuleRealtimeInvalidationFrame frame;
      try {
        frame = RuleRealtimeInvalidationFrame.fromJson(raw);
      } on FormatException {
        // Legacy hoặc payload lỗi định dạng không được phép làm hỏng luồng HTTP Rule CRUD.
        return;
      }
      final parity = widget.parityController;
      final accepted =
          parity?.acceptRealtimeInvalidation(frame) ??
          (frame.workspaceId.toLowerCase() == widget.workspaceId.toLowerCase());
      if (!accepted) return;

      final currentBase = _controller.editor.base;
      if (_controller.inEditor &&
          currentBase != null &&
          currentBase.id.toLowerCase() == frame.resourceId.toLowerCase()) {
        if (frame.revision <= currentBase.revision) return;
        if (_controller.editor.dirty) {
          setState(() {
            _realtimeBannerMessage =
                'Phát hiện cập nhật mới từ máy chủ (Rev ${frame.revision}). Bản nháp đang sửa vẫn được giữ an toàn — bấm Tải lại để đối chiếu.';
          });
        } else {
          setState(() => _realtimeBannerMessage = null);
          parity?.clearPendingRefetch();
          unawaited(_controller.openRuleDraft(currentBase.id));
        }
      }
    }, onError: (_) {});
  }

  /// Theo dõi bộ đếm sửa draft để đánh dấu kết quả dry-run cũ và đóng panel parity khi rời editor.
  void _handleEditorStateChange() {
    if (!mounted) return;
    final nextGen = _controller.editor.editGeneration;
    if (nextGen != _lastObservedEditGen) {
      _lastObservedEditGen = nextGen;
      widget.parityController?.markDraftEditedAfterDryRun();
    }
    if (!_controller.inEditor &&
        (_showParityPanel || _realtimeBannerMessage != null)) {
      setState(() {
        _showParityPanel = false;
        _realtimeBannerMessage = null;
      });
    }
  }

  /// Dọn toàn bộ draft, subscription và tăng generation nếu `WorkspaceRulesFlow` rời cây widget.
  @override
  void dispose() {
    unawaited(_ruleWsSubscription?.cancel());
    _controller.removeListener(_handleEditorStateChange);
    _controller.dispose();
    super.dispose();
  }

  /// Điều hướng back Android an toàn giữa panel kiểm thử, trình soạn thảo, danh sách và workspace summary.
  void _handleBack() {
    if (_showParityPanel) {
      setState(() => _showParityPanel = false);
      return;
    }
    if (_controller.inEditor) {
      _realtimeBannerMessage = null;
      _controller.backToList();
      return;
    }
    _controller.purgeForContextChange();
    widget.onClose();
  }

  /// Dựng màn danh sách, trình soạn thảo hoặc bảng kiểm thử/xuất bản kèm `PopScope`.
  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final parity = widget.parityController;
        final Widget screen;
        if (_showParityPanel && parity != null && _controller.inEditor) {
          final base = _controller.editor.base;
          screen = Scaffold(
            appBar: AppBar(
              leading: IconButton(
                key: const ValueKey('rule-parity-back'),
                tooltip: 'Về trình soạn Rule',
                icon: const Icon(Icons.arrow_back_rounded),
                onPressed: () => setState(() => _showParityPanel = false),
              ),
              title: Text(
                base == null
                    ? 'Kiểm thử & Xuất bản'
                    : 'Kiểm thử · ${base.name}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              actions: [
                if (widget.onToggleTheme != null)
                  IconButton(
                    tooltip: 'Đổi giao diện sáng/tối',
                    icon: const Icon(Icons.brightness_6_outlined),
                    onPressed: widget.onToggleTheme,
                  ),
              ],
            ),
            body: RuleExecutionHistoryScreen(
              controller: parity,
              displayTimezone: widget.displayTimezone,
              sampleRuleId: base?.id,
              ruleDraft: base,
              workingDraftContent: _controller.editor.working,
              draftEditGeneration: _controller.editor.editGeneration,
              onRuleLifecycleChanged: _controller.syncLifecycleSummary,
            ),
          );
        } else if (_controller.inEditor) {
          screen = RuleEditorScreen(
            controller: _controller,
            workspaceName: widget.workspaceName,
            onToggleTheme: widget.onToggleTheme,
            isWorkspaceAdmin: widget.isWorkspaceAdmin,
            onOpenParityPanel: parity == null
                ? null
                : () => setState(() => _showParityPanel = true),
            realtimeInvalidationMessage: _realtimeBannerMessage,
            onRefreshAfterRealtime: () {
              final id = _controller.editor.base?.id;
              if (id == null) return;
              setState(() => _realtimeBannerMessage = null);
              parity?.clearPendingRefetch();
              unawaited(_controller.openRuleDraft(id));
            },
          );
        } else {
          screen = RuleListScreen(
            controller: _controller,
            workspaceName: widget.workspaceName,
            onBack: _handleBack,
            onToggleTheme: widget.onToggleTheme,
          );
        }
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
