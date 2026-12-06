import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Loại thao tác vật lý hoặc thực thi có thể bị mất phản hồi HTTP (`FEAT-TN-043` / `044`).
enum AmbiguousIntentKind { command, ruleRunNow }

/// Trạng thái đối soát cục bộ của một request đã phát nhưng chưa rõ kết quả (`SUBMISSION_UNCERTAIN` khác `UNKNOWN` server).
enum AmbiguousIntentState {
  submissionUncertain,
  awaitingServerResult,
  reconciledTerminal,
}

/// Descriptor đọc-chỉ dùng tra cứu lại thao tác đã phát (`GET /commands/{id}` hoặc lookup); TUYỆT ĐỐI KHÔNG tự replay POST.
final class AmbiguousIntentDescriptor {
  /// Tạo bản ghi nhận diện tối thiểu không chứa tham số thô hay bí mật thiết bị.
  /// Input
  /// Param: accountId — UUID tài khoản sở hữu intent.
  /// Param: workspaceId — UUID workspace phát lệnh/run.
  /// Param: targetId — UUID thiết bị (với command) hoặc rule (với RunNow).
  /// Param: kind — loại thao tác (`command` hoặc `ruleRunNow`).
  /// Param: idempotencyKey — khóa idempotency cố định 16–128 ASCII đã gắn vào request gốc.
  /// Param: bodyHash — digest SHA-256 của request canonical (không phải quyền truy cập).
  /// Param: submittedAtUtc — thời điểm bắt đầu gửi theo UTC.
  /// Param: serverOperationId — `commandId` hoặc `executionId` nếu đã nhận được (null nếu mất response 202).
  /// Param: serverState — trạng thái server gần nhất đọc được qua GET (`PENDING`, `UNKNOWN`, `SUCCEEDED`, `FAILED`, ...).
  /// Param: serverRevision — revision mới nhất của command/execution để chặn response cũ lùi trạng thái.
  /// Param: clockUntrusted — true nếu phát hiện đồng hồ máy lùi sau cold start (`RC-OFFLINE-012`).
  const AmbiguousIntentDescriptor({
    required this.accountId,
    required this.workspaceId,
    required this.targetId,
    required this.kind,
    required this.idempotencyKey,
    required this.bodyHash,
    required this.submittedAtUtc,
    this.serverOperationId,
    this.serverState,
    this.serverRevision = 0,
    this.clockUntrusted = false,
  });

  final String accountId;
  final String workspaceId;
  final String targetId;
  final AmbiguousIntentKind kind;
  final String idempotencyKey;
  final String bodyHash;
  final DateTime submittedAtUtc;
  final String? serverOperationId;
  final String? serverState;
  final int serverRevision;
  final bool clockUntrusted;

  /// Output: trạng thái phân biệt giữa chưa xác nhận tiếp nhận (`SUBMISSION_UNCERTAIN`) và đã có ID chờ outcome server.
  AmbiguousIntentState get uiState {
    if (serverState == 'SUCCEEDED' ||
        serverState == 'FAILED' ||
        serverState == 'CANCELLED' ||
        serverState == 'EXPIRED') {
      return AmbiguousIntentState.reconciledTerminal;
    }
    if (serverOperationId != null || serverState != null) {
      return AmbiguousIntentState.awaitingServerResult;
    }
    return AmbiguousIntentState.submissionUncertain;
  }

  /// Kiểm tra descriptor đã quá hạn lưu trữ 24 giờ tính từ `submittedAtUtc` chưa.
  /// Input
  /// Param: nowUtc — thời điểm hiện tại theo UTC.
  /// Output: true khi đã quá 24 giờ; lưu ý hết hạn không chứng minh thao tác chưa từng chạy (`RC-OFFLINE-009`).
  bool isExpiredAt(DateTime nowUtc) =>
      nowUtc.toUtc().difference(submittedAtUtc.toUtc()) >=
      const Duration(hours: 24);

  /// Tạo bản sao cập nhật kết quả đối soát từ GET theo quy tắc monotonic revision.
  /// Input
  /// Param: operationId — `commandId`/`executionId` server trả về.
  /// Param: state — trạng thái authoritative từ server (ví dụ `UNKNOWN`, `SUCCEEDED`, `FAILED`).
  /// Param: revision — revision của đối tượng trên server.
  /// Output: descriptor mới hoặc giữ nguyên nếu revision truyền vào cũ hơn bản hiện có.
  AmbiguousIntentDescriptor reconcileServerResult({
    String? operationId,
    String? state,
    int revision = 0,
  }) {
    if (revision < serverRevision) {
      return this;
    }
    return AmbiguousIntentDescriptor(
      accountId: accountId,
      workspaceId: workspaceId,
      targetId: targetId,
      kind: kind,
      idempotencyKey: idempotencyKey,
      bodyHash: bodyHash,
      submittedAtUtc: submittedAtUtc,
      serverOperationId: operationId ?? serverOperationId,
      serverState: state ?? serverState,
      serverRevision: revision > serverRevision ? revision : serverRevision,
      clockUntrusted: clockUntrusted,
    );
  }

