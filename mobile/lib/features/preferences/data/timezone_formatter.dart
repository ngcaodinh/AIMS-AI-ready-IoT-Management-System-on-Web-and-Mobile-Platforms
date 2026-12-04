/// Kết quả chuẩn hóa múi giờ IANA ở biên client trước khi gửi hoặc định dạng hiển thị.
final class NormalizedTimezoneResult {
  /// Giữ trạng thái hợp lệ và tên canonical (ví dụ `Asia/Ho_Chi_Minh`, `UTC`).
  /// Input
  /// Param: canonical — tên IANA chuẩn sau ánh xạ alias nếu hợp lệ, hoặc null.
  /// Param: isValid — true khi tên khớp định dạng IANA cho phép và không phải offset/viết tắt.
  const NormalizedTimezoneResult({
    required this.canonical,
    required this.isValid,
  });

  final String? canonical;
  final bool isValid;
}

/// Kết quả định dạng một mốc UTC sang múi giờ hiển thị mà không sửa instant gốc.
final class FormattedTimestampLabel {
  /// Giữ nhãn hiển thị kèm offset/tên vùng và cờ fallback khi runtime thiếu dữ liệu múi giờ.
  /// Input
  /// Param: label — chuỗi ngày giờ đã định dạng kèm offset (ví dụ `2026-09-22 10:00:00 +07:00 (Asia/Ho_Chi_Minh)`).
  /// Param: usedTemporaryUtcFallback — true nếu runtime không biết offset của zone hợp lệ và phải ghi nhãn `UTC tạm thời`.
  /// Param: rawUtcIso — chuỗi UTC gốc được bảo toàn nguyên vẹn để đối chiếu.
  const FormattedTimestampLabel({
    required this.label,
    required this.usedTemporaryUtcFallback,
    required this.rawUtcIso,
  });

  final String label;
  final bool usedTemporaryUtcFallback;
  final String rawUtcIso;
}

/// Quy tắc độ lệch giờ cố định hoặc có DST cho một số vùng IANA phổ biến (không thêm package ngoài).
final class _ZoneRule {
  /// Khởi tạo mô tả độ lệch tiêu chuẩn (phút) và quy tắc DST nếu có.
  const _ZoneRule({
    required this.standardOffsetMinutes,
    this.dstKind = _DstRuleKind.none,
  });

  final int standardOffsetMinutes;
  final _DstRuleKind dstKind;
}

enum _DstRuleKind { none, usEasternCentralPacific, euWesternCentral, auEastern }

/// Bộ xử lý múi giờ IANA và định dạng nhãn từ UTC instant dùng chung cho FEAT-TN-041/065.
abstract final class TimezoneDisplayFormatter {
  // Ánh xạ alias đồng bộ chính xác với Web 497 và Backend 503 (zero-only GMT/Etc -> UTC; loại trừ Etc/GMT+7).
  static const Map<String, String> canonicalAliasMap = {
    'Asia/Saigon': 'Asia/Ho_Chi_Minh',
    'Etc/UTC': 'UTC',
    'Etc/UCT': 'UTC',
    'Etc/Universal': 'UTC',
    'Etc/Zulu': 'UTC',
    'Etc/GMT': 'UTC',
    'Etc/GMT+0': 'UTC',
    'Etc/GMT-0': 'UTC',
    'Etc/GMT0': 'UTC',
    'GMT': 'UTC',
    'GMT0': 'UTC',
    'GMT+0': 'UTC',
    'GMT-0': 'UTC',
  };

  // Danh sách múi giờ hiển thị gợi ý cho selector; mọi múi giờ hỗ trợ đều phân biệt hoa thường.
  static const List<String> supportedDisplayTimezones = [
    'UTC',
    'Asia/Ho_Chi_Minh',
    'Asia/Bangkok',
    'Asia/Singapore',
    'Asia/Jakarta',
    'Asia/Tokyo',
    'Asia/Seoul',
    'Europe/London',
    'Europe/Berlin',
    'Europe/Paris',
    'America/New_York',
    'America/Chicago',
    'America/Los_Angeles',
    'Australia/Sydney',
  ];

