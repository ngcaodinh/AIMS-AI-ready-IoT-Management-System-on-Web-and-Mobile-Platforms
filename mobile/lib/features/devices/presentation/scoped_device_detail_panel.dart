import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/workspace_read_cache.dart';
import '../../auth/data/workspace_transport.dart';
import '../../commands/data/command_models.dart';
import '../../commands/data/http_command_repository.dart';
import '../../commands/data/pending_command_store.dart';
import '../../commands/presentation/tracked_command_detail.dart';
import '../../dashboards/data/dashboard_runtime_models.dart';
import '../../dashboards/data/http_dashboard_repository.dart';
import '../../dashboards/presentation/dashboard_view_state.dart';
import '../../telemetry/data/http_telemetry_repository.dart';
import '../../telemetry/data/telemetry_history_models.dart';
import '../../telemetry/presentation/scoped_telemetry_history.dart';
import '../../workspaces/presentation/workspace_selection_state.dart';
import '../data/device_detail_snapshot.dart';
import '../data/device_presence_snapshot.dart';
import '../data/device_realtime_client.dart';
import 'device_detail_screen.dart';
import 'device_detail_state.dart';

/// Vỏ điều phối scoped Batch 1 (Lịch sử/CSV, Lệnh SET_VALUE và Presence v2 589) bọc quanh `DeviceDetailScreen`.
final class ScopedDeviceDetailPanel extends StatefulWidget {
  /// Tạo panel chi tiết thiết bị gắn chặt ngữ cảnh account/workspace/contextGeneration.
  const ScopedDeviceDetailPanel({
    super.key,
    required this.state,
    required this.transport,
    required this.accountId,
    required this.workspaceId,
    required this.workspaceName,
    required this.workspaceRole,
    required this.workspaceRoleLabel,
    required this.workspaceOperational,
    required this.cache,
    required this.onBack,
    required this.onRefresh,
    required this.onReconnectRealtime,
    required this.onSwitchWorkspace,
    required this.onChangeWorkspace,
    this.switchableWorkspaces = const [],
    this.onLogout,
    this.onToggleTheme,
    this.pendingStore,
  });

  final DeviceDetailState state;
  final WorkspaceTransport transport;
  final String accountId;
  final String workspaceId;
  final String workspaceName;
  final String workspaceRole;
  final String workspaceRoleLabel;
  final bool workspaceOperational;
  final WorkspaceReadCache cache;
  final List<WorkspaceOption> switchableWorkspaces;
  final VoidCallback onBack;
  final Future<void> Function() onRefresh;
  final Future<void> Function() onReconnectRealtime;
  final Future<void> Function(WorkspaceOption option) onSwitchWorkspace;
  final Future<void> Function() onChangeWorkspace;
  final Future<void> Function()? onLogout;
  final VoidCallback? onToggleTheme;
  final PendingCommandStore? pendingStore;

  /// Tạo state điều phối presence v2, history/CSV và command lifecycle cho màn thiết bị.
  @override
  State<ScopedDeviceDetailPanel> createState() =>
      _ScopedDeviceDetailPanelState();
}

