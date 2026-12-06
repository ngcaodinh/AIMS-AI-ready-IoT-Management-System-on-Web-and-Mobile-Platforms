import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/workspace_read_cache.dart';
import '../../auth/data/workspace_transport.dart';
import '../../commands/data/command_models.dart';
import '../../commands/data/http_command_repository.dart';
import '../../commands/data/pending_command_store.dart';
import '../../commands/presentation/tracked_command_detail.dart';
import '../../devices/data/device_detail_snapshot.dart';
import '../../devices/data/device_presence_snapshot.dart';
import '../../devices/data/device_realtime_client.dart';
import '../../devices/data/realtime_subscription_controller.dart';
import '../../telemetry/data/http_telemetry_repository.dart';
import '../../telemetry/data/telemetry_history_models.dart';
import '../../telemetry/presentation/scoped_telemetry_history.dart';
import '../data/dashboard_detail.dart';
import '../data/dashboard_list_item.dart';
import '../data/dashboard_runtime_models.dart';
import '../data/http_dashboard_repository.dart';
import 'dashboard_list_screen.dart';
import 'dashboard_list_state.dart';
import 'dashboard_screen.dart';
import 'dashboard_view_state.dart';

final class WorkspaceDashboardFlow extends StatefulWidget {
  /// Hiển thị dashboard trong cây auth để protected UI biến mất khi scope thay đổi.
  const WorkspaceDashboardFlow({
    super.key,
    required this.transport,
    required this.accountId,
    required this.workspaceId,
    required this.workspaceName,
    required this.cache,
    required this.onClose,
    this.isWorkspaceAdmin = false,
    this.pendingStore,
    this.onToggleTheme,
    this.createRealtimeTicket,
    this.realtimeClient,
    this.realtimeBackoffDelays,
  });

  final WorkspaceTransport transport;
  final String accountId;
  final String workspaceId;
  final String workspaceName;
  final bool isWorkspaceAdmin;
  final WorkspaceReadCache cache;
  final VoidCallback onClose;
  final PendingCommandStore? pendingStore;
  final VoidCallback? onToggleTheme;
  final Future<RealtimeTicketResponse> Function(String workspaceId)?
  createRealtimeTicket;
  final AppDeviceRealtimeClient? realtimeClient;
  final List<Duration>? realtimeBackoffDelays;

  /// Tạo state gắn vòng đời với đúng scope đã chọn.
  @override
  State<WorkspaceDashboardFlow> createState() => _WorkspaceDashboardFlowState();
}

