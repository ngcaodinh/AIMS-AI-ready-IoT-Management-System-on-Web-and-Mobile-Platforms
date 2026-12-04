import '../../batch3/data/batch3_http_transport.dart';

/// Mức độ nghiêm trọng tối thiểu để gửi push notification của một workspace (`FEAT-TN-048`).
enum PushMinSeverity {
  info('INFO'),
  warning('WARNING'),
  critical('CRITICAL');

  const PushMinSeverity(this.wireValue);

  final String wireValue;

  /// Giải mã chuỗi wire `INFO|WARNING|CRITICAL`; từ chối `ERROR` hoặc giá trị lạ.
  /// Input
  /// Param: value — chuỗi wire từ API hoặc input.
  /// Output: giá trị `PushMinSeverity` tương ứng.
  /// Errors: `FormatException` nếu giá trị không nằm trong enum hợp lệ.
  static PushMinSeverity fromWire(Object? value) {
    for (final item in PushMinSeverity.values) {
      if (item.wireValue == value) return item;
    }
    throw const FormatException('INVALID_MIN_SEVERITY');
  }

  /// Kiểm tra một sự kiện có đủ ngưỡng tối thiểu để phát push hay không (không dùng thứ tự chữ cái).
  /// Input
  /// Param: eventSeverity — mức nghiêm trọng của sự kiện.
  /// Output: true nếu `eventSeverity` >= ngưỡng `this`.
  bool allows(PushMinSeverity eventSeverity) => index <= eventSeverity.index;
}

/// DTO phản hồi khi `PATCH /api/v1/me/preferences` thành công (`FEAT-TN-041`).
final class ProfilePreferencesDto {
  /// Giữ trạng thái múi giờ toàn cục của chính chủ account và revision CAS.
  /// Input
  /// Param: displayTimezone — múi giờ IANA canonical trả về từ server.
  /// Param: preferencesRevision — revision nguyên dương (>=1).
  const ProfilePreferencesDto({
    required this.displayTimezone,
    required this.preferencesRevision,
  });

  final String displayTimezone;
  final int preferencesRevision;

  /// Kiểm tra cấu trúc JSON đóng `{displayTimezone, preferencesRevision}` theo hợp đồng `FEAT-TN-041`.
  /// Input
  /// Param: value — object JSON nhận từ phản hồi HTTP 200.
  /// Output: `ProfilePreferencesDto` bất biến đã kiểm biên.
  /// Errors: `FormatException` nếu thiếu khóa, thừa khóa hoặc sai kiểu.
  factory ProfilePreferencesDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {'displayTimezone', 'preferencesRevision'},
    );
    final tz = map['displayTimezone'];
    if (tz is! String || tz.isEmpty) {
      throw const FormatException('INVALID_DISPLAY_TIMEZONE');
    }
    final rev = requireWireInt(map['preferencesRevision'], min: 1);
    return ProfilePreferencesDto(displayTimezone: tz, preferencesRevision: rev);
  }
}

/// Tùy chọn nhận push theo từng cặp `(workspaceId, userId)` (`FEAT-TN-048`).
final class WorkspacePushPreferenceDto {
  /// Khởi tạo snapshot tùy chọn push theo workspace và revision CAS.
  /// Input
  /// Param: workspaceId — UUID workspace sở hữu preference này.
  /// Param: pushEnabled — bật/tắt nhận push cho workspace (mặc định `false`).
  /// Param: minSeverity — mức nghiêm trọng tối thiểu (mặc định `INFO`).
  /// Param: revision — revision CAS (`0` cho virtual missing row trước lần lưu đầu tiên).
  /// Param: effectiveAt — mốc UTC có hiệu lực do server ghi nhận, null nếu `revision == 0`.
  const WorkspacePushPreferenceDto({
    required this.workspaceId,
    required this.pushEnabled,
    required this.minSeverity,
    required this.revision,
    required this.effectiveAt,
  });

  final String workspaceId;
  final bool pushEnabled;
  final PushMinSeverity minSeverity;
  final int revision;
  final String? effectiveAt;

  /// Giải mã JSON đóng cho `GET/PATCH /api/v1/me/workspace-notification-preferences`.
  /// Input
  /// Param: value — JSON object từ phản hồi 200.
  /// Output: `WorkspacePushPreferenceDto` đã kiểm toàn bộ khóa và biên revision/UTC.
  /// Errors: `FormatException` nếu thiếu khóa, `revision == 0` mà `effectiveAt != null` hoặc ngược lại.
  factory WorkspacePushPreferenceDto.fromJson(Object? value) {
    final map = requireClosedJsonObject(
      value,
      requiredKeys: const {
        'workspaceId',
        'pushEnabled',
        'minSeverity',
        'revision',
        'effectiveAt',
      },
    );
    final workspaceId = requireWireUuid(map['workspaceId']);
    final pushEnabled = map['pushEnabled'];
    if (pushEnabled is! bool) {
      throw const FormatException('INVALID_PUSH_ENABLED');
    }
    final minSeverity = PushMinSeverity.fromWire(map['minSeverity']);
    final revision = requireWireInt(map['revision'], min: 0);
    final rawEffectiveAt = map['effectiveAt'];
    String? effectiveAt;
    if (rawEffectiveAt != null) {
      effectiveAt = requireWireUtc(rawEffectiveAt);
    }
    // Hàng chưa tồn tại (`revision == 0`) không được có effectiveAt giả; hàng đã lưu (`revision >= 1`) phải có UTC.
    if (revision == 0 && effectiveAt != null) {
      throw const FormatException('INVALID_VIRTUAL_PREFERENCE_EFFECTIVE_AT');
    }
    if (revision >= 1 && effectiveAt == null) {
      throw const FormatException('MISSING_PREFERENCE_EFFECTIVE_AT');
    }
    return WorkspacePushPreferenceDto(
      workspaceId: workspaceId,
      pushEnabled: pushEnabled,
      minSeverity: minSeverity,
      revision: revision,
      effectiveAt: effectiveAt,
    );
  }
}

/// Dữ liệu nháp chỉnh sửa cấu hình workspace cho Admin (`PATCH /api/v1/workspaces/{id}`, `FEAT-TN-065`).
final class WorkspaceSettingsPatchInput {
  /// Khởi tạo patch chỉ gồm các trường được phép sửa bởi Admin workspace.
  /// Input
  /// Param: name — tên workspace mới (tùy chọn), kiểm NFC+trim 1..100 code points.
  /// Param: description — mô tả mới hoặc null để xóa (tùy chọn), tối đa 500 code points.
  /// Param: defaultTimezone — múi giờ mặc định mới cho rule draft tương lai (tùy chọn).
  const WorkspaceSettingsPatchInput({
    this.name,
    this.includeDescription = false,
    this.description,
    this.defaultTimezone,
  });

  final String? name;
  final bool includeDescription;
  final String? description;
  final String? defaultTimezone;

  /// Tạo JSON body hợp lệ cho `PATCH /api/v1/workspaces/{id}`, từ chối patch rỗng.
  /// Output: map JSON không chứa trường quyền hoặc khóa ngoài allowlist.
  /// Errors: `FormatException` nếu không có trường nào thay đổi.
  Map<String, Object?> toJson() {
    final map = <String, Object?>{};
    if (name != null) map['name'] = name;
    if (includeDescription) map['description'] = description;
    if (defaultTimezone != null) map['defaultTimezone'] = defaultTimezone;
    if (map.isEmpty) {
      throw const FormatException('EMPTY_WORKSPACE_PATCH');
    }
    return map;
  }
}