final class _ScopedDeviceDetailPanelState extends State<ScopedDeviceDetailPanel>
    with WidgetsBindingObserver {
  late final HttpTelemetryRepository _telemetry = HttpTelemetryRepository(
    widget.transport,
  );
  late final HttpCommandRepository _commands = HttpCommandRepository(
    widget.transport,
  );
  late final HttpDashboardRepository _dashboards = HttpDashboardRepository(
    widget.transport,
    widget.accountId,
  );
  late final CommandIntentTracker _tracker = CommandIntentTracker(
    _commands,
    widget.pendingStore ?? const SecurePendingCommandStore(),
  );
  final _monotonicClock = Stopwatch()..start();

  int _recoveryGeneration = 0;
  int _presenceEpoch = 0;
  bool _resyncInFlight = false;
  bool _resyncPending = false;
  Timer? _freshWindowTimer;

  late DevicePresenceGateState _gate = _newCleanGate();
  Map<String, LatestStreamReading> _latestReadings = const {};
  Map<String, ActuatorCommandSnapshot> _actuators = const {};
  final _sessionRequestedValues = <PendingCommandScope, Object>{};

  PinnedTemplateStream? _openHistoryStream;
  PendingCommandScope? _openCommandScope;

  DevicePresenceGateState _newCleanGate() => DevicePresenceGateState(
    authGeneration: widget.state.contextGeneration,
    workspaceId: widget.workspaceId,
    deviceId: widget.state.deviceId ?? '',
    recoveryGeneration: _recoveryGeneration,
    wsReady: _isTransportReady(widget.state, widget.workspaceOperational),
  );

  bool _isTransportReady(DeviceDetailState s, bool op) =>
      op &&
      s.realtimePhase == RealtimeConnectionPhase.authenticated &&
      !s.isPresenceStale &&
      !s.isCachedSnapshot;

  /// Đăng ký vòng đời nền và khởi chạy đồng bộ presence/telemetry lần đầu khi có detail.
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.state.detail != null) {
      _scheduleResync();
    }
  }

  /// Xóa readiness ngay lập tức khi app vào nền hoặc resume và kích hoạt đọc lại an toàn.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _clearGateReadiness(bumpRecovery: true, wsReady: false);
      return;
    }
    if (state == AppLifecycleState.resumed) {
      _clearGateReadiness(bumpRecovery: true);
      if (widget.state.detail != null) {
        _scheduleResync();
      }
    }
  }

  /// Giám sát đổi context, WS disconnect, cache fallback, stale flag hoặc presence WS revision mới.
  @override
  void didUpdateWidget(covariant ScopedDeviceDetailPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldS = oldWidget.state;
    final newS = widget.state;
    final scopeChanged =
        oldS.contextGeneration != newS.contextGeneration ||
        oldWidget.workspaceId != widget.workspaceId ||
        oldS.deviceId != newS.deviceId;
    if (scopeChanged) {
      _freshWindowTimer?.cancel();
      _recoveryGeneration += 1;
      _presenceEpoch += 1;
      _resyncPending = false;
      _openHistoryStream = null;
      _openCommandScope = null;
      _latestReadings = const {};
      _actuators = const {};
      _sessionRequestedValues.clear();
      _gate = _newCleanGate();
      if (newS.detail != null) _scheduleResync();
      return;
    }

    final wasReady = _isTransportReady(oldS, oldWidget.workspaceOperational);
    final nowReady = _isTransportReady(newS, widget.workspaceOperational);
    if (wasReady && !nowReady) {
      _clearGateReadiness(bumpRecovery: true, wsReady: false);
    } else if (!wasReady && nowReady) {
      _gate = _gate.withWsReady(true);
      _scheduleResync();
    }

    if (oldS.lastPresenceRevision != newS.lastPresenceRevision &&
        newS.lastPresenceRevision != null) {
      // Mọi chuyển đổi presence v1 qua WS xóa hiệu lực clockStatus cho tới khi snapshot v2 mới về.
      _clearGateReadiness(bumpRecovery: true);
      _scheduleResync();
      return;
    }

    if (oldS.detail != newS.detail && newS.detail != null) {
      _scheduleResync();
    }
  }

  /// Hủy timer và dọn command cache khi đóng màn thiết bị.
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _freshWindowTimer?.cancel();
    _commands.clear();
    super.dispose();
  }

  void _clearGateReadiness({required bool bumpRecovery, bool? wsReady}) {
    if (bumpRecovery) _recoveryGeneration += 1;
    _freshWindowTimer?.cancel();
    _freshWindowTimer = null;
    setState(() {
      _gate = _gate.clearReadiness(
        nextWsReady:
            wsReady ??
            _isTransportReady(widget.state, widget.workspaceOperational),
        bumpRecoveryGeneration: bumpRecovery,
      );
    });
  }

  /// Gộp nhịp đọc `/devices/{id}/presence` no-store, RAW telemetry và pending commands.
  void _scheduleResync() {
    if (_resyncInFlight) {
      _resyncPending = true;
      return;
    }
    _resyncInFlight = true;
    unawaited(() async {
      try {
        while (mounted && widget.state.detail != null) {
          _resyncPending = false;
          await _runScopedSync();
          if (!_resyncPending) break;
        }
      } finally {
        _resyncInFlight = false;
      }
    }());
  }

  /// Đọc presence và dữ liệu hiển thị trong scope hiện hành, bỏ snapshot từ trước lần phục hồi.
  Future<void> _runScopedSync() async {
    final detail = widget.state.detail;
    final devId = detail?.id;
    if (detail == null || devId == null) return;
    final epoch = ++_presenceEpoch;
    final fetchAuthGen = widget.state.contextGeneration;
    final fetchWorkspace = widget.workspaceId;
    final runtime = _runtimeFromDetail(detail);

    _gate = _gate.withWsReady(
      _isTransportReady(widget.state, widget.workspaceOperational),
    );
    final fetchRecovery = _gate.recoveryGeneration;
    try {
      final snap = await fetchDevicePresenceSnapshot(
        widget.transport,
        fetchWorkspace,
        devId,
        clock: _monotonicClock,
      );
      if (!mounted || epoch != _presenceEpoch) return;
      // Áp dụng trên gate hiện hành để kết quả cũ không mở lại điều khiển sau disconnect.
      final applied = _gate.applySnapshot(
        snap,
        fetchAuthGeneration: fetchAuthGen,
        fetchWorkspaceId: fetchWorkspace,
        fetchDeviceId: devId,
        fetchRecoveryGeneration: fetchRecovery,
      );
      _gate = applied.outcome == PresenceSnapshotOutcome.foreignRejected
          ? applied.state.clearReadiness()
          : applied.state;
    } on Exception {
      if (!mounted || epoch != _presenceEpoch) return;
      if (_gate.recoveryGeneration == fetchRecovery) {
        _gate = _gate.clearReadiness();
      }
    }

    final readings = await _dashboards.loadLatestReadings(
      fetchWorkspace,
      runtime,
      detail.templateSnapshot.streams.map((s) => s.key),
      telemetry: _telemetry,
      nowUtc: DateTime.now().toUtc(),
    );
    if (!mounted || epoch != _presenceEpoch) return;

    final restoredActuators = <String, ActuatorCommandSnapshot>{};
    await Future.wait(
      detail.capabilities.map((cap) async {
        final scope = (
          accountId: widget.accountId,
          workspaceId: fetchWorkspace,
          deviceId: detail.id,
          actuatorKey: cap.stream,
        );
        try {
          final desc = await _tracker.pending(scope);
          if (desc != null) {
            CommandDto? cmd;
            if (desc.commandId != null && desc.commandId!.isNotEmpty) {
              try {
                cmd = await _commands.getCommand(
                  fetchWorkspace,
                  desc.commandId!,
                );
              } on Exception {
                cmd = null;
              }
            }
            restoredActuators[actuatorSnapshotKey(
              detail.id,
              cap.stream,
            )] = ActuatorCommandSnapshot(
              deviceId: detail.id,
              actuatorKey: cap.stream,
              activeCommand: cmd,
              pendingDescriptor: desc,
            );
          }
        } on Exception {
          // Storage lỗi giữ fail-closed.
        }
      }),
    );
    if (!mounted || epoch != _presenceEpoch) return;

    setState(() {
      _latestReadings = readings;
      if (restoredActuators.isNotEmpty) {
        _actuators = {..._actuators, ...restoredActuators};
      }
    });
    _rescheduleFreshTimer();
  }

  void _rescheduleFreshTimer() {
    _freshWindowTimer?.cancel();
    _freshWindowTimer = null;
    final snap = _gate.snapshot;
    if (snap == null ||
        _gate.clockSnapshotInvalidated ||
        _gate.requiresSnapshotRefetch ||
        !snap.isExactClockSynced) {
      return;
    }
    final remaining = snap.remainingFreshWindowAt(_monotonicClock.elapsed);
    if (remaining == null) return;
    _freshWindowTimer = Timer(
      remaining + const Duration(milliseconds: 50),

      /// Khóa điều khiển ngay khi cửa sổ `0..30s` theo đồng hồ đơn điệu hết hạn.
      () {
        if (!mounted) return;
        setState(() {});
      },
    );
  }

  String? _currentPresenceBlockReason() {
    final detail = widget.state.detail;
    if (detail == null)
      return PresenceClockEligibility.missingSnapshot.blockMessage;
    return _gate
        .evaluateControlReadiness(
          currentElapsed: _monotonicClock.elapsed,
          credentialStatus: detail.credentialStatus,
          maintenanceOverride: detail.maintenance,
          lifecycleOverride: detail.lifecycle,
          connectivityOverride:
              _gate.snapshot?.connectivity ?? detail.connectivity,
        )
        .blockMessage;
  }

  /// Chạy preflight scoped no-store `/devices/{id}/presence` cho cả gửi mới và gửi lại cùng Idempotency-Key.
  Future<String?> _verifyDeviceCommandPreflight(
    String deviceId,
    String actuatorKey,
  ) async {
    final detail = widget.state.detail;
    if (!mounted ||
        detail == null ||
        detail.id.toLowerCase() != deviceId.toLowerCase()) {
      return 'Ngữ cảnh thiết bị đã thay đổi.';
    }
    final transportReady = _isTransportReady(
      widget.state,
      widget.workspaceOperational,
    );
    if (!transportReady || !_canWriteActuator(detail, actuatorKey)) {
      const msg =
          'Điều kiện realtime, workspace hoặc quyền ghi của actuator chưa sẵn sàng.';
      _rejectRelockAndResync(msg);
      return msg;
    }

    final initialGate = _gate.withWsReady(transportReady);
    _gate = initialGate;
    final fetchAuthGen = widget.state.contextGeneration;
    final fetchWorkspace = widget.workspaceId;
    final fetchRecovery = initialGate.recoveryGeneration;
    DevicePresenceSnapshot preflight;
    try {
      preflight = await fetchDevicePresenceSnapshot(
        widget.transport,
        fetchWorkspace,
        detail.id,
        clock: _monotonicClock,
      );
    } on Exception {
      if (!mounted) return 'Ngữ cảnh thiết bị đã thay đổi.';
      const msg =
          'Không xác minh được `/devices/{id}/presence` v2 trước khi gửi lệnh — đã khóa lại.';
      _rejectRelockAndResync(msg);
      return msg;
    }
    final latestDetail = widget.state.detail;
    if (!mounted ||
        widget.state.contextGeneration != fetchAuthGen ||
        widget.workspaceId != fetchWorkspace ||
        latestDetail == null ||
        latestDetail.id != detail.id) {
      return 'Ngữ cảnh thiết bị đã thay đổi.';
    }
    final nowTransportReady = _isTransportReady(
      widget.state,
      widget.workspaceOperational,
    );
    final currentGate = _gate.withWsReady(nowTransportReady);
    final applied = currentGate.applySnapshot(
      preflight,
      fetchAuthGeneration: fetchAuthGen,
      fetchWorkspaceId: fetchWorkspace,
      fetchDeviceId: detail.id,
      fetchRecoveryGeneration: fetchRecovery,
    );
    _gate = applied.state;
    final eligibility = _gate.evaluateControlReadiness(
      currentElapsed: _monotonicClock.elapsed,
      isWritableCapability: _canWriteActuator(latestDetail, actuatorKey),
      credentialStatus: latestDetail.credentialStatus,
      maintenanceOverride: latestDetail.maintenance,
      lifecycleOverride: latestDetail.lifecycle,
    );
    if (!nowTransportReady ||
        !_gate.wsReady ||
        applied.outcome != PresenceSnapshotOutcome.applied ||
        eligibility != PresenceClockEligibility.ready) {
      final msg =
          eligibility.blockMessage ??
          'Điều kiện presence v2 trước lệnh không đạt — đang đồng bộ lại.';
      _rejectRelockAndResync(msg);
      return msg;
    }
    return null;
  }

  /// Kiểm tra quyền Admin/chủ thiết bị, capability và quyền ghi đã pin cho actuator trong scope hiện hành.
  bool _canWriteActuator(DeviceDetailSnapshot detail, String actuatorKey) =>
      (widget.workspaceRole == 'ADMIN' ||
          detail.ownerId.toLowerCase() == widget.accountId.toLowerCase()) &&
      detail.capabilities.any(
        (capability) => capability.stream == actuatorKey,
      ) &&
      detail.templateSnapshot.streams.any(
        (stream) =>
            stream.key == actuatorKey &&
            stream.direction != TemplateStreamDirection.read,
      );

  /// Xác nhận giá trị, chạy preflight và gửi lệnh trong scope thiết bị đang mở.
  Future<void> _promptAndSendCommand(DeviceCapabilityCommand cap) async {
    final detail = widget.state.detail;
    if (detail == null) return;
    final stream = detail.templateSnapshot.streams
        .where((s) => s.key == cap.stream)
        .firstOrNull;
    final Object? value = await _showCommandInputDialog(cap, stream);
    if (value == null || !mounted) return;
    final fetchWorkspace = widget.workspaceId;

    final blockReason = await _verifyDeviceCommandPreflight(
      detail.id,
      cap.stream,
    );
    if (blockReason != null || !mounted) return;

    final scope = (
      accountId: widget.accountId,
      workspaceId: fetchWorkspace,
      deviceId: detail.id,
      actuatorKey: cap.stream,
    );
    _sessionRequestedValues[scope] = value;
    try {
      final cmd = await _tracker.submit(scope, value);
      final desc = await _tracker.pending(scope);
      if (!mounted) return;
      setState(() {
        _actuators = Map<String, ActuatorCommandSnapshot>.from(_actuators)
          ..[actuatorSnapshotKey(
            detail.id,
            cap.stream,
          )] = ActuatorCommandSnapshot(
            deviceId: detail.id,
            actuatorKey: cap.stream,
            activeCommand: cmd,
            pendingDescriptor: desc,
          );
      });
      _rescheduleFreshTimer();
    } on CommandRepositoryException catch (error) {
      final desc = await _tracker.pending(scope).catchError((_) => null);
      if (!mounted) return;
      setState(() {
        final key = actuatorSnapshotKey(detail.id, cap.stream);
        _actuators = Map<String, ActuatorCommandSnapshot>.from(_actuators)
          ..[key] = ActuatorCommandSnapshot(
            deviceId: detail.id,
            actuatorKey: cap.stream,
            activeCommand: _actuators[key]?.activeCommand,
            pendingDescriptor: desc,
          );
      });
      final relock = switch (error.kind) {
        CommandFailureKind.clockUnsynced ||
        CommandFailureKind.deviceOffline ||
        CommandFailureKind.deviceMaintenance ||
        CommandFailureKind.deviceBusy ||
        CommandFailureKind.forbidden ||
        CommandFailureKind.unauthorized ||
        CommandFailureKind.resourceNotFound => true,
        _ => false,
      };
      if (relock) {
        _rejectRelockAndResync(error.message);
      } else {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(SnackBar(content: Text(error.message)));
      }
    }
  }

  void _rejectRelockAndResync(String message) {
    _clearGateReadiness(bumpRecovery: true);
    _scheduleResync();
    ScaffoldMessenger.maybeOf(context)
        ?.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<Object?> _showCommandInputDialog(
    DeviceCapabilityCommand cap,
    PinnedTemplateStream? stream,
  ) {
    final textController = TextEditingController(text: '${cap.safeValue}');
    var boolVal = cap.safeValue is bool ? cap.safeValue as bool : true;
    final enumOptions = stream?.enumValues?.whereType<String>().toList() ?? [];
    final resolvedType =
        stream?.type ??
        (cap.safeValue is bool
            ? TemplateStreamType.boolean
            : (cap.safeValue is num
                  ? TemplateStreamType.number
                  : TemplateStreamType.string));
    var selectedEnum = enumOptions.contains(cap.safeValue)
        ? cap.safeValue as String
        : (enumOptions.isNotEmpty ? enumOptions.first : '${cap.safeValue}');
    final formKey = GlobalKey<FormState>();

    return showDialog<Object>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text('Gửi SET_VALUE → ${cap.stream}'),
          content: Form(
            key: formKey,
            child: switch (resolvedType) {
              TemplateStreamType.boolean => SwitchListTile(
                value: boolVal,
                title: Text(boolVal ? 'BẬT (true)' : 'TẮT (false)'),
                onChanged: (next) => setDialogState(() => boolVal = next),
              ),
              TemplateStreamType.enumType when enumOptions.isNotEmpty => Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final option in enumOptions)
                    ChoiceChip(
                      label: Text(option),
                      selected: selectedEnum == option,
                      onSelected: (_) =>
                          setDialogState(() => selectedEnum = option),
                    ),
                ],
              ),
              TemplateStreamType.number => TextFormField(
                controller: textController,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                  signed: true,
                ),
                decoration: InputDecoration(
                  labelText: 'Giá trị số',
                  helperText: stream?.min != null || stream?.max != null
                      ? 'Miền: ${stream?.min ?? '-'} .. ${stream?.max ?? '-'}'
                      : null,
                ),
                validator: (raw) {
                  final parsed = num.tryParse((raw ?? '').trim());
                  if (parsed == null || !parsed.isFinite) {
                    return 'Nhập số hữu hạn hợp lệ.';
                  }
                  if (stream?.min != null && parsed < stream!.min!) {
                    return 'Nhỏ hơn ngưỡng tối thiểu ${stream.min}.';
                  }
                  if (stream?.max != null && parsed > stream!.max!) {
                    return 'Vượt ngưỡng tối đa ${stream.max}.';
                  }
                  return null;
                },
              ),
              _ => TextFormField(
                controller: textController,
                decoration: const InputDecoration(labelText: 'Giá trị gửi'),
                validator: (raw) =>
                    (raw ?? '').trim().isEmpty ? 'Không được để trống.' : null,
              ),
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Hủy'),
            ),
            FilledButton(
              onPressed: () {
                if (resolvedType == TemplateStreamType.boolean) {
                  Navigator.of(dialogContext).pop(boolVal);
                  return;
                }
                if (resolvedType == TemplateStreamType.enumType &&
                    enumOptions.isNotEmpty) {
                  Navigator.of(dialogContext).pop(selectedEnum);
                  return;
                }
                if (!formKey.currentState!.validate()) return;
                final text = textController.text.trim();
                Navigator.of(dialogContext).pop(
                  resolvedType == TemplateStreamType.number
                      ? num.parse(text)
                      : text,
                );
              },
              child: const Text('Xác nhận gửi'),
            ),
          ],
        ),
      ),
    ).whenComplete(textController.dispose);
  }

  DashboardDeviceRuntime _runtimeFromDetail(
    DeviceDetailSnapshot detail,
  ) => DashboardDeviceRuntime(
    deviceId: detail.id,
    deviceName: detail.name,
    ownerId: detail.ownerId,
    lifecycle: switch (detail.lifecycle) {
      DeviceLifecycle.registered => DeviceLifecycleState.registered,
      DeviceLifecycle.active => DeviceLifecycleState.active,
      DeviceLifecycle.suspended => DeviceLifecycleState.suspended,
      DeviceLifecycle.archived => DeviceLifecycleState.archived,
    },
    connectivity: switch (detail.connectivity) {
      DeviceConnectivity.online => DeviceConnectivityState.online,
      DeviceConnectivity.offline => DeviceConnectivityState.offline,
      DeviceConnectivity.unknown => DeviceConnectivityState.unknown,
    },
    maintenance: switch (detail.maintenance) {
      DeviceMaintenance.none => DeviceMaintenanceState.none,
      DeviceMaintenance.ota => DeviceMaintenanceState.ota,
    },
    credentialStatus: switch (detail.credentialStatus) {
      DeviceCredentialStatus.provisioning => DeviceCredentialState.provisioning,
      DeviceCredentialStatus.active => DeviceCredentialState.active,
      DeviceCredentialStatus.revocationPending =>
        DeviceCredentialState.revocationPending,
      DeviceCredentialStatus.revoked => DeviceCredentialState.revoked,
    },
    lastSeen: detail.lastSeen?.toUtc().toIso8601String(),
    snapshotAt: detail.snapshotAt.toUtc().toIso8601String(),
    streams: {
      for (final s in detail.templateSnapshot.streams)
        s.key: TelemetryStreamDescriptor(
          key: s.key,
          valueType: switch (s.type) {
            TemplateStreamType.number => TelemetryStreamValueType.number,
            TemplateStreamType.boolean => TelemetryStreamValueType.boolean,
            TemplateStreamType.string => TelemetryStreamValueType.stringValue,
            TemplateStreamType.enumType => TelemetryStreamValueType.enumValue,
          },
          unit: s.unit,
          min: s.min,
          max: s.max,
          writable: s.direction != TemplateStreamDirection.read,
        ),
    },
  );

  /// Điều hướng giữa màn DeviceDetail, Lịch sử/CSV stream và Chi tiết/Đối soát lệnh.
  @override
  Widget build(BuildContext context) {
    final detail = widget.state.detail;
    final historyStream = _openHistoryStream;
    if (historyStream != null && detail != null) {
      return ScopedTelemetryHistory(
        repository: _telemetry,
        workspaceId: widget.workspaceId,
        accountId: widget.accountId,
        device: _runtimeFromDetail(detail),
        initialStream: historyStream.key,
        cache: widget.cache,
        onToggleTheme: widget.onToggleTheme,
        onBack: () => setState(() => _openHistoryStream = null),
      );
    }

    final cmdScope = _openCommandScope;
    if (cmdScope != null && detail != null) {
      return TrackedCommandDetail(
        scope: cmdScope,
        deviceName: detail.name,
        tracker: _tracker,
        repository: _commands,
        canAcknowledge:
            widget.workspaceRole == 'ADMIN' ||
            detail.ownerId.toLowerCase() == widget.accountId.toLowerCase(),
        pendingRequestedValue: _sessionRequestedValues[cmdScope],
        retryBlockedReason: _currentPresenceBlockReason(),
        verifyRetryPreflight: () => _verifyDeviceCommandPreflight(
          cmdScope.deviceId,
          cmdScope.actuatorKey,
        ),
        onBack: () {
          setState(() => _openCommandScope = null);
          _scheduleResync();
        },
      );
    }

    return DeviceDetailScreen(
      state: widget.state,
      workspaceName: widget.workspaceName,
      workspaceRoleLabel: widget.workspaceRoleLabel,
      workspaceOperational: widget.workspaceOperational,
      switchableWorkspaces: widget.switchableWorkspaces,
      onBack: widget.onBack,
      onRefresh: () async {
        await widget.onRefresh();
        if (mounted) _scheduleResync();
      },
      onReconnectRealtime: widget.onReconnectRealtime,
      onSwitchWorkspace: widget.onSwitchWorkspace,
      onChangeWorkspace: widget.onChangeWorkspace,
      onLogout: widget.onLogout,
      onToggleTheme: widget.onToggleTheme,
      commandApiAvailable: true,
      presenceControlBlockReason: _currentPresenceBlockReason(),
      latestReadings: _latestReadings,
      actuatorSnapshots: _actuators,
      onOpenStreamHistory: (stream) =>
          setState(() => _openHistoryStream = stream),
      onSendCommand: _promptAndSendCommand,
      onOpenCommandDetail: detail == null
          ? null
          : (cap) {
              setState(() {
                _openCommandScope = (
                  accountId: widget.accountId,
                  workspaceId: widget.workspaceId,
                  deviceId: detail.id,
                  actuatorKey: cap.stream,
                );
              });
            },
    );
  }
}
