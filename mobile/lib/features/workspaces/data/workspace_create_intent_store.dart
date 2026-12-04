import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../../auth/data/app_auth_failure.dart';

/// Chỉ lưu metadata của một create chưa đối soát cho từng account, không lưu body.
final class WorkspaceCreateIntentStore {
  /// Dùng kho riêng để logout không xóa nhầm descriptor của POST chưa rõ kết quả.
  const WorkspaceCreateIntentStore();

  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(
      resetOnError: false,
      storageNamespace: 'nexa_workspace_create_v1',
    ),
  );
  static const _native = MethodChannel('dev.nexa.nexa_iot/batch1');

  /// Dùng lại khóa nếu body khớp trong cửa sổ receipt; khác body giữ intent cũ.
  /// Input
  /// Param: account — account đã xác minh, xác định partition lưu trữ.
  /// Param: body — payload cố định gửi API, chỉ lưu SHA-256.
  /// Param: now — thời điểm UTC để chặn replay ngoài cửa sổ 24 giờ.
  /// Output: khóa đã có ACK ghi hoặc khóa retry; lỗi lưu trữ chặn POST.
  Future<String> prepare(
    String account,
    Map<String, Object?> body,
    DateTime now,
  ) async {
    // Tận dụng SHA-256 native đã có; phương thức chỉ băm byte, không biết endpoint.
    final bytes = await _native.invokeMethod<Uint8List>(
      'digestCommandBody',
      Uint8List.fromList(utf8.encode(jsonEncode(body))),
    );
    if (bytes == null || bytes.length != 32) {
      throw const FormatException('WORKSPACE_CREATE_DIGEST');
    }
    final hash = base64UrlEncode(bytes);
    final storageKey = _key(account);
    final raw = await _storage.read(key: storageKey);
    if (raw != null) {
      final item = jsonDecode(raw);
      if (item is! Map<String, dynamic> ||
          item['key'] is! String ||
          !RegExp(r'^[A-Za-z0-9_-]{32}$').hasMatch(item['key'] as String) ||
          item['hash'] is! String ||
          item['time'] is! int) {
        throw const FormatException('WORKSPACE_CREATE_DESCRIPTOR');
      }
      final age = now.difference(
        DateTime.fromMillisecondsSinceEpoch(item['time'] as int, isUtc: true),
      );
      if (age.isNegative ||
          (age < const Duration(hours: 24) && item['hash'] != hash) ||
          (age >= const Duration(hours: 24) && item['hash'] == hash)) {
        throw const AppAuthFailure(AppAuthFailureKind.workspaceCreatePending);
      }
      if (age < const Duration(hours: 24)) return item['key'] as String;
    }
    final random = Random.secure();
    final key = base64UrlEncode(
      List<int>.generate(
        24,

        /// Sinh byte ngẫu nhiên độc lập cho khóa receipt, không dùng danh tính.
        (_) => random.nextInt(256),
      ),
    );
    await _storage.write(
      key: storageKey,
      value: jsonEncode({
        'key': key,
        'hash': hash,
        'time': now.millisecondsSinceEpoch,
      }),
    );
    return key;
  }

  /// Chỉ bỏ intent của đúng account sau ACK hoặc lỗi chắc chắn chưa tạo.
  Future<void> clear(String account) => _storage.delete(key: _key(account));

  /// Chuẩn hóa UUID để các representation không tạo hai partition.
  String _key(String account) => 'workspace.create.${account.toLowerCase()}';
}
