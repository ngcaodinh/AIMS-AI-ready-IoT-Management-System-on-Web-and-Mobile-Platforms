import '../../batch3/data/batch3_capability_gates.dart';
import '../../batch3/data/batch3_http_transport.dart';
import 'push_models.dart';

/// Giao diện repository cho đăng ký cài đặt push (045), push-test và chẩn đoán Admin (048).
abstract interface class PushRepository {
  /// Bảng cổng năng lực hiện hành để báo `BLOCKED_DEPENDENCY` khi backend chưa sẵn sàng.
  Batch3CapabilityRegistry get capabilities;

  /// Đăng ký mới hoặc rebind cài đặt push hiện tại (`POST /api/v1/me/push-installations`, route global).
  /// Input
  /// Param: installationId — UUID ngẫu nhiên client tạo trước khi gửi.
  /// Param: appVersion — phiên bản ứng dụng hiện hành.
  /// Param: token — FCM token không rỗng (không log).
  /// Param: permissionStatus — phải là `GRANTED` khi first create với token.
  /// Param: installationSequence — bộ đếm đơn điệu >= 1 đã lưu bền vững trước POST.
  /// Param: installationProof — header `X-Installation-Proof` khi cập nhật hoặc rebind sang account mới.
  /// Param: isCurrent — callback generation ngăn response cũ áp dụng sai phiên.
  /// Output: `PushInstallationStatusDto` (kèm `installationProof` một lần duy nhất nếu HTTP 201).
  Future<PushInstallationStatusDto> upsertInstallation({
    required String installationId,
    required String appVersion,
    required String token,
    required PushPermissionStatus permissionStatus,
    required int installationSequence,
    String? installationProof,
    bool Function()? isCurrent,
  });

  /// Cập nhật một phần thông tin của cài đặt đã tồn tại (`PATCH /api/v1/me/push-installations/{id}`).
  /// Input
  /// Param: serverId — UUID bản ghi phía server (khác `installationId`).
  /// Param: installationProof — secret proof sở hữu cài đặt gửi qua header `X-Installation-Proof`.
  /// Param: installationSequence — sequence mới lớn hơn sequence đã chấp nhận.
  /// Param: token — FCM token mới nếu vừa refresh (tùy chọn).
  /// Param: permissionStatus — trạng thái OS mới (`GRANTED|DENIED|NOT_DETERMINED`, tùy chọn).
  /// Param: appVersion — phiên bản app mới (tùy chọn).
  /// Param: isCurrent — callback generation.
  /// Output: `PushInstallationStatusDto` đã redaction (không token/proof).
  Future<PushInstallationStatusDto> patchInstallation({
    required String serverId,
    required String installationProof,
    required int installationSequence,
    String? token,
    PushPermissionStatus? permissionStatus,
    String? appVersion,
    bool Function()? isCurrent,
  });

  /// Vô hiệu hóa binding của phiên hiện hành (`DELETE /api/v1/me/push-installations/{id}` -> 204).
  /// Không cần proof; server đối chiếu owner và `activeSessionId` hiện tại.
  Future<void> deleteInstallation(
    String serverId, {
    bool Function()? isCurrent,
  });

  /// Gửi yêu cầu push kiểm thử cho cài đặt hiện tại (`POST /api/v1/me/push-test`).
  /// Input
  /// Param: workspaceId — UUID workspace đang chọn (`X-Workspace-Id`).
  /// Param: installationId — UUID ngẫu nhiên của cài đặt hiện tại.
  /// Param: idempotencyKey — khóa idempotency cố định 16–128 ASCII cho cùng intent.
  /// Param: isCurrent — callback generation.
  /// Output: `PushTestAdmissionDto` (202 notificationId, không có nghĩa OS đã hiển thị).
  Future<PushTestAdmissionDto> sendPushTest({
    required String workspaceId,
    required String installationId,
    required String idempotencyKey,
    bool Function()? isCurrent,
  });

  /// Đọc danh sách chẩn đoán `PushDelivery` đã redaction dành riêng cho Admin workspace (`GET /api/v1/push-deliveries`).
  /// Input
  /// Param: workspaceId — UUID workspace cần xem.
  /// Param: status — lọc trạng thái thuộc `PENDING..SUPPRESSED` (tùy chọn).
  /// Param: fromUtc — mốc đầu UTC `[from, to)` (tùy chọn).
  /// Param: toUtc — mốc cuối UTC (tùy chọn, khoảng tối đa 30 ngày).
  /// Param: cursor — con trỏ keyset opaque (tùy chọn).
  /// Param: limit — số bản ghi mỗi trang (1..100, mặc định 20).
  /// Param: isCurrent — callback generation.
  /// Output: `PushDeliveriesPageDto` đã lọc toàn bộ token/proof/private text.
  Future<PushDeliveriesPageDto> listPushDeliveries(
    String workspaceId, {
    PushDeliveryStatus? status,
    String? fromUtc,
    String? toUtc,
    String? cursor,
    int limit = 20,
    bool Function()? isCurrent,
  });
}

/// Triển khai HTTP thật cho `PushRepository`, giữ cổng `BLOCKED_DEPENDENCY` khi backend chưa mount route.
final class HttpPushRepository implements PushRepository {
  /// Khởi tạo repository với transport Batch 3 và registry cổng năng lực.
  const HttpPushRepository({
    required Batch3Transport transport,
    this.capabilities = const Batch3CapabilityRegistry(),
  }) : _transport = transport;

