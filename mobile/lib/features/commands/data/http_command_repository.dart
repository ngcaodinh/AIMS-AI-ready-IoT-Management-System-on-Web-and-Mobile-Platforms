import 'dart:async';

import '../../../core/validation/batch_wire.dart';
import '../../auth/data/workspace_transport.dart';
import 'command_models.dart';

final class HttpCommandRepository implements CommandRepository {
  /// Dùng một repository cho mỗi scope đã chọn và theo dõi revision trong RAM.
  HttpCommandRepository(this._transport);

  final WorkspaceTransport _transport;
  final _snapshots = <(String, String), CommandDto>{};
  final _invalidations = <(String, String), Future<CommandDto>>{};

  /// Dùng event đã pin làm tín hiệu GET, không dùng payload làm kết quả thiết bị.
  Future<CommandDto?> refreshOnInvalidation(
    String workspaceId,
    Object? event,
  ) async {
    final body = wireObject(event, {
      'eventId',
      'type',
      'workspaceId',
      'resourceId',
      'revision',
      'occurredAt',
      'data',
    });
    if (body['type'] != 'command.updated')
      throw const FormatException('INVALID_COMMAND_EVENT');
    wireUuid(body['eventId']);
    wireUtc(body['occurredAt']);
    final scope = wireUuid(body['workspaceId']);
    final command = wireUuid(body['resourceId']);
    final revision = wireInt(body['revision'], min: 1);
    final device = wireUuid(wireObject(body['data'], {'deviceId'})['deviceId']);
    if (!sameWireId(workspaceId, scope)) return null;
    final key = (scope.toLowerCase(), command.toLowerCase());
    final previous = _snapshots[key];
    if (previous == null ||
        previous.revision >= revision ||
        !sameWireId(previous.deviceId, device))
      return null;
    final active = _invalidations[key];
    if (active != null) return active;
    final read = _read(
      workspaceId,
      WorkspaceRequest(['commands', command]),
      commandId: command,
      deviceId: device,
    );
    _invalidations[key] = read;
    try {
      return await read;
    } finally {
      // Future đã được chờ phía trên; chỉ gỡ tham chiếu khỏi bảng gộp request.
      unawaited(_invalidations.remove(key));
    }
  }

  /// Gửi đúng một intent SET_VALUE với key do người dùng đã xác nhận.
  @override
  Future<CommandDto> submitSetValue(SubmitSetValueRequest request) async {
    try {
      final key = validatedCommandKey(request.idempotencyKey);
      final body = setValueBody(request.actuatorKey, request.value);
      return await _read(
        request.workspaceId,
        WorkspaceRequest(
          ['devices', wireUuid(request.deviceId), 'commands'],
          idempotencyKey: key,
          body: body,
          successStatus: 202,
        ),
        deviceId: request.deviceId,
        actuatorKey: request.actuatorKey,
        requestedValue: request.value,
      );
    } on FormatException {
      throw const CommandRepositoryException(
        CommandFailureKind.commandInvalid,
        'Lệnh không hợp lệ.',
      );
    }
  }

  /// Đọc ledger hiện hành để cập nhật kết quả đang theo dõi.
  @override
  Future<CommandDto> getCommand(String workspaceId, String commandId) => _read(
    workspaceId,
    WorkspaceRequest(['commands', wireUuid(commandId)]),
    commandId: commandId,
  );

  /// Lookup chỉ đọc; 404 intent không xác nhận là lệnh chưa từng được nhận.
  @override
  Future<CommandDto?> lookupCommandByKey(
    String workspaceId,
    String deviceId,
    String idempotencyKey,
  ) async {
    try {
      return await _read(
        workspaceId,
        WorkspaceRequest([
          'devices',
          wireUuid(deviceId),
          'commands',
          'lookup',
        ], idempotencyKey: validatedCommandKey(idempotencyKey)),
        deviceId: deviceId,
      );
    } on CommandRepositoryException catch (error) {
      if (error.kind == CommandFailureKind.intentNotFound) return null;
      rethrow;
    }
  }

  /// Gửi một xác nhận UNKNOWN có precondition và key, không tự gửi lại.
  @override
  Future<CommandDto> acknowledgeUnknown(
    AcknowledgeUnknownRequest request,
  ) async {
    final reason = request.reason.trim();
    if (reason.isEmpty ||
        reason.runes.length > 1000 ||
        request.expectedRevision < 1) {
      throw const CommandRepositoryException(
        CommandFailureKind.commandInvalid,
        'Lý do hoặc revision không hợp lệ.',
      );
    }
    return _read(
      request.workspaceId,
      WorkspaceRequest(
        ['commands', wireUuid(request.commandId), 'acknowledge-unknown'],
        expectedRevision: request.expectedRevision,
        idempotencyKey: validatedCommandKey(request.idempotencyKey),
        body: {
          'reason': reason,
          if (request.observedValue case final observation?)
            'observedValue': wireScalar(observation),
        },
      ),
      commandId: request.commandId,
      resolutionAck: true,
    );
  }

