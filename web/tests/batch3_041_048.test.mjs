import assert from 'node:assert/strict';
import { test } from 'node:test';
import { AuthCoordinator } from '../src/features/auth/coordinator.ts';
import { WorkspaceApiError } from '../src/features/workspace/workspaceApi.ts';
import {
  formatUtcInstant,
  normalizeProfileTimezone,
} from '../src/features/preferences/timezoneFormatter.ts';
import { formatUtcTimestampInTimezone } from '../src/features/telemetry/telemetryContract.ts';
import {
  buildPatchProfilePreferencesPayload,
  parseAuditLogsPageDto,
  parseProfilePreferencesDto,
  WB12_BLOCKED_CAPABILITIES,
} from '../src/features/preferences/preferencesContract.ts';
import {
  listAuditLogsApi,
  patchProfilePreferencesApi,
  probeProfilePreferencesCapabilityApi,
} from '../src/features/preferences/preferencesApi.ts';
import {
  buildPatchWorkspacePushPreferencePayload,
  formatSafeDiagnosticCode,
  parsePushDeliveriesPageDto,
  parseWorkspacePushPreferenceDto,
  WB15_BLOCKED_CAPABILITIES,
} from '../src/features/push/pushContract.ts';
import {
  getWorkspacePushPreferenceApi,
  listPushDeliveriesApi,
  patchWorkspacePushPreferenceApi,
} from '../src/features/push/pushApi.ts';
import {
  parseEventMutationDto,
  parseNotificationDto,
  validateEventResolveReason,
  validateInboxQueryFilters,
  WB11_BLOCKED_CAPABILITIES,
} from '../src/features/inbox/inboxContract.ts';
import {
  ackEventApi,
  getEventDetailApi,
  getNotificationDetailApi,
  listEventsApi,
  listNotificationsApi,
  markNotificationReadApi,
  resolveEventApi,
} from '../src/features/inbox/inboxApi.ts';

const USER_ID = '11111111-1111-4111-8111-111111111111';
const OTHER_USER_ID = '22222222-2222-4222-8222-222222222222';
const WORKSPACE_A = '33333333-3333-4333-8333-333333333333';
const WORKSPACE_B = '44444444-4444-4444-8444-444444444444';
const CONTEXT_A = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const CONTEXT_B = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
const DELIVERY_ID = '55555555-5555-4555-8555-555555555555';
const NOTIFICATION_ID = '66666666-6666-4666-8666-666666666666';
const EVENT_ID = '77777777-7777-4777-8777-777777777777';
const AUDIT_ID = '88888888-8888-4888-8888-888888888888';

const SESSION_A = { contextId: CONTEXT_A, csrfToken: '<synthetic-csrf-a>' };

/** Tạo Response JSON tổng hợp trong RAM phục vụ unit/contract test không chạm network thật. */
function jsonResponse(body, status = 200, headers = {}) {
  return new Response(status === 204 ? null : JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...headers },
  });
}

/** Ghi lại mọi lời gọi `fetch` trong RAM và trả về lần lượt các phản hồi synthetic. */
function mockFetchQueue(replies) {
  const calls = [];
  globalThis.window = { setTimeout, clearTimeout };
  globalThis.fetch = async (url, init = {}) => {
    calls.push({ url, init });
    const next = replies.shift();
    assert.notEqual(next, undefined, `Unexpected fetch call: ${url}`);
    if (next instanceof Error) throw next;
    return next;
  };
  return calls;
}

