import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'push_models.dart';

/// Boundary lưu trữ bền vững cho `installationId`, `installationProof` và `installationSequence`.
/// Tách biệt namespace với session auth và phải tồn tại qua logout (`FEAT-TN-045` §8.2–8.4).
abstract interface class PushInstallationStore {
  /// Đọc thông tin cài đặt hiện tại từ vùng nhớ bảo mật, trả null nếu chưa khởi tạo.
  Future<PushInstallationRecord?> readRecord();

  /// Lưu nguyên tử `PushInstallationRecord` và chờ xác nhận ACK từ OS secure storage.
  Future<void> writeRecord(PushInstallationRecord record);

  /// Xóa bản ghi cũ khi thực hiện recovery cài đặt mới (mất proof/rollback).
  Future<void> deleteRecord();
}

/// Adapter `FlutterSecureStorage` dùng namespace riêng `nexa_push_installation_v1`.
final class SecurePushInstallationStore implements PushInstallationStore {
  /// Khởi tạo store cô lập với `nexa_auth_session_v1` để logout auth không làm mất `installationProof`.
  const SecurePushInstallationStore();

  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(
      resetOnError: false,
      storageNamespace: 'nexa_push_installation_v1',
    ),
  );
  static const _recordKey = 'push_installation_record_v1';

  /// Đọc record JSON từ secure storage; ném `FormatException` nếu dữ liệu bị hỏng/sai schema.
  @override
  Future<PushInstallationRecord?> readRecord() async {
    final raw = await _storage.read(key: _recordKey);
    if (raw == null || raw.isEmpty) return null;
    return PushInstallationRecord.fromJson(jsonDecode(raw));
  }

  /// Ghi đè record xuống secure storage và chờ plugin xác nhận ACK.
  @override
  Future<void> writeRecord(PushInstallationRecord record) =>
      _storage.write(key: _recordKey, value: jsonEncode(record.toJson()));

  /// Xóa record hiện hành khỏi namespace push (dùng riêng khi reset sang installationId mới).
  @override
  Future<void> deleteRecord() => _storage.delete(key: _recordKey);
}