  /// Chặn snapshot sai scope và admission replay cũ trước khi cập nhật revision.
  Future<CommandDto> _read(
    String workspaceId,
    WorkspaceRequest request, {
    String? commandId,
    String? deviceId,
    String? actuatorKey,
    Object? requestedValue,
    bool resolutionAck = false,
  }) async {
    try {
      final response = await _transport(workspaceId, request);
      final result = parseCommandDto(response.json);
      if (!sameWireId(result.workspaceId, workspaceId) ||
          (commandId != null && !sameWireId(result.id, commandId)) ||
          (deviceId != null && !sameWireId(result.deviceId, deviceId)) ||
          (actuatorKey != null && result.actuatorKey != actuatorKey) ||
          (requestedValue != null && result.requestedValue != requestedValue) ||
          (request.successStatus == 202 &&
              (result.state != CommandState.admitted ||
                  result.revision != 1)) ||
          (resolutionAck &&
              (result.resolutionStatus !=
                      CommandResolutionStatus.acknowledgedUnknown ||
                  result.revision <= request.expectedRevision!))) {
        throw const FormatException('MISMATCHED_COMMAND');
      }
      final key = (workspaceId.toLowerCase(), result.id.toLowerCase());
      final previous = _snapshots[key];
      if (previous != null && previous.revision >= result.revision)
        return previous;
      _snapshots[key] = result;
      return result;
    } on WorkspaceFailure catch (error) {
      if (error.status == 401 ||
          error.status == 403 ||
          error.status == 404 ||
          error.code == 'CONTEXT_CHANGED') {
        _snapshots.removeWhere((key, _) => key.$1 == workspaceId.toLowerCase());
      }
      throw _commandFailure(error);
    } on FormatException {
      throw CommandRepositoryException(
        request.body == null
            ? CommandFailureKind.protocol
            : CommandFailureKind.networkUncertain,
        'Không thể xác minh phản hồi của lệnh.',
      );
    }
  }

  /// Xóa snapshot khi đóng scope hoặc mất quyền.
  void clear() => _snapshots.clear();
}

/// Tạo body đóng để caller không gán source, thời hạn hoặc kết quả thiết bị.
Map<String, Object?> setValueBody(String actuatorKey, Object value) {
  if (actuatorKey.isEmpty) throw const FormatException('INVALID_ACTUATOR_KEY');
  return {
    'type': 'SET_VALUE',
    'params': {'key': actuatorKey, 'value': wireScalar(value)},
  };
}

/// Kiểm ASCII hiển thị và độ dài trước khi dùng key trong HTTP header.
String validatedCommandKey(String value) {
  if (value.length < 16 ||
      value.length > 128 ||
      value.codeUnits.any((byte) => byte < 33 || byte > 126)) {
    throw const CommandRepositoryException(
      CommandFailureKind.idempotencyKeyInvalid,
      'Khóa gửi lệnh không hợp lệ.',
    );
  }
  return value;
}

const _states = {
  'ADMITTED': CommandState.admitted,
  'DISPATCHING': CommandState.dispatching,
  'DISPATCHED': CommandState.dispatched,
  'ACCEPTED': CommandState.accepted,
  'FAILED': CommandState.failed,
  'EXPIRED_BEFORE_DISPATCH': CommandState.expiredBeforeDispatch,
  'CANCELLED': CommandState.cancelled,
  'SUCCEEDED': CommandState.succeeded,
  'TIMED_OUT': CommandState.timedOut,
};

