import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../../core/validation/batch_wire.dart';
import 'command_models.dart';
import 'http_command_repository.dart';

typedef PendingCommandScope = ({
  String accountId,
  String workspaceId,
  String deviceId,
  String actuatorKey,
});

abstract interface class PendingCommandStore {
  /// Đọc descriptor của actuator trong đúng scope, không đọc kho bearer.
  Future<PendingCommandDescriptor?> read(PendingCommandScope scope);

  /// Ghi metadata khôi phục trước khi cho phép gửi request mutation.
  Future<void> write(
    PendingCommandScope scope,
    PendingCommandDescriptor descriptor,
  );

  /// Xóa đúng bản ghi của actuator khi intent không còn theo dõi được.
  Future<void> delete(PendingCommandScope scope);
}

final class SecurePendingCommandStore implements PendingCommandStore {
  /// Dùng key riêng với credential và các rules loại backup hiện có.
  const SecurePendingCommandStore([
    this._storage = const FlutterSecureStorage(),
  ]);
  final FlutterSecureStorage _storage;

  /// Mã hóa namespace để stream key không thể tách hoặc đổi partition.
  static String _key(PendingCommandScope scope) =>
      'batch1.command.${base64Url.encode(utf8.encode(jsonEncode([scope.accountId.toLowerCase(), scope.workspaceId.toLowerCase(), scope.deviceId.toLowerCase(), scope.actuatorKey])))}';

  /// Kiểm bản ghi đã giải mã thuộc đúng scope; lỗi storage giữ intent bị khóa.
  @override
  Future<PendingCommandDescriptor?> read(PendingCommandScope scope) async {
    final value = await _storage.read(key: _key(scope));
    if (value == null) return null;
    final item = wireObject(jsonDecode(value), {
      'idempotencyKey',
      'bodyHash',
      'submittedAt',
      'commandId',
      'submissionUncertain',
    });
    final hash = wireType<String>(item['bodyHash']);
    if (hash.length != 64 || !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash)) {
      throw const FormatException('INVALID_COMMAND_DESCRIPTOR');
    }
    return PendingCommandDescriptor(
      accountId: scope.accountId,
      workspaceId: scope.workspaceId,
      deviceId: scope.deviceId,
      actuatorKey: scope.actuatorKey,
      idempotencyKey: validatedCommandKey(
        wireType<String>(item['idempotencyKey']),
      ),
      bodyHash: hash,
      submittedAt: wireUtc(item['submittedAt']),
      commandId: item['commandId'] == null ? null : wireUuid(item['commandId']),
      submissionUncertain: wireType<bool>(item['submissionUncertain']),
    );
  }

  /// Ghi metadata tối thiểu, không lưu payload actuator, token hoặc offline outbox.
  @override
  Future<void> write(
    PendingCommandScope scope,
    PendingCommandDescriptor descriptor,
  ) => _storage.write(
    key: _key(scope),
    value: jsonEncode({
      'idempotencyKey': descriptor.idempotencyKey,
      'bodyHash': descriptor.bodyHash,
      'submittedAt': descriptor.submittedAt,
      'commandId': descriptor.commandId,
      'submissionUncertain': descriptor.submissionUncertain,
    }),
  );

  /// Xóa theo key riêng, không enumerate các mục secure storage.
  @override
  Future<void> delete(PendingCommandScope scope) =>
      _storage.delete(key: _key(scope));
}

final class CommandIntentTracker {
  /// Tách bền vững trạng thái theo dõi khỏi widget và không giữ request đã gửi.
  CommandIntentTracker(
    this._repository,
    this._store, {
    DateTime Function()? now,
    Future<String> Function(Map<String, Object?>)? digest,
  }) : _now = now ?? DateTime.now,
       _digest = digest ?? _androidDigest;

  final CommandRepository _repository;
  final PendingCommandStore _store;
  final DateTime Function() _now;
  final Future<String> Function(Map<String, Object?>) _digest;
  final _busy = <PendingCommandScope>{};

  /// Trả descriptor trong 24h; clock lùi chỉ cho giữ trạng thái không chắc chắn.
  Future<PendingCommandDescriptor?> pending(PendingCommandScope scope) =>
      _exclusive(
        scope,

        /// Tuần tự hóa cleanup hết hạn với việc ghi cùng descriptor.
        () => _readPending(scope),
      );

  /// Kiểm TTL dưới khóa cùng actuator để cleanup không đụng intent mới.
  Future<PendingCommandDescriptor?> _readPending(
    PendingCommandScope scope,
  ) async {
    final descriptor = await _store.read(scope);
    if (descriptor == null) return null;
    final age = _now().toUtc().difference(
      DateTime.parse(descriptor.submittedAt),
    );
    if (age >= const Duration(hours: 24)) {
      await _store.delete(scope);
      return null;
    }
    return descriptor;
  }

  /// Đối soát chỉ bằng GET theo ID đã biết hoặc lookup key của intent.
  Future<CommandDto?> recover(PendingCommandScope scope) => _exclusive(
    scope,

    /// Giữ descriptor khi lookup 404 vì kết quả vẫn không xác định.
    () async {
      final descriptor = await _readPending(scope);
      if (descriptor == null) return null;
      final id = descriptor.commandId;
      final result = id == null
          ? await _repository.lookupCommandByKey(
              scope.workspaceId,
              scope.deviceId,
              descriptor.idempotencyKey,
            )
          : await _repository.getCommand(scope.workspaceId, id);
      if (result != null) await _record(scope, descriptor, result);
      return result;
    },
  );

