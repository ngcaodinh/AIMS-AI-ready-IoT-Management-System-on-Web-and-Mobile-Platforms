import { useEffect, useRef } from 'react';
import type { SessionMetadata } from '../auth/api.ts';
import {
  createWorkspaceRealtimeController,
  getRealtimeResourceKey,
  type RealtimeInvalidationEvent,
  type RealtimeResourceRef,
  type WorkspaceRealtimeController,
} from './realtimeClient.ts';

// Socket v1 chỉ nhận UUID đã biết. Nhịp này phát hiện bản ghi mới khi tab đang hiển thị.
const DISCOVERY_INTERVAL_MS = 15_000;

interface CommittedRealtimeOptions {
  workspaceId: string;
  session: SessionMetadata;
  offline: boolean;
  resources: readonly RealtimeResourceRef[];
  refresh: () => void;
  recheck: () => void;
  onEvent: (event: RealtimeInvalidationEvent) => void;
}

/**
 * Đồng bộ ảnh chụp HTTP sau ACK, khi quay lại tab và khi có thay đổi đã commit.
 * Input
 * Param: options — phạm vi phiên, UUID đã đọc được và callback của màn hình.
 * Side effects: đóng socket và dừng discovery khi rời workspace hoặc offline.
 */
export function useCommittedRealtime(options: CommittedRealtimeOptions): void {
  const { workspaceId, session, offline, resources } = options;
  const latest = useRef(options);
  latest.current = options;
  const socket = useRef<WorkspaceRealtimeController | null>(null);
  const resourceKey = useRef('');
  const rejectedKey = useRef<string | null>(null);

  /** Quản lý vòng đời socket theo scope và kiểm tra quyền bằng HTTP khi socket bị từ chối. */
  useEffect(() => {
    if (offline) return;
    rejectedKey.current = null;
    const current = createWorkspaceRealtimeController({
      workspaceId,
      session,
      resources: latest.current.resources,
      /** Màn hình lấy ảnh chụp HTTP nên trạng thái socket không thay đổi quyền thao tác. */
      onStatusChange: () => {},
      /** Đồng bộ khoảng thời gian giữa snapshot đầu và ACK, kể cả khi kết nối lại. */
      onSubscribed: () => latest.current.refresh(),
      /** Kiểm tra lại dữ liệu đã tải khi quyền của một đăng ký thay đổi. */
      onSubscriptionError: ({ code }) => {
        if (code === 'RESOURCE_NOT_FOUND' && rejectedKey.current !== resourceKey.current) {
          // Một snapshot HTTP có thể vẫn chứa đúng tập bị từ chối; không gửi lại vô hạn.
          rejectedKey.current = resourceKey.current;
          latest.current.recheck();
        }
      },
      /** Xóa ảnh chụp hiện tại trước khi đối soát lại quyền/phiên. */
      onPolicyClose: () => latest.current.recheck(),
      /** Chuyển invalidation hợp lệ để màn hình kiểm tra revision trước khi tải. */
      onEvent: (event) => latest.current.onEvent(event),
    });
    socket.current = current;
    resourceKey.current = latest.current.resources.map(getRealtimeResourceKey).join(',');

    /** Chỉ dò bản ghi mới khi người dùng đang xem tab. */
    function discoverVisibleRecords(): void {
      if (document.visibilityState === 'visible') latest.current.refresh();
    }
    const interval = window.setInterval(discoverVisibleRecords, DISCOVERY_INTERVAL_MS);
    document.addEventListener('visibilitychange', discoverVisibleRecords);
    /** Hủy cập nhật phạm vi cũ và gỡ các nguồn kích hoạt refresh. */
    return () => {
      current.close();
      socket.current = null;
      window.clearInterval(interval);
      document.removeEventListener('visibilitychange', discoverVisibleRecords);
    };
  }, [workspaceId, session, offline]);

  /** Chỉ gửi diff đăng ký khi tập UUID thay đổi. */
  useEffect(() => {
    const nextKey = resources.map(getRealtimeResourceKey).join(',');
    if (nextKey !== resourceKey.current && nextKey !== rejectedKey.current) {
      resourceKey.current = nextKey;
      socket.current?.setResources(resources);
    }
  }, [resources]);
}
