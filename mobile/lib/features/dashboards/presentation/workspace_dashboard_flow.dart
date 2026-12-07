import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/workspace_read_cache.dart';
import '../../auth/data/workspace_transport.dart';
import '../../commands/data/command_models.dart';
import '../../commands/data/http_command_repository.dart';
import '../../commands/data/pending_command_store.dart';
import '../../commands/presentation/tracked_command_detail.dart';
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
  final Future<RealtimeTicketResponse> Function(String workspaceId)?
  createRealtimeTicket;
  final AppDeviceRealtimeClient? realtimeClient;
  final List<Duration>? realtimeBackoffDelays;

  /// Tạo state gắn vòng đời với đúng scope đã chọn.
  @override
  State<WorkspaceDashboardFlow> createState() => _WorkspaceDashboardFlowState();
}

final class _WorkspaceDashboardFlowState extends State<WorkspaceDashboardFlow> {
  late final _dashboards = HttpDashboardRepository(
    widget.transport,
    widget.accountId,
  );
  late final _telemetry = HttpTelemetryRepository(widget.transport);
  late final _commands = HttpCommandRepository(widget.transport);
  late final _tracker = CommandIntentTracker(
    _commands,
    const SecurePendingCommandStore(),
  );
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
  RealtimeSubscriptionController? _wsController;
  CoalescedPostAckSync? _postAckSync;
  bool _wsSubscribed = false;
  int _commandRefreshNonce = 0;
  int _telemetryRefreshNonce = 0;
  final _trackedCommandIds = <String>{};
  final _presenceRevisions = <String, int>{};
  final _deviceRevisions = <String, int>{};

  /// Bắt đầu GET danh sách trong scope vừa được xác nhận.
  @override
  void initState() {
    super.initState();
    unawaited(_loadList());
  }

  /// Dừng kết nối WS và bộ đếm gộp refetch khi rời scope dashboard hiện tại.
  void _stopRealtime() {
    _wsSubscribed = false;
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
    _stopRealtime();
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

    final devices = <String, DashboardDeviceRuntime>{};
    final deniedDevices = <String>{};
    final ids = {
      for (final tile in result.widgets) tile.binding.deviceId.toLowerCase(),
    };
    await Future.wait(
      ids.map(
        /// Tải metadata riêng từng device; bearer và scope vẫn do repository kiểm.
        (id) async {
          try {
            devices[id] = await _dashboards.getDeviceRuntime(
              widget.workspaceId,
              id,
            );
          } on WorkspaceFailure catch (failure) {
            if (failure.status == 403 || failure.status == 404)
              deniedDevices.add(id);
          } on FormatException {
            // Thiết bị trả metadata sai không được dùng làm authority cho binding.
          }
        },
      ),
    );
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
    final now = DateTime.now().toUtc();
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
            final prevRev = _presenceRevisions[devId] ?? 0;
            if (frame.revision <= prevRev) return;
            _presenceRevisions[devId] = frame.revision;
            unawaited(_refreshDeviceOnly(item, devId, generation));
          case AppRealtimeInvalidationEvent(:final message):
            switch (message) {
              case RealtimePrivateInvalidationMessage():
                break;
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
                unawaited(_refreshDeviceOnly(item, devId, generation));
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
                  _commands
                      .refreshOnInvalidation(
                        widget.workspaceId,
                        message.rawPayload,
                      )
                      .catchError((_) => null),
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

  /// Làm mới runtime cho một thiết bị cụ thể khi có `device.presence.changed` hoặc `device.updated`.
  Future<void> _refreshDeviceOnly(
    DashboardListItem item,
    String deviceId,
    int generation,
  ) async {
    try {
      final latestDevice = await _dashboards.getDeviceRuntime(
        widget.workspaceId,
        deviceId,
      );
      if (!_current(generation)) return;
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
    } on Exception {
      // Giữ nguyên state hiện hành nếu HTTP reload riêng thiết bị gặp lỗi tạm thời.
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
    final now = DateTime.now().toUtc();
    await Future.wait(
      matchingCharts.map((tile) async {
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
    );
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
        devicesById: latestDetail.devicesById,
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
        if (cmdId != null && cmdId.isNotEmpty) {
          _trackedCommandIds.add(cmdId.toLowerCase());
        }
        snapshots[actuatorSnapshotKey(
          scope.deviceId,
          scope.actuatorKey,
        )] = ActuatorCommandSnapshot(
          deviceId: scope.deviceId,
          actuatorKey: scope.actuatorKey,
          pendingDescriptor: descriptor,
        );
      }
    } on Exception {
      // Storage hỏng không mở đường điều khiển hoặc hiển thị trạng thái dự đoán.
    }
  }

  /// Mở chi tiết cho descriptor hiện có, giữ lệnh mới bị khóa do thiếu runtime.
  void _openCommand(DashboardWidget tile) {
    final device = _detail?.deviceFor(tile.binding.deviceId);
    final scope = _commandScope(tile, device);
    if (device == null ||
        scope == null ||
        _detail
                ?.actuatorFor(scope.deviceId, scope.actuatorKey)
                ?.pendingDescriptor ==
            null)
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
        onBack: _back,
      );
    } else if (item != null && detail != null) {
      screen = DashboardScreen(
        state: detail,
        onBack: _back,
        onOpenHistory: _openHistory,
        onOpenCommandDetail: _openCommand,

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
