import { isValidIanaTimezone } from '../workspace/workspaceContract.ts';

/** Kết quả định dạng nhãn thời gian từ một instant UTC theo múi giờ hiển thị của hồ sơ. */
export interface FormattedUtcInstant {
  label: string;
  rawUtc: string | null;
  effectiveTimezone: string;
  isTemporaryUtcFallback: boolean;
}

// Bảng ánh xạ alias IANA đã biết sang tên canonical; phân biệt hoa/thường và không nhận offset/viết tắt.
const CANONICAL_TIMEZONE_ALIASES: Readonly<Record<string, string>> = {
  'Asia/Saigon': 'Asia/Ho_Chi_Minh',
  'Etc/UTC': 'UTC',
  'Etc/GMT': 'UTC',
  'Etc/GMT+0': 'UTC',
  'Etc/GMT-0': 'UTC',
  'Etc/GMT0': 'UTC',
};

/**
 * Chuẩn hóa tên múi giờ IANA theo bảng alias đã freeze cho FEAT-TN-041 (giữ nguyên tên phân biệt hoa/thường).
 * Input
 * Param: rawTimezone — chuỗi tên múi giờ chưa chuẩn hóa hoặc từ cấu hình hồ sơ.
 * Output: tên canonical nếu hợp lệ theo chuẩn IANA, hoặc `null` nếu là khoảng trắng, offset, viết tắt hay không hợp lệ.
 */
export function normalizeProfileTimezone(rawTimezone: string): string | null {
  if (typeof rawTimezone !== 'string') return null;
  const canonicalCandidate = CANONICAL_TIMEZONE_ALIASES[rawTimezone] ?? rawTimezone;
  if (!isValidIanaTimezone(canonicalCandidate)) return null;
  return canonicalCandidate;
}

/**
 * Kiểm tra runtime trình duyệt có định dạng được một múi giờ IANA cụ thể bằng `Intl.DateTimeFormat` hay không.
 * Input
 * Param: timeZone — định danh IANA hoặc `UTC`.
 * Output: true nếu runtime hỗ trợ định dạng múi giờ này.
 */
export function isRuntimeTimezoneSupported(timeZone: string): boolean {
  if (!isValidIanaTimezone(timeZone)) return false;
  try {
    new Intl.DateTimeFormat('vi-VN', { timeZone }).format(new Date(0));
    return true;
  } catch {
    return false;
  }
}

/**
 * Trích xuất nhãn offset tường minh (ví dụ `UTC`, `GMT+7`, `GMT-4`, `GMT-5`) để phân biệt hai instant trùng giờ địa phương khi lặp giờ DST.
 * Input
 * Param: date — đối tượng Date ứng với instant UTC cần gắn nhãn.
 * Param: timeZone — múi giờ đích đã kiểm chứng hợp lệ trên runtime.
 * Output: chuỗi nhãn offset/zone ngắn gọn.
 */
function resolveTimezoneOffsetBadge(date: Date, timeZone: string): string {
  if (timeZone === 'UTC') return 'UTC';
  try {
    const parts = new Intl.DateTimeFormat('en-US', {
      timeZone,
      timeZoneName: 'shortOffset',
    }).formatToParts(date);
    const zonePart = parts.find(
      /** Tìm phần tử `timeZoneName` đại diện cho offset của instant tại thời điểm cụ thể. */
      (part) => part.type === 'timeZoneName',
    )?.value;
    if (zonePart && zonePart.trim().length > 0) {
      return zonePart.trim();
    }
  } catch {
    // Dự phòng nếu bản ICU không hỗ trợ `shortOffset`: dùng `short` để giữ phân biệt múi giờ.
  }
  try {
    const fallbackParts = new Intl.DateTimeFormat('en-US', {
      timeZone,
      timeZoneName: 'short',
    }).formatToParts(date);
    const fallbackZone = fallbackParts.find(
      /** Lấy mã múi giờ ngắn (`EDT`/`EST`) khi `shortOffset` không khả dụng. */
      (part) => part.type === 'timeZoneName',
    )?.value;
    if (fallbackZone && fallbackZone.trim().length > 0) {
      return fallbackZone.trim();
    }
  } catch {
    // Bỏ qua nếu formatter dự phòng cũng không hỗ trợ.
  }
  return timeZone;
}