final class _WorkspaceDashboardFlowState extends State<WorkspaceDashboardFlow>
    with WidgetsBindingObserver {
  late final _dashboards = HttpDashboardRepository(
    widget.transport,
    widget.accountId,
  );
  late final _telemetry = HttpTelemetryRepository(widget.transport);
  late final _commands = HttpCommandRepository(widget.transport);
  late final _tracker = CommandIntentTracker(
    _commands,
    widget.pendingStore ?? const SecurePendingCommandStore(),
  );
  final _monotonicClock = Stopwatch()..start();
  DashboardListPhase _listPhase = DashboardListPhase.loading;
  List<DashboardListItem> _items = const [];
  final _listCursors = <String>{};
  String? _cursor;
  String? _listSync;
  DashboardListItem? _selected;
  DashboardViewState? _detail;
  ({DashboardDeviceRuntime device, String stream})? _history;
  ({DashboardDeviceRuntime device, PendingCommandScope scope})? _command;
  int _generation = 0;
  int _authGeneration = 0;
  int _recoveryGeneration = 0;
  RealtimeSubscriptionController? _wsController;
  CoalescedPostAckSync? _postAckSync;
  bool _wsSubscribed = false;
  int _commandRefreshNonce = 0;
  int _telemetryRefreshNonce = 0;
  final _trackedCommandIds = <String>{};
  final _presenceGates = <String, DevicePresenceGateState>{};
  final _sessionRequestedValues = <PendingCommandScope, Object>{};
  final _pendingDeviceResyncs = <String>{};
  final _inflightDeviceResyncs = <String>{};
  final _deviceRevisions = <String, int>{};
  Timer? _freshWindowTimer;

  /// Bắt đầu GET danh sách trong scope vừa được xác nhận và lắng nghe vòng đời nền OS.
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_loadList());
  }

  /// Xóa readiness điều khiển khi app vào nền hoặc quay lại foreground và nạp lại snapshot mới.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _clearAllPresenceReadiness(nextWsReady: false, bumpRecovery: true);
      return;
    }
    if (state == AppLifecycleState.resumed) {
      _clearAllPresenceReadiness(nextWsReady: false, bumpRecovery: true);
      final selected = _selected;
      if (selected != null) {
        unawaited(_loadDetail(selected));
      }
    }
  }

  /// Reset toàn bộ gate và cache khi workspace hoặc tài khoản thay đổi.
  @override
  void didUpdateWidget(covariant WorkspaceDashboardFlow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.workspaceId != widget.workspaceId ||
        oldWidget.accountId != widget.accountId) {
      _authGeneration += 1;
      _stopRealtime();
      _presenceGates.clear();
      _sessionRequestedValues.clear();
      _trackedCommandIds.clear();
      _deviceRevisions.clear();
      unawaited(_loadList());
    }
  }

  /// Dừng kết nối WS và bộ đếm gộp refetch khi rời scope dashboard hiện tại.
  void _stopRealtime({bool notify = true}) {
    _wsSubscribed = false;
    _freshWindowTimer?.cancel();
    _freshWindowTimer = null;
    _pendingDeviceResyncs.clear();
    _inflightDeviceResyncs.clear();
    _clearAllPresenceReadiness(
      nextWsReady: false,
      bumpRecovery: true,
      notify: notify,
    );
    _postAckSync?.dispose();
    _postAckSync = null;
    final ws = _wsController;
    _wsController = null;
    if (ws != null) {
      unawaited(ws.dispose());
    }
  }

  /// Xóa ledger snapshot và đóng kết nối WS khi authority của màn không còn hiện hành.
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stopRealtime(notify: false);
    _commands.clear();
    super.dispose();
  }

  /// Phân vùng cache theo đúng account/workspace và loại tài nguyên.
  WorkspaceCacheKey _cacheKey(Object resource) => (
    account: widget.accountId.toLowerCase(),
    workspace: widget.workspaceId.toLowerCase(),
    resource: resource,
  );

  /// Chặn kết quả của yêu cầu cũ sau khi đóng hoặc chuyển tài nguyên.
  bool _current(int generation) => mounted && generation == _generation;

  /// Tải hoặc phân trang danh sách; chỉ dùng cache khi lỗi mạng.
  Future<void> _loadList({bool more = false}) async {
    final cursor = more ? _cursor : null;
    if (more && (cursor == null || _listPhase != DashboardListPhase.ready))
      return;
    final generation = ++_generation;
    setState(() {
      _listPhase = more
          ? DashboardListPhase.loadingMore
          : DashboardListPhase.loading;
      if (!more) {
        _items = const [];
        _cursor = null;
        _listCursors.clear();
      }
    });
    final key = _cacheKey('dashboard-list');
    try {
      final page = await _dashboards.listDashboards(
        widget.workspaceId,
        cursor: cursor,
      );
      if (!_current(generation)) return;
      if (page.nextCursor case final next?) {
        if (!_listCursors.add(next))
          throw const WorkspaceFailure('CURSOR_INVALID', status: 400);
      }
      final merged = <String, DashboardListItem>{
        for (final item in [..._items, ...page.items])
          item.id.toLowerCase(): item,
      }.values.toList();
      widget.cache.put(key, List<DashboardListItem>.unmodifiable(merged));
      setState(() {
        _items = merged;
        _cursor = page.nextCursor;
        _listPhase = DashboardListPhase.ready;
        _listSync = DateTime.now().toUtc().toIso8601String();
      });
    } catch (error) {
      if (!_current(generation)) return;
      final phase = switch (error) {
        WorkspaceFailure(status: 401) ||
        WorkspaceFailure(
          code: 'CONTEXT_CHANGED',
        ) => DashboardListPhase.authRequired,
        WorkspaceFailure(status: 403 || 404) =>
          DashboardListPhase.permissionDenied,
        WorkspaceFailure(status: 503) ||
        WorkspaceFailure(
          code: 'NETWORK_UNAVAILABLE',
        ) => DashboardListPhase.offline,
        WorkspaceFailure(code: 'CURSOR_INVALID') =>
          DashboardListPhase.staleCursor,
        _ => DashboardListPhase.error,
      };
      if (phase == DashboardListPhase.permissionDenied ||
          phase == DashboardListPhase.authRequired) {
        widget.cache.removeScope(key.account, key.workspace);
      }
      final cached = phase == DashboardListPhase.offline
          ? widget.cache.get<List<DashboardListItem>>(key)
          : null;
      setState(() {
        _listPhase = phase;
        _items =
            cached?.value ??
            (phase == DashboardListPhase.staleCursor ? _items : const []);
        _listSync = cached?.syncedAt;
        _cursor = null;
      });
    }
  }

  /// Tạo snapshot hiển thị dashboard từ các nguồn REST đã được kiểm.
  DashboardViewState _view(
    DashboardListItem item,
    DashboardSyncPhase phase, {
    bool realtimeConnected = false,
    DashboardReadResult? result,
    Map<String, DashboardDeviceRuntime> devices = const {},
    Set<DashboardBinding> denied = const {},
    Map<String, DashboardChartRuntime> charts = const {},
    String? syncedAt,
    Map<String, ActuatorCommandSnapshot> actuators = const {},
  }) => DashboardViewState(
    generation: _generation,
    workspaceId: widget.workspaceId,
    workspaceName: widget.workspaceName,
    dashboardId: item.id,
    syncPhase: phase,
    realtimeConnected: realtimeConnected,
    readResult: result,
    devicesById: devices,
    deniedBindings: denied,
    chartsByWidgetId: charts,
    lastSyncedAt: syncedAt,
    actuatorSnapshots: actuators,
  );

  /// Gom danh sách tài nguyên WS duy nhất gồm `DASHBOARD`, các `DEVICE` bind và `COMMAND` đã biết.
  List<RealtimeResourceRef> _desiredResources(DashboardDetail detail) =>
      dedupeRealtimeResources([
        RealtimeResourceRef(
          resourceType: RealtimeResourceType.dashboard,
          resourceId: detail.id,
        ),
        for (final id in {
          for (final w in detail.widgets) w.binding.deviceId.toLowerCase(),
        }..removeWhere((s) => s.isEmpty))
          RealtimeResourceRef(
            resourceType: RealtimeResourceType.device,
            resourceId: id,
          ),
        for (final cmdId in _trackedCommandIds)
          RealtimeResourceRef(
            resourceType: RealtimeResourceType.command,
            resourceId: cmdId,
          ),
      ]);

  /// Tải detail và gom từng device một lần; khi đã nối WS sẽ mở subscribe/ACK trước khi mở điều khiển.
  Future<void> _loadDetail(DashboardListItem item) async {
    _stopRealtime();
    final generation = ++_generation;
    final key = _cacheKey(('dashboard', item.id.toLowerCase()));
    setState(() {
      _selected = item;
      _detail = _view(item, DashboardSyncPhase.loading);
    });
    try {
      final snapshot = await _fetchDashboardBundle(item, generation);
      if (!_current(generation) || snapshot == null) return;
      final hasRealtime =
          widget.createRealtimeTicket != null && widget.realtimeClient != null;
      if (snapshot.result is! DashboardDetail || !hasRealtime) {
        setState(
          () => _detail = _view(
            item,
            DashboardSyncPhase.partialSync,
            result: snapshot.result,
            devices: snapshot.devices,
            denied: snapshot.denied,
            charts: snapshot.charts,
            syncedAt: snapshot.syncedAt,
            actuators: snapshot.actuators,
          ),
        );
        return;
      }

      // Khóa điều khiển trong pha SYNCING cho tới khi `subscribe.ack` + refetch hậu ACK kết thúc sạch.
      final detailDto = snapshot.result as DashboardDetail;
      setState(
        () => _detail = _view(
          item,
          DashboardSyncPhase.syncing,
          realtimeConnected: false,
          result: detailDto,
          devices: snapshot.devices,
          denied: snapshot.denied,
          charts: snapshot.charts,
          syncedAt: snapshot.syncedAt,
          actuators: snapshot.actuators,
        ),
      );
      _startDashboardRealtime(item, detailDto, generation);
    } catch (error) {
      if (!_current(generation)) return;
      final phase = switch (error) {
        WorkspaceFailure(status: 401 || 403) ||
        WorkspaceFailure(
          code: 'CONTEXT_CHANGED',
        ) => DashboardSyncPhase.authRequired,
        WorkspaceFailure(status: 404) => DashboardSyncPhase.notFound,
        WorkspaceFailure(status: 503) ||
        WorkspaceFailure(
          code: 'NETWORK_UNAVAILABLE',
        ) => DashboardSyncPhase.offline,
        _ => DashboardSyncPhase.error,
      };
      if (phase == DashboardSyncPhase.authRequired ||
          phase == DashboardSyncPhase.notFound)
        widget.cache.remove(key);
      final cached = phase == DashboardSyncPhase.offline
          ? widget.cache.get<DashboardReadResult>(key)
          : null;
      setState(
        () => _detail = _view(
          item,
          phase,
          result: cached?.value,
          syncedAt: cached?.syncedAt,
        ),
      );
    }
  }

  /// Tải đồng bộ một vòng đầy đủ Dashboard + Devices + Charts + Pending Commands từ REST.
  Future<
    ({
      DashboardReadResult result,
      Map<String, DashboardDeviceRuntime> devices,
      Set<DashboardBinding> denied,
      Map<String, DashboardChartRuntime> charts,
      String? syncedAt,
      Map<String, ActuatorCommandSnapshot> actuators,
    })?
  >
  _fetchDashboardBundle(DashboardListItem item, int generation) async {
    final key = _cacheKey(('dashboard', item.id.toLowerCase()));
    final result = await _dashboards.getDashboard(widget.workspaceId, item.id);
    if (!_current(generation)) return null;
    widget.cache.put(key, result);
    if (result is! DashboardDetail) {
      return (
        result: result,
        devices: const <String, DashboardDeviceRuntime>{},
        denied: const <DashboardBinding>{},
        charts: const <String, DashboardChartRuntime>{},
        syncedAt: null,
        actuators: const <String, ActuatorCommandSnapshot>{},
      );
    }

    final now = DateTime.now().toUtc();
    final devices = <String, DashboardDeviceRuntime>{};
    final deniedDevices = <String>{};
    final boundStreamsByDevice = <String, Set<String>>{};
    for (final tile in result.widgets) {
      final devId = tile.binding.deviceId.toLowerCase();
      final streamKey = tile.binding.stream;
      if (streamKey != null && tile.type != DashboardWidgetType.chart) {
        boundStreamsByDevice
            .putIfAbsent(devId, () => <String>{})
            .add(streamKey);
      }
    }
    final ids = {
      for (final tile in result.widgets) tile.binding.deviceId.toLowerCase(),
    };
    await Future.wait(
      ids.map(
        /// Tải metadata riêng từng device, probe presence v1/v2 no-store và latest telemetry RAW.
        (id) async {
          try {
            final runtime = await _loadHydratedDevice(
              id,
              boundStreamsByDevice[id] ?? const <String>{},
              now,
              generation,
            );
            if (runtime != null) devices[id] = runtime;
          } on WorkspaceFailure catch (failure) {
            if (failure.status == 403 || failure.status == 404)
              deniedDevices.add(id);
          } on FormatException {
            // Thiết bị trả metadata sai không được dùng làm authority cho binding.
          }
        },
      ),
    );
    _rescheduleFreshWindowTimer();
    if (!_current(generation)) return null;
    final denied = <DashboardBinding>{
      for (final tile in result.widgets)
        if (deniedDevices.contains(tile.binding.deviceId.toLowerCase()) ||
            (tile.binding.stream != null &&
                (devices[tile.binding.deviceId.toLowerCase()]?.streams
                        .containsKey(tile.binding.stream) ==
                    false)))
          tile.binding,
    };

    final charts = <String, DashboardChartRuntime>{};
    final actuators = <String, ActuatorCommandSnapshot>{};
    final actuatorScopes = <PendingCommandScope>{};
    for (final tile in result.widgets) {
      if (!denied.contains(tile.binding) &&
          (tile.type == DashboardWidgetType.switchControl ||
              tile.type == DashboardWidgetType.button)) {
        final scope = _commandScope(
          tile,
          devices[tile.binding.deviceId.toLowerCase()],
        );
        if (scope != null) actuatorScopes.add(scope);
      }
    }
    final queries =
        <
          (
            String,
            String,
            DashboardChartResolution,
            DashboardChartAggregate?,
            int,
          ),
          Future<DashboardChartRuntime>
        >{};
    await Future.wait([
      for (final scope in actuatorScopes) _restoreActuator(scope, actuators),
      ...result.widgets.map(
        /// Gom CHART trùng binding và filter vào cùng một request chain.
        (tile) async {
          if (tile.type != DashboardWidgetType.chart ||
              denied.contains(tile.binding))
            return;
          final device = devices[tile.binding.deviceId.toLowerCase()];
          final stream = tile.binding.stream;
          if (device == null ||
              stream == null ||
              device.streams[stream]?.supportsNumericAggregate != true) {
            charts[tile.id] = const DashboardChartRuntime(
              status: WidgetDataStatus.unavailable,
            );
            return;
          }
          final chart = tile.config is DashboardChartConfig
              ? tile.config as DashboardChartConfig
              : null;
          final resolution =
              chart?.resolution ?? DashboardChartResolution.minute;
          final queryKey = (
            device.deviceId,
            stream,
            resolution,
            resolution == DashboardChartResolution.raw
                ? null
                : chart?.aggregate ?? DashboardChartAggregate.avg,
            chart?.windowSeconds ?? 3600,
          );
          charts[tile.id] = await queries.putIfAbsent(
            queryKey,

            /// Khởi tạo truy vấn chart duy nhất với cùng mốc UTC snapshot.
            () => _chart(device.deviceId, stream, chart, now, generation),
          );
        },
      ),
    ]);
    if (!_current(generation)) return null;
    return (
      result: result,
      devices: devices,
      denied: denied,
      charts: charts,
      syncedAt: now.toIso8601String(),
      actuators: actuators,
    );
  }

  /// Khởi tạo phiên WS subscribe/ACK + coalesced refetch cho dashboard đang mở.
  void _startDashboardRealtime(
    DashboardListItem item,
    DashboardDetail initialDetail,
    int generation,
  ) {
    final ticketCreator = widget.createRealtimeTicket;
    final client = widget.realtimeClient;
    if (ticketCreator == null || client == null) return;

    final postAckSync = CoalescedPostAckSync(
      runFetch: () async {
        final bundle = await _fetchDashboardBundle(item, generation);
        if (!_current(generation) || bundle == null) return;
        setState(() {
          final currentReady = _wsSubscribed;
          _detail = _view(
            item,
            currentReady
                ? DashboardSyncPhase.syncing
                : DashboardSyncPhase.realtimeDisconnected,
            realtimeConnected: false,
            result: bundle.result,
            devices: bundle.devices,
            denied: bundle.denied,
            charts: bundle.charts,
            syncedAt: bundle.syncedAt,
            actuators: bundle.actuators,
          );
          if (bundle.result is DashboardDetail) {
            _wsController?.setResources(
              _desiredResources(bundle.result as DashboardDetail),
            );
          }
        });
      },
      onPhaseChanged: (syncing) {
        if (!_current(generation)) return;
        final currentDetail = _detail;
        if (currentDetail == null) return;
        if (!syncing && _wsSubscribed) {
          setState(() {
            _detail = DashboardViewState(
              generation: _generation,
              workspaceId: widget.workspaceId,
              workspaceName: widget.workspaceName,
              dashboardId: currentDetail.dashboardId,
              syncPhase: DashboardSyncPhase.ready,
              realtimeConnected: true,
              readResult: currentDetail.readResult,
              deniedBindings: currentDetail.deniedBindings,
              devicesById: currentDetail.devicesById,
              chartsByWidgetId: currentDetail.chartsByWidgetId,
              actuatorSnapshots: currentDetail.actuatorSnapshots,
              lastSyncedAt: currentDetail.lastSyncedAt,
            );
          });
        }
      },
    );
    _postAckSync = postAckSync;

    final controller = RealtimeSubscriptionController(
      workspaceId: widget.workspaceId,
      contextGeneration: generation,
      createTicket: ticketCreator,
      realtimeClient: client,
      initialResources: _desiredResources(initialDetail),
      backoffDelays:
          widget.realtimeBackoffDelays ??
          const [
            Duration(milliseconds: 250),
            Duration(milliseconds: 500),
            Duration(milliseconds: 1000),
          ],
      onSubscribed: (resources, isInitialForSocket, isReconnect) {
        if (!_current(generation)) return;
        if (isInitialForSocket) {
          _wsSubscribed = true;
          for (final entry in _presenceGates.entries.toList()) {
            _presenceGates[entry.key] = entry.value.withWsReady(true);
          }
          postAckSync.requestSync();
          return;
        }
        // Khi subscribe bổ sung `COMMAND` vừa mở trên `TrackedCommandDetail`, refetch command hậu ACK ngay.
        if (resources.any(
          (ref) => ref.resourceType == RealtimeResourceType.command,
        )) {
          setState(() => _commandRefreshNonce += 1);
        }
      },
      onInvalidation: (event) {
        if (!_current(generation)) return;
        postAckSync.notifyInvalidation();
        switch (event) {
          case AppRealtimeFrameEvent(:final frame):
            final devId = frame.resourceId.toLowerCase();
            final gate = _gateFor(devId);
            final decision = gate.applyWsTransition(
              eventAuthGeneration: _authGeneration,
              eventWorkspaceId: frame.workspaceId,
              eventDeviceId: frame.resourceId,
              eventId: frame.eventId,
              revision: frame.revision,
              to: frame.connectivityTo,
              lastSeenUtc: frame.lastSeen?.toUtc().toIso8601String(),
            );
            _presenceGates[devId] = decision.state;
            if (decision.outcome == PresenceWsOutcome.applied ||
                decision.shouldRefetchSnapshot) {
              _publishGateProjectionForDevice(devId);
              _scheduleDeviceResync(item, devId, generation);
            }
          case AppRealtimeInvalidationEvent(:final message):
            switch (message) {
              case RealtimeDashboardConfigUpdatedMessage():
                if (message.resourceId.toLowerCase() != item.id.toLowerCase()) {
                  return;
                }
                if (message.changeKind == 'DELETED') {
                  _stopRealtime();
                  widget.cache.remove(
                    _cacheKey(('dashboard', item.id.toLowerCase())),
                  );
                  setState(() {
                    _items = _items
                        .where(
                          (d) => d.id.toLowerCase() != item.id.toLowerCase(),
                        )
                        .toList();
                    _detail = _view(
                      item,
                      DashboardSyncPhase.notFound,
                      realtimeConnected: false,
                      result: _detail?.readResult,
                    );
                  });
                  return;
                }
                postAckSync.requestSync();
              case RealtimeDeviceUpdatedMessage():
                final devId = message.resourceId.toLowerCase();
                final prevRev = _deviceRevisions[devId] ?? 0;
                if (message.revision <= prevRev) return;
                _deviceRevisions[devId] = message.revision;
                _scheduleDeviceResync(item, devId, generation);
              case RealtimeTelemetryStoredMessage():
                // telemetry.stored đã được `BoundedEventIdDeduper` khử trùng theo `eventId`; luôn refetch telemetry.
                setState(() => _telemetryRefreshNonce += 1);
                unawaited(
                  _refreshTelemetryChartsForDevice(
                    item,
                    message.resourceId.toLowerCase(),
                    generation,
                  ),
                );
              case RealtimeCommandUpdatedMessage():
                unawaited(
                  _handleCommandUpdatedEvent(
                    item,
                    message.rawPayload,
                    generation,
                  ),
                );
                setState(() => _commandRefreshNonce += 1);
            }
          case AppRealtimeAuthenticatedEvent():
          case AppRealtimeControlEvent():
          case AppRealtimeClosedEvent():
            break;
        }
      },
      onDisconnected: ({required failed, closeCode, errorCode}) {
        if (!_current(generation)) return;
        _wsSubscribed = false;
        _clearAllPresenceReadiness(nextWsReady: false, bumpRecovery: true);
        final currentDetail = _detail;
        if (currentDetail == null) return;
        setState(() {
          _detail = DashboardViewState(
            generation: _generation,
            workspaceId: widget.workspaceId,
            workspaceName: widget.workspaceName,
            dashboardId: currentDetail.dashboardId,
            syncPhase: DashboardSyncPhase.realtimeDisconnected,
            realtimeConnected: false,
            readResult: currentDetail.readResult,
            deniedBindings: currentDetail.deniedBindings,
            devicesById: currentDetail.devicesById,
            chartsByWidgetId: currentDetail.chartsByWidgetId,
            actuatorSnapshots: currentDetail.actuatorSnapshots,
            lastSyncedAt: currentDetail.lastSyncedAt,
          );
        });
      },
      onPolicyClose: (reason) {
        if (!_current(generation)) return;
        _stopRealtime();
        widget.cache.removeScope(
          widget.accountId.toLowerCase(),
          widget.workspaceId.toLowerCase(),
        );
        final currentDetail = _detail;
        if (currentDetail == null) return;
        setState(() {
          _detail = _view(
            item,
            DashboardSyncPhase.authRequired,
            realtimeConnected: false,
          );
        });
      },
    );
    _wsController = controller;
    controller.start();
  }

  /// Đọc hoặc khởi tạo gate presence cho thiết bị trong context hiện hành.
  DevicePresenceGateState _gateFor(String deviceId) {
    final devKey = deviceId.toLowerCase();
    return _presenceGates.putIfAbsent(
      devKey,
      () => DevicePresenceGateState(
        authGeneration: _authGeneration,
        workspaceId: widget.workspaceId,
        deviceId: devKey,
        recoveryGeneration: _recoveryGeneration,
        wsReady: _wsSubscribed,
      ),
    );
  }

  /// Xóa readiness điều khiển của mọi thiết bị trong RAM và cập nhật UI ngay lập tức.
  void _clearAllPresenceReadiness({
    bool? nextWsReady,
    bool bumpRecovery = false,
    bool notify = true,
  }) {
    if (bumpRecovery) _recoveryGeneration += 1;
    for (final entry in _presenceGates.entries.toList()) {
      _presenceGates[entry.key] = entry.value.clearReadiness(
        nextWsReady: nextWsReady,
        bumpRecoveryGeneration: bumpRecovery,
      );
    }
    _freshWindowTimer?.cancel();
    _freshWindowTimer = null;
    final current = _detail;
    if (!notify || !mounted || current == null || current.devicesById.isEmpty) {
      return;
    }
    final lockedDevices = <String, DashboardDeviceRuntime>{
      for (final entry in current.devicesById.entries)
        entry.key: _projectGateOntoRuntime(entry.value, _gateFor(entry.key)),
    };
    setState(() {
      _detail = DashboardViewState(
        generation: _generation,
        workspaceId: widget.workspaceId,
        workspaceName: widget.workspaceName,
        dashboardId: current.dashboardId,
        syncPhase: current.syncPhase,
        realtimeConnected: nextWsReady == false
            ? false
            : current.realtimeConnected,
        readResult: current.readResult,
        deniedBindings: current.deniedBindings,
        devicesById: lockedDevices,
        chartsByWidgetId: current.chartsByWidgetId,
        actuatorSnapshots: current.actuatorSnapshots,
        lastSyncedAt: current.lastSyncedAt,
      );
    });
  }

  /// Ánh xạ trạng thái DevicePresenceGateState sang `DashboardDeviceRuntime` fail-closed.
  DashboardDeviceRuntime _projectGateOntoRuntime(
    DashboardDeviceRuntime base,
    DevicePresenceGateState gate,
  ) {
    final snap = gate.snapshot;
    final blockReason = gate
        .evaluateControlReadiness(
          currentElapsed: _monotonicClock.elapsed,
          credentialStatus: _toDetailCredential(base.credentialStatus),
          maintenanceOverride: _toDetailMaintenance(base.maintenance),
          lifecycleOverride: _toDetailLifecycle(base.lifecycle),
          connectivityOverride:
              snap?.connectivity ?? _toDetailConnectivity(base.connectivity),
        )
        .blockMessage;
    final clockStatus =
        snap == null ||
            gate.clockSnapshotInvalidated ||
            gate.requiresSnapshotRefetch ||
            !snap.hasClockProjection
        ? DeviceClockStatus.unknown
        : (snap.isExactClockSynced
              ? DeviceClockStatus.synced
              : (snap.clockStatus == null
                    ? DeviceClockStatus.unknown
                    : DeviceClockStatus.unsynced));
    return base.copyWith(
      lifecycle: snap == null ? null : _toRuntimeLifecycle(snap.lifecycle),
      connectivity: snap == null
          ? null
          : _toRuntimeConnectivity(snap.connectivity),
      lastSeen: snap?.lastSeen,
      presenceVersion: snap?.presenceVersion,
      clockStatus: clockStatus,
      presenceControlBlockReason: blockReason,
      clearPresenceControlBlockReason: blockReason == null,
    );
  }

  /// Chiếu lại trạng thái gate hiện có cho một thiết bị mà không chờ vòng HTTP kế tiếp.
  void _publishGateProjectionForDevice(String deviceId) {
    final current = _detail;
    final devKey = deviceId.toLowerCase();
    final existing = current?.devicesById[devKey];
    if (current == null || existing == null) return;
    final updated = Map<String, DashboardDeviceRuntime>.from(
      current.devicesById,
    )..[devKey] = _projectGateOntoRuntime(existing, _gateFor(devKey));
    setState(() {
      _detail = DashboardViewState(
        generation: _generation,
        workspaceId: widget.workspaceId,
        workspaceName: widget.workspaceName,
        dashboardId: current.dashboardId,
        syncPhase: current.syncPhase,
        realtimeConnected: current.realtimeConnected,
        readResult: current.readResult,
        deniedBindings: current.deniedBindings,
        devicesById: updated,
        chartsByWidgetId: current.chartsByWidgetId,
        actuatorSnapshots: current.actuatorSnapshots,
        lastSyncedAt: current.lastSyncedAt,
      );
    });
  }

  /// Đọc thiết bị, `/devices/{id}/presence` no-store (fenced) và điểm RAW mới nhất cho widget bind.
  Future<DashboardDeviceRuntime?> _loadHydratedDevice(
    String deviceId,
    Set<String> boundStreams,
    DateTime now,
    int generation,
  ) async {
    final base = await _dashboards.getDeviceRuntime(
      widget.workspaceId,
      deviceId,
    );
    if (!_current(generation)) return null;
    return _hydrateDeviceRuntime(base, boundStreams, now, generation);
  }

  /// Thực hiện read scoped no-store `/devices/{id}/presence` + RAW telemetry trên `DashboardDeviceRuntime`.
  Future<DashboardDeviceRuntime?> _hydrateDeviceRuntime(
    DashboardDeviceRuntime base,
    Set<String> boundStreams,
    DateTime now,
    int generation,
  ) async {
    final devKey = base.deviceId.toLowerCase();
    // Ghi nhận wsReady trước await vào gate hiện hành để nếu WS ngắt giữa chừng sẽ bump recoveryGeneration.
    final initialGate = _gateFor(devKey).withWsReady(_wsSubscribed);
    _presenceGates[devKey] = initialGate;
    final fetchAuthGen = _authGeneration;
    final fetchRecoveryGen = initialGate.recoveryGeneration;
    try {
      final presenceSnap = await fetchDevicePresenceSnapshot(
        widget.transport,
        widget.workspaceId,
        base.deviceId,
        clock: _monotonicClock,
      );
      if (!_current(generation)) return null;
      // Áp dụng kết quả vào gate hiện tại và kiểm tra lại trạng thái subscription sau await.
      var currentGate = _gateFor(devKey).withWsReady(_wsSubscribed);
      final applied = currentGate.applySnapshot(
        presenceSnap,
        fetchAuthGeneration: fetchAuthGen,
        fetchWorkspaceId: widget.workspaceId,
        fetchDeviceId: devKey,
        fetchRecoveryGeneration: fetchRecoveryGen,
      );
      currentGate = applied.state;
      if (applied.outcome == PresenceSnapshotOutcome.foreignRejected) {
        currentGate = currentGate.clearReadiness(nextWsReady: _wsSubscribed);
      }
      _presenceGates[devKey] = currentGate;
    } on Exception {
      if (!_current(generation)) return null;
      _presenceGates[devKey] = _gateFor(devKey)
          .withWsReady(_wsSubscribed)
          .clearReadiness(nextWsReady: _wsSubscribed);
    }

    var latestByStream = base.latestByStream;
    if (boundStreams.isNotEmpty) {
      final loaded = await _dashboards.loadLatestReadings(
        widget.workspaceId,
        base,
        boundStreams,
        telemetry: _telemetry,
        nowUtc: now,
      );
      if (!_current(generation)) return null;
      if (loaded.isNotEmpty) {
        latestByStream = {...latestByStream, ...loaded};
      }
    }
    final finalGate = _gateFor(devKey).withWsReady(_wsSubscribed);
    _presenceGates[devKey] = finalGate;
    return _projectGateOntoRuntime(
      base.copyWith(latestByStream: latestByStream),
      finalGate,
    );
  }

  /// Gộp nhịp resync trên một thiết bị khi WS báo transition hoặc gap/inconsistent.
  void _scheduleDeviceResync(
    DashboardListItem item,
    String deviceId,
    int generation,
  ) {
    final devKey = deviceId.toLowerCase();
    if (_inflightDeviceResyncs.contains(devKey)) {
      _pendingDeviceResyncs.add(devKey);
      return;
    }
    _inflightDeviceResyncs.add(devKey);
    unawaited(() async {
      try {
        while (_current(generation)) {
          _pendingDeviceResyncs.remove(devKey);
          await _refreshDeviceOnly(item, devKey, generation);
          if (!_pendingDeviceResyncs.contains(devKey)) break;
        }
      } finally {
        _inflightDeviceResyncs.remove(devKey);
      }
    }());
  }

  /// Lên lịch tự động khóa lại control ngay khi cửa sổ tươi 0..30s của `lastSeen` hết hạn.
  void _rescheduleFreshWindowTimer() {
    _freshWindowTimer?.cancel();
    _freshWindowTimer = null;
    Duration? earliest;
    final nowElapsed = _monotonicClock.elapsed;
    for (final gate in _presenceGates.values) {
      final snap = gate.snapshot;
      if (snap == null ||
          gate.clockSnapshotInvalidated ||
          gate.requiresSnapshotRefetch ||
          !snap.isExactClockSynced) {
        continue;
      }
      final rem = snap.remainingFreshWindowAt(nowElapsed);
      if (rem != null && (earliest == null || rem < earliest)) {
        earliest = rem;
      }
    }
    if (earliest == null) return;
    _freshWindowTimer = Timer(
      earliest + const Duration(milliseconds: 50),

      /// Đánh dấu hết hạn cửa sổ tươi ngay khi đồng hồ đơn điệu vượt quá 30 giây.
      () {
        if (!mounted) return;
        final current = _detail;
        if (current == null) return;
        final updated = <String, DashboardDeviceRuntime>{
          for (final entry in current.devicesById.entries)
            entry.key: _projectGateOntoRuntime(
              entry.value,
              _gateFor(entry.key),
            ),
        };
        setState(() {
          _detail = DashboardViewState(
            generation: _generation,
            workspaceId: widget.workspaceId,
            workspaceName: widget.workspaceName,
            dashboardId: current.dashboardId,
            syncPhase: current.syncPhase,
            realtimeConnected: current.realtimeConnected,
            readResult: current.readResult,
            deniedBindings: current.deniedBindings,
            devicesById: updated,
            chartsByWidgetId: current.chartsByWidgetId,
            actuatorSnapshots: current.actuatorSnapshots,
            lastSyncedAt: current.lastSyncedAt,
          );
        });
        _rescheduleFreshWindowTimer();
      },
    );
  }

  /// Làm mới runtime cho một thiết bị cụ thể khi có `device.presence.changed` hoặc `device.updated`.
  Future<void> _refreshDeviceOnly(
    DashboardListItem item,
    String deviceId,
    int generation,
  ) async {
    try {
      final readResult = _detail?.readResult;
      final boundStreams = <String>{
        if (readResult is DashboardDetail)
          for (final tile in readResult.widgets)
            if (tile.binding.deviceId.toLowerCase() == deviceId.toLowerCase() &&
                tile.binding.stream != null &&
                tile.type != DashboardWidgetType.chart)
              tile.binding.stream!,
      };
      final latestDevice = await _loadHydratedDevice(
        deviceId,
        boundStreams,
        DateTime.now().toUtc(),
        generation,
      );
      if (!_current(generation) || latestDevice == null) return;
      final current = _detail;
      if (current == null || current.dashboardId != item.id) return;
      final updatedDevices = Map<String, DashboardDeviceRuntime>.from(
        current.devicesById,
      )..[deviceId.toLowerCase()] = latestDevice;
      setState(() {
        _detail = DashboardViewState(
          generation: _generation,
          workspaceId: widget.workspaceId,
          workspaceName: widget.workspaceName,
          dashboardId: current.dashboardId,
          syncPhase: current.syncPhase,
          realtimeConnected: current.realtimeConnected,
          readResult: current.readResult,
          deniedBindings: current.deniedBindings,
          devicesById: updatedDevices,
          chartsByWidgetId: current.chartsByWidgetId,
          actuatorSnapshots: current.actuatorSnapshots,
          lastSyncedAt: DateTime.now().toUtc().toIso8601String(),
        );
      });
      _rescheduleFreshWindowTimer();
    } on Exception {
      // Giữ nguyên state hiện hành nếu HTTP reload riêng thiết bị gặp lỗi tạm thời.
    }
  }

  /// Cập nhật `actuatorSnapshots` ngay khi WS `command.updated` hoàn tất GET mới nhất.
  Future<void> _handleCommandUpdatedEvent(
    DashboardListItem item,
    Map<String, Object?> payload,
    int generation,
  ) async {
    try {
      final cmd = await _commands.refreshOnInvalidation(
        widget.workspaceId,
        payload,
      );
      if (!_current(generation) || cmd == null) return;
      final current = _detail;
      if (current == null || current.dashboardId != item.id) return;
      final key = actuatorSnapshotKey(cmd.deviceId, cmd.actuatorKey);
      final existing = current.actuatorSnapshots[key];
      final updatedActuators = Map<String, ActuatorCommandSnapshot>.from(
        current.actuatorSnapshots,
      );
      updatedActuators[key] = ActuatorCommandSnapshot(
        deviceId: cmd.deviceId,
        actuatorKey: cmd.actuatorKey,
        activeCommand: cmd,
        pendingDescriptor: existing?.pendingDescriptor,
      );
      setState(() {
        _detail = DashboardViewState(
          generation: _generation,
          workspaceId: widget.workspaceId,
          workspaceName: widget.workspaceName,
          dashboardId: current.dashboardId,
          syncPhase: current.syncPhase,
          realtimeConnected: current.realtimeConnected,
          readResult: current.readResult,
          deniedBindings: current.deniedBindings,
          devicesById: current.devicesById,
          chartsByWidgetId: current.chartsByWidgetId,
          actuatorSnapshots: updatedActuators,
          lastSyncedAt: current.lastSyncedAt,
        );
      });
    } on Exception {
      // Giữ snapshot cũ nếu command GET hậu invalidation lỗi tạm thời.
    }
  }

  /// Refetch các CHART widget gắn với `deviceId` ngay khi nhận `telemetry.stored` hợp lệ.
  Future<void> _refreshTelemetryChartsForDevice(
    DashboardListItem item,
    String deviceId,
    int generation,
  ) async {
    final current = _detail;
    final readResult = current?.readResult;
    if (current == null || readResult is! DashboardDetail) return;
    final matchingCharts = readResult.widgets.where(
      (tile) =>
          tile.type == DashboardWidgetType.chart &&
          tile.binding.deviceId.toLowerCase() == deviceId.toLowerCase() &&
          !current.deniedBindings.contains(tile.binding),
    );
    if (matchingCharts.isEmpty) return;
    final updatedCharts = Map<String, DashboardChartRuntime>.from(
      current.chartsByWidgetId,
    );
    final updatedDevices = Map<String, DashboardDeviceRuntime>.from(
      current.devicesById,
    );
    final devKey = deviceId.toLowerCase();
    final targetDevice = updatedDevices[devKey];
    final boundStreams = <String>{
      for (final tile in readResult.widgets)
        if (tile.binding.deviceId.toLowerCase() == devKey &&
            tile.binding.stream != null &&
            tile.type != DashboardWidgetType.chart &&
            !current.deniedBindings.contains(tile.binding))
          tile.binding.stream!,
    };
    final now = DateTime.now().toUtc();
    await Future.wait([
      ...matchingCharts.map((tile) async {
        final stream = tile.binding.stream;
        if (stream == null) return;
        final chartCfg = tile.config is DashboardChartConfig
            ? tile.config as DashboardChartConfig
            : null;
        updatedCharts[tile.id] = await _chart(
          deviceId,
          stream,
          chartCfg,
          now,
          generation,
        );
      }),
      if (targetDevice != null && boundStreams.isNotEmpty)
        () async {
          final loaded = await _dashboards.loadLatestReadings(
            widget.workspaceId,
            targetDevice,
            boundStreams,
            telemetry: _telemetry,
            nowUtc: now,
          );
          if (_current(generation) && loaded.isNotEmpty) {
            updatedDevices[devKey] = targetDevice.copyWith(
              latestByStream: {...targetDevice.latestByStream, ...loaded},
            );
          }
        }(),
    ]);
    if (!_current(generation)) return;
    final latestDetail = _detail;
    if (latestDetail == null || latestDetail.dashboardId != item.id) return;
    setState(() {
      _detail = DashboardViewState(
        generation: _generation,
        workspaceId: widget.workspaceId,
        workspaceName: widget.workspaceName,
        dashboardId: latestDetail.dashboardId,
        syncPhase: latestDetail.syncPhase,
        realtimeConnected: latestDetail.realtimeConnected,
        readResult: latestDetail.readResult,
        deniedBindings: latestDetail.deniedBindings,
        devicesById: updatedDevices,
        chartsByWidgetId: updatedCharts,
        actuatorSnapshots: latestDetail.actuatorSnapshots,
        lastSyncedAt: now.toIso8601String(),
      );
    });
  }

  /// Tải đủ dữ liệu lịch sử của CHART trong giới hạn server và scope hiện hành.
  Future<DashboardChartRuntime> _chart(
    String deviceId,
    String stream,
    DashboardChartConfig? config,
    DateTime now,
    int generation,
  ) async {
    final resolution = TelemetryResolution
        .values[config?.resolution?.index ?? TelemetryResolution.minute.index];
    final aggregate = resolution == TelemetryResolution.raw
        ? null
        : TelemetryAggregate.values[config?.aggregate?.index ??
              TelemetryAggregate.avg.index];
    final from = now
        .subtract(Duration(seconds: config?.windowSeconds ?? 3600))
        .toIso8601String();
    try {
      TelemetryHistorySeries? series;
      final cursors = <String>{};
      do {
        if (!_current(generation))
          return const DashboardChartRuntime(
            status: WidgetDataStatus.unavailable,
          );
        final page = await _telemetry.fetchHistory(
          TelemetryHistoryQuery(
            workspaceId: widget.workspaceId,
            deviceId: deviceId,
            stream: stream,
            fromUtc: from,
            toUtc: now.toIso8601String(),
            resolution: resolution,
            aggregate: aggregate,
            cursor: series?.nextCursor,
            limit: 100,
          ),
        );
        series = series == null ? page : appendTelemetryPage(series, page);
        if (series.nextCursor case final cursor?) {
          if (!cursors.add(cursor) || page.isEmpty) {
            throw const FormatException('INVALID_CHART_CURSOR');
          }
        }
      } while (series.nextCursor != null);
      return DashboardChartRuntime(
        status: series.isEmpty
            ? WidgetDataStatus.empty
            : WidgetDataStatus.ready,
        series: series,
      );
    } on TelemetryRepositoryException catch (failure) {
      return DashboardChartRuntime(
        status: switch (failure.kind) {
          TelemetryFailureKind.queryTooLarge => WidgetDataStatus.queryTooLarge,
          TelemetryFailureKind.scopeRequired ||
          TelemetryFailureKind.resourceNotFound ||
          TelemetryFailureKind.unauthorized => WidgetDataStatus.unavailable,
          _ => WidgetDataStatus.error,
        },
      );
    } on FormatException {
      return const DashboardChartRuntime(status: WidgetDataStatus.error);
    }
  }

  /// Mở lịch sử từ stream thuộc template đã pin của device, không dùng latest để suy kiểu.
  void _openHistory(DashboardWidget tile) {
    final device = _detail?.deviceFor(tile.binding.deviceId);
    final stream = tile.binding.stream;
    if (device == null || stream == null || !device.streams.containsKey(stream))
      return;
    setState(() => _history = (device: device, stream: stream));
  }

  /// Xác định actuator từ binding và metadata device hiện hành.
  PendingCommandScope? _commandScope(
    DashboardWidget tile,
    DashboardDeviceRuntime? device,
  ) {
    final stream = tile.binding.stream;
    if (device == null || stream == null || !device.streams.containsKey(stream))
      return null;
    return (
      accountId: widget.accountId,
      workspaceId: widget.workspaceId,
      deviceId: device.deviceId,
      actuatorKey: stream,
    );
  }

  /// Nạp descriptor đã ghi trước đó, không tự POST hoặc suy ra trạng thái đầu ra.
  Future<void> _restoreActuator(
    PendingCommandScope scope,
    Map<String, ActuatorCommandSnapshot> snapshots,
  ) async {
    try {
      final descriptor = await _tracker.pending(scope);
      if (descriptor != null) {
        final cmdId = descriptor.commandId;
        CommandDto? activeCommand;
        if (cmdId != null && cmdId.isNotEmpty) {
          _trackedCommandIds.add(cmdId.toLowerCase());
          try {
            activeCommand = await _commands.getCommand(
              widget.workspaceId,
              cmdId,
            );
          } on Exception {
            // Giữ descriptor để người dùng mở đối soát thủ công nếu GET tạm lỗi.
          }
        }
        snapshots[actuatorSnapshotKey(
          scope.deviceId,
          scope.actuatorKey,
        )] = ActuatorCommandSnapshot(
          deviceId: scope.deviceId,
          actuatorKey: scope.actuatorKey,
          activeCommand: activeCommand,
          pendingDescriptor: descriptor,
        );
      }
    } on Exception {
      // Storage hỏng không mở đường điều khiển hoặc hiển thị trạng thái dự đoán.
    }
  }

  /// Thực thi preflight scoped no-store `/devices/{id}/presence` cho cả gửi mới và gửi lại cùng key.
  /// Input
  /// Param: deviceId — UUID thiết bị mục tiêu.
  /// Param: actuatorKey — khóa actuator cần kiểm tra quyền ghi.
  /// Param: generation — thế hệ hiển thị dashboard khi bắt đầu thao tác.
  /// Output: `null` nếu toàn bộ điều kiện sẵn sàng; chuỗi thông báo chặn nếu fail-closed.
  Future<String?> _runScopedCommandPreflight(
    String deviceId,
    String actuatorKey,
    int generation,
  ) async {
    if (!_current(generation)) {
      return 'Ngữ cảnh phiên hoặc dashboard đã thay đổi.';
    }
    final currentDetail = _detail;
    final currentItem = _selected;
    final device = currentDetail?.deviceFor(deviceId);
    if (currentDetail == null || currentItem == null || device == null) {
      return 'Không còn thông tin thiết bị trong phiên hiện tại.';
    }
    final devKey = device.deviceId.toLowerCase();
    final isWritable = device.isStreamWritable(actuatorKey);
    if (!_wsSubscribed || !device.authorized || !isWritable) {
      const msg =
          'Điều kiện realtime, quyền truy cập hoặc quyền ghi của actuator chưa sẵn sàng.';
      _rejectRelockAndResync(currentItem, devKey, generation, msg);
      return msg;
    }

    final initialGate = _gateFor(devKey).withWsReady(_wsSubscribed);
    _presenceGates[devKey] = initialGate;
    final fetchAuthGen = _authGeneration;
    final fetchRecoveryGen = initialGate.recoveryGeneration;
    final fetchWorkspace = widget.workspaceId;
    DevicePresenceSnapshot preflightSnap;
    try {
      preflightSnap = await fetchDevicePresenceSnapshot(
        widget.transport,
        fetchWorkspace,
        device.deviceId,
        clock: _monotonicClock,
      );
    } on Exception {
      if (!_current(generation)) {
        return 'Ngữ cảnh phiên hoặc dashboard đã thay đổi.';
      }
      const msg =
          'Không xác minh được snapshot presence v2 trước khi gửi lệnh — đã khóa lại.';
      _rejectRelockAndResync(currentItem, devKey, generation, msg);
      return msg;
    }
    if (!_current(generation)) {
      return 'Ngữ cảnh phiên hoặc dashboard đã thay đổi.';
    }

    // Kiểm tra lại gate và WS subscription hiện tại sau khi await; không phục hồi trạng thái đã ngắt.
    final currentGate = _gateFor(devKey).withWsReady(_wsSubscribed);
    final applied = currentGate.applySnapshot(
      preflightSnap,
      fetchAuthGeneration: fetchAuthGen,
      fetchWorkspaceId: fetchWorkspace,
      fetchDeviceId: devKey,
      fetchRecoveryGeneration: fetchRecoveryGen,
    );
    _presenceGates[devKey] = applied.state;
    final latestDevice = _detail?.deviceFor(deviceId);
    if (latestDevice == null ||
        !_wsSubscribed ||
        !applied.state.wsReady ||
        applied.outcome != PresenceSnapshotOutcome.applied) {
      const msg =
          'Snapshot presence hoặc kết nối realtime đã thay đổi trong lúc xác minh — đang đồng bộ lại.';
      _rejectRelockAndResync(currentItem, devKey, generation, msg);
      return msg;
    }

    final eligibility = applied.state.evaluateControlReadiness(
      currentElapsed: _monotonicClock.elapsed,
      hasWriteAccess: latestDevice.authorized,
      isWritableCapability: latestDevice.isStreamWritable(actuatorKey),
      credentialStatus: _toDetailCredential(latestDevice.credentialStatus),
      maintenanceOverride: _toDetailMaintenance(latestDevice.maintenance),
      lifecycleOverride: _toDetailLifecycle(latestDevice.lifecycle),
    );
    if (eligibility != PresenceClockEligibility.ready) {
      final msg =
          eligibility.blockMessage ??
          'Thiết bị không còn đủ điều kiện điều khiển.';
      _rejectRelockAndResync(currentItem, devKey, generation, msg);
      return msg;
    }
    return null;
  }

  /// Thực thi preflight no-store `/devices/{id}/presence` mới ngay trước POST tường minh; fail-closed và resync khi trượt guard.
  Future<void> _dispatchWidgetCommand(
    DashboardWidget tile,
    Object value,
    int generation,
  ) async {
    if (!_current(generation)) return;
    final currentDetail = _detail;
    final currentItem = _selected;
    final device = currentDetail?.deviceFor(tile.binding.deviceId);
    final scope = _commandScope(tile, device);
    if (currentDetail == null ||
        currentItem == null ||
        device == null ||
        scope == null) {
      return;
    }
    final devKey = device.deviceId.toLowerCase();
    final blockReason = await _runScopedCommandPreflight(
      device.deviceId,
      scope.actuatorKey,
      generation,
    );
    if (blockReason != null || !_current(generation)) return;
    _sessionRequestedValues[scope] = value;
    try {
      final command = await _tracker.submit(scope, value);
      if (!_current(generation)) return;
      final descriptor = await _tracker.pending(scope);
      if (!_current(generation)) return;
      _trackedCommandIds.add(command.id.toLowerCase());
      final latestRead = _detail?.readResult;
      if (latestRead is DashboardDetail) {
        _wsController?.setResources(_desiredResources(latestRead));
      }
      final latestDevice = _detail?.deviceFor(devKey);
      _updateActuatorSnapshot(
        scope,
        ActuatorCommandSnapshot(
          deviceId: scope.deviceId,
          actuatorKey: scope.actuatorKey,
          activeCommand: command,
          pendingDescriptor: descriptor,
        ),
        // Lệnh có thể hoàn tất sau disconnect; giữ gate và thiết bị đang hiển thị.
        deviceUpdate: latestDevice == null
            ? null
            : _projectGateOntoRuntime(latestDevice, _gateFor(devKey)),
      );
      _rescheduleFreshWindowTimer();
    } on CommandRepositoryException catch (error) {
      if (!_current(generation)) return;
      PendingCommandDescriptor? descriptor;
      try {
        descriptor = await _tracker.pending(scope);
      } on Exception {
        descriptor = null;
      }
      if (!_current(generation)) return;
      _updateActuatorSnapshot(
        scope,
        ActuatorCommandSnapshot(
          deviceId: scope.deviceId,
          actuatorKey: scope.actuatorKey,
          activeCommand: _detail
              ?.actuatorFor(scope.deviceId, scope.actuatorKey)
              ?.activeCommand,
          pendingDescriptor: descriptor,
        ),
      );
      final shouldRelock = switch (error.kind) {
        CommandFailureKind.clockUnsynced ||
        CommandFailureKind.deviceOffline ||
        CommandFailureKind.deviceMaintenance ||
        CommandFailureKind.deviceBusy ||
        CommandFailureKind.forbidden ||
        CommandFailureKind.unauthorized ||
        CommandFailureKind.resourceNotFound => true,
        _ => false,
      };
      if (shouldRelock) {
        _rejectRelockAndResync(currentItem, devKey, generation, error.message);
      } else {
        _showCommandFeedback(error.message);
      }
    }
  }

  /// Khóa readiness, ghi đè thông điệp chặn an toàn và kích hoạt resync có gộp nhịp.
  void _rejectRelockAndResync(
    DashboardListItem item,
    String deviceId,
    int generation,
    String message,
  ) {
    final devKey = deviceId.toLowerCase();
    _presenceGates[devKey] = _gateFor(devKey).clearReadiness();
    _publishGateProjectionForDevice(devKey);
    _scheduleDeviceResync(item, devKey, generation);
    _showCommandFeedback(message);
  }

  /// Cập nhật `actuatorSnapshots` và tùy chọn cập nhật runtime thiết bị mà không lạc quan sửa reported.
  void _updateActuatorSnapshot(
    PendingCommandScope scope,
    ActuatorCommandSnapshot snapshot, {
    DashboardDeviceRuntime? deviceUpdate,
  }) {
    final current = _detail;
    if (current == null) return;
    final updatedActuators = Map<String, ActuatorCommandSnapshot>.from(
      current.actuatorSnapshots,
    )..[actuatorSnapshotKey(scope.deviceId, scope.actuatorKey)] = snapshot;
    final updatedDevices = deviceUpdate == null
        ? current.devicesById
        : (Map<String, DashboardDeviceRuntime>.from(current.devicesById)
            ..[deviceUpdate.deviceId.toLowerCase()] = deviceUpdate);
    setState(() {
      _detail = DashboardViewState(
        generation: _generation,
        workspaceId: widget.workspaceId,
        workspaceName: widget.workspaceName,
        dashboardId: current.dashboardId,
        syncPhase: current.syncPhase,
        realtimeConnected: current.realtimeConnected,
        readResult: current.readResult,
        deniedBindings: current.deniedBindings,
        devicesById: updatedDevices,
        chartsByWidgetId: current.chartsByWidgetId,
        actuatorSnapshots: updatedActuators,
        lastSyncedAt: current.lastSyncedAt,
      );
    });
  }

  /// Hiển thị thông báo ngắn khi từ chối hoặc gặp SUBMISSION_UNCERTAIN (không tự retry).
  void _showCommandFeedback(String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(SnackBar(content: Text(message)));
  }

  /// Mở chi tiết khi đã có descriptor hoặc activeCommand từ phiên/server.
  void _openCommand(DashboardWidget tile) {
    final device = _detail?.deviceFor(tile.binding.deviceId);
    final scope = _commandScope(tile, device);
    final snapshot = scope == null
        ? null
        : _detail?.actuatorFor(scope.deviceId, scope.actuatorKey);
    if (device == null ||
        scope == null ||
        (snapshot?.pendingDescriptor == null &&
            snapshot?.activeCommand == null))
      return;
    setState(() => _command = (device: device, scope: scope));
  }

  /// Quay lại màn trước và hủy quyền publish của yêu cầu detail cũ.
  void _back() {
    if (_command != null) {
      setState(() => _command = null);
      return;
    }
    if (_history != null) {
      setState(() => _history = null);
      return;
    }
    if (_selected == null) {
      _stopRealtime();
      widget.onClose();
      return;
    }
    _stopRealtime();
    _generation++;
    setState(() {
      _selected = null;
      _detail = null;
    });
  }

  /// Chọn màn đã có trong handoff và chỉ cấp callback phù hợp với REST hiện tại.
  @override
  Widget build(BuildContext context) {
    final history = _history;
    final command = _command;
    final item = _selected;
    final detail = _detail;
    final Widget screen;
    if (command != null) {
      final currentDevice = detail?.deviceFor(command.device.deviceId);
      final retryLockReason = !_wsSubscribed
          ? 'Mất đồng bộ realtime — chỉ được tra cứu chỉ đọc.'
          : currentDevice?.presenceControlBlockReason;
      screen = TrackedCommandDetail(
        scope: command.scope,
        deviceName: command.device.deviceName,
        tracker: _tracker,
        repository: _commands,
        canAcknowledge:
            widget.isWorkspaceAdmin ||
            command.device.ownerId?.toLowerCase() ==
                widget.accountId.toLowerCase(),
        externalRefreshNonce: _commandRefreshNonce,
        pendingRequestedValue: _sessionRequestedValues[command.scope],
        retryBlockedReason: retryLockReason,
        verifyRetryPreflight: () => _runScopedCommandPreflight(
          command.scope.deviceId,
          command.scope.actuatorKey,
          _generation,
        ),
        onCommandIdKnown: (cmdId) {
          final normalized = cmdId.toLowerCase();
          if (_trackedCommandIds.add(normalized)) {
            final currentDetail = _detail?.readResult;
            if (currentDetail is DashboardDetail) {
              _wsController?.setResources(_desiredResources(currentDetail));
            }
          }
        },
        onBack: _back,
      );
    } else if (history != null) {
      screen = ScopedTelemetryHistory(
        repository: _telemetry,
        workspaceId: widget.workspaceId,
        accountId: widget.accountId,
        device: history.device,
        initialStream: history.stream,
        cache: widget.cache,
        externalRefreshNonce: _telemetryRefreshNonce,
        onToggleTheme: widget.onToggleTheme,
        onBack: _back,
      );
    } else if (item != null && detail != null) {
      screen = DashboardScreen(
        state: detail,
        onBack: _back,
        onToggleTheme: widget.onToggleTheme,
        onOpenHistory: _openHistory,
        onOpenCommandDetail: _openCommand,
        onSwitchToggle: _dispatchWidgetCommand,
        onButtonConfirm: _dispatchWidgetCommand,

        /// Tải lại detail và nối lại WS mới ngay từ frame hiện hành.
        onRefresh: (generation) async {
          if (_current(generation)) await _loadDetail(item);
        },
      );
    } else {
      screen = DashboardListScreen(
        state: DashboardListState(
          generation: _generation,
          workspaceId: widget.workspaceId,
          workspaceName: widget.workspaceName,
          phase: _listPhase,
          items: _items,
          hasMore: _cursor != null,
          lastSyncedAt: _listSync,
        ),
        onBackToWorkspaces: _back,

        /// Chọn mục chỉ từ danh sách của scope còn hiệu lực.
        onSelectDashboard: (item, generation) async {
          if (_current(generation) && _listPhase == DashboardListPhase.ready)
            await _loadDetail(item);
        },

        /// Refresh thay thế cache bằng một danh sách đã recheck.
        onRefresh: (generation) async {
          if (_current(generation)) await _loadList();
        },

        /// Phân trang chỉ khi cursor còn thuộc snapshot hiện hành.
        onLoadMore: (generation) async {
          if (_current(generation)) await _loadList(more: true);
        },
      );
    }
    return PopScope(
      canPop: false,

      /// Hỗ trợ nút back Android mà không giữ protected route ngoài auth.
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: screen,
    );
  }
}