test('041 timezone validation and canonical formatting preserve UTC instants, DST offset distinction, and fallback label',
  /** Kiểm chứng UT-PREF-001/002, RC-PREF-002/007/008 và AT-WF-041-01 trên formatter và validator múi giờ. */
  () => {
    assert.deepEqual(buildPatchProfilePreferencesPayload({ displayTimezone: 'Asia/Ho_Chi_Minh' }), {
      displayTimezone: 'Asia/Ho_Chi_Minh',
    });
    assert.equal(normalizeProfileTimezone('Asia/Saigon'), 'Asia/Ho_Chi_Minh');
    assert.equal(normalizeProfileTimezone('Etc/UTC'), 'UTC');
    assert.deepEqual(buildPatchProfilePreferencesPayload({ displayTimezone: 'UTC' }), {
      displayTimezone: 'UTC',
    });

    // Từ chối offset, viết tắt, khoảng trắng biên, chữ thường, object rỗng và field cấm (RC-PREF-002).
    for (const invalidZone of ['', ' ', ' UTC', '+07:00', 'ICT', 'asia/ho_chi_minh', 'Mars/Olympus', null, 123]) {
      assert.throws(
        () => buildPatchProfilePreferencesPayload({ displayTimezone: invalidZone }),
        (err) => err instanceof WorkspaceApiError && err.status === 422 && err.code === 'TIMEZONE_INVALID',
      );
    }
    assert.throws(
      () => buildPatchProfilePreferencesPayload({}),
      (err) => err instanceof WorkspaceApiError && err.status === 422 && err.code === 'VALIDATION_ERROR',
    );
    for (const forbidden of ['pushEnabled', 'minSeverity', 'userId', 'workspaceId', 'role']) {
      assert.throws(
        () => buildPatchProfilePreferencesPayload({ displayTimezone: 'UTC', [forbidden]: 'x' }),
        (err) => err instanceof WorkspaceApiError && err.status === 422 && err.code === 'VALIDATION_ERROR',
      );
    }

    // AT-WF-041-01: đổi Asia/Ho_Chi_Minh sang UTC thay đổi nhãn nhưng giữ nguyên rawUtc.
    const instant = '2026-09-22T03:00:00Z';
    const hcmFormatted = formatUtcInstant(instant, 'Asia/Ho_Chi_Minh');
    const utcFormatted = formatUtcInstant(instant, 'UTC');
    assert.equal(hcmFormatted.rawUtc, instant);
    assert.equal(utcFormatted.rawUtc, instant);
    assert.notEqual(hcmFormatted.label, utcFormatted.label);
    assert.match(hcmFormatted.label, /10:00:00/);
    assert.match(utcFormatted.label, /03:00:00/);

    // RC-PREF-008: hai instant DST repeated hour ở America/New_York (01:30 EDT vs 01:30 EST) phân biệt bằng offset.
    const dstBefore = formatUtcInstant('2026-11-01T05:30:00Z', 'America/New_York');
    const dstAfter = formatUtcInstant('2026-11-01T06:30:00Z', 'America/New_York');
    assert.notEqual(dstBefore.label, dstAfter.label);
    assert.match(dstBefore.label, /GMT-4|EDT/);
    assert.match(dstAfter.label, /GMT-5|EST/);

    // RC-PREF-007: runtime thiếu hỗ trợ zone -> fallback tạm UTC có nhãn rõ, không sửa rawUtc.
    const unsupported = formatUtcInstant(instant, 'Mars/Olympus');
    assert.equal(unsupported.isTemporaryUtcFallback, true);
    assert.equal(unsupported.effectiveTimezone, 'UTC');
    assert.equal(unsupported.rawUtc, instant);
    assert.match(unsupported.label, /UTC tạm thời/);
  },
);