/**
 * Định dạng mốc UTC RFC3339 sang nhãn hiển thị theo `displayTimezone` mà không làm thay đổi instant UTC gốc.
 * Nếu runtime thiếu tzdb hỗ trợ zone máy chủ đã lưu, chỉ hiển thị tạm theo UTC kèm nhãn `UTC tạm thời` và tuyệt đối không tự PATCH lên máy chủ.
 * Input
 * Param: isoUtc — chuỗi thời gian UTC RFC3339 kết thúc bằng `Z`, hoặc `null`.
 * Param: displayTimezone — múi giờ IANA đang cấu hình ở `/me`.
 * Param: fallback — văn bản hiển thị khi `isoUtc` là `null`.
 * Output: `FormattedUtcInstant` chứa nhãn đã định dạng, `rawUtc` giữ nguyên, múi giờ thực dùng và cờ fallback tạm thời.
 */
export function formatUtcInstant(
  isoUtc: string | null,
  displayTimezone: string,
  fallback = 'Chưa có',
): FormattedUtcInstant {
  if (!isoUtc) {
    return {
      label: fallback,
      rawUtc: null,
      effectiveTimezone: displayTimezone || 'UTC',
      isTemporaryUtcFallback: false,
    };
  }
  const parsedMs = Date.parse(isoUtc);
  if (!Number.isFinite(parsedMs)) {
    return {
      label: isoUtc,
      rawUtc: isoUtc,
      effectiveTimezone: displayTimezone || 'UTC',
      isTemporaryUtcFallback: false,
    };
  }

  const normalizedZone = normalizeProfileTimezone(displayTimezone);
  const canFormatRequested = normalizedZone !== null && isRuntimeTimezoneSupported(normalizedZone);
  const effectiveTimezone = canFormatRequested ? normalizedZone : 'UTC';
  const isTemporaryUtcFallback = !canFormatRequested && displayTimezone !== 'UTC';

  const instant = new Date(parsedMs);
  const localizedDateTime = new Intl.DateTimeFormat('vi-VN', {
    timeZone: effectiveTimezone,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    second: '2-digit',
    hourCycle: 'h23',
  }).format(instant);
  const offsetBadge = resolveTimezoneOffsetBadge(instant, effectiveTimezone);
  const suffix = isTemporaryUtcFallback
    ? `${offsetBadge} · UTC tạm thời`
    : `${effectiveTimezone} · ${offsetBadge}`;

  return {
    label: `${localizedDateTime} (${suffix})`,
    rawUtc: isoUtc,
    effectiveTimezone,
    isTemporaryUtcFallback,
  };
}

export const DISPLAY_TIMEZONE_OPTIONS = [
  'UTC',
  'Asia/Ho_Chi_Minh',
  'Asia/Bangkok',
  'Asia/Tokyo',
  'Europe/London',
  'America/New_York',
] as const;

/**
 * Tạo danh sách tùy chọn múi giờ cho dropdown vận hành/dashboard sao cho luôn bao gồm
 * múi giờ IANA hợp lệ từ hồ sơ cá nhân (`activeDisplayTimezone`) mà không trùng lặp.
 * Input
 * Param: activeTimezone — múi giờ hiện tại từ hồ sơ hoặc lựa chọn tạm thời trên UI.
 * Output: mảng định danh IANA đã khử trùng, giữ nguyên các mốc phổ biến.
 */
export function resolveDisplayTimezoneOptions(activeTimezone?: string): string[] {
  const normalized = activeTimezone ? normalizeProfileTimezone(activeTimezone) : null;
  if (!normalized || (DISPLAY_TIMEZONE_OPTIONS as readonly string[]).includes(normalized)) {
    return [...DISPLAY_TIMEZONE_OPTIONS];
  }
  return [normalized, ...DISPLAY_TIMEZONE_OPTIONS];
}

/**
 * Trả chuỗi nhãn thời gian gọn dùng trực tiếp trong UI từ một instant UTC và `displayTimezone` hồ sơ.
 * Input
 * Param: isoUtc — chuỗi thời gian UTC RFC3339 hoặc `null`.
 * Param: displayTimezone — múi giờ hiển thị IANA từ hồ sơ cá nhân.
 * Param: fallback — nhãn mặc định khi giá trị thời gian trống.
 * Output: chuỗi nhãn thời gian đã định dạng kèm thông tin offset/múi giờ.
 */
export function formatUtcLabel(
  isoUtc: string | null,
  displayTimezone = 'UTC',
  fallback = 'Chưa có',
): string {
  return formatUtcInstant(isoUtc, displayTimezone, fallback).label;
}