/// Ánh xạ trạng thái credential runtime sang model device detail dùng chung ở gate presence.
DeviceCredentialStatus _toDetailCredential(DeviceCredentialState value) =>
    switch (value) {
      DeviceCredentialState.provisioning => DeviceCredentialStatus.provisioning,
      DeviceCredentialState.active => DeviceCredentialStatus.active,
      DeviceCredentialState.revocationPending =>
        DeviceCredentialStatus.revocationPending,
      DeviceCredentialState.revoked => DeviceCredentialStatus.revoked,
    };

/// Ánh xạ trạng thái bảo trì runtime sang model device detail dùng chung.
DeviceMaintenance _toDetailMaintenance(DeviceMaintenanceState value) =>
    switch (value) {
      DeviceMaintenanceState.none => DeviceMaintenance.none,
      DeviceMaintenanceState.ota => DeviceMaintenance.ota,
    };

/// Ánh xạ vòng đời runtime sang model device detail dùng chung.
DeviceLifecycle _toDetailLifecycle(DeviceLifecycleState value) =>
    switch (value) {
      DeviceLifecycleState.registered => DeviceLifecycle.registered,
      DeviceLifecycleState.active => DeviceLifecycle.active,
      DeviceLifecycleState.suspended => DeviceLifecycle.suspended,
      DeviceLifecycleState.archived => DeviceLifecycle.archived,
    };

