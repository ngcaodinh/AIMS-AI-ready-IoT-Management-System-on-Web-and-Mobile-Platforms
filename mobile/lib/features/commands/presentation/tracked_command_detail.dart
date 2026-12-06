import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/command_models.dart';
import '../data/pending_command_store.dart';
import 'command_detail_screen.dart';
import 'command_detail_state.dart';

final class TrackedCommandDetail extends StatefulWidget {
  /// Hiển thị một descriptor đã có; mở màn chỉ thực hiện GET đối soát.
  const TrackedCommandDetail({
    super.key,
    required this.scope,
    required this.deviceName,
    required this.tracker,
    required this.repository,
    required this.canAcknowledge,
    required this.onBack,
    this.externalRefreshNonce = 0,
    this.pendingRequestedValue,
    this.verifyRetryPreflight,
    this.retryBlockedReason,
    this.onCommandIdKnown,
  });
  final PendingCommandScope scope;
  final String deviceName;
  final CommandIntentTracker tracker;
  final CommandRepository repository;
  final bool canAcknowledge;
  final VoidCallback onBack;
  final int externalRefreshNonce;
  // Chỉ giữ trong RAM khi user vừa bấm điều khiển ở phiên hiện tại để cho phép retry cùng key.
  final Object? pendingRequestedValue;

  /// Callback chạy preflight presence/WS/quyền theo scope hiện hành trước khi cho phép gửi lại cùng key.
  /// Trả null nếu đủ điều kiện; trả thông điệp lý do tiếng Việt để chặn fail-closed.
  final Future<String?> Function()? verifyRetryPreflight;

  /// Lý do khóa điều khiển hiện tại (nếu đã biết ở host), vẫn giữ tra cứu chỉ đọc hoạt động.
  final String? retryBlockedReason;
  final void Function(String commandId)? onCommandIdKnown;

  /// Tạo view theo dõi riêng cho actuator đang mở.
  @override
  State<TrackedCommandDetail> createState() => _TrackedCommandDetailState();
}

/// Báo preflight từ chối retry mà vẫn giữ descriptor để tra cứu chỉ đọc.
final class _RetryBlocked implements Exception {
  /// Giữ lý do khóa hiển thị trong màn đối soát lệnh.
  const _RetryBlocked(this.message);

  final String message;
}

final class _TrackedCommandDetailState extends State<TrackedCommandDetail> {
  static const _platform = MethodChannel('dev.nexa.nexa_iot/batch1');
  CommandDetailPhase _phase = CommandDetailPhase.loading;
  CommandDto? _command;
  PendingCommandDescriptor? _descriptor;
  Timer? _poll;
  bool _inconclusive = false;
  bool _busy = false;
  int _generation = 0;
  String? _retryBlockedMessage;
  ({String reason, Object? value, int revision, String key})? _ackDraft;

  /// Khởi động bằng GET và không dùng descriptor làm lệnh cần gửi.
  @override
  void initState() {
    super.initState();
    unawaited(_refresh(_generation));
  }