/// Giải mã CommandDTO đóng, kiểm quan hệ giữa state, outcome và bằng chứng read-back.
CommandDto parseCommandDto(Object? value) {
  final body = wireObject(value, {
    'id',
    'workspaceId',
    'deviceId',
    'actuatorKey',
    'type',
    'source',
    'state',
    'outcome',
    'requestedValue',
    'reported',
    'issuedAt',
    'expiresAt',
    'revision',
    'resultCode',
    'acceptedAt',
    'completedAt',
    'resultReceivedAt',
    'observedAt',
    'provenance',
    'resolutionStatus',
    'resolutionReason',
    'resolvedBy',
    'resolvedAt',
    'manualObservation',
    'lateEvidence',
  });
  final state = wireEnum(_states, body['state']);
  final outcome = wireEnum({
    'PENDING': CommandOutcome.pending,
    'SUCCEEDED': CommandOutcome.succeeded,
    'FAILED': CommandOutcome.failed,
    'UNKNOWN': CommandOutcome.unknown,
  }, body['outcome']);
  final expectedOutcome = switch (state) {
    CommandState.admitted ||
    CommandState.dispatching ||
    CommandState.dispatched ||
    CommandState.accepted => CommandOutcome.pending,
    CommandState.succeeded => CommandOutcome.succeeded,
    CommandState.timedOut => CommandOutcome.unknown,
    _ => CommandOutcome.failed,
  };
  final status = wireEnum({
    'UNRESOLVED': CommandResolutionStatus.unresolved,
    'ACKNOWLEDGED_UNKNOWN': CommandResolutionStatus.acknowledgedUnknown,
    'DEVICE_CONFIRMED_LATE': CommandResolutionStatus.deviceConfirmedLate,
  }, body['resolutionStatus']);
  final actuator = wireType<String>(body['actuatorKey']);
  final reported = _reported(body['reported'], actuator);
  final observation = wireOptionalUtc(body['observedAt']);
  final received = wireOptionalUtc(body['resultReceivedAt']);
  final completed = wireOptionalUtc(body['completedAt']);
  final resultCode = wireType<String?>(body['resultCode']);
  final reason = wireType<String?>(body['resolutionReason']);
  final resolvedBy = body['resolvedBy'] == null
      ? null
      : wireUuid(body['resolvedBy']);
  final resolvedAt = wireOptionalUtc(body['resolvedAt']);
  final manual = _manualObservation(body['manualObservation']);
  final late = [
    for (final item in wireType<List<Object?>>(body['lateEvidence']))
      _lateEvidence(item, actuator),
  ];
  final provenance = body['provenance'];
  if (body['type'] != 'SET_VALUE' ||
      actuator.isEmpty ||
      resultCode == '' ||
      outcome != expectedOutcome ||
      (completed == null) != (outcome == CommandOutcome.pending) ||
      (reported == null && (observation != null || provenance != null)) ||
      (reported != null &&
          (provenance != 'DEVICE_RESULT' ||
              received == null ||
              (state != CommandState.succeeded &&
                  state != CommandState.failed))) ||
      (state == CommandState.succeeded &&
          (reported == null ||
              observation == null ||
              resultCode != 'APPLIED')) ||
      (status == CommandResolutionStatus.deviceConfirmedLate) !=
          late.isNotEmpty ||
      (status != CommandResolutionStatus.unresolved &&
          state != CommandState.timedOut) ||
      (status == CommandResolutionStatus.unresolved &&
          (reason != null ||
              resolvedBy != null ||
              resolvedAt != null ||
              manual != null)) ||
      (status == CommandResolutionStatus.acknowledgedUnknown &&
          (reason == null ||
              reason.isEmpty ||
              reason.runes.length > 1000 ||
              resolvedBy == null ||
              resolvedAt == null))) {
    throw const FormatException('INVALID_COMMAND_STATE');
  }
  return CommandDto(
    id: wireUuid(body['id']),
    workspaceId: wireUuid(body['workspaceId']),
    deviceId: wireUuid(body['deviceId']),
    actuatorKey: actuator,
    source: wireEnum({
      'MANUAL': CommandSource.manual,
      'INTEGRATION': CommandSource.integration,
      'AUTOMATION': CommandSource.automation,
    }, body['source']),
    state: state,
    outcome: outcome,
    requestedValue: wireScalar(body['requestedValue']),
    reported: reported,
    issuedAt: wireUtc(body['issuedAt']),
    expiresAt: wireUtc(body['expiresAt']),
    revision: wireInt(body['revision'], min: 1),
    resultCode: resultCode,
    acceptedAt: wireOptionalUtc(body['acceptedAt']),
    completedAt: completed,
    resultReceivedAt: received,
    observedAt: observation,
    provenance: provenance == null ? null : CommandProvenance.deviceResult,
    resolutionStatus: status,
    resolutionReason: reason,
    resolvedBy: resolvedBy,
    resolvedAt: resolvedAt,
    manualObservation: manual,
    lateEvidence: List.unmodifiable(late),
  );
}

/// Giữ read-back của đúng actuator, không dùng request value làm giá trị thiết bị.
Map<String, Object?>? _reported(Object? value, String actuator) {
  if (value == null) return null;
  final body = wireObject(value, {actuator});
  return Map.unmodifiable({actuator: wireScalar(body[actuator])});
}