  /// Gửi intent mới đã được xác nhận hoặc retry do người dùng chọn với đúng key và body.
  Future<CommandDto> submit(
    PendingCommandScope scope,
    Object value, {
    bool explicitRetry = false,
  }) => _exclusive(
    scope,

    /// Hoàn thành secure storage ACK trước POST; không tự gửi từ pending hoặc resume.
    () async {
      final current = await _readPending(scope);
      final hash = await _digest(setValueBody(scope.actuatorKey, value));
      final now = _now().toUtc();
      if (explicitRetry) {
        if (current == null ||
            !current.submissionUncertain ||
            current.bodyHash != hash ||
            now.isBefore(DateTime.parse(current.submittedAt))) {
          throw const CommandRepositoryException(
            CommandFailureKind.idempotencyConflict,
            'Không thể gửi lại intent này.',
          );
        }
      } else if (current != null) {
        final id = current.commandId;
        final previous = id == null
            ? null
            : await _repository.getCommand(scope.workspaceId, id);
        if (previous == null ||
            previous.isPending ||
            previous.canAcknowledgeUnknown) {
          throw const CommandRepositoryException(
            CommandFailureKind.deviceBusy,
            'Thiết bị còn lệnh đang theo dõi hoặc cần đối soát.',
          );
        }
        await _record(scope, current, previous);
      }
      final descriptor =
          (explicitRetry ? current : null) ??
          PendingCommandDescriptor(
            accountId: scope.accountId,
            workspaceId: scope.workspaceId,
            deviceId: scope.deviceId,
            actuatorKey: scope.actuatorKey,
            idempotencyKey: newCommandKey(),
            bodyHash: hash,
            submittedAt: now.toIso8601String(),
            submissionUncertain: true,
          );
      if (!explicitRetry) await _store.write(scope, descriptor);
      final request = SubmitSetValueRequest(
        workspaceId: scope.workspaceId,
        deviceId: scope.deviceId,
        actuatorKey: scope.actuatorKey,
        value: value,
        idempotencyKey: descriptor.idempotencyKey,
      );
      final CommandDto result;
      try {
        result = await _repository.submitSetValue(request);
      } on CommandRepositoryException catch (error) {
        // Chỉ xóa intent mới khi provider trả lỗi từ chối nghiệp vụ đã nhận diện.
        if (!explicitRetry &&
            const {
              CommandFailureKind.commandInvalid,
              CommandFailureKind.deviceOffline,
              CommandFailureKind.deviceMaintenance,
              CommandFailureKind.deviceBusy,
              CommandFailureKind.deviceStateConflict,
              CommandFailureKind.clockUnsynced,
              CommandFailureKind.resourceNotFound,
              CommandFailureKind.forbidden,
            }.contains(error.kind)) {
          if (current == null) {
            await _store.delete(scope);
          } else {
            await _store.write(scope, current);
          }
        }
        rethrow;
      }
      await _record(scope, descriptor, result);
      return result;
    },
  );

  /// Chỉ lưu ID sau khi DTO còn thuộc đúng actuator; terminal được giữ để đối soát.
  Future<void> _record(
    PendingCommandScope scope,
    PendingCommandDescriptor old,
    CommandDto result,
  ) async {
    if (!sameWireId(result.workspaceId, scope.workspaceId) ||
        !sameWireId(result.deviceId, scope.deviceId) ||
        result.actuatorKey != scope.actuatorKey ||
        (old.commandId != null && !sameWireId(old.commandId!, result.id))) {
      throw const CommandRepositoryException(
        CommandFailureKind.protocol,
        'Phản hồi không khớp lệnh theo dõi.',
      );
    }
    if (old.commandId != null && !old.submissionUncertain) return;
    await _store.write(
      scope,
      PendingCommandDescriptor(
        accountId: scope.accountId,
        workspaceId: scope.workspaceId,
        deviceId: scope.deviceId,
        actuatorKey: scope.actuatorKey,
        idempotencyKey: old.idempotencyKey,
        bodyHash: old.bodyHash,
        submittedAt: old.submittedAt,
        commandId: result.id,
        submissionUncertain: false,
      ),
    );
  }

  /// Giữ một mutation hoặc lookup tại một thời điểm cho mỗi actuator.
  Future<T> _exclusive<T>(
    PendingCommandScope scope,
    Future<T> Function() action,
  ) async {
    if (!_busy.add(scope)) {
      throw const CommandRepositoryException(
        CommandFailureKind.deviceBusy,
        'Một thao tác đang được xử lý.',
      );
    }
    try {
      return await action();
    } finally {
      _busy.remove(scope);
    }
  }
}

/// Tạo key ngẫu nhiên cho một ý định do người dùng mới xác nhận.
String newCommandKey() {
  final random = Random.secure();
  return List.generate(
        24,

        /// Bổ sung byte ngẫu nhiên vào key opaque, không dùng định danh cá nhân.
        (_) => random.nextInt(256),
      )
      .map(
        /// Chuyển byte thành hai ký tự ASCII có thể gửi trong header.
        (value) => value.toRadixString(16).padLeft(2, '0'),
      )
      .join();
}

/// Băm body ổn định bằng SHA-256 của Android để nhận diện retry cùng body trong 24h.
Future<String> _androidDigest(Map<String, Object?> body) async {
  const platform = MethodChannel('dev.nexa.nexa_iot/batch1');
  final digest = await platform.invokeMethod<Uint8List>(
    'digestCommandBody',
    Uint8List.fromList(utf8.encode(jsonEncode(body))),
  );
  if (digest == null || digest.length != 32)
    throw const FormatException('COMMAND_DIGEST_UNAVAILABLE');
  return digest
      .map(
        /// Giữ chính xác 64 ký tự hex cho descriptor.
        (byte) => byte.toRadixString(16).padLeft(2, '0'),
      )
      .join();
}
