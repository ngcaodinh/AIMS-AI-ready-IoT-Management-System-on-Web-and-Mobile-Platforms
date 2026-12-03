import '../../auth/data/full_session_profile.dart';
import '../../batch3/data/batch3_capability_gates.dart';
import '../../batch3/data/batch3_http_transport.dart';
import '../../workspaces/data/workspace_access_detail.dart';
import 'preferences_models.dart';
import 'timezone_formatter.dart';

/// Giao diện repository cho tùy chọn múi giờ cá nhân (041), push theo workspace (048) và cấu hình workspace (065).
abstract interface class PreferencesRepository {
  /// Bảng trạng thái cổng endpoint hiện hành; UI dùng để hiển thị `BLOCKED_DEPENDENCY` trung thực.
  Batch3CapabilityRegistry get capabilities;

  /// Đọc hồ sơ toàn cục hiện hành (`GET /api/v1/me`) để lấy `displayTimezone` và `preferencesRevision`.
  /// Input
  /// Param: isCurrent — callback kiểm tra generation trước/sau gọi mạng.
  /// Output: `FullSessionProfile` đã kiểm cấu trúc.
  Future<FullSessionProfile> getProfile({bool Function()? isCurrent});

  /// Cập nhật `displayTimezone` toàn cục với CAS `If-Match` (`PATCH /api/v1/me/preferences`).
  /// Input
  /// Param: timezone — chuỗi múi giờ IANA hợp lệ (không nhận offset/viết tắt/khoảng trắng).
  /// Param: expectedRevision — `preferencesRevision` hiện hành (>=1).
  /// Param: isCurrent — callback kiểm tra generation để loại bỏ phản hồi cũ.
  /// Output: `ProfilePreferencesDto` mới với revision tăng đúng 1.
  Future<ProfilePreferencesDto> patchProfileTimezone(
    String timezone,
    int expectedRevision, {
    bool Function()? isCurrent,
  });

  /// Đọc tùy chọn nhận push của chính user trong `workspaceId` (`GET /api/v1/me/workspace-notification-preferences`).
  /// Input
  /// Param: workspaceId — UUID workspace đang hoạt động.
  /// Param: isCurrent — callback kiểm tra contextGeneration hiện hành.
  /// Output: `WorkspacePushPreferenceDto` (hoặc virtual revision=0 nếu server chưa có row).
  Future<WorkspacePushPreferenceDto> getWorkspacePushPreference(
    String workspaceId, {
    bool Function()? isCurrent,
  });

  /// Cập nhật tùy chọn push theo workspace với CAS `If-Match` (`PATCH /api/v1/me/workspace-notification-preferences`).
  /// Input
  /// Param: workspaceId — UUID workspace cần chỉnh.
  /// Param: expectedRevision — revision hiện hành (>=0; truyền 0 cho lần lưu đầu tiên trên missing row).
  /// Param: pushEnabled — bật/tắt push cho workspace (tùy chọn).
  /// Param: minSeverity — ngưỡng mức độ tối thiểu (tùy chọn).
  /// Param: isCurrent — callback kiểm tra generation.
  /// Output: `WorkspacePushPreferenceDto` sau commit kèm `effectiveAt` UTC.
  Future<WorkspacePushPreferenceDto> patchWorkspacePushPreference(
    String workspaceId,
    int expectedRevision, {
    bool? pushEnabled,
    PushMinSeverity? minSeverity,
    bool Function()? isCurrent,
  });

  /// Đọc chi tiết workspace hiện hành (`GET /api/v1/workspaces/{id}`) để đồng bộ `revision` trước khi sửa.
  /// Input
  /// Param: workspaceId — UUID workspace cần đọc.
  /// Param: isCurrent — callback kiểm tra generation.
  /// Output: `WorkspaceAccessDetail` đã đối khớp đúng `workspaceId`.
  Future<WorkspaceAccessDetail> getWorkspaceDetail(
    String workspaceId, {
    bool Function()? isCurrent,
  });