/// Giải mã quan sát do người vận hành ghi ở trục resolution riêng.
CommandManualObservation? _manualObservation(Object? value) {
  if (value == null) return null;
  final item = wireObject(value, {'source', 'value', 'actorId', 'recordedAt'});
  if (item['source'] != 'MANUAL_OBSERVATION')
    throw const FormatException('INVALID_MANUAL_OBSERVATION');
  return CommandManualObservation(
    value: wireScalar(item['value']),
    actorId: wireUuid(item['actorId']),
    recordedAt: wireUtc(item['recordedAt']),
  );
}

/// Kiểm bằng chứng đến muộn mà không đổi outcome UNKNOWN của command.
CommandLateEvidence _lateEvidence(Object? value, String actuator) {
  final item = wireObject(value, {
    'id',
    'source',
    'receivedAt',
    'bodyHash',
    'state',
    'resultCode',
    'reported',
    'appliedAt',
  });
  final hash = wireType<String>(item['bodyHash']);
  final state = wireEnum(_states, item['state']);
  final code = wireType<String>(item['resultCode']);
  final appliedAt = wireOptionalUtc(item['appliedAt']);
  final reported = _reported(item['reported'], actuator);
  if (item['source'] != 'DEVICE_RESULT' ||
      hash.length != 64 ||
      !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash) ||
      (appliedAt != null && appliedAt.length != 24) ||
      (state != CommandState.succeeded && state != CommandState.failed) ||
      (state == CommandState.succeeded &&
          (code != 'APPLIED' || appliedAt == null || reported == null)) ||
      (state == CommandState.failed &&
          !const {
            'EXPIRED',
            'CLOCK_UNSYNCED',
            'CAPABILITY_INVALID',
            'DEVICE_MAINTENANCE',
            'APPLY_FAILED',
            'READBACK_FAILED',
            'READBACK_MISMATCH',
          }.contains(code))) {
    throw const FormatException('INVALID_LATE_EVIDENCE');
  }
  return CommandLateEvidence(
    id: wireUuid(item['id']),
    receivedAt: wireUtc(item['receivedAt']),
    bodyHash: hash,
    state: state,
    resultCode: code,
    reported: reported,
    appliedAt: appliedAt,
  );
}

/// Chỉ nhận mã nghiệp vụ đi cùng HTTP status đã pin.
CommandRepositoryException _commandFailure(
  WorkspaceFailure error,
) => CommandRepositoryException(
  switch ((error.status, error.code)) {
    (400, 'IDEMPOTENCY_KEY_INVALID' || 'IDEMPOTENCY_KEY_REQUIRED') =>
      CommandFailureKind.idempotencyKeyInvalid,
    (409, 'IDEMPOTENCY_CONFLICT') => CommandFailureKind.idempotencyConflict,
    (409, 'IDEMPOTENCY_KEY_EXPIRED') =>
      CommandFailureKind.idempotencyKeyExpired,
    (409, 'DEVICE_OFFLINE') => CommandFailureKind.deviceOffline,
    (409, 'DEVICE_MAINTENANCE') => CommandFailureKind.deviceMaintenance,
    (409, 'DEVICE_BUSY') => CommandFailureKind.deviceBusy,
    (409, 'DEVICE_STATE_CONFLICT') => CommandFailureKind.deviceStateConflict,
    (409, 'CLOCK_UNSYNCED') => CommandFailureKind.clockUnsynced,
    (428, 'PRECONDITION_REQUIRED') => CommandFailureKind.preconditionRequired,
    (412, 'VERSION_CONFLICT') => CommandFailureKind.versionConflict,
    (409, 'COMMAND_NOT_UNKNOWN') => CommandFailureKind.commandNotUnknown,
    (409, 'COMMAND_ALREADY_RESOLVED') =>
      CommandFailureKind.commandAlreadyResolved,
    (404, 'COMMAND_INTENT_NOT_FOUND') => CommandFailureKind.intentNotFound,
    (404, 'RESOURCE_NOT_FOUND') => CommandFailureKind.resourceNotFound,
    (401, _) || (_, 'CONTEXT_CHANGED') => CommandFailureKind.unauthorized,
    (403, _) => CommandFailureKind.forbidden,
    (503, _) ||
    (_, 'NETWORK_UNAVAILABLE') => CommandFailureKind.networkUncertain,
    (400 || 413 || 415 || 422, _) => CommandFailureKind.commandInvalid,
    _ => CommandFailureKind.protocol,
  },
  'Không thể xác minh trạng thái lệnh.',
  currentRevision: error.currentRevision,
);
