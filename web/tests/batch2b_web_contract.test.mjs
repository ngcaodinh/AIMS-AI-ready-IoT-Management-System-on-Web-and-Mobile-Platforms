import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { parseExecutionDetail, parseExecutionPage } from '../src/features/rules/ruleHistoryApi.ts';
import { parseRealtimeControlFrame, parseRealtimeInvalidationFrame } from '../src/features/workspace/realtimeClient.ts';

const fixture = JSON.parse(readFileSync(new URL('../../contracts/fixtures/rule/batch2b-runtime.v1.json', import.meta.url)));
const [skipped] = fixture.historyPage.items;

/** Xác minh bỏ qua do bận là quyết định lịch sử, không phải execution đã bắt đầu. */
test('Batch 2B history parses the provider page and rejects an inconsistent skip', () => {
  const page = parseExecutionPage(fixture.historyPage);
  assert.equal(page.items[0].terminalReason, 'SKIPPED_BUSY');
  assert.equal(page.items[0].startedAt, null);
  assert.throws(
    /** Đưa vào skip có startedAt để kiểm tra guard của parser. */
    () => parseExecutionPage({ items: [{ ...skipped, startedAt: skipped.createdAt }], nextCursor: null }),
    { code: 'PROTOCOL_ERROR' },
  );
});

/** Xác minh policy đóng băng và kết quả UNKNOWN được giữ nguyên khi có late evidence. */
test('Batch 2B detail retains immutable policy, action order, and late evidence', () => {
  const late = { evidenceId: fixture.realtime[0].eventId, receivedAt: '2026-12-04T02:00:01.123456+00:00' };
  const action = {
    index: 0, stableActionId: 'a'.repeat(64), type: 'SET_VALUE', status: 'NEEDS_ATTENTION',
    startedAt: skipped.createdAt, completedAt: skipped.completedAt, dueAt: null, commandId: null,
    resultCode: 'UNKNOWN', reason: null, lateEvidence: [late],
  };
  const detail = {
    ...skipped, startedAt: skipped.createdAt, status: 'NEEDS_ATTENTION', terminalReason: 'UNKNOWN',
    summary: { terminalActionIndex: 0 }, deadline: skipped.completedAt,
    ruleVersion: { ruleVersionId: skipped.ruleVersionId, policy: { onFailure: 'CONTINUE' } },
    trigger: {}, inputSnapshot: {}, conditionTrace: {},
    actionTimeline: [{ ...action, index: 1, status: 'CANCELLED', resultCode: 'CANCELLED_GUARD', lateEvidence: [] }, action],
  };
  const parsed = parseExecutionDetail(detail, skipped.executionId);
  assert.equal(parsed.ruleVersion.policy.onFailure, 'CONTINUE');
  assert.equal(parsed.status, 'NEEDS_ATTENTION');
  assert.deepEqual(parsed.actionTimeline.map(
    /** Kiểm tra thứ tự và mã kết quả của từng bước. */
    (step) => step.resultCode,
  ), ['UNKNOWN', 'CANCELLED_GUARD']);
  assert.deepEqual(parsed.actionTimeline[0].lateEvidence, [late]);
  assert.throws(
    /** Không nhận chi tiết thuộc ID khác với request. */
    () => parseExecutionDetail(detail, skipped.ruleVersionId),
    { code: 'PROTOCOL_ERROR' },
  );
});

/** Kiểm tra luồng metadata tách riêng Event/Notification, bao gồm recipient PUSH_TEST. */
test('Batch 2B socket accepts scoped resources and rejects malformed or foreign invalidations', () => {
  const [event, notification] = fixture.realtime;
  assert.equal(parseRealtimeInvalidationFrame(JSON.stringify(event), event.workspaceId).event.resourceType, 'EVENT');
  assert.equal(parseRealtimeInvalidationFrame(JSON.stringify(notification), event.workspaceId).event.resourceType, 'NOTIFICATION');
  assert.equal(parseRealtimeInvalidationFrame(JSON.stringify(event), event.resourceId), null);
  assert.equal(parseRealtimeInvalidationFrame(JSON.stringify({
    ...notification, data: { ...notification.data, notificationId: event.resourceId },
  }), event.workspaceId), null);
  const execution = {
    ...event, type: 'execution.updated', resourceId: skipped.executionId, data: { ruleId: skipped.ruleVersionId },
  };
  assert.equal(parseRealtimeInvalidationFrame(JSON.stringify(execution), event.workspaceId).event.ruleId, skipped.ruleVersionId);
  const ack = { type: 'subscribe.ack', requestId: 'batch-2b', resources: [
    { resourceType: 'EXECUTION', resourceId: skipped.executionId },
    { resourceType: 'EVENT', resourceId: event.resourceId },
    { resourceType: 'NOTIFICATION', resourceId: notification.resourceId },
    { resourceType: 'NOTIFICATION_FEED', resourceId: event.workspaceId },
  ] };
  assert.deepEqual(parseRealtimeControlFrame(JSON.stringify(ack)), ack);
});
