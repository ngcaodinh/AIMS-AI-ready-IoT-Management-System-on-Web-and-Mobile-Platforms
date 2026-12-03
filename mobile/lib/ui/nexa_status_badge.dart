import 'package:flutter/material.dart';

import 'nexa_auth_theme.dart';

/// Nhóm sắc thái ngữ nghĩa dùng thống nhất giữa Web và Android theo design-system.md.
enum NexaStatusTone { neutral, info, success, warning, danger }

/// Huy hiệu trạng thái kèm icon và chữ rõ nghĩa để không chỉ dựa vào màu sắc.
class NexaStatusBadge extends StatelessWidget {
  /// Tạo huy hiệu viên thuốc dùng chung cho widget, trạng thái thiết bị, quality và lệnh.
  /// Input
  /// Param: label — nhãn trạng thái đã chuẩn hóa theo nghiệp vụ.
  /// Param: tone — ngữ nghĩa màu nền/chữ từ theme hiện hành.
  /// Param: icon — biểu tượng trực quan đi kèm văn bản.
  const NexaStatusBadge({
    super.key,
    required this.label,
    required this.tone,
    this.icon,
  });

  final String label;
  final NexaStatusTone tone;
  final IconData? icon;

  /// Dựng pill co giãn theo text scale lớn của Android và giữ độ tương phản sáng/tối.
  /// Input
  /// Param: context — theme hiện hành chứa ColorScheme và NexaAuthTokens.
  /// Output: huy hiệu hoàn chỉnh kèm ngữ nghĩa văn bản đầy đủ.
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final tokens = NexaAuthTokens.of(context);
    final (background, foreground, border) = switch (tone) {
      NexaStatusTone.success => (
        scheme.primaryContainer,
        scheme.onPrimaryContainer,
        scheme.primary.withValues(alpha: .32),
      ),
      NexaStatusTone.warning => (
        scheme.tertiaryContainer,
        scheme.onTertiaryContainer,
        scheme.tertiary.withValues(alpha: .38),
      ),
      NexaStatusTone.danger => (
        scheme.errorContainer,
        scheme.onErrorContainer,
        scheme.error.withValues(alpha: .38),
      ),
      NexaStatusTone.info => (
        tokens.surfaceAlt,
        scheme.primary,
        scheme.primary.withValues(alpha: .28),
      ),
      NexaStatusTone.neutral => (
        tokens.surfaceAlt,
        scheme.onSurfaceVariant,
        tokens.line,
      ),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            ExcludeSemantics(child: Icon(icon, size: 15, color: foreground)),
            const SizedBox(width: 6),
          ],
          Flexible(
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: foreground,
                height: 1.25,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Khung thông báo trạng thái cho màn hình hoặc từng khối dữ liệu (syncing, offline, stale, lỗi).
class NexaInlineBanner extends StatelessWidget {
  /// Tạo banner có thanh accent và hành động tùy chọn với target chạm tối thiểu 48dp.
  /// Input
  /// Param: title — tiêu đề trạng thái ngắn gọn.
  /// Param: description — mô tả nguyên nhân và giới hạn hiện tại.
  /// Param: tone — sắc thái cảnh báo/lỗi/thông tin/hoàn tất.
  /// Param: icon — icon đại diện cạnh tiêu đề.
  /// Param: actionLabel — nhãn nút hành động tùy chọn (ví dụ Thử lại hoặc Kiểm tra lại).
  /// Param: onAction — callback khi người dùng chủ động bấm nút hành động.
  const NexaInlineBanner({
    super.key,
    required this.title,
    required this.description,
    required this.tone,
    required this.icon,
    this.actionLabel,
    this.onAction,
  });

  final String title;
  final String description;
  final NexaStatusTone tone;
  final IconData icon;
  final String? actionLabel;
  final VoidCallback? onAction;

  /// Dựng banner semantic liveRegion giúp trình đọc màn hình nhận diện thay đổi trạng thái.
  /// Input
  /// Param: context — ngữ cảnh theme hiện tại.
  /// Output: banner đồng bộ ngôn ngữ thẻ Nexa, không cắt chữ ở font lớn.
  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final tokens = NexaAuthTokens.of(context);
    final (background, foreground, border) = switch (tone) {
      NexaStatusTone.success => (
        scheme.primaryContainer,
        scheme.onPrimaryContainer,
        scheme.primary.withValues(alpha: .32),
      ),
      NexaStatusTone.warning => (
        scheme.tertiaryContainer,
        scheme.onTertiaryContainer,
        scheme.tertiary.withValues(alpha: .4),
      ),
      NexaStatusTone.danger => (
        scheme.errorContainer,
        scheme.onErrorContainer,
        scheme.error.withValues(alpha: .4),
      ),
      NexaStatusTone.info || NexaStatusTone.neutral => (
        tokens.surfaceAlt,
        scheme.onSurface,
        tokens.line,
      ),
    };
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: background,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ExcludeSemantics(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Icon(icon, size: 20, color: foreground),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: foreground,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        description,
                        style: TextStyle(
                          fontSize: 13.5,
                          height: 1.45,
                          color: foreground.withValues(alpha: .9),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton(
                  onPressed: onAction,
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    foregroundColor: foreground,
                    side: BorderSide(color: foreground.withValues(alpha: .35)),
                  ),
                  child: Text(actionLabel!),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Định dạng chuỗi UTC RFC3339 sang nhãn giờ thiết bị và giữ nhãn UTC gốc khi cần đối chiếu Web/App.
/// Input
/// Param: utcWire — chuỗi timestamp UTC từ hợp đồng server.
/// Param: includeUtc — bật để hiển thị cả giờ UTC canonical phục vụ kiểm tra parity.
/// Output: chuỗi hiển thị thân thiện, giữ nguyên chuỗi gốc nếu không parse được thay vì tự bịa giờ.
String formatNexaTimestamp(String? utcWire, {bool includeUtc = false}) {
  if (utcWire == null || utcWire.isEmpty) return 'Chưa có thời điểm';
  final parsed = DateTime.tryParse(utcWire);
  if (parsed == null) return utcWire;
  final local = parsed.toLocal();
  final localText = _formatDateTime(local);
  if (!includeUtc) return localText;
  final utcText = _formatDateTime(parsed.toUtc());
  return '$localText (UTC: $utcText)';
}

/// Chuẩn hóa DateTime thành dd/MM HH:mm:ss không phụ thuộc package intl bên ngoài.
/// Input
/// Param: dt — mốc thời gian đã chuyển về múi giờ cần hiển thị.
/// Output: chuỗi có độ rộng chữ số cố định giúp thẳng hàng trên badge và danh sách.
String _formatDateTime(DateTime dt) {
  final day = dt.day.toString().padLeft(2, '0');
  final month = dt.month.toString().padLeft(2, '0');
  final hour = dt.hour.toString().padLeft(2, '0');
  final minute = dt.minute.toString().padLeft(2, '0');
  final second = dt.second.toString().padLeft(2, '0');
  return '$day/$month $hour:$minute:$second';
}