  /// Cập nhật metadata/defaultTimezone của workspace (`PATCH /api/v1/workspaces/{id}`, Admin + CAS).
  /// Input
  /// Param: workspaceId — UUID workspace cần sửa (khớp path và `X-Workspace-Id`).
  /// Param: expectedRevision — revision hiện hành của workspace (>=1).
  /// Param: input — các trường cho phép sửa (`name`, `description`, `defaultTimezone`).
  /// Param: isCurrent — callback kiểm tra generation.
  /// Output: `WorkspaceAccessDetail` mới sau commit.
  Future<WorkspaceAccessDetail> patchWorkspaceSettings(
    String workspaceId,
    int expectedRevision,
    WorkspaceSettingsPatchInput input, {
    bool Function()? isCurrent,
  });
}

/// Triển khai HTTP thật cho `PreferencesRepository`, luôn tôn trọng cổng `BLOCKED_DEPENDENCY` và không mock thành công.
final class HttpPreferencesRepository implements PreferencesRepository {
  /// Khởi tạo repository gắn với `Batch3Transport` và bảng cổng năng lực hiện tại.
  /// Input
  /// Param: transport — hàm gửi request HTTPS mang bearer và header scoped.
  /// Param: capabilities — bảng trạng thái route đã được backend mount.
  const HttpPreferencesRepository({
    required Batch3Transport transport,
    this.capabilities = const Batch3CapabilityRegistry(),
  }) : _transport = transport;

  final Batch3Transport _transport;

  @override
  final Batch3CapabilityRegistry capabilities;

  /// Đọc `GET /api/v1/me` không gửi `X-Workspace-Id` (route global).
  /// Input
  /// Param: isCurrent — callback chặn phản hồi nếu account/session vừa đổi.
  /// Output: `FullSessionProfile` với `displayTimezone` và `preferencesRevision`.
  @override
  Future<FullSessionProfile> getProfile({bool Function()? isCurrent}) async {
    _ensureReady(Batch3CapabilityId.getProfile);
    final res = await _transport(
      const Batch3HttpRequest(
        method: 'GET',
        pathSegments: ['me'],
        expectedStatuses: {200},
      ),
      isCurrent: isCurrent,
    );
    return FullSessionProfile.fromJson(res.json);
  }