  // Bảng quy tắc IANA nội bộ để tính chính xác DST gap/repeat mà không tự chế thư viện ngoài.
  static const Map<String, _ZoneRule> _knownZones = {
    'UTC': _ZoneRule(standardOffsetMinutes: 0),
    'Asia/Ho_Chi_Minh': _ZoneRule(standardOffsetMinutes: 7 * 60),
    'Asia/Bangkok': _ZoneRule(standardOffsetMinutes: 7 * 60),
    'Asia/Jakarta': _ZoneRule(standardOffsetMinutes: 7 * 60),
    'Asia/Singapore': _ZoneRule(standardOffsetMinutes: 8 * 60),
    'Asia/Tokyo': _ZoneRule(standardOffsetMinutes: 9 * 60),
    'Asia/Seoul': _ZoneRule(standardOffsetMinutes: 9 * 60),
    'Europe/London': _ZoneRule(
      standardOffsetMinutes: 0,
      dstKind: _DstRuleKind.euWesternCentral,
    ),
    'Europe/Berlin': _ZoneRule(
      standardOffsetMinutes: 60,
      dstKind: _DstRuleKind.euWesternCentral,
    ),
    'Europe/Paris': _ZoneRule(
      standardOffsetMinutes: 60,
      dstKind: _DstRuleKind.euWesternCentral,
    ),
    'America/New_York': _ZoneRule(
      standardOffsetMinutes: -5 * 60,
      dstKind: _DstRuleKind.usEasternCentralPacific,
    ),
    'America/Chicago': _ZoneRule(
      standardOffsetMinutes: -6 * 60,
      dstKind: _DstRuleKind.usEasternCentralPacific,
    ),
    'America/Los_Angeles': _ZoneRule(
      standardOffsetMinutes: -8 * 60,
      dstKind: _DstRuleKind.usEasternCentralPacific,
    ),
    'Australia/Sydney': _ZoneRule(
      standardOffsetMinutes: 10 * 60,
      dstKind: _DstRuleKind.auEastern,
    ),
  };

  // Từ chối offset (+07:00), viết tắt (ICT), lowercase sai quy chuẩn hoặc khoảng trắng thừa.
  static final RegExp _ianaRegionPattern = RegExp(
    r'^[A-Z][A-Za-z0-9_+-]*(?:/[A-Za-z0-9_+-]+){1,2}$',
  );
  static final RegExp _offsetOrAbbrevPattern = RegExp(
    r'^(?:[+-]\d{2}:?\d{2}|ICT|EST|EDT|PST|PDT|CST|CDT|JST|CET|CEST|BST|Z)$',
    caseSensitive: false,
  );

  /// Chuẩn hóa và kiểm tra chuỗi múi giờ IANA ở client (server vẫn là nơi xác thực cuối cùng).
  /// Input
  /// Param: raw — chuỗi múi giờ nguyên bản, không tự trim khoảng trắng hoặc đoán thành phố.
  /// Output: `NormalizedTimezoneResult` chứa tên canonical nếu hợp lệ.
  static NormalizedTimezoneResult normalizeIanaTimezone(String raw) {
    if (raw.isEmpty || raw.trim() != raw) {
      return const NormalizedTimezoneResult(canonical: null, isValid: false);
    }
    if (_offsetOrAbbrevPattern.hasMatch(raw)) {
      return const NormalizedTimezoneResult(canonical: null, isValid: false);
    }
    final mapped = canonicalAliasMap[raw] ?? raw;
    if (mapped == 'UTC') {
      return const NormalizedTimezoneResult(canonical: 'UTC', isValid: true);
    }
    if (!_ianaRegionPattern.hasMatch(mapped)) {
      return const NormalizedTimezoneResult(canonical: null, isValid: false);
    }
    // Từ chối chuỗi như `asia/ho_chi_minh` hoặc vùng toàn chữ thường không chuẩn IANA.
    final parts = mapped.split('/');
    if (parts.any((segment) => segment.isEmpty)) {
      return const NormalizedTimezoneResult(canonical: null, isValid: false);
    }
    return NormalizedTimezoneResult(canonical: mapped, isValid: true);
  }

  /// Định dạng mốc UTC sang nhãn theo `displayTimezone`, kèm offset rõ để phân biệt DST repeat.
  /// Input
  /// Param: utcInstant — thời điểm UTC gốc (`observedAt`, `dueAt`, `createdAt`, `effectiveAt`).
  /// Param: displayTimezone — chuỗi múi giờ IANA đang được chọn ở profile hoặc rule.
  /// Output: `FormattedTimestampLabel` bảo toàn nguyên vẹn `rawUtcIso`, không bao giờ mutate instant.
  static FormattedTimestampLabel formatUtcInstant(
    DateTime utcInstant,
    String displayTimezone,
  ) {
    final utc = utcInstant.toUtc();
    final rawUtcIso = utc.toIso8601String();
    final normalized = normalizeIanaTimezone(displayTimezone);
    final canonical = normalized.canonical;
    final rule = canonical == null ? null : _knownZones[canonical];
    if (canonical == null || rule == null) {
      // Nếu runtime thiếu dữ liệu múi giờ cho zone hợp lệ của server, tạm hiển thị UTC kèm nhãn cảnh báo (FEAT-TN-041 §8.3).
      final formatted = _formatWithOffset(utc, 0);
      return FormattedTimestampLabel(
        label: '$formatted +00:00 (UTC tạm thời)',
        usedTemporaryUtcFallback: true,
        rawUtcIso: rawUtcIso,
      );
    }
    final offsetMinutes = _offsetMinutesFor(utc, rule);
    final formatted = _formatWithOffset(utc, offsetMinutes);
    final offsetTag = _formatOffsetTag(offsetMinutes);
    return FormattedTimestampLabel(
      label: '$formatted $offsetTag ($canonical)',
      usedTemporaryUtcFallback: false,
      rawUtcIso: rawUtcIso,
    );
  }

