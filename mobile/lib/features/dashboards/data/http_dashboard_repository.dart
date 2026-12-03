import '../../../core/validation/batch_wire.dart';
import '../../auth/data/workspace_transport.dart';
import '../../commands/data/command_models.dart';
import '../../telemetry/data/telemetry_history_models.dart';
import 'dashboard_detail.dart';
import 'dashboard_list_item.dart';
import 'dashboard_runtime_models.dart';

final class HttpDashboardRepository implements DashboardRepository {
  /// Dùng scope phiên và danh tính đã xác thực để kiểm tra owner dashboard.
  HttpDashboardRepository(this._transport, this.accountId);
  final WorkspaceTransport _transport;
  final String accountId;

  /// Đọc đúng trang của owner hiện hành và giữ nguyên cursor opaque.
  @override
  Future<DashboardListPage> listDashboards(
    String workspaceId, {
    String? cursor,
  }) async {
    final response = await _transport(
      workspaceId,
      WorkspaceRequest(
        ['dashboards'],
        query: {if (wireCursor(cursor) case final value?) 'cursor': value},
      ),
    );
    return parseDashboardList(
      response.json,
      workspaceId: workspaceId,
      accountId: accountId,
    );
  }

  /// Đối chiếu định danh và ETag khi dùng lại parser 021-A.
  @override
  Future<DashboardReadResult> getDashboard(
    String workspaceId,
    String dashboardId,
  ) async {
    final response = await _transport(
      workspaceId,
      WorkspaceRequest(['dashboards', wireUuid(dashboardId)]),
    );
    final body = wireObject(response.json);
    if (!sameWireId(wireUuid(body['id']), dashboardId) ||
        !sameWireId(wireUuid(body['workspaceId']), workspaceId) ||
        !sameWireId(wireUuid(body['ownerId']), accountId)) {
      throw const FormatException('DASHBOARD_SCOPE_MISMATCH');
    }
    final result = DashboardReadResult.fromJson(body);
    if (result is DashboardDetail &&
        response.headers['etag'] != '"${result.revision}"') {
      throw const FormatException('DASHBOARD_ETAG_MISMATCH');
    }
    return result;
  }

  /// Đọc metadata FEAT-TN-007 đã pin, để latest và clock ở trạng thái chưa xác minh.
  @override
  Future<DashboardDeviceRuntime> getDeviceRuntime(
    String workspaceId,
    String deviceId,
  ) async {
    final response = await _transport(
      workspaceId,
      WorkspaceRequest(['devices', wireUuid(deviceId)]),
    );
    return parseDashboardDevice(response.json, workspaceId, deviceId);
  }

  /// Trả lỗi typed khi chưa có nguồn snapshot actuator đã pin.
  @override
  Future<ActuatorCommandSnapshot> getActuatorSnapshot(
    String workspaceId,
    String deviceId,
    String actuatorKey,
  ) async => throw const WorkspaceFailure('ACTUATOR_RUNTIME_UNAVAILABLE');
}

/// Đọc metadata dashboard thuộc đúng chủ sở hữu và workspace.
DashboardListPage parseDashboardList(
  Object? value, {
  required String workspaceId,
  required String accountId,
}) {
  final body = wireObject(value, {'items', 'nextCursor'});
  final items = wireType<List<Object?>>(body['items']);
  if (items.length > 100) throw const FormatException('INVALID_DASHBOARD_PAGE');
  final ids = <String>{};
  return DashboardListPage(
    items: [
      for (final item in items)
        _dashboardListItem(item, workspaceId, accountId, ids),
    ],
    nextCursor: wireCursor(body['nextCursor']),
  );
}