  /// Refetch khi WebSocket nhận `command.updated` hoặc `subscribe.ack` cho `COMMAND`.
  @override
  void didUpdateWidget(covariant TrackedCommandDetail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.externalRefreshNonce != oldWidget.externalRefreshNonce) {
      unawaited(_refresh(_generation));
    }
  }

  /// Dừng timer và fence phản hồi khi app mất scope hoặc rời màn.
  @override
  void dispose() {
    _generation++;
    _poll?.cancel();
    super.dispose();
  }

  /// Chỉ nhận kết quả cho đúng lifetime của màn đang được hiển thị.
  bool _current(int generation) => mounted && generation == _generation;

  /// Đọc trạng thái ledger, tự kiểm lại giới hạn polling ở mỗi lần đọc.
  Future<void> _refresh(int generation) async {
    if (!_current(generation) || _busy) return;
    _busy = true;
    _poll?.cancel();
    try {
      final descriptor = await widget.tracker.pending(widget.scope);
      if (!_current(generation)) return;
      _descriptor = descriptor;
      if (descriptor == null) {
        setState(() {
          _command = null;
          _phase = CommandDetailPhase.error;
        });
        return;
      }
      final knownDescriptorId = descriptor.commandId;
      if (knownDescriptorId != null && knownDescriptorId.isNotEmpty) {
        widget.onCommandIdKnown?.call(knownDescriptorId);
      }
      final command = await widget.tracker.recover(widget.scope);
      if (!_current(generation)) return;
      if (command != null) {
        widget.onCommandIdKnown?.call(command.id);
      }
      setState(() {
        _command = command;
        _inconclusive = command == null && descriptor.submissionUncertain;
        _phase = CommandDetailPhase.ready;
      });
      if (command?.isPending == true) {
        _poll = Timer(
          const Duration(seconds: 2),

          /// Poll GET khi còn pending; dừng khi state terminal hoặc rời màn.
          () => unawaited(_refresh(generation)),
        );
      }
    } on CommandRepositoryException catch (error) {
      if (_current(generation)) _showFailure(error);
    } on Exception {
      if (_current(generation))
        setState(() => _phase = CommandDetailPhase.error);
    } finally {
      _busy = false;
    }
  }

  /// Giữ draft form và idempotency key khi mất ACK, đổi key sau thay đổi body hoặc revision.
  Future<void> _acknowledge({
    required String reason,
    Object? observedValue,
    required int expectedRevision,
    required int expectedGeneration,
  }) async {
    final command = _command;
    if (!_current(expectedGeneration) ||
        _busy ||
        !widget.canAcknowledge ||
        command == null ||
        !command.canAcknowledgeUnknown ||
        command.revision != expectedRevision)
      return;
    _busy = true;
    setState(() => _phase = CommandDetailPhase.submittingAck);
    try {
      String? normalized;
      if (!Platform.isAndroid) {
        normalized = reason.trim();
      } else {
        try {
          normalized = await _platform.invokeMethod<String>(
            'normalizeReason',
            reason.trim(),
          );
        } on MissingPluginException {
          normalized = reason.trim();
        }
      }
      if (!_current(expectedGeneration)) return;
      if (normalized == null)
        throw const FormatException('UNAVAILABLE_REASON_NORMALIZATION');
      final previous = _ackDraft;
      final key =
          previous != null &&
              previous.reason == normalized &&
              previous.value == observedValue &&
              previous.revision == expectedRevision
          ? previous.key
          : newCommandKey();
      _ackDraft = (
        reason: normalized,
        value: observedValue,
        revision: expectedRevision,
        key: key,
      );
      final result = await widget.repository.acknowledgeUnknown(
        AcknowledgeUnknownRequest(
          workspaceId: widget.scope.workspaceId,
          commandId: command.id,
          expectedRevision: expectedRevision,
          idempotencyKey: key,
          reason: normalized,
          observedValue: observedValue,
        ),
      );
      if (!_current(expectedGeneration)) return;
      setState(() {
        _command = result;
        _phase = CommandDetailPhase.ready;
        _ackDraft = null;
      });
    } on CommandRepositoryException catch (error) {
      if (!_current(expectedGeneration)) return;
      if (error.kind == CommandFailureKind.versionConflict) {
        _ackDraft = null;
        // Giữ cùng widget/controller để người dùng kiểm revision mới mà không mất lý do đã nhập.
        try {
          final refreshed = await widget.repository.getCommand(
            widget.scope.workspaceId,
            command.id,
          );
          if (_current(expectedGeneration)) _command = refreshed;
        } on CommandRepositoryException catch (readFailure) {
          if (!_current(expectedGeneration)) return;
          if (readFailure.kind == CommandFailureKind.forbidden ||
              readFailure.kind == CommandFailureKind.unauthorized ||
              readFailure.kind == CommandFailureKind.resourceNotFound) {
            _showFailure(readFailure);
            return;
          }
        }
      }
      if (_current(expectedGeneration)) _showFailure(error);
    } on Exception {
      if (_current(expectedGeneration))
        setState(() => _phase = CommandDetailPhase.error);
    } finally {
      _busy = false;
    }
  }

  /// Xóa snapshot nếu mất quyền và tách lỗi mạng khỏi kết quả vật lý của lệnh.
  void _showFailure(CommandRepositoryException error) {
    setState(() {
      _phase = switch (error.kind) {
        CommandFailureKind.unauthorized ||
        CommandFailureKind.forbidden => CommandDetailPhase.unauthorized,
        CommandFailureKind.resourceNotFound => CommandDetailPhase.notFound,
        CommandFailureKind.networkUncertain => CommandDetailPhase.offline,
        CommandFailureKind.versionConflict =>
          CommandDetailPhase.versionConflict,
        _ => CommandDetailPhase.error,
      };
      if (_phase == CommandDetailPhase.unauthorized ||
          _phase == CommandDetailPhase.notFound) {
        _command = null;
        _descriptor = null;
        _ackDraft = null;
      }
    });
  }

  /// Chủ động phát lại cùng Idempotency-Key và body chỉ sau khi preflight theo scope hiện tại đạt chuẩn.
  /// Khi preflight khóa hoặc thiếu cấu hình xác minh, fail-closed không POST và giữ nguyên tra cứu chỉ đọc.
  Future<void> _retrySameKey(int generation) async {
    final pendingValue = widget.pendingRequestedValue;
    final descriptor = _descriptor;
    if (!_current(generation) ||
        _busy ||
        pendingValue == null ||
        descriptor == null ||
        !descriptor.submissionUncertain)
      return;
    final preflight = widget.verifyRetryPreflight;
    if (preflight == null) {
      setState(() {
        _retryBlockedMessage = widget.retryBlockedReason ?? 'Không thể gửi lại vì thiếu bước xác minh trạng thái thiết bị/realtime hiện hành; chỉ có thể tra cứu chỉ đọc.';
        _phase = CommandDetailPhase.ready;
      });
      return;
    }
    _busy = true;
    setState(() {
      _retryBlockedMessage = null;
      _phase = CommandDetailPhase.loading;
    });
    final scope = widget.scope;
    const contextChanged = 'Ngữ cảnh theo dõi lệnh đã thay đổi.';
    try {
      final result = await widget.tracker.submit(
        scope,
        pendingValue,
        explicitRetry: true,

        /// Chỉ cấp quyền retry khi scope còn hiện hành trước và sau GET presence.
        beforeRetryPost: () async {
          if (!_current(generation) || widget.scope != scope) {
            throw const _RetryBlocked(contextChanged);
          }
          final preflightBlock = await preflight();
          if (!_current(generation) || widget.scope != scope) {
            throw const _RetryBlocked(contextChanged);
          }
          final blockReason = preflightBlock ?? widget.retryBlockedReason;
          if (blockReason != null) throw _RetryBlocked(blockReason);
        },
      );
      final latestDescriptor = await widget.tracker.pending(scope);
      if (!_current(generation) || widget.scope != scope) return;
      widget.onCommandIdKnown?.call(result.id);
      setState(() {
        _command = result;
        _descriptor = latestDescriptor;
        _inconclusive = false;
        _phase = CommandDetailPhase.ready;
      });
      if (result.isPending) {
        _poll?.cancel();
        _poll = Timer(
          const Duration(seconds: 2),

          /// Poll trạng thái lệnh sau khi phát lại cùng key thành công.
          () => unawaited(_refresh(generation)),
        );
      }
    } on _RetryBlocked catch (error) {
      if (!_current(generation) || widget.scope != scope) return;
      setState(() {
        _retryBlockedMessage = error.message;
        _phase = CommandDetailPhase.ready;
      });
    } on CommandRepositoryException catch (error) {
      final latestDescriptor = await widget.tracker.pending(widget.scope);
      if (!_current(generation)) return;
      if (latestDescriptor != null) _descriptor = latestDescriptor;
      _showFailure(error);
    } on Exception {
      if (_current(generation))
        setState(() => _phase = CommandDetailPhase.error);
    } finally {
      _busy = false;
    }
  }

  /// Đưa dữ liệu có thẩm quyền xuống UI hiện có, không khôi phục POST từ payload cũ.
  @override
  Widget build(BuildContext context) => CommandDetailScreen(
    state: CommandDetailState(
      generation: _generation,
      workspaceId: widget.scope.workspaceId,
      deviceName: widget.deviceName,
      phase: _phase,
      command: _command,
      pendingDescriptor: _descriptor,
      canAcknowledge:
          widget.canAcknowledge &&
          _phase != CommandDetailPhase.offline &&
          _phase != CommandDetailPhase.error,
      lookupInconclusive: _inconclusive,
      errorMessage: _phase == CommandDetailPhase.error && _descriptor == null
          ? 'Không còn dữ liệu theo dõi lệnh trên thiết bị.'
          : (_retryBlockedMessage ?? widget.retryBlockedReason),
    ),
    onBack: widget.onBack,
    onRefresh: _refresh,
    onLookupIntent: _refresh,
    onRetrySameKey:
        widget.pendingRequestedValue != null &&
            (_descriptor?.submissionUncertain ?? false) &&
            widget.retryBlockedReason == null
        ? _retrySameKey
        : null,
    onAcknowledgeUnknown: widget.canAcknowledge ? _acknowledge : null,
  );
}
