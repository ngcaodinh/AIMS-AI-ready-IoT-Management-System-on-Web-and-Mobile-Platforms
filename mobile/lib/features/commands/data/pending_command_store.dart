import 'dart:convert';
import 'dart:io' show Platform;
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

  /// Gửi intent mới hoặc retry đúng key/body, chạy kiểm tra retry sau khi đã đọc secure storage.
  Future<CommandDto> submit(
    PendingCommandScope scope,
    Object value, {
    bool explicitRetry = false,
    Future<void> Function()? beforeRetryPost,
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
      // Kiểm tra scope và presence hiện hành sát POST của lượt retry, sau khi hoàn tất mọi thao tác local.
      if (explicitRetry && beforeRetryPost != null) await beforeRetryPost();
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

/// Băm body ổn định bằng SHA-256 của Android để nhận diện retry cùng body trong 24h; dùng SHA-256 Dart thuần ngoài Android hoặc khi thiếu plugin.
Future<String> _androidDigest(Map<String, Object?> body) async {
  final encoded = Uint8List.fromList(utf8.encode(jsonEncode(body)));
  if (!Platform.isAndroid) {
    return _sha256Hex(encoded);
  }
  const platform = MethodChannel('dev.nexa.nexa_iot/batch1');
  Uint8List? digest;
  try {
    digest = await platform.invokeMethod<Uint8List>(
      'digestCommandBody',
      encoded,
    );
  } on MissingPluginException {
    return _sha256Hex(encoded);
  }
  if (digest == null || digest.length != 32)
    throw const FormatException('COMMAND_DIGEST_UNAVAILABLE');
  return digest
      .map(
        /// Giữ chính xác 64 ký tự hex cho descriptor.
        (byte) => byte.toRadixString(16).padLeft(2, '0'),
      )
      .join();
}

/// Tính SHA-256 thuần Dart theo FIPS 180-4 khi chạy trên host test không gắn Android plugin.
/// Input
/// Param: bytes — mảng byte UTF-8 cần băm.
/// Output: chuỗi SHA-256 hex 64 ký tự viết thường.
String _sha256Hex(List<int> bytes) {
  const k = <int>[
    0x428a2f98,
    0x71374491,
    0xb5c0fbcf,
    0xe9b5dba5,
    0x3956c25b,
    0x59f111f1,
    0x923f82a4,
    0xab1c5ed5,
    0xd807aa98,
    0x12835b01,
    0x243185be,
    0x550c7dc3,
    0x72be5d74,
    0x80deb1fe,
    0x9bdc06a7,
    0xc19bf174,
    0xe49b69c1,
    0xefbe4786,
    0x0fc19dc6,
    0x240ca1cc,
    0x2de92c6f,
    0x4a7484aa,
    0x5cb0a9dc,
    0x76f988da,
    0x983e5152,
    0xa831c66d,
    0xb00327c8,
    0xbf597fc7,
    0xc6e00bf3,
    0xd5a79147,
    0x06ca6351,
    0x14292967,
    0x27b70a85,
    0x2e1b2138,
    0x4d2c6dfc,
    0x53380d13,
    0x650a7354,
    0x766a0abb,
    0x81c2c92e,
    0x92722c85,
    0xa2bfe8a1,
    0xa81a664b,
    0xc24b8b70,
    0xc76c51a3,
    0xd192e819,
    0xd6990624,
    0xf40e3585,
    0x106aa070,
    0x19a4c116,
    0x1e376c08,
    0x2748774c,
    0x34b0bcb5,
    0x391c0cb3,
    0x4ed8aa4a,
    0x5b9cca4f,
    0x682e6ff3,
    0x748f82ee,
    0x78a5636f,
    0x84c87814,
    0x8cc70208,
    0x90befffa,
    0xa4506ceb,
    0xbef9a3f7,
    0xc67178f2,
  ];
  final h = <int>[
    0x6a09e667,
    0xbb67ae85,
    0x3c6ef372,
    0xa54ff53a,
    0x510e527f,
    0x9b05688c,
    0x1f83d9ab,
    0x5be0cd19,
  ];
  int rotr(int x, int n) =>
      ((x & 0xffffffff) >> n) | ((x << (32 - n)) & 0xffffffff);

  final bitLen = bytes.length * 8;
  final padded = <int>[...bytes, 0x80];
  while ((padded.length % 64) != 56) {
    padded.add(0);
  }
  for (var shift = 56; shift >= 0; shift -= 8) {
    padded.add((bitLen >> shift) & 0xff);
  }

  final w = List<int>.filled(64, 0);
  for (var offset = 0; offset < padded.length; offset += 64) {
    for (var i = 0; i < 16; i++) {
      final base = offset + i * 4;
      w[i] =
          (padded[base] << 24) |
          (padded[base + 1] << 16) |
          (padded[base + 2] << 8) |
          padded[base + 3];
    }
    for (var i = 16; i < 64; i++) {
      final s0 =
          rotr(w[i - 15], 7) ^
          rotr(w[i - 15], 18) ^
          ((w[i - 15] & 0xffffffff) >> 3);
      final s1 =
          rotr(w[i - 2], 17) ^
          rotr(w[i - 2], 19) ^
          ((w[i - 2] & 0xffffffff) >> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xffffffff;
    }
    var a = h[0], b = h[1], c = h[2], d = h[3];
    var e = h[4], f = h[5], g = h[6], hh = h[7];
    for (var i = 0; i < 64; i++) {
      final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final ch = (e & f) ^ ((~e) & g);
      final temp1 = (hh + s1 + ch + k[i] + w[i]) & 0xffffffff;
      final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = (s0 + maj) & 0xffffffff;
      hh = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xffffffff;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xffffffff;
    }
    h[0] = (h[0] + a) & 0xffffffff;
    h[1] = (h[1] + b) & 0xffffffff;
    h[2] = (h[2] + c) & 0xffffffff;
    h[3] = (h[3] + d) & 0xffffffff;
    h[4] = (h[4] + e) & 0xffffffff;
    h[5] = (h[5] + f) & 0xffffffff;
    h[6] = (h[6] + g) & 0xffffffff;
    h[7] = (h[7] + hh) & 0xffffffff;
  }
  return h
      .map(
        /// Xuất 8 word 32-bit big-endian thành chuỗi hex 64 ký tự.
        (word) => word.toRadixString(16).padLeft(8, '0'),
      )
      .join();
}