  /// Tạo bản sao đánh dấu đồng hồ không đáng tin cậy khi phát hiện lùi giờ sau restart.
  AmbiguousIntentDescriptor markClockUntrusted() => AmbiguousIntentDescriptor(
    accountId: accountId,
    workspaceId: workspaceId,
    targetId: targetId,
    kind: kind,
    idempotencyKey: idempotencyKey,
    bodyHash: bodyHash,
    submittedAtUtc: submittedAtUtc,
    serverOperationId: serverOperationId,
    serverState: serverState,
    serverRevision: serverRevision,
    clockUntrusted: true,
  );

  /// Tuần tự hóa JSON đóng vào secure storage (tuyệt đối không lưu password/raw payload/token).
  Map<String, Object?> toJson() => {
    'version': 1,
    'accountId': accountId,
    'workspaceId': workspaceId,
    'targetId': targetId,
    'kind': kind.name,
    'idempotencyKey': idempotencyKey,
    'bodyHash': bodyHash,
    'submittedAtUtc': submittedAtUtc.toUtc().toIso8601String(),
    'serverOperationId': serverOperationId,
    'serverState': serverState,
    'serverRevision': serverRevision,
    'clockUntrusted': clockUntrusted,
  };

  /// Giải mã descriptor từ secure storage; ném `FormatException` nếu dữ liệu hỏng.
  factory AmbiguousIntentDescriptor.fromJson(Object? value) {
    if (value is! Map<String, Object?> || value['version'] != 1) {
      throw const FormatException('INVALID_INTENT_DESCRIPTOR');
    }
    final kindRaw = value['kind'];
    final kind = AmbiguousIntentKind.values.firstWhere(
      (item) => item.name == kindRaw,
      orElse: () => throw const FormatException('INVALID_INTENT_KIND'),
    );
    final submitted = DateTime.tryParse(
      value['submittedAtUtc'] as String? ?? '',
    );
    if (submitted == null) {
      throw const FormatException('INVALID_INTENT_TIMESTAMP');
    }
    return AmbiguousIntentDescriptor(
      accountId: value['accountId'] as String,
      workspaceId: value['workspaceId'] as String,
      targetId: value['targetId'] as String,
      kind: kind,
      idempotencyKey: value['idempotencyKey'] as String,
      bodyHash: value['bodyHash'] as String,
      submittedAtUtc: submitted.toUtc(),
      serverOperationId: value['serverOperationId'] as String?,
      serverState: value['serverState'] as String?,
      serverRevision: (value['serverRevision'] as int?) ?? 0,
      clockUntrusted: (value['clockUntrusted'] as bool?) ?? false,
    );
  }
}

/// Boundary lưu descriptor bảo vệ trước khi phát `POST` command hoặc `RunNow` (`FEAT-TN-043` §8.3).
abstract interface class AmbiguousIntentStore {
  /// Đọc toàn bộ descriptor thuộc một tài khoản (cần tách biệt theo account).
  Future<List<AmbiguousIntentDescriptor>> readAll();

  /// Ghi đè danh sách descriptor một cách nguyên tử trước khi phát POST.
  Future<void> writeAll(List<AmbiguousIntentDescriptor> items);

  /// Xóa sạch mọi descriptor khi logout hoặc dọn tài khoản.
  Future<void> clearAll();
}

/// Lưu trữ descriptor trên `FlutterSecureStorage` với namespace riêng biệt khỏi session và push proof.
final class SecureAmbiguousIntentStore implements AmbiguousIntentStore {
  /// Dùng namespace `nexa_ambiguous_intent_v1` để không đụng key auth hoặc push proof.
  const SecureAmbiguousIntentStore();

  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(
      resetOnError: false,
      storageNamespace: 'nexa_ambiguous_intent_v1',
    ),
  );
  static const _key = 'pending_descriptors_v1';

  /// Đọc danh sách descriptor đã lưu trong secure storage.
  @override
  Future<List<AmbiguousIntentDescriptor>> readAll() async {
    final raw = await _storage.read(key: _key);
    if (raw == null || raw.isEmpty) return const [];
    final decoded = jsonDecode(raw);
    if (decoded is! List<Object?>) {
      throw const FormatException('INVALID_INTENT_LIST');
    }
    return decoded.map(AmbiguousIntentDescriptor.fromJson).toList();
  }

  /// Ghi danh sách descriptor xuống secure storage và chờ plugin xác nhận ACK.
  @override
  Future<void> writeAll(List<AmbiguousIntentDescriptor> items) =>
      _storage.write(
        key: _key,
        value: jsonEncode(items.map((item) => item.toJson()).toList()),
      );

  /// Xóa key danh sách descriptor của app.
  @override
  Future<void> clearAll() => _storage.delete(key: _key);
}