  /// Tính tổng độ lệch phút (bao gồm DST nếu vùng áp dụng) tại thời điểm UTC cho trước.
  static int _offsetMinutesFor(DateTime utc, _ZoneRule rule) {
    final std = rule.standardOffsetMinutes;
    return switch (rule.dstKind) {
      _DstRuleKind.none => std,
      _DstRuleKind.usEasternCentralPacific =>
        _isUsDstActive(utc, std) ? std + 60 : std,
      _DstRuleKind.euWesternCentral => _isEuDstActive(utc) ? std + 60 : std,
      _DstRuleKind.auEastern => _isAuEasternDstActive(utc) ? std + 60 : std,
    };
  }

  /// Kiểm tra quy tắc DST Mỹ (chủ nhật thứ 2 tháng 3 lúc 02:00 local -> chủ nhật đầu tháng 11 lúc 02:00 local).
  static bool _isUsDstActive(DateTime utc, int stdOffsetMinutes) {
    final year = utc.year;
    final marchStartLocal = _nthSunday(
      year,
      3,
      2,
    ).add(const Duration(hours: 2));
    final novEndLocal = _nthSunday(year, 11, 1).add(const Duration(hours: 2));
    // Mốc bắt đầu tính theo giờ chuẩn (STD); mốc kết thúc tính theo giờ mùa hè (STD + 60 phút).
    final startUtc = marchStartLocal.subtract(
      Duration(minutes: stdOffsetMinutes),
    );
    final endUtc = novEndLocal.subtract(
      Duration(minutes: stdOffsetMinutes + 60),
    );
    return !utc.isBefore(startUtc) && utc.isBefore(endUtc);
  }

  /// Kiểm tra quy tắc DST châu Âu (01:00 UTC chủ nhật cuối tháng 3 -> 01:00 UTC chủ nhật cuối tháng 10).
  static bool _isEuDstActive(DateTime utc) {
    final year = utc.year;
    final startUtc = _lastSunday(year, 3).add(const Duration(hours: 1));
    final endUtc = _lastSunday(year, 10).add(const Duration(hours: 1));
    return !utc.isBefore(startUtc) && utc.isBefore(endUtc);
  }

  /// Kiểm tra quy tắc DST Đông Úc (chủ nhật đầu tháng 10 -> chủ nhật đầu tháng 4 năm sau).
  static bool _isAuEasternDstActive(DateTime utc) {
    final year = utc.year;
    final octStartUtc = _nthSunday(
      year,
      10,
      1,
    ).add(const Duration(hours: 2)).subtract(const Duration(minutes: 10 * 60));
    final aprilEndUtc = _nthSunday(
      year,
      4,
      1,
    ).add(const Duration(hours: 3)).subtract(const Duration(minutes: 11 * 60));
    // Nam bán cầu: DST kéo dài từ tháng 10 tới hết tháng 3/đầu tháng 4 năm sau.
    return !utc.isBefore(octStartUtc) || utc.isBefore(aprilEndUtc);
  }

  /// Tìm ngày chủ nhật thứ `n` (1-based) của một tháng/năm ở UTC 00:00.
  static DateTime _nthSunday(int year, int month, int n) {
    final first = DateTime.utc(year, month, 1);
    final offset = (DateTime.sunday - first.weekday) % 7;
    return DateTime.utc(year, month, 1 + offset + (n - 1) * 7);
  }

  /// Tìm ngày chủ nhật cuối cùng của một tháng/năm ở UTC 00:00.
  static DateTime _lastSunday(int year, int month) {
    final lastDay = DateTime.utc(year, month + 1, 0);
    final back = (lastDay.weekday - DateTime.sunday) % 7;
    return DateTime.utc(year, month, lastDay.day - back);
  }

  /// Định dạng mốc UTC sau khi cộng độ lệch phút hiển thị thành `YYYY-MM-DD HH:MM:SS`.
  static String _formatWithOffset(DateTime utc, int offsetMinutes) {
    final shifted = utc.add(Duration(minutes: offsetMinutes));
    final y = shifted.year.toString().padLeft(4, '0');
    final m = shifted.month.toString().padLeft(2, '0');
    final d = shifted.day.toString().padLeft(2, '0');
    final hh = shifted.hour.toString().padLeft(2, '0');
    final mm = shifted.minute.toString().padLeft(2, '0');
    final ss = shifted.second.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm:$ss';
  }

  /// Định dạng độ lệch phút thành nhãn `+HH:MM` hoặc `-HH:MM`.
  static String _formatOffsetTag(int offsetMinutes) {
    final sign = offsetMinutes >= 0 ? '+' : '-';
    final abs = offsetMinutes.abs();
    final hh = (abs ~/ 60).toString().padLeft(2, '0');
    final mm = (abs % 60).toString().padLeft(2, '0');
    return '$sign$hh:$mm';
  }
}