test('041 PATCH /me/preferences sends global If-Match CAS without X-Workspace-Id and handles 412/404 BLOCKED_DEPENDENCY',
  /** Kiểm chứng CT-PREF-001/003 và RC-PREF-001 cho PATCH /api/v1/me/preferences. */
  async () => {
    const calls = mockFetchQueue([
      jsonResponse({ displayTimezone: 'UTC', preferencesRevision: 8 }, 200),
      jsonResponse({ error: { code: 'VERSION_CONFLICT', message: 'Stale revision', details: { currentRevision: 9 }, correlationId: 'corr_1' } }, 412),
      jsonResponse({ error: { code: 'RESOURCE_NOT_FOUND', message: 'Not mounted', details: {}, correlationId: 'corr_2' } }, 404),
    ]);

    const ok = await patchProfilePreferencesApi({
      session: SESSION_A,
      ifMatchRevision: 7,
      displayTimezone: 'UTC',
    });
    assert.deepEqual(ok, { displayTimezone: 'UTC', preferencesRevision: 8 });
    assert.equal(calls[0].url, '/api/v1/me/preferences');
    assert.equal(calls[0].init.method, 'PATCH');
    assert.equal(calls[0].init.headers['If-Match'], '"7"');
    assert.equal(calls[0].init.headers['X-Auth-Context-Id'], CONTEXT_A);
    assert.equal(calls[0].init.headers['X-CSRF-Token'], SESSION_A.csrfToken);
    assert.equal(Object.hasOwn(calls[0].init.headers, 'X-Workspace-Id'), false);

    await assert.rejects(
      () => patchProfilePreferencesApi({ session: SESSION_A, ifMatchRevision: 7, displayTimezone: 'UTC' }),
      (err) => err instanceof WorkspaceApiError && err.status === 412 && err.code === 'VERSION_CONFLICT' && err.currentRevision === 9,
    );

    await assert.rejects(
      () => patchProfilePreferencesApi({ session: SESSION_A, ifMatchRevision: 8, displayTimezone: 'Asia/Bangkok' }),
      (err) => err instanceof WorkspaceApiError && err.code === 'ENDPOINT_UNAVAILABLE',
    );
    assert.equal(WB12_BLOCKED_CAPABILITIES.patchPreferences.status, 'BLOCKED_DEPENDENCY');

    assert.throws(
      () => parseProfilePreferencesDto({ displayTimezone: 'UTC', preferencesRevision: 0 },),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
  },
);

test('041 AuthCoordinator.applyProfilePreferences enforces contextId fence and monotonic preferencesRevision (RC-PREF-004/005)',
  /** Kiểm chứng response account cũ hoặc revision cũ không thể ghi đè profilePreferences hiện hành. */
  async () => {
    const storage = new Map();
    let latestState;
    let lockTail = Promise.resolve();
    globalThis.window = { setTimeout, clearTimeout };
    globalThis.localStorage = {
      getItem: (k) => storage.get(k) ?? null,
      setItem: (k, v) => storage.set(k, v),
      removeItem: (k) => storage.delete(k),
    };
    Object.defineProperty(globalThis, 'navigator', {
      configurable: true,
      value: {
        locks: {
          async request(_n, op) {
            const res = lockTail.then(op);
            lockTail = res.catch(() => undefined);
            return res;
          },
        },
      },
    });
    const readinessReply = jsonResponse({
      error: { code: 'SESSION_EXPIRED', message: 'expired', details: {}, correlationId: 'corr_ready' },
    }, 401);
    const replies = [
      jsonResponse({ me: { id: USER_ID, email: 'u@example.test', mustChangePassword: false }, limited: false, expiresAt: '2030-01-01T00:00:00Z' }, 200, {
        'X-Auth-Context-Id': CONTEXT_A,
        'X-CSRF-Token': SESSION_A.csrfToken,
      }),
      jsonResponse({
        id: USER_ID,
        email: 'u@example.test',
        mustChangePassword: false,
        displayTimezone: 'Asia/Ho_Chi_Minh',
        preferencesRevision: 7,
      }, 200, { 'X-Auth-Context-Id': CONTEXT_A, 'X-CSRF-Token': SESSION_A.csrfToken }),
      jsonResponse({ items: [], nextCursor: null }, 200),
    ];
    globalThis.fetch = async (url, init = {}) => {
      if (url === '/api/v1/me' && init.credentials === 'omit') return readinessReply.clone();
      return replies.shift();
    };

    const coordinator = new AuthCoordinator((s) => { latestState = s; });
    await coordinator.restore();
    await coordinator.signIn('u@example.test', 'ValidPass123');
    // Bỏ qua response đầu ở index 0 vì đã dùng cho readiness probe.
    assert.equal(latestState.phase, 'picker');
    assert.deepEqual(latestState.profilePreferences, { displayTimezone: 'Asia/Ho_Chi_Minh', preferencesRevision: 7 });

    // Revision mới hợp lệ -> cập nhật.
    assert.equal(coordinator.applyProfilePreferences({ displayTimezone: 'UTC', preferencesRevision: 8 }, CONTEXT_A), true);
    assert.deepEqual(latestState.profilePreferences, { displayTimezone: 'UTC', preferencesRevision: 8 });

    // Revision cũ (7 < 8) -> bị từ chối.
    assert.equal(coordinator.applyProfilePreferences({ displayTimezone: 'Asia/Tokyo', preferencesRevision: 7 }, CONTEXT_A), false);
    assert.deepEqual(latestState.profilePreferences, { displayTimezone: 'UTC', preferencesRevision: 8 });

    // Sai contextId (account khác) -> bị từ chối.
    assert.equal(coordinator.applyProfilePreferences({ displayTimezone: 'Asia/Tokyo', preferencesRevision: 9 }, CONTEXT_B), false);
    assert.deepEqual(latestState.profilePreferences, { displayTimezone: 'UTC', preferencesRevision: 8 });
  },
);

test('040 WB-12 Audit log parser enforces workspace scope, redacts secrets, and validates time range',
  /** Kiểm chứng parseAuditLogsPageDto và listAuditLogsApi chặn secret, cross-workspace và map 404 thành BLOCKED_DEPENDENCY. */
  async () => {
    const validAudit = {
      schemaVersion: 1,
      id: AUDIT_ID,
      workspaceId: WORKSPACE_A,
      actorType: 'USER',
      actorId: USER_ID,
      initiatedBy: null,
      ruleOwnerId: null,
      action: 'WORKSPACE_CREATED',
      resourceType: 'WORKSPACE',
      resourceId: WORKSPACE_A,
      phase: 'MUTATION',
      result: 'COMMITTED',
      reasonCode: null,
      revisionBefore: null,
      revisionAfter: 1,
      changes: [{ field: 'defaultTimezone', before: null, after: 'Asia/Bangkok' }],
      links: [],
      occurredAt: '2026-12-03T10:00:00Z',
      createdAt: '2026-12-03T10:00:00Z',
      correlationId: 'corr_audit_1',
      entryPoint: 'HTTP',
    };
    const parsed = parseAuditLogsPageDto({ items: [validAudit], nextCursor: null }, WORKSPACE_A);
    assert.equal(parsed.items.length, 1);

    // Chặn trường bí mật lọt vào changes[] và chặn item khác workspace.
    assert.throws(
      () => parseAuditLogsPageDto({
        items: [{ ...validAudit, changes: [{ field: 'wifiPassword', before: null, after: 'secret' }] }],
        nextCursor: null,
      }, WORKSPACE_A),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
    assert.throws(
      () => parseAuditLogsPageDto({ items: [validAudit], nextCursor: null }, WORKSPACE_B),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    const calls = mockFetchQueue([
      jsonResponse({ error: { code: 'RESOURCE_NOT_FOUND', message: 'Not mounted', details: {}, correlationId: 'c' } }, 404),
    ]);
    await assert.rejects(
      () => listAuditLogsApi({
        workspaceId: WORKSPACE_A,
        session: SESSION_A,
        filters: { from: '2026-10-01T00:00:00Z', to: '2026-12-01T00:00:00Z' },
      }),
      (err) => err instanceof WorkspaceApiError && err.code === 'QUERY_TOO_LARGE',
    );
    await assert.rejects(
      () => listAuditLogsApi({ workspaceId: WORKSPACE_A, session: SESSION_A }),
      (err) => err instanceof WorkspaceApiError && err.code === 'ENDPOINT_UNAVAILABLE',
    );
    assert.equal(calls.length, 1);
  },
);

test('048 WB-15 workspace push preference CAS supports missing row rev 0, A/B isolation, and strict enum/unknown field rejection',
  /** Kiểm chứng CT-PUSHPREF-001, RC-PUSHPREF-001/002 và AT-WF-048-01 trên API preference workspace. */
  () => {
    assert.deepEqual(
      buildPatchWorkspacePushPreferencePayload({ pushEnabled: true, minSeverity: 'CRITICAL' }),
      { pushEnabled: true, minSeverity: 'CRITICAL' },
    );
    for (const bad of [
      {},
      { pushEnabled: null },
      { minSeverity: 'ERROR' },
      { pushEnabled: true, userId: USER_ID },
      { pushEnabled: true, workspaceId: WORKSPACE_A },
      { pushEnabled: true, permissionStatus: 'GRANTED' },
    ]) {
      assert.throws(
        () => buildPatchWorkspacePushPreferencePayload(bad),
        (err) => err instanceof WorkspaceApiError && err.status === 422 && err.code === 'VALIDATION_ERROR',
      );
    }

    // Missing row virtual projection revision=0 với effectiveAt=null.
    const missingRow = parseWorkspacePushPreferenceDto(
      { workspaceId: WORKSPACE_A, pushEnabled: false, minSeverity: 'INFO', revision: 0, effectiveAt: null },
      WORKSPACE_A,
    );
    assert.equal(missingRow.revision, 0);

    // Chặn dữ liệu workspace A lọt sang B.
    assert.throws(
      () => parseWorkspacePushPreferenceDto(
        { workspaceId: WORKSPACE_A, pushEnabled: true, minSeverity: 'INFO', revision: 1, effectiveAt: '2026-12-03T10:00:00Z' },
        WORKSPACE_B,
      ),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
  },
);

test('048 WB-15 GET/PATCH workspace preference wires If-Match "0" and "7" with BLOCKED_DEPENDENCY check',
  /** Kiểm chứng gọi API thật cho missing-row rev 0, CAS rev 7, 412 conflict và 404 ENDPOINT_UNAVAILABLE. */
  async () => {
    const calls = mockFetchQueue([
      jsonResponse({ workspaceId: WORKSPACE_A, pushEnabled: false, minSeverity: 'INFO', revision: 0, effectiveAt: null }, 200),
      jsonResponse({ workspaceId: WORKSPACE_A, pushEnabled: true, minSeverity: 'WARNING', revision: 1, effectiveAt: '2026-12-03T10:05:00Z' }, 200),
      jsonResponse({ error: { code: 'VERSION_CONFLICT', message: 'conflict', details: { currentRevision: 2 }, correlationId: 'c' } }, 412),
      jsonResponse({ error: { code: 'RESOURCE_NOT_FOUND', message: 'not mounted', details: {}, correlationId: 'c2' } }, 404),
    ]);

    const initial = await getWorkspacePushPreferenceApi({ workspaceId: WORKSPACE_A, session: SESSION_A });
    assert.equal(initial.revision, 0);
    assert.equal(calls[0].init.headers['X-Workspace-Id'], WORKSPACE_A);

    const created = await patchWorkspacePushPreferenceApi({
      workspaceId: WORKSPACE_A,
      session: SESSION_A,
      ifMatchRevision: 0,
      payload: { pushEnabled: true, minSeverity: 'WARNING' },
    });
    assert.equal(created.revision, 1);
    assert.equal(calls[1].init.headers['If-Match'], '"0"');
    assert.equal(calls[1].init.headers['X-Workspace-Id'], WORKSPACE_A);
    assert.equal(calls[1].init.headers['X-CSRF-Token'], SESSION_A.csrfToken);

    await assert.rejects(
      () => patchWorkspacePushPreferenceApi({
        workspaceId: WORKSPACE_A,
        session: SESSION_A,
        ifMatchRevision: 1,
        payload: { pushEnabled: false },
      }),
      (err) => err instanceof WorkspaceApiError && err.status === 412 && err.code === 'VERSION_CONFLICT',
    );

    await assert.rejects(
      () => getWorkspacePushPreferenceApi({ workspaceId: WORKSPACE_B, session: SESSION_A }),
      (err) => err instanceof WorkspaceApiError && err.code === 'ENDPOINT_UNAVAILABLE',
    );
    assert.equal(WB15_BLOCKED_CAPABILITIES.preference.status, 'BLOCKED_DEPENDENCY');
  },
);

test('048 WB-15 Admin push diagnostics redacts secrets/PII, blocks SUPPRESSED_PERMISSION filter, and enforces workspace scope',
  /** Kiểm chứng AT-WF-048-03, CT-PUSHPREF-003 và SEC-PUSHPREF-005 trên parser và API chẩn đoán Admin. */
  async () => {
    const validDelivery = {
      deliveryId: DELIVERY_ID,
      workspaceId: WORKSPACE_A,
      createdAt: '2026-12-03T10:00:00Z',
      status: 'ACCEPTED',
      reasonCode: null,
      attemptCount: 1,
      nextAttemptAt: null,
      expiresAt: '2026-12-03T11:00:00Z',
      updatedAt: '2026-12-03T10:00:05Z',
      revision: 2,
      attempts: [
        {
          attemptNo: 1,
          startedAt: '2026-12-03T10:00:01Z',
          finishedAt: '2026-12-03T10:00:02Z',
          httpStatus: 200,
          errorCode: null,
          latencyMs: 120,
          resultKnown: true,
        },
      ],
    };

    const page = parsePushDeliveriesPageDto({ items: [validDelivery], nextCursor: null }, WORKSPACE_A);
    assert.equal(page.items[0].status, 'ACCEPTED');
    assert.match(formatSafeDiagnosticCode('SUPPRESSED_PREFERENCE'), /tắt|minSeverity/);

    // Từ chối tuyệt đối mọi trường bí mật hoặc PII bị rò từ response lỗi.
    for (const leakedKey of [
      'token',
      'tokenHash',
      'installationProof',
      'ciphertext',
      'sessionId',
      'recipientId',
      'email',
      'notificationText',
      'providerMessageId',
      'rawError',
    ]) {
      assert.throws(
        () => parsePushDeliveriesPageDto({ items: [{ ...validDelivery, [leakedKey]: 'secret-val' }], nextCursor: null }, WORKSPACE_A),
        (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
      );
    }

    // Từ chối vượt quá 4 attempt hoặc lệch workspace.
    assert.throws(
      () => parsePushDeliveriesPageDto({ items: [{ ...validDelivery, attemptCount: 5 }], nextCursor: null }, WORKSPACE_A),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
    assert.throws(
      () => parsePushDeliveriesPageDto({ items: [validDelivery], nextCursor: null }, WORKSPACE_B),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    mockFetchQueue([
      jsonResponse({ error: { code: 'RESOURCE_NOT_FOUND', message: 'not mounted', details: {}, correlationId: 'c' } }, 404),
    ]);

    // Từ chối `SUPPRESSED_PERMISSION` làm filter status (chỉ thuộc reasonCode).
    await assert.rejects(
      () => listPushDeliveriesApi({
        workspaceId: WORKSPACE_A,
        session: SESSION_A,
        filters: { status: 'SUPPRESSED_PERMISSION' },
      }),
      (err) => err instanceof WorkspaceApiError && err.status === 422 && err.code === 'VALIDATION_ERROR',
    );

    await assert.rejects(
      () => listPushDeliveriesApi({ workspaceId: WORKSPACE_A, session: SESSION_A }),
      (err) => err instanceof WorkspaceApiError && err.code === 'ENDPOINT_UNAVAILABLE',
    );
  },
);

test('037/038/047/048 Inbox Notification union, readAt isolation, and Event ACK/Resolve contracts fail closed',
  /** Kiểm chứng ADR-002 DEC-04 (EVENT vs PUSH_TEST union), tách biệt readAt/ACK và validate resolve reason 1-500 code points. */
  async () => {
    const validEventNotif = {
      schemaVersion: 1,
      notificationId: NOTIFICATION_ID,
      kind: 'EVENT',
      eventId: EVENT_ID,
      workspaceId: WORKSPACE_A,
      recipientId: USER_ID,
      text: 'Nhiệt độ vượt ngưỡng',
      target: { type: 'EVENT', id: EVENT_ID },
      createdAt: '2026-12-03T10:00:00Z',
      readAt: null,
      revision: 1,
      updatedAt: '2026-12-03T10:00:00Z',
    };
    const parsedEventNotif = parseNotificationDto(validEventNotif, WORKSPACE_A, USER_ID);
    assert.equal(parsedEventNotif.kind, 'EVENT');
    assert.equal(parsedEventNotif.readAt, null);

    const validPushTestNotif = {
      schemaVersion: 1,
      notificationId: NOTIFICATION_ID,
      kind: 'PUSH_TEST',
      eventId: null,
      workspaceId: WORKSPACE_A,
      recipientId: USER_ID,
      text: 'Thông báo kiểm thử push',
      target: { type: 'NOTIFICATION', id: NOTIFICATION_ID },
      createdAt: '2026-12-03T10:00:00Z',
      readAt: null,
      revision: 1,
      updatedAt: '2026-12-03T10:00:00Z',
      pushTestStatus: {
        status: 'ACCEPTED',
        reasonCode: null,
        attemptCount: 1,
        updatedAt: '2026-12-03T10:00:02Z',
      },
    };
    const parsedTest = parseNotificationDto(validPushTestNotif, WORKSPACE_A, USER_ID);
    assert.equal(parsedTest.kind, 'PUSH_TEST');
    assert.equal(parsedTest.pushTestStatus?.status, 'ACCEPTED');

    // Fail-closed: kind=EVENT không được có eventId=null; PUSH_TEST không được trỏ EVENT giả; recipient khác bị chặn.
    assert.throws(
      () => parseNotificationDto({ ...validEventNotif, eventId: null }, WORKSPACE_A, USER_ID),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
    assert.throws(
      () => parseNotificationDto({ ...validPushTestNotif, target: { type: 'EVENT', id: EVENT_ID } }, WORKSPACE_A, USER_ID),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
    assert.throws(
      () => parseNotificationDto(validEventNotif, WORKSPACE_A, OTHER_USER_ID),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    // Resolve reason validation (1-500 code points NFC + trim).
    assert.equal(validateEventResolveReason('  Đã kiểm tra cảm biến  '), 'Đã kiểm tra cảm biến');
    assert.equal(validateEventResolveReason('😀'.repeat(500)), '😀'.repeat(500));
    assert.throws(
      () => validateEventResolveReason('   '),
      (err) => err instanceof WorkspaceApiError && err.code === 'EVENT_REASON_INVALID',
    );
    assert.throws(
      () => validateEventResolveReason('😀'.repeat(501)),
      (err) => err instanceof WorkspaceApiError && err.code === 'EVENT_REASON_INVALID',
    );

    const mutationAck = parseEventMutationDto({
      schemaVersion: 1,
      eventId: EVENT_ID,
      state: 'ACKNOWLEDGED',
      acknowledgedAt: '2026-12-03T10:01:00Z',
      acknowledgedBy: USER_ID,
      resolvedAt: null,
      resolvedBy: null,
      resolutionReason: null,
      revision: 2,
      updatedAt: '2026-12-03T10:01:00Z',
      correlationId: 'corr_ack',
      idempotent: false,
    }, EVENT_ID);
    assert.equal(mutationAck.state, 'ACKNOWLEDGED');

    const calls = mockFetchQueue([
      jsonResponse({ ...validEventNotif, readAt: '2026-12-03T10:02:00Z', revision: 2 }, 200),
      jsonResponse({ error: { code: 'RESOURCE_NOT_FOUND', message: 'foreign', details: {}, correlationId: 'c' } }, 404),
      jsonResponse(mutationAck, 200),
      jsonResponse({ ...mutationAck, state: 'RESOLVED', resolvedAt: '2026-12-03T10:03:00Z', resolvedBy: USER_ID, resolutionReason: 'Xong', revision: 3 }, 200),
      jsonResponse({ error: { code: 'RESOURCE_NOT_FOUND', message: 'not mounted', details: {}, correlationId: 'c2' } }, 404),
      jsonResponse({ error: { code: 'RESOURCE_NOT_FOUND', message: 'not mounted', details: {}, correlationId: 'c3' } }, 404),
    ]);

    const readRes = await markNotificationReadApi({
      workspaceId: WORKSPACE_A,
      session: SESSION_A,
      notificationId: NOTIFICATION_ID,
      currentUserId: USER_ID,
    });
    assert.equal(readRes.readAt, '2026-12-03T10:02:00Z');
    assert.equal(calls[0].init.body, undefined);

    // Foreign notification UUID giữ nguyên 404 RESOURCE_NOT_FOUND (không biến thành BLOCKED).
    await assert.rejects(
      () => markNotificationReadApi({
        workspaceId: WORKSPACE_A,
        session: SESSION_A,
        notificationId: NOTIFICATION_ID,
        currentUserId: USER_ID,
      }),
      (err) => err instanceof WorkspaceApiError && err.status === 404 && err.code === 'RESOURCE_NOT_FOUND',
    );

    const ackRes = await ackEventApi({ workspaceId: WORKSPACE_A, session: SESSION_A, eventId: EVENT_ID });
    assert.equal(ackRes.state, 'ACKNOWLEDGED');
    const resolveRes = await resolveEventApi({ workspaceId: WORKSPACE_A, session: SESSION_A, eventId: EVENT_ID, reason: ' Xong ' });
    assert.equal(resolveRes.state, 'RESOLVED');

    await assert.rejects(
      () => listNotificationsApi({ workspaceId: WORKSPACE_A, session: SESSION_A, currentUserId: USER_ID }),
      (err) => err instanceof WorkspaceApiError && err.code === 'ENDPOINT_UNAVAILABLE',
    );
    await assert.rejects(
      () => listEventsApi({ workspaceId: WORKSPACE_A, session: SESSION_A }),
      (err) => err instanceof WorkspaceApiError && err.code === 'ENDPOINT_UNAVAILABLE',
    );
    assert.equal(WB11_BLOCKED_CAPABILITIES.notifications.status, 'BLOCKED_DEPENDENCY');
    assert.equal(WB11_BLOCKED_CAPABILITIES.events.status, 'BLOCKED_DEPENDENCY');
  },
);

test('041 profile write probe requires an exact PATCH token in 405 Allow and propagates 401/409',
  /** Xác minh thăm dò chỉ dùng GET toàn cục, phân biệt quyền đọc với khả năng ghi và giữ lỗi phiên. */
  async () => {
    const calls = mockFetchQueue([
      new Response(null, { status: 405, headers: { Allow: 'OPTIONS, pAtCh' } }),
      jsonResponse({ displayTimezone: 'UTC', preferencesRevision: 1 }, 200),
      new Response(null, { status: 405 }),
      new Response(null, { status: 405, headers: { Allow: 'POST, X-PATCH, PATCH-OTHER' } }),
      jsonResponse({ error: { code: 'RESOURCE_NOT_FOUND', message: 'Not mounted', details: {}, correlationId: 'c404' } }, 404),
      jsonResponse({ error: { code: 'SESSION_REVOKED', message: 'Revoked', details: {}, correlationId: 'c401' } }, 401),
      jsonResponse({ error: { code: 'AUTH_CONTEXT_MISMATCH', message: 'Mismatch', details: {}, correlationId: 'c409' } }, 409),
    ]);

    assert.equal(await probeProfilePreferencesCapabilityApi(SESSION_A), true);
    assert.equal(await probeProfilePreferencesCapabilityApi(SESSION_A), false, 'GET-only 200');
    assert.equal(await probeProfilePreferencesCapabilityApi(SESSION_A), false, '405 without Allow');
    assert.equal(await probeProfilePreferencesCapabilityApi(SESSION_A), false, '405 without an exact PATCH token');
    assert.equal(await probeProfilePreferencesCapabilityApi(SESSION_A), false);

    await assert.rejects(
      /** Thăm dò phản hồi bị thu hồi phiên để kiểm tra mã lỗi chuyển lên AuthPage. */
      () => probeProfilePreferencesCapabilityApi(SESSION_A),
      /** Chỉ chấp nhận lỗi thu hồi phiên từ backend. */
      (err) => err instanceof WorkspaceApiError && err.status === 401 && err.code === 'SESSION_REVOKED',
    );
    await assert.rejects(
      () => probeProfilePreferencesCapabilityApi(SESSION_A),
      (err) => err instanceof WorkspaceApiError && err.status === 409 && err.code === 'AUTH_CONTEXT_MISMATCH',
    );
    assert.equal(calls.length, 7);
    for (const { url, init } of calls) {
      assert.equal(url, '/api/v1/me/preferences');
      assert.equal(init.method, 'GET');
      assert.equal(init.headers['X-Auth-Context-Id'], CONTEXT_A);
      assert.equal(Object.hasOwn(init.headers, 'X-Workspace-Id'), false);
    }
  },
);

test('047/038 Web parity: getNotificationDetailApi, getEventDetailApi, pagination filters, and unmounted event ACK/Resolve gate',
  /** Kiểm chứng hợp đồng 047 GET /notifications/{id}, GET /events/{id}, lọc phân trang và chặn 038 unmounted thành ENDPOINT_UNAVAILABLE. */
  async () => {
    assert.throws(
      () => validateInboxQueryFilters({ from: '2026-12-05T00:00:00Z', to: '2026-12-04T00:00:00Z' }),
      (err) => err instanceof WorkspaceApiError && err.code === 'QUERY_TOO_LARGE',
    );
    assert.throws(
      () => validateInboxQueryFilters({ limit: 101 }),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );

    const pushTestNotif = {
      schemaVersion: 1,
      notificationId: NOTIFICATION_ID,
      kind: 'PUSH_TEST',
      eventId: null,
      workspaceId: WORKSPACE_A,
      recipientId: USER_ID,
      text: 'Kiểm thử thông báo đẩy từ Android',
      target: { type: 'NOTIFICATION', id: NOTIFICATION_ID },
      createdAt: '2026-12-06T09:00:00Z',
      readAt: null,
      revision: 1,
      updatedAt: '2026-12-06T09:00:00Z',
      pushTestStatus: {
        status: 'ACCEPTED',
        reasonCode: null,
        attemptCount: 1,
        updatedAt: '2026-12-06T09:00:02Z',
      },
    };
    const eventRow = {
      schemaVersion: 1,
      eventType: 'THRESHOLD_CROSSED',
      workspaceId: WORKSPACE_A,
      eventId: EVENT_ID,
      episodeKey: 'ep-1',
      payloadHash: 'hash-1',
      severity: 'WARNING',
      state: 'OPEN',
      ruleId: '00000000-0000-4000-8000-000000000077',
      deviceId: '00000000-0000-4000-8000-000000000088',
      createdAt: '2026-12-06T09:00:00Z',
      acknowledgedAt: null,
      acknowledgedBy: null,
      resolvedAt: null,
      resolvedBy: null,
      resolutionReason: null,
      revision: 1,
      updatedAt: '2026-12-06T09:00:00Z',
    };

    const calls = mockFetchQueue([
      jsonResponse({ items: [pushTestNotif], nextCursor: 'cur-notif-2' }, 200),
      jsonResponse(pushTestNotif, 200),
      jsonResponse(eventRow, 200),
      // GET /notifications/{id} khi bị thu hồi quyền hoặc thuộc workspace khác -> 404 ẩn.
      jsonResponse({ error: { code: 'RESOURCE_NOT_FOUND', message: 'Hidden', details: {}, correlationId: 'c404' } }, 404),
      // POST /events/{id}/ack chưa mount (empty 404) -> ENDPOINT_UNAVAILABLE.
      new Response('', { status: 404 }),
      // POST /events/{id}/resolve chưa mount (405) -> ENDPOINT_UNAVAILABLE.
      new Response('', { status: 405 }),
    ]);

    const page = await listNotificationsApi({
      workspaceId: WORKSPACE_A,
      session: SESSION_A,
      currentUserId: USER_ID,
      from: '2026-12-06T00:00:00Z',
      to: '2026-12-07T00:00:00Z',
      limit: 10,
    });
    assert.equal(page.nextCursor, 'cur-notif-2');
    assert.match(calls[0].url, /from=2026-12-06T00%3A00%3A00Z/);
    assert.match(calls[0].url, /limit=10/);

    const detail = await getNotificationDetailApi({
      workspaceId: WORKSPACE_A,
      session: SESSION_A,
      notificationId: NOTIFICATION_ID,
      currentUserId: USER_ID,
    });
    assert.equal(detail.pushTestStatus?.status, 'ACCEPTED');
    assert.equal(detail.readAt, null);

    const evDetail = await getEventDetailApi({
      workspaceId: WORKSPACE_A,
      session: SESSION_A,
      eventId: EVENT_ID,
    });
    assert.equal(evDetail.eventId, EVENT_ID);

    await assert.rejects(
      () => getNotificationDetailApi({
        workspaceId: WORKSPACE_A,
        session: SESSION_A,
        notificationId: '00000000-0000-4000-8000-000000000999',
      }),
      (err) => err instanceof WorkspaceApiError && err.status === 404 && err.code === 'RESOURCE_NOT_FOUND',
    );
    await assert.rejects(
      () => ackEventApi({ workspaceId: WORKSPACE_A, session: SESSION_A, eventId: EVENT_ID }),
      (err) => err instanceof WorkspaceApiError && err.code === 'ENDPOINT_UNAVAILABLE',
    );
    await assert.rejects(
      () => resolveEventApi({ workspaceId: WORKSPACE_A, session: SESSION_A, eventId: EVENT_ID, reason: 'Xong' }),
      (err) => err instanceof WorkspaceApiError && err.code === 'ENDPOINT_UNAVAILABLE',
    );
    assert.equal(WB11_BLOCKED_CAPABILITIES.eventAck.status, 'BLOCKED_DEPENDENCY');
    assert.equal(WB11_BLOCKED_CAPABILITIES.eventResolve.status, 'BLOCKED_DEPENDENCY');
    assert.equal(WB11_BLOCKED_CAPABILITIES.executionTarget.status, 'BLOCKED_DEPENDENCY');
  },
);

test('041/047 telemetry formatter DST parity, unmounted detail routes, and DEVICE/EXECUTION notification targets',
  /** Kiểm chứng formatUtcTimestampInTimezone giữ DST offset/fallback UTC, route detail chưa mount map ENDPOINT_UNAVAILABLE và parse target DEVICE/EXECUTION. */
  async () => {
    const dstBefore = formatUtcTimestampInTimezone('2026-11-01T05:30:00Z', 'America/New_York');
    const dstAfter = formatUtcTimestampInTimezone('2026-11-01T06:30:00Z', 'America/New_York');
    assert.notEqual(dstBefore, dstAfter);
    assert.match(dstBefore, /GMT-4|EDT/);
    assert.match(dstAfter, /GMT-5|EST/);
    assert.match(formatUtcTimestampInTimezone('2026-12-03T09:00:00Z', 'Mars/Olympus'), /UTC tạm thời/);

    const deviceTargetNotif = parseNotificationDto({
      schemaVersion: 1,
      notificationId: NOTIFICATION_ID,
      kind: 'EVENT',
      eventId: EVENT_ID,
      workspaceId: WORKSPACE_A,
      recipientId: USER_ID,
      text: 'Thiết bị mất kết nối',
      target: { type: 'DEVICE', id: '00000000-0000-4000-8000-000000000088' },
      createdAt: '2026-12-06T09:00:00Z',
      readAt: null,
      revision: 1,
      updatedAt: '2026-12-06T09:00:00Z',
    }, WORKSPACE_A, USER_ID);
    assert.equal(deviceTargetNotif.target.type, 'DEVICE');

    // Notification schema pushTestStatus cho phép bỏ qua reasonCode (không bắt buộc null).
    const testNoReason = parseNotificationDto({
      schemaVersion: 1,
      notificationId: NOTIFICATION_ID,
      kind: 'PUSH_TEST',
      eventId: null,
      workspaceId: WORKSPACE_A,
      recipientId: USER_ID,
      text: 'Kiểm thử push',
      target: { type: 'NOTIFICATION', id: NOTIFICATION_ID },
      createdAt: '2026-12-06T09:00:00Z',
      readAt: null,
      revision: 1,
      updatedAt: '2026-12-06T09:00:00Z',
      pushTestStatus: {
        status: 'PENDING',
        attemptCount: 0,
        updatedAt: '2026-12-06T09:00:00Z',
      },
    }, WORKSPACE_A, USER_ID);
    assert.equal(testNoReason.pushTestStatus?.reasonCode, null);

    mockFetchQueue([
      new Response('', { status: 404 }),
      new Response('', { status: 405 }),
    ]);

    await assert.rejects(
      () => getNotificationDetailApi({
        workspaceId: WORKSPACE_A,
        session: SESSION_A,
        notificationId: NOTIFICATION_ID,
        currentUserId: USER_ID,
      }),
      (err) => err instanceof WorkspaceApiError && err.code === 'ENDPOINT_UNAVAILABLE',
    );
    await assert.rejects(
      () => getEventDetailApi({
        workspaceId: WORKSPACE_A,
        session: SESSION_A,
        eventId: EVENT_ID,
      }),
      (err) => err instanceof WorkspaceApiError && err.code === 'ENDPOINT_UNAVAILABLE',
    );
  },
);
