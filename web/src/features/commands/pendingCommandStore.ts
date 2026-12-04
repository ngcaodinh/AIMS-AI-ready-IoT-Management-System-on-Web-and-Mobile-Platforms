import { isContractUuid, isJsonRecord } from '../workspace/workspaceApi.ts';
import {
  COMMAND_DESCRIPTOR_RETENTION_MS,
  isValidIdempotencyKey,
  type WritableCommandValue,
} from './commandContract.ts';

export interface PendingCommandDescriptor {
  accountId: string;
  workspaceId: string;
  deviceId: string;
  actuatorKey: string;
  idempotencyKey: string;
  bodyHash: string;
  requestedValue: WritableCommandValue;
  submittedAt: string;
  commandId?: string;
}

export interface DescriptorStorageAdapter {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

const STORAGE_KEY_PREFIX = 'nexa-pending-cmd-v1:';

/**
 * Tạo khóa cô lập tuyệt đối theo `(accountId, workspaceId)` để mô tả ý định của tài khoản/workspace A
 * không bao giờ hiển thị hoặc được đối soát trong tài khoản/workspace B.
 * Input
 * Param: accountId — UUID tài khoản đang đăng nhập.
 * Param: workspaceId — UUID workspace hiện hành.
 * Output: chuỗi khóa storage an toàn.
 */
function scopeKey(accountId: string, workspaceId: string): string {
  return `${STORAGE_KEY_PREFIX}${accountId}:${workspaceId}`;
}

/**
 * Lấy adapter `sessionStorage` mặc định khi chạy trên trình duyệt mà không lỗi nếu storage bị chặn.
 * Output: `DescriptorStorageAdapter` hoặc `null` trong môi trường không có DOM storage.
 */
function defaultStorage(): DescriptorStorageAdapter | null {
  try {
    if (typeof window !== 'undefined' && window.sessionStorage) {
      return window.sessionStorage;
    }
  } catch {
    // Nếu trình duyệt chặn Web Storage thì fallback hoàn toàn sang bộ nhớ trong tiến trình.
  }
  return null;
}

/**
 * Kiểm tra cấu trúc một `PendingCommandDescriptor` chưa tin cậy đọc từ storage và loại bỏ bản ghi quá hạn 24h
 * hoặc chứa trường nhạy cảm không thuộc hợp đồng.
 * Input
 * Param: raw — object JSON đọc từ storage.
 * Param: accountId — UUID tài khoản hiện hành.
 * Param: workspaceId — UUID workspace hiện hành.
 * Param: nowMs — mốc thời gian UTC kiểm tra TTL 24 giờ.
 * Output: `PendingCommandDescriptor` hợp lệ hoặc `null` nếu hỏng/sai scope/hết hạn.
 */
function sanitizeDescriptor(
  raw: unknown,
  accountId: string,
  workspaceId: string,
  nowMs: number,
): PendingCommandDescriptor | null {
  if (!isJsonRecord(raw)) return null;
  if (
    raw.accountId !== accountId
    || raw.workspaceId !== workspaceId
    || !isContractUuid(raw.deviceId)
    || typeof raw.actuatorKey !== 'string' || raw.actuatorKey.length < 1
    || typeof raw.idempotencyKey !== 'string' || !isValidIdempotencyKey(raw.idempotencyKey)
    || typeof raw.bodyHash !== 'string' || !/^[0-9a-f]{64}$/.test(raw.bodyHash)
    || !(typeof raw.requestedValue === 'number' || typeof raw.requestedValue === 'boolean' || typeof raw.requestedValue === 'string')
    || typeof raw.submittedAt !== 'string'
  ) {
    return null;
  }
  const submittedMs = Date.parse(raw.submittedAt);
  if (!Number.isFinite(submittedMs) || (nowMs - submittedMs) >= COMMAND_DESCRIPTOR_RETENTION_MS) {
    return null;
  }
  if (raw.commandId !== undefined && !isContractUuid(raw.commandId)) {
    return null;
  }
  return {
    accountId,
    workspaceId,
    deviceId: raw.deviceId,
    actuatorKey: raw.actuatorKey,
    idempotencyKey: raw.idempotencyKey,
    bodyHash: raw.bodyHash,
    requestedValue: raw.requestedValue,
    submittedAt: raw.submittedAt,
    ...(raw.commandId ? { commandId: raw.commandId } : {}),
  };
}

/**
 * Quản lý descriptor ý định lệnh chờ đối soát theo đúng phạm vi `(accountId, workspaceId)` trong tối đa 24 giờ.
 * Không lưu token/bearer và không tự động gửi lại POST khi khôi phục kết nối (chỉ dùng cho GET/lookup).
 */
export class ScopedPendingCommandStore {
  private readonly memory = new Map<string, PendingCommandDescriptor[]>();