/// Ánh xạ kết nối runtime sang model device detail dùng chung.
DeviceConnectivity _toDetailConnectivity(DeviceConnectivityState value) =>
    switch (value) {
      DeviceConnectivityState.online => DeviceConnectivity.online,
      DeviceConnectivityState.offline => DeviceConnectivity.offline,
      DeviceConnectivityState.unknown => DeviceConnectivity.unknown,
    };

/// Ánh xạ vòng đời từ presence snapshot về runtime dashboard.
DeviceLifecycleState _toRuntimeLifecycle(DeviceLifecycle value) =>
    switch (value) {
      DeviceLifecycle.registered => DeviceLifecycleState.registered,
      DeviceLifecycle.active => DeviceLifecycleState.active,
      DeviceLifecycle.suspended => DeviceLifecycleState.suspended,
      DeviceLifecycle.archived => DeviceLifecycleState.archived,
    };

/// Ánh xạ kết nối từ presence snapshot về runtime dashboard.
DeviceConnectivityState _toRuntimeConnectivity(DeviceConnectivity value) =>
    switch (value) {
      DeviceConnectivity.online => DeviceConnectivityState.online,
      DeviceConnectivity.offline => DeviceConnectivityState.offline,
      DeviceConnectivity.unknown => DeviceConnectivityState.unknown,
    };