/// Quản lý vòng đời descriptor đọc-chỉ (`FEAT-TN-043` / `044`): commit trước POST, GET reconcile, zero auto-replay.
final class AmbiguousIntentTracker {
  /// Khởi tạo tracker gắn store bảo vệ và đồng hồ UTC hiện tại.
  /// Input
  /// Param: store — bộ lưu bền vững tách biệt với session.
  /// Param: nowUtc — hàm lấy thời điểm UTC để kiểm tra TTL 24 giờ và lùi đồng hồ.
  AmbiguousIntentTracker({
    required AmbiguousIntentStore store,
    DateTime Function()? nowUtc,
  }) : _store = store,
       _nowUtc = nowUtc ?? (() => DateTime.now().toUtc());

  final AmbiguousIntentStore _store;
  final DateTime Function() _nowUtc;
  List<AmbiguousIntentDescriptor> _items = const [];

  /// Output: danh sách descriptor thuộc đúng `(accountId, workspaceId)` để hiển thị UI đối soát.
  /// Lưu ý: chuyển workspace chỉ ẩn danh sách A, không xóa dữ liệu đối soát khi quay lại A (`RC-OFFLINE-007`).
  List<AmbiguousIntentDescriptor> itemsForScope(
    String accountId,
    String workspaceId,
  ) => List.unmodifiable(
    _items.where(
      (item) => item.accountId == accountId && item.workspaceId == workspaceId,
    ),
  );

  /// Nạp lại descriptor sau cold-start và phát hiện đồng hồ bị lùi để đánh dấu không đáng tin.
  /// Chỉ dọn bản ghi hết hạn 24h khi đồng hồ bình thường; TUYỆT ĐỐI không phát POST tự động (`RC-OFFLINE-001`).
  Future<void> restoreAndPrune(String currentAccountId) async {
    final loaded = await _store.readAll();
    final now = _nowUtc().toUtc();
    final updated = <AmbiguousIntentDescriptor>[];
    for (final item in loaded) {
      // Tài khoản khác đang đăng nhập không được giữ descriptor của tài khoản trước (`RC-OFFLINE-007`).
      if (item.accountId != currentAccountId) continue;
      if (now.isBefore(item.submittedAtUtc)) {
        updated.add(item.markClockUntrusted());
      } else if (!item.isExpiredAt(now)) {
        updated.add(item);
      }
    }
    _items = List.unmodifiable(updated);
    await _store.writeAll(_items);
  }

  /// Ghi descriptor bền vững TRƯỚC KHI phát request POST thật; nếu ghi lỗi thì caller CẤM gửi POST (`RC-OFFLINE-002`).
  /// Input
  /// Param: descriptor — metadata của intent sắp gửi (đã có `idempotencyKey` và `bodyHash`).
  Future<void> recordBeforePost(AmbiguousIntentDescriptor descriptor) async {
    final next = [
      for (final item in _items)
        if (!(item.accountId == descriptor.accountId &&
            item.workspaceId == descriptor.workspaceId &&
            item.idempotencyKey == descriptor.idempotencyKey))
          item,
      descriptor,
    ];
    await _store.writeAll(next);
    _items = List.unmodifiable(next);
  }

  /// Cập nhật kết quả sau khi nhận phản hồi `202` hoặc kết quả `GET /commands/{id}` / `GET /executions/{id}`.
  Future<void> reconcile({
    required String accountId,
    required String workspaceId,
    required String idempotencyKey,
    String? serverOperationId,
    String? serverState,
    int revision = 0,
  }) async {
    final next = [
      for (final item in _items)
        if (item.accountId == accountId &&
            item.workspaceId == workspaceId &&
            item.idempotencyKey == idempotencyKey)
          item.reconcileServerResult(
            operationId: serverOperationId,
            state: serverState,
            revision: revision,
          )
        else
          item,
    ];
    await _store.writeAll(next);
    _items = List.unmodifiable(next);
  }

  /// Dọn descriptor của một workspace bị thu hồi quyền.
  Future<void> purgeWorkspace(String accountId, String workspaceId) async {
    final next = [
      for (final item in _items)
        if (!(item.accountId == accountId && item.workspaceId == workspaceId))
          item,
    ];
    await _store.writeAll(next);
    _items = List.unmodifiable(next);
  }

  /// Xóa một descriptor đã kết thúc đối soát terminal (`reconciledTerminal`) theo thao tác rõ ràng của người dùng.
  /// Input
  /// Param: accountId — UUID tài khoản.
  /// Param: workspaceId — UUID workspace chứa descriptor.
  /// Param: idempotencyKey — khóa idempotency duy nhất của descriptor cần đóng.
  Future<void> dismissReconciled(
    String accountId,
    String workspaceId,
    String idempotencyKey,
  ) async {
    final next = [
      for (final item in _items)
        if (!(item.accountId == accountId &&
            item.workspaceId == workspaceId &&
            item.idempotencyKey == idempotencyKey))
          item,
    ];
    await _store.writeAll(next);
    _items = List.unmodifiable(next);
  }

  /// Xóa toàn bộ descriptor khi logout hoặc chuyển tài khoản (`AT-WF-043-03`).
  Future<void> clearOnLogout() async {
    _items = const [];
    await _store.clearAll();
  }
}