  /** Khởi tạo store với adapter storage tùy chọn (mặc định dùng `sessionStorage` nếu khả dụng). */
  constructor(private readonly storage: DescriptorStorageAdapter | null = defaultStorage()) {}

  /**
   * Đọc danh sách descriptor còn hạn (< 24h) cho đúng `(accountId, workspaceId)`.
   * Input
   * Param: accountId — UUID tài khoản hiện hành.
   * Param: workspaceId — UUID workspace hiện hành.
   * Param: nowMs — mốc thời gian hiện tại (ms) để lọc bỏ bản ghi quá 24 giờ.
   * Output: mảng `PendingCommandDescriptor` thuộc đúng scope.
   */
  list(accountId: string, workspaceId: string, nowMs = Date.now()): PendingCommandDescriptor[] {
    if (!isContractUuid(accountId) || !isContractUuid(workspaceId)) {
      return [];
    }
    const key = scopeKey(accountId, workspaceId);
    let rawList: unknown[] | undefined = this.memory.get(key);
    if (!rawList && this.storage) {
      try {
        const text = this.storage.getItem(key);
        if (text) {
          const parsed: unknown = JSON.parse(text);
          if (Array.isArray(parsed)) rawList = parsed;
        }
      } catch {
        rawList = undefined;
      }
    }
    if (!rawList) return [];
    const valid: PendingCommandDescriptor[] = [];
    for (const entry of rawList) {
      const clean = sanitizeDescriptor(entry, accountId, workspaceId, nowMs);
      if (clean) valid.push(clean);
    }
    this.memory.set(key, valid);
    return valid;
  }

  /**
   * Lưu hoặc cập nhật descriptor (ví dụ gắn thêm `commandId` sau khi đã admit hoặc đối soát lookup 200).
   * Input
   * Param: descriptor — mô tả ý định đã gắn `accountId`, `workspaceId`, `idempotencyKey`, `bodyHash`.
   * Param: nowMs — mốc thời gian hiện tại (ms).
   */
  upsert(descriptor: PendingCommandDescriptor, nowMs = Date.now()): void {
    const existing = this.list(descriptor.accountId, descriptor.workspaceId, nowMs);
    const filtered = existing.filter((item) => item.idempotencyKey !== descriptor.idempotencyKey);
    const clean = sanitizeDescriptor(descriptor, descriptor.accountId, descriptor.workspaceId, nowMs);
    if (!clean) return;
    const next = [clean, ...filtered].slice(0, 50);
    const key = scopeKey(descriptor.accountId, descriptor.workspaceId);
    this.memory.set(key, next);
    try {
      this.storage?.setItem(key, JSON.stringify(next));
    } catch {
      // Giữ trạng thái an toàn trong RAM nếu storage đầy hoặc bị khóa.
    }
  }

  /**
   * Xóa một descriptor theo `idempotencyKey` trong đúng `(accountId, workspaceId)` khi đã đối soát xong hoặc hết ý nghĩa.
   * Input
   * Param: accountId — UUID tài khoản.
   * Param: workspaceId — UUID workspace.
   * Param: idempotencyKey — khóa cần gỡ.
   */
  remove(accountId: string, workspaceId: string, idempotencyKey: string): void {
    const existing = this.list(accountId, workspaceId);
    const next = existing.filter((item) => item.idempotencyKey !== idempotencyKey);
    const key = scopeKey(accountId, workspaceId);
    this.memory.set(key, next);
    try {
      if (next.length === 0) {
        this.storage?.removeItem(key);
      } else {
        this.storage?.setItem(key, JSON.stringify(next));
      }
    } catch {
      // Bỏ qua lỗi Web Storage.
    }
  }

  /**
   * Xóa toàn bộ descriptor trong bộ nhớ và storage của một `(accountId, workspaceId)` khi logout hoặc thu hồi.
   * Input
   * Param: accountId — UUID tài khoản.
   * Param: workspaceId — UUID workspace.
   */
  clearScope(accountId: string, workspaceId: string): void {
    const key = scopeKey(accountId, workspaceId);
    this.memory.delete(key);
    try {
      this.storage?.removeItem(key);
    } catch {
      // Bỏ qua lỗi Web Storage.
    }
  }
}