/// So khớp scope và định danh trước khi mục được hiển thị trong danh sách.
DashboardListItem _dashboardListItem(
  Object? value,
  String workspaceId,
  String accountId,
  Set<String> ids,
) {
  final body = wireObject(value, {
    'id',
    'workspaceId',
    'ownerId',
    'name',
    'schemaVersion',
    'revision',
    'createdAt',
    'updatedAt',
  });
  final id = wireUuid(body['id']);
  final workspace = wireUuid(body['workspaceId']);
  final owner = wireUuid(body['ownerId']);
  final name = wireType<String>(body['name']);
  if (!sameWireId(workspace, workspaceId) ||
      !sameWireId(owner, accountId) ||
      !ids.add(id.toLowerCase()) ||
      name.isEmpty ||
      name.runes.length > 100) {
    throw const FormatException('INVALID_DASHBOARD_LIST_ITEM');
  }
  return DashboardListItem(
    id: id,
    workspaceId: workspace,
    ownerId: owner,
    name: name,
    schemaVersion: wireInt(body['schemaVersion'], min: 1),
    revision: wireInt(body['revision'], min: 1),
    createdAt: wireUtc(body['createdAt']),
    updatedAt: wireUtc(body['updatedAt']),
  );
}

/// Chiếu device detail v1 sang metadata đã pin, không suy presence hay quyền điều khiển.
DashboardDeviceRuntime parseDashboardDevice(
  Object? value,
  String workspaceId,
  String deviceId,
) {
  final body = wireObject(value);
  final id = wireUuid(body['id']);
  if (!sameWireId(id, deviceId) ||
      !sameWireId(wireUuid(body['workspaceId']), workspaceId)) {
    throw const FormatException('INVALID_DEVICE_SCOPE');
  }
  final template = wireObject(body['templateSnapshot'], {
    'id',
    'schemaVersion',
    'model',
    'streams',
    'commands',
  });
  final streams = wireType<List<Object?>>(template['streams']);
  if (template['schemaVersion'] != 1 ||
      !sameWireId(
        wireUuid(template['id']),
        wireUuid(body['templateVersionId']),
      ) ||
      streams.isEmpty ||
      streams.length > 64) {
    throw const FormatException('INVALID_DEVICE_TEMPLATE');
  }
  final descriptors = <String, TelemetryStreamDescriptor>{};
  for (final item in streams) {
    final stream = wireObject(item);
    final key = wireType<String>(stream['key']);
    final match = RegExp(r'^[a-z][a-z0-9_]{0,63}$').firstMatch(key);
    if (match?.end != key.length || descriptors.containsKey(key)) {
      throw const FormatException('INVALID_DEVICE_STREAM');
    }
    final type = wireEnum({
      'NUMBER': TelemetryStreamValueType.number,
      'BOOLEAN': TelemetryStreamValueType.boolean,
      'STRING': TelemetryStreamValueType.stringValue,
      'ENUM': TelemetryStreamValueType.enumValue,
    }, stream['type']);
    descriptors[key] = TelemetryStreamDescriptor(
      key: key,
      valueType: type,
      unit: wireType<String?>(stream['unit']),
    );
  }
  return DashboardDeviceRuntime(
    deviceId: id,
    deviceName: wireType<String>(body['name']),
    ownerId: wireUuid(body['ownerId']),
    lifecycle: wireEnum({
      'REGISTERED': DeviceLifecycleState.registered,
      'ACTIVE': DeviceLifecycleState.active,
      'SUSPENDED': DeviceLifecycleState.suspended,
      'ARCHIVED': DeviceLifecycleState.archived,
    }, body['lifecycle']),
    connectivity: DeviceConnectivityState.unknown,
    maintenance: wireEnum({
      'NONE': DeviceMaintenanceState.none,
      'OTA': DeviceMaintenanceState.ota,
    }, body['maintenance']),
    credentialStatus: wireEnum({
      'PROVISIONING': DeviceCredentialState.provisioning,
      'ACTIVE': DeviceCredentialState.active,
      'REVOCATION_PENDING': DeviceCredentialState.revocationPending,
      'REVOKED': DeviceCredentialState.revoked,
    }, body['credentialStatus']),
    snapshotAt: wireUtc(body['snapshotAt']),
    streams: Map.unmodifiable(descriptors),
  );
}
