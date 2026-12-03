import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  buildRealtimeSubscriptionFrame,
  createBoundedEventIdDeduper,
  createCoalescedPostAckSync,
  createWorkspaceRealtimeController,
  dedupeRealtimeResources,
  haveSameOrderedResources,
  parseRealtimeControlFrame,
  parseRealtimeInvalidationFrame,
  parseRealtimeTicketDto,
} from '../src/features/workspace/realtimeClient.ts';
import { WorkspaceApiError } from '../src/features/workspace/workspaceApi.ts';

const WORKSPACE_ID = '11111111-1111-4111-8111-111111111111';
const FOREIGN_WORKSPACE_ID = '99999999-9999-4999-8999-999999999999';
const DASHBOARD_ID = '22222222-2222-4222-8222-222222222222';
const DEVICE_ID = '33333333-3333-4333-8333-333333333333';
const COMMAND_ID = '44444444-4444-4444-8444-444444444444';
const VALID_TICKET_1 = '0123456789abcdef'.repeat(4);
const VALID_TICKET_2 = 'fedcba9876543210'.repeat(4);
const SESSION = {
  contextId: '55555555-5555-4555-8555-555555555555',
  csrfToken: '<synthetic-csrf-token>',
};

/**
 * Tạo fake WebSocket đồng bộ/bất đồng bộ phục vụ kiểm thử handshake first-frame và subscribe/ACK.
 */