  final Batch3Transport _transport;

  @override
  final Batch3CapabilityRegistry capabilities;

  /// Gửi `POST /api/v1/me/push-installations` (global route, không gửi `X-Workspace-Id`).
  @override
  Future<PushInstallationStatusDto> upsertInstallation({
    required String installationId,
    required String appVersion,
    required String token,
    required PushPermissionStatus permissionStatus,
    required int installationSequence,
    String? installationProof,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.pushInstallations);
    if (token.trim().isEmpty || installationSequence < 1) {
      throw const Batch3ApiException(
        code: 'VALIDATION_ERROR',
        message: 'Thiếu token FCM hợp lệ hoặc installationSequence.',
        status: 422,
      );
    }
    final res = await _transport(
      Batch3HttpRequest(
        method: 'POST',
        pathSegments: const ['me', 'push-installations'],
        body: {
          'installationId': installationId,
          'platform': 'ANDROID',
          'appVersion': appVersion,
          'token': token,
          'permissionStatus': permissionStatus.wireValue,
          'installationSequence': installationSequence,
        },
        workspaceId: null,
        installationProof: installationProof,
        expectedStatuses: const {200, 201},
      ),
      isCurrent: isCurrent,
    );
    return PushInstallationStatusDto.fromJson(
      res.json,
      isFirstCreate: res.status == 201,
    );
  }

  /// Gửi `PATCH /api/v1/me/push-installations/{id}` kèm header `X-Installation-Proof`.
  @override
  Future<PushInstallationStatusDto> patchInstallation({
    required String serverId,
    required String installationProof,
    required int installationSequence,
    String? token,
    PushPermissionStatus? permissionStatus,
    String? appVersion,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.pushInstallations);
    if (installationProof.isEmpty || installationSequence < 1) {
      throw const Batch3ApiException(
        code: 'VALIDATION_ERROR',
        message: 'Thiếu bằng chứng cài đặt hoặc sequence hợp lệ.',
        status: 422,
      );
    }
    final body = <String, Object?>{
      'installationSequence': installationSequence,
    };
    if (token != null) body['token'] = token;
    if (permissionStatus != null) {
      body['permissionStatus'] = permissionStatus.wireValue;
    }
    if (appVersion != null) body['appVersion'] = appVersion;

    final res = await _transport(
      Batch3HttpRequest(
        method: 'PATCH',
        pathSegments: ['me', 'push-installations', serverId],
        body: body,
        workspaceId: null,
        installationProof: installationProof,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    return PushInstallationStatusDto.fromJson(res.json, isFirstCreate: false);
  }

  /// Gửi `DELETE /api/v1/me/push-installations/{id}` (204 khi disabled thành công hoặc idempotent cùng phiên).
  @override
  Future<void> deleteInstallation(
    String serverId, {
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.pushInstallations);
    await _transport(
      Batch3HttpRequest(
        method: 'DELETE',
        pathSegments: ['me', 'push-installations', serverId],
        workspaceId: null,
        expectedStatuses: const {204},
      ),
      isCurrent: isCurrent,
    );
  }

  /// Gửi `POST /api/v1/me/push-test` kèm `X-Workspace-Id` và `Idempotency-Key`.
  @override
  Future<PushTestAdmissionDto> sendPushTest({
    required String workspaceId,
    required String installationId,
    required String idempotencyKey,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.pushTest);
    final res = await _transport(
      Batch3HttpRequest(
        method: 'POST',
        pathSegments: const ['me', 'push-test'],
        workspaceId: workspaceId,
        idempotencyKey: idempotencyKey,
        body: {'installationId': installationId},
        expectedStatuses: const {202},
      ),
      isCurrent: isCurrent,
    );
    return PushTestAdmissionDto.fromJson(res.json);
  }

  /// Đọc `GET /api/v1/push-deliveries` cho Admin workspace với bộ lọc chuẩn.
  @override
  Future<PushDeliveriesPageDto> listPushDeliveries(
    String workspaceId, {
    PushDeliveryStatus? status,
    String? fromUtc,
    String? toUtc,
    String? cursor,
    int limit = 20,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.adminPushDiagnostics);
    if (limit < 1 || limit > 100) {
      throw const Batch3ApiException(
        code: 'VALIDATION_ERROR',
        message: 'Số lượng bản ghi mỗi trang phải từ 1 đến 100.',
        status: 422,
      );
    }
    final query = <String, String>{'limit': '$limit'};
    if (status != null) query['status'] = status.wireValue;
    if (fromUtc != null) query['from'] = fromUtc;
    if (toUtc != null) query['to'] = toUtc;
    if (cursor != null) query['cursor'] = cursor;

    final res = await _transport(
      Batch3HttpRequest(
        method: 'GET',
        pathSegments: const ['push-deliveries'],
        queryParameters: query,
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    return PushDeliveriesPageDto.fromJson(res.json);
  }

  /// Kiểm tra cổng năng lực trước khi phát request; báo `BLOCKED_DEPENDENCY` nếu chưa mở.
  void _ensureReady(Batch3CapabilityId capability) {
    if (!capabilities.isReady(capability)) {
      final desc = capabilities.describe(capability);
      throw Batch3ApiException(
        code: 'BLOCKED_DEPENDENCY',
        message: desc.reason,
      );
    }
  }
}