  /// Gửi `PATCH /api/v1/me/preferences` chỉ gồm `{displayTimezone}` và `If-Match`.
  /// Input
  /// Param: timezone — tên vùng IANA đã kiểm chuẩn trước khi gửi.
  /// Param: expectedRevision — `preferencesRevision` (>=1).
  /// Param: isCurrent — callback generation.
  /// Output: `ProfilePreferencesDto` đã tăng revision.
  /// Errors: `Batch3ApiException` nếu cổng bị chặn, múi giờ sai, hoặc 412/428/422.
  @override
  Future<ProfilePreferencesDto> patchProfileTimezone(
    String timezone,
    int expectedRevision, {
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.patchProfilePreferences);
    if (expectedRevision < 1) {
      throw const Batch3ApiException(
        code: 'VALIDATION_ERROR',
        message: 'Revision hồ sơ không hợp lệ.',
        status: 422,
      );
    }
    final normalized = TimezoneDisplayFormatter.normalizeIanaTimezone(timezone);
    if (!normalized.isValid || normalized.canonical == null) {
      throw const Batch3ApiException(
        code: 'TIMEZONE_INVALID',
        message: 'Múi giờ IANA không hợp lệ.',
        status: 422,
      );
    }
    final res = await _transport(
      Batch3HttpRequest(
        method: 'PATCH',
        pathSegments: const ['me', 'preferences'],
        body: {'displayTimezone': normalized.canonical},
        // Route toàn cục tuyệt đối không gắn X-Workspace-Id.
        workspaceId: null,
        ifMatchRevision: expectedRevision,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    return ProfilePreferencesDto.fromJson(res.json);
  }

  /// Đọc tùy chọn nhận push theo workspace (`GET /api/v1/me/workspace-notification-preferences`).
  /// Input
  /// Param: workspaceId — UUID workspace gửi qua `X-Workspace-Id`.
  /// Param: isCurrent — callback generation.
  /// Output: `WorkspacePushPreferenceDto` khớp đúng `workspaceId`.
  @override
  Future<WorkspacePushPreferenceDto> getWorkspacePushPreference(
    String workspaceId, {
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.workspacePushPreference);
    final res = await _transport(
      Batch3HttpRequest(
        method: 'GET',
        pathSegments: const ['me', 'workspace-notification-preferences'],
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final dto = WorkspacePushPreferenceDto.fromJson(res.json);
    if (dto.workspaceId.toLowerCase() != workspaceId.toLowerCase()) {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Phản hồi preference không khớp workspace đã yêu cầu.',
      );
    }
    return dto;
  }

  /// Cập nhật `pushEnabled`/`minSeverity` cho workspace với `If-Match`.
  /// Input
  /// Param: workspaceId — UUID workspace cần lưu.
  /// Param: expectedRevision — revision hiện hành (>=0).
  /// Param: pushEnabled — bật hoặc tắt push cho workspace.
  /// Param: minSeverity — mức nghiêm trọng tối thiểu (`INFO|WARNING|CRITICAL`).
  /// Param: isCurrent — callback generation.
  /// Output: `WorkspacePushPreferenceDto` mới sau commit.
  @override
  Future<WorkspacePushPreferenceDto> patchWorkspacePushPreference(
    String workspaceId,
    int expectedRevision, {
    bool? pushEnabled,
    PushMinSeverity? minSeverity,
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.workspacePushPreference);
    if (expectedRevision < 0) {
      throw const Batch3ApiException(
        code: 'VALIDATION_ERROR',
        message: 'Revision tùy chọn push không hợp lệ.',
        status: 422,
      );
    }
    final body = <String, Object?>{};
    if (pushEnabled != null) body['pushEnabled'] = pushEnabled;
    if (minSeverity != null) body['minSeverity'] = minSeverity.wireValue;
    if (body.isEmpty) {
      throw const Batch3ApiException(
        code: 'VALIDATION_ERROR',
        message: 'Cần ít nhất một trường để cập nhật tùy chọn push.',
        status: 422,
      );
    }
    final res = await _transport(
      Batch3HttpRequest(
        method: 'PATCH',
        pathSegments: const ['me', 'workspace-notification-preferences'],
        body: body,
        workspaceId: workspaceId,
        ifMatchRevision: expectedRevision,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final dto = WorkspacePushPreferenceDto.fromJson(res.json);
    if (dto.workspaceId.toLowerCase() != workspaceId.toLowerCase()) {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Phản hồi preference không khớp workspace đã yêu cầu.',
      );
    }
    return dto;
  }

  /// Đọc chi tiết workspace hiện tại từ `GET /api/v1/workspaces/{id}`.
  /// Input
  /// Param: workspaceId — UUID workspace cần đọc.
  /// Param: isCurrent — callback generation.
  /// Output: `WorkspaceAccessDetail` khớp `workspaceId`.
  @override
  Future<WorkspaceAccessDetail> getWorkspaceDetail(
    String workspaceId, {
    bool Function()? isCurrent,
  }) async {
    final res = await _transport(
      Batch3HttpRequest(
        method: 'GET',
        pathSegments: ['workspaces', workspaceId],
        workspaceId: workspaceId,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final detail = WorkspaceAccessDetail.fromJson(res.json);
    if (detail.id.toLowerCase() != workspaceId.toLowerCase()) {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Chi tiết workspace trả về không khớp định danh đã chọn.',
      );
    }
    return detail;
  }

  /// Lưu cài đặt workspace của Admin qua `PATCH /api/v1/workspaces/{id}` với `If-Match`.
  /// Input
  /// Param: workspaceId — UUID workspace cần cập nhật.
  /// Param: expectedRevision — `WorkspaceDetail.revision` hiện tại (>=1).
  /// Param: input — các trường cho phép (`name`, `description`, `defaultTimezone`).
  /// Param: isCurrent — callback generation.
  /// Output: `WorkspaceAccessDetail` đã cập nhật.
  @override
  Future<WorkspaceAccessDetail> patchWorkspaceSettings(
    String workspaceId,
    int expectedRevision,
    WorkspaceSettingsPatchInput input, {
    bool Function()? isCurrent,
  }) async {
    _ensureReady(Batch3CapabilityId.workspaceSettingsPatch);
    if (expectedRevision < 1) {
      throw const Batch3ApiException(
        code: 'VALIDATION_ERROR',
        message: 'Revision workspace không hợp lệ.',
        status: 422,
      );
    }
    if (input.name != null) {
      final trimmed = input.name!.trim();
      final points = countUnicodeCodePoints(trimmed);
      if (trimmed.isEmpty ||
          points > 100 ||
          _containsControlCharacters(trimmed)) {
        throw const Batch3ApiException(
          code: 'VALIDATION_ERROR',
          message: 'Tên workspace phải từ 1–100 ký tự và không chứa ký tự điều khiển.',
          status: 422,
        );
      }
    }
    if (input.includeDescription && input.description != null) {
      if (countUnicodeCodePoints(input.description!) > 500) {
        throw const Batch3ApiException(
          code: 'VALIDATION_ERROR',
          message: 'Mô tả workspace không được vượt quá 500 ký tự.',
          status: 422,
        );
      }
    }
    if (input.defaultTimezone != null) {
      final tz = TimezoneDisplayFormatter.normalizeIanaTimezone(
        input.defaultTimezone!,
      );
      if (!tz.isValid) {
        throw const Batch3ApiException(
          code: 'TIMEZONE_INVALID',
          message: 'Múi giờ mặc định của workspace không hợp lệ.',
          status: 422,
        );
      }
    }
    final res = await _transport(
      Batch3HttpRequest(
        method: 'PATCH',
        pathSegments: ['workspaces', workspaceId],
        body: input.toJson(),
        workspaceId: workspaceId,
        ifMatchRevision: expectedRevision,
        expectedStatuses: const {200},
      ),
      isCurrent: isCurrent,
    );
    final detail = WorkspaceAccessDetail.fromJson(res.json);
    if (detail.id.toLowerCase() != workspaceId.toLowerCase()) {
      throw const Batch3ApiException(
        code: 'PROTOCOL_ERROR',
        message: 'Phản hồi cập nhật không khớp workspace đã chọn.',
      );
    }
    return detail;
  }

  /// Kiểm tra một năng lực trước khi phát request; ném `BLOCKED_DEPENDENCY` nếu chưa mở.
  /// Input
  /// Param: capability — năng lực cần gọi lên backend.
  /// Errors: `Batch3ApiException` mang mã `BLOCKED_DEPENDENCY`.
  void _ensureReady(Batch3CapabilityId capability) {
    if (!capabilities.isReady(capability)) {
      final descriptor = capabilities.describe(capability);
      throw Batch3ApiException(
        code: 'BLOCKED_DEPENDENCY',
        message: descriptor.reason,
      );
    }
  }

  /// Kiểm tra chuỗi có chứa ký tự điều khiển ASCII (0x00..0x1F, 0x7F) hay không.
  /// Input
  /// Param: value — chuỗi đã chuẩn hóa đầu/cuối.
  /// Output: true nếu phát hiện ký tự điều khiển không hợp lệ.
  bool _containsControlCharacters(String value) {
    for (final rune in value.runes) {
      if (rune < 0x20 || rune == 0x7F) return true;
    }
    return false;
  }
}