class FakeRealtimeSocket {
  readyState = 0;
  sentFrames = [];
  closedWith = [];
  #listeners = {
    open: [],
    message: [],
    close: [],
    error: [],
  };

  constructor(url) {
    this.url = url;
  }

  addEventListener(type, listener) {
    this.#listeners[type]?.push(listener);
  }

  send(data) {
    this.sentFrames.push(data);
  }

  close(code = 1000, reason = '') {
    if (this.readyState === 3) return;
    this.readyState = 3;
    this.closedWith.push({ code, reason });
    this.emitClose(code, reason);
  }

  emitOpen() {
    this.readyState = 1;
    for (const cb of this.#listeners.open) cb();
  }

  emitMessage(data) {
    for (const cb of this.#listeners.message) cb({ data });
  }

  emitClose(code = 1000, reason = '') {
    this.readyState = 3;
    for (const cb of this.#listeners.close) cb({ code, reason });
  }
}

test('realtime wire framing enforces 64-hex ticket, uppercase resourceType, limits 1-64, and control ACK/error parsing', () => {
  const parsedTicket = parseRealtimeTicketDto({
    ticket: VALID_TICKET_1,
    expiresAt: '2026-12-03T12:00:00Z',
  });
  assert.equal(parsedTicket.ticket, VALID_TICKET_1);

  assert.throws(
    () =>
      parseRealtimeTicketDto({
        ticket: 'UPPERCASE' + '0'.repeat(55),
        expiresAt: '2026-12-03T12:00:00Z',
      }),
    WorkspaceApiError,
  );
  assert.throws(
    () =>
      parseRealtimeTicketDto({
        ticket: 'abcd',
        expiresAt: '2026-12-03T12:00:00Z',
      }),
    WorkspaceApiError,
  );

  const deduped = dedupeRealtimeResources([
    { resourceType: 'DASHBOARD', resourceId: DASHBOARD_ID.toUpperCase() },
    { resourceType: 'DASHBOARD', resourceId: DASHBOARD_ID },
    { resourceType: 'DEVICE', resourceId: DEVICE_ID },
    { resourceType: 'COMMAND', resourceId: COMMAND_ID },
  ]);
  assert.equal(deduped.length, 3);
  assert.equal(deduped[0].resourceId, DASHBOARD_ID);

  const subRaw = buildRealtimeSubscriptionFrame('subscribe', 'req-ascii_01', deduped);
  const subJson = JSON.parse(subRaw);
  assert.equal(subJson.type, 'subscribe');
  assert.equal(subJson.requestId, 'req-ascii_01');
  assert.deepEqual(subJson.resources, deduped);

  assert.throws(
    () => buildRealtimeSubscriptionFrame('subscribe', 'bad space', deduped),
    WorkspaceApiError,
  );
  assert.throws(
    () => buildRealtimeSubscriptionFrame('subscribe', 'req-empty', []),
    WorkspaceApiError,
  );

  const ack = parseRealtimeControlFrame(
    JSON.stringify({
      type: 'subscribe.ack',
      requestId: 'req-ascii_01',
      resources: deduped,
    }),
  );
  assert.equal(ack?.type, 'subscribe.ack');
  assert.equal(ack?.type === 'subscribe.ack' && haveSameOrderedResources(deduped, ack.resources), true);
  assert.equal(
    ack?.type === 'subscribe.ack' && haveSameOrderedResources([...deduped].reverse(), ack.resources),
    false,
  );

  const denial = parseRealtimeControlFrame(
    JSON.stringify({
      type: 'error',
      requestId: null,
      code: 'INVALID_SUBSCRIPTION',
    }),
  );
  assert.deepEqual(denial, {
    type: 'error',
    requestId: null,
    code: 'INVALID_SUBSCRIPTION',
  });
});

test('invalidation parser covers config.updated (UPDATED/DELETED), device.updated, telemetry.stored revision=null, and cross-workspace isolation', () => {
  const updatedDashboard = parseRealtimeInvalidationFrame(
    JSON.stringify({
      eventId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa1',
      type: 'config.updated',
      workspaceId: WORKSPACE_ID,
      resourceId: DASHBOARD_ID,
      revision: 5,
      occurredAt: '2026-12-03T10:00:00Z',
      data: { resourceType: 'DASHBOARD', changeKind: 'UPDATED' },
    }),
    WORKSPACE_ID,
  );
  assert.equal(updatedDashboard?.kind, 'dashboard');
  assert.equal(updatedDashboard?.event.data.changeKind, 'UPDATED');
  assert.equal(updatedDashboard?.event.revision, 5);

  const deletedDashboard = parseRealtimeInvalidationFrame(
    JSON.stringify({
      eventId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa2',
      type: 'config.updated',
      workspaceId: WORKSPACE_ID,
      resourceId: DASHBOARD_ID,
      revision: 6,
      occurredAt: '2026-12-03T10:01:00Z',
      data: { resourceType: 'DASHBOARD', changeKind: 'DELETED' },
    }),
    WORKSPACE_ID,
  );
  assert.equal(deletedDashboard?.kind, 'dashboard');
  assert.equal(deletedDashboard?.event.data.changeKind, 'DELETED');
  assert.equal(deletedDashboard?.event.revision, 6);

  const deviceUpdated = parseRealtimeInvalidationFrame(
    JSON.stringify({
      eventId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa3',
      type: 'device.updated',
      workspaceId: WORKSPACE_ID,
      resourceId: DEVICE_ID,
      revision: 9,
      occurredAt: '2026-12-03T10:02:00Z',
      data: {
        resourceType: 'DEVICE',
        changeKind: 'UPDATED',
        changedFields: ['name', 'room'],
      },
    }),
    WORKSPACE_ID,
  );
  assert.equal(deviceUpdated?.kind, 'device_updated');
  assert.deepEqual(deviceUpdated?.event.data.changedFields, ['name', 'room']);

  const telemetryStored = parseRealtimeInvalidationFrame(
    JSON.stringify({
      eventId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa4',
      type: 'telemetry.stored',
      workspaceId: WORKSPACE_ID,
      resourceId: DEVICE_ID,
      revision: null,
      occurredAt: '2026-12-03T10:03:00Z',
      data: {},
    }),
    WORKSPACE_ID,
  );
  assert.equal(telemetryStored?.kind, 'telemetry');
  assert.equal(telemetryStored?.event.revision, null);
  assert.deepEqual(telemetryStored?.event.data, {});

  // telemetry.stored bắt buộc revision=null và data={}, cũng như chặn frame khác workspace.
  assert.equal(
    parseRealtimeInvalidationFrame(
      JSON.stringify({
        eventId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa5',
        type: 'telemetry.stored',
        workspaceId: WORKSPACE_ID,
        resourceId: DEVICE_ID,
        revision: 1,
        occurredAt: '2026-12-03T10:03:00Z',
        data: {},
      }),
      WORKSPACE_ID,
    ),
    null,
  );
  assert.equal(
    parseRealtimeInvalidationFrame(
      JSON.stringify({
        eventId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa6',
        type: 'telemetry.stored',
        workspaceId: FOREIGN_WORKSPACE_ID,
        resourceId: DEVICE_ID,
        revision: null,
        occurredAt: '2026-12-03T10:03:00Z',
        data: {},
      }),
      WORKSPACE_ID,
    ),
    null,
  );

  const dedupe = createBoundedEventIdDeduper(2);
  assert.equal(dedupe('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa4'), true);
  assert.equal(dedupe('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa4'), false);
  assert.equal(dedupe('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa7'), true);
  assert.equal(dedupe('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa8'), true);
  // Đã bị đẩy ra khỏi cửa sổ kích thước 2 nên ID đầu có thể nhận lại.
  assert.equal(dedupe('aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa4'), true);
});

test('controller executes raw first-frame auth, subscribe.ack gate, dynamic COMMAND diff, eventId dedupe, reconnect fresh ticket, and 1008 policy stop', async () => {
  const sockets = [];
  const statuses = [];
  const subscribedCallbacks = [];
  const subscriptionErrors = [];
  const policyCloses = [];
  const deliveredEvents = [];
  const issuedTickets = [VALID_TICKET_1, VALID_TICKET_2];
  let ticketCalls = 0;

  const controller = createWorkspaceRealtimeController({
    workspaceId: WORKSPACE_ID,
    session: SESSION,
    resources: [
      { resourceType: 'DASHBOARD', resourceId: DASHBOARD_ID },
      { resourceType: 'DEVICE', resourceId: DEVICE_ID },
    ],
    maxReconnectAttempts: 2,
    reconnectBackoffMs: [10, 20],
    ticketFetcher: async () => {
      const idx = ticketCalls;
      ticketCalls += 1;
      return {
        ticket: issuedTickets[idx] ?? VALID_TICKET_2,
        expiresAt: '2026-12-03T12:00:00Z',
      };
    },
    webSocketFactory: (wsUrl) => {
      const sock = new FakeRealtimeSocket(wsUrl);
      sockets.push(sock);
      return sock;
    },
    onStatusChange: (s) => statuses.push(s),
    onSubscribed: (info) => subscribedCallbacks.push(info),
    onSubscriptionError: (err) => subscriptionErrors.push(err),
    onPolicyClose: (info) => policyCloses.push(info),
    onEvent: (ev) => deliveredEvents.push(ev),
  });

  await new Promise((r) => setTimeout(r, 0));
  assert.equal(sockets.length, 1);
  assert.equal(sockets[0].url.includes('?'), false);

  sockets[0].emitOpen();
  assert.equal(sockets[0].sentFrames[0], VALID_TICKET_1);
  assert.equal(statuses.includes('authenticated'), false);

  sockets[0].emitMessage('AUTHENTICATED');
  assert.equal(statuses.includes('authenticated'), false);
  const sub1 = JSON.parse(sockets[0].sentFrames[1]);
  assert.equal(sub1.type, 'subscribe');
  assert.equal(sub1.resources.length, 2);

  sockets[0].emitMessage(
    JSON.stringify({
      type: 'subscribe.ack',
      requestId: sub1.requestId,
      resources: sub1.resources,
    }),
  );
  assert.equal(statuses.at(-1), 'authenticated');
  assert.equal(subscribedCallbacks.length, 1);
  assert.equal(subscribedCallbacks[0].isInitialForSocket, true);
  assert.equal(subscribedCallbacks[0].isReconnect, false);

  // Thêm COMMAND mới trên cùng socket đang mở -> chỉ gửi diff subscribe cho COMMAND.
  controller.setResources([
    { resourceType: 'DASHBOARD', resourceId: DASHBOARD_ID },
    { resourceType: 'DEVICE', resourceId: DEVICE_ID },
    { resourceType: 'COMMAND', resourceId: COMMAND_ID },
  ]);
  const subCmd = JSON.parse(sockets[0].sentFrames[2]);
  assert.equal(subCmd.type, 'subscribe');
  assert.deepEqual(subCmd.resources, [{ resourceType: 'COMMAND', resourceId: COMMAND_ID }]);
  sockets[0].emitMessage(
    JSON.stringify({
      type: 'subscribe.ack',
      requestId: subCmd.requestId,
      resources: subCmd.resources,
    }),
  );
  assert.equal(subscribedCallbacks.length, 2);
  assert.equal(subscribedCallbacks[1].isInitialForSocket, false);

  // telemetry.stored trùng eventId chỉ được dispatch 1 lần duy nhất.
  const telemetryPayload = JSON.stringify({
    eventId: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbb1',
    type: 'telemetry.stored',
    workspaceId: WORKSPACE_ID,
    resourceId: DEVICE_ID,
    revision: null,
    occurredAt: '2026-12-03T10:05:00Z',
    data: {},
  });
  sockets[0].emitMessage(telemetryPayload);
  sockets[0].emitMessage(telemetryPayload);
  assert.equal(deliveredEvents.length, 1);

  // Đóng socket thường (1006) -> tự xin ticket mới (VALID_TICKET_2) và subscribe lại từ đầu.
  sockets[0].emitClose(1006, 'network drop');
  await new Promise((r) => setTimeout(r, 30));
  assert.equal(sockets.length, 2);
  sockets[1].emitOpen();
  assert.equal(sockets[1].sentFrames[0], VALID_TICKET_2);
  sockets[1].emitMessage('AUTHENTICATED');
  const subReconnect = JSON.parse(sockets[1].sentFrames[1]);
  assert.equal(subReconnect.resources.length, 3);
  sockets[1].emitMessage(
    JSON.stringify({
      type: 'subscribe.ack',
      requestId: subReconnect.requestId,
      resources: subReconnect.resources,
    }),
  );
  assert.equal(subscribedCallbacks.at(-1)?.isReconnect, true);

  // Đóng mã 1008 -> gọi onPolicyClose và KHÔNG reconnect thêm.
  sockets[1].emitClose(1008, 'AUTH_REVOKED');
  await new Promise((r) => setTimeout(r, 30));
  assert.equal(sockets.length, 2);
  assert.equal(policyCloses.length, 1);
  assert.equal(policyCloses[0].code, 1008);
  assert.equal(subscriptionErrors.length, 0);

  controller.close();
});

test('coalesced post-ACK sync merges in-flight invalidations up to 3 immediate rounds then holds syncing through bounded backoff', async () => {
  const phases = [];
  let fetchCount = 0;
  let pendingResolve = null;

  const runner = createCoalescedPostAckSync(
    () =>
      new Promise((resolve) => {
        fetchCount += 1;
        pendingResolve = resolve;
      }),
    (phase) => phases.push(phase),
    {
      maxImmediateRounds: 3,
      retryDelaysMs: [15],
    },
  );

  // Vòng 1 đang bay -> báo invalidation -> chạy ngay vòng 2; vòng 2 -> vòng 3; vòng 3 -> lùi backoff rồi mới ready.
  runner.requestSync();
  assert.equal(fetchCount, 1);
  assert.deepEqual(phases, ['syncing']);

  runner.notifyInvalidation();
  pendingResolve();
  await new Promise((r) => setTimeout(r, 0));
  assert.equal(fetchCount, 2);

  runner.notifyInvalidation();
  pendingResolve();
  await new Promise((r) => setTimeout(r, 0));
  assert.equal(fetchCount, 3);

  // Ở vòng thứ 3 (đã chạm ngưỡng maxImmediateRounds=3), đánh dấu bẩn tiếp sẽ chờ timer backoff 15ms.
  runner.notifyInvalidation();
  pendingResolve();
  await new Promise((r) => setTimeout(r, 5));
  assert.equal(phases.includes('ready'), false);
  await new Promise((r) => setTimeout(r, 25));
  assert.equal(fetchCount, 4);

  pendingResolve();
  await new Promise((r) => setTimeout(r, 0));
  assert.equal(phases.at(-1), 'ready');

  runner.dispose();
});
