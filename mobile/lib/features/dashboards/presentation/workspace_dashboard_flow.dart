import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/workspace_read_cache.dart';
import '../../auth/data/workspace_transport.dart';
import '../../commands/data/command_models.dart';
import '../../commands/data/http_command_repository.dart';
import '../../commands/data/pending_command_store.dart';
import '../../commands/presentation/tracked_command_detail.dart';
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
  });

  final WorkspaceTransport transport;
  final String accountId;
  final String workspaceId;
  final String workspaceName;
  final bool isWorkspaceAdmin;
  final WorkspaceReadCache cache;
  final VoidCallback onClose;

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

  /// Bắt đầu GET danh sách trong scope vừa được xác nhận.
  @override
  void initState() {
    super.initState();
    unawaited(_loadList());
  }

  /// Xóa ledger snapshot khi authority của màn không còn hiện hành.
  @override
  void dispose() {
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
    readResult: result,
    devicesById: devices,
    deniedBindings: denied,
    chartsByWidgetId: charts,
    lastSyncedAt: syncedAt,
    actuatorSnapshots: actuators,
  );

  /// Tải detail và gom từng device một lần; lỗi binding không làm ẩn widget khác.
  Future<void> _loadDetail(DashboardListItem item) async {
    final generation = ++_generation;
    final key = _cacheKey(('dashboard', item.id.toLowerCase()));
    setState(() {
      _selected = item;
      _detail = _view(item, DashboardSyncPhase.loading);
    });
    try {
      final result = await _dashboards.getDashboard(
        widget.workspaceId,
        item.id,
      );
      if (!_current(generation)) return;
      widget.cache.put(key, result);
      if (result is! DashboardDetail) {
        setState(
          () => _detail = _view(
            item,
            DashboardSyncPhase.partialSync,
            result: result,
          ),
        );
        return;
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
      if (!_current(generation)) return;
      final denied = <DashboardBinding>{
        for (final tile in result.widgets)
          if (deniedDevices.contains(tile.binding.deviceId.toLowerCase()) ||
              (tile.binding.stream != null &&
                  (devices[tile.binding.deviceId.toLowerCase()]?.streams
                          .containsKey(tile.binding.stream) ==
                      false)))
            tile.binding,
      };
      setState(
        () => _detail = _view(
          item,
          DashboardSyncPhase.partialSync,
          result: result,
          devices: devices,
          denied: denied,
        ),
      );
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
      if (!_current(generation)) return;
      setState(
        () => _detail = _view(
          item,
          DashboardSyncPhase.partialSync,
          result: result,
          devices: devices,
          denied: denied,
          charts: charts,
          syncedAt: now.toIso8601String(),
          actuators: actuators,
        ),
      );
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
      widget.onClose();
      return;
    }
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
        onBack: _back,
      );
    } else if (item != null && detail != null) {
      screen = DashboardScreen(
        state: detail,
        onBack: _back,
        onOpenHistory: _openHistory,
        onOpenCommandDetail: _openCommand,

        /// Tải lại detail chỉ từ frame hiện hành.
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
