import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  attachExactDefaultNumberToken,
  attachExactSafeValueNumberToken,
  buildTemplateCreatePayload,
  computeTemplateSchemaDiff,
  getCommandSafeValueDescriptor,
  getStreamDefaultDescriptor,
  getStreamEnumDescriptors,
  hasLegacyNumericEnum,
  normalizeStreamInput,
  parseTemplateDto,
  parseTemplateJsonText,
  parseTemplatePublishedDto,
  parseTemplateVersionDto,
  parseTemplateVersionPageDto,
  serializeTemplateRequestJson,
} from '../src/features/templates/templateContract.ts';
import {
  cloneTemplateDraftApi,
  createTemplateDraftApi,
  getTemplateApi,
  getTemplateVersionApi,
  listTemplatesApi,
  listTemplateVersionsApi,
  patchTemplateDraftApi,
  publishTemplateApi,
  recoverPublishBySourceRevisionApi,
} from '../src/features/templates/templateApi.ts';
import { liveFieldPathToElementId } from '../src/features/templates/templateFieldPath.ts';
import {
  buildLiveDraftPatchPayload,
  extractStreamDefaults,
  fetchVerifiedFreshTemplateRoot,
  liveDtoToForm,
  liveTemplateToEditorDto,
  rebaseLocalDraftOntoServerRoot,
  serializeDraftStateKey,
  validateLiveDraftBeforeSubmit,
} from '../src/features/templates/templateDraftState.ts';
import { workspaceRequest, WorkspaceApiError } from '../src/features/workspace/workspaceApi.ts';

const WORKSPACE_ID = '00000000-0000-4000-8000-000000000001';
const TEMPLATE_ID = '00000000-0000-4000-8000-000000000002';
const VERSION_V1_ID = '00000000-0000-4000-8000-000000000003';
const VERSION_V2_ID = '00000000-0000-4000-8000-000000000004';
const CTX = {
  workspaceId: WORKSPACE_ID,
  session: {
    contextId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    csrfToken: '<synthetic-csrf-token>',
  },
};

/** Tạo Response JSON tổng hợp trong RAM; không mở kết nối mạng thật. */
function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
  });
}

test('G1 stream normalization keeps channelKind and direction independent and maps valid legacy mode once',
  /** Kiểm tra quy tắc G1: channelKind/direction độc lập, mode tương thích map đúng 1 trục kèm trục còn lại, và loại bỏ mode khi xuất wire. */
  () => {
    const legacyDir = normalizeStreamInput({
      key: 'fan',
      type: 'BOOLEAN',
      mode: 'READ_WRITE',
      channelKind: 'STATE',
      default: true,
    }, 0);
    assert.deepEqual(legacyDir, {
      key: 'fan',
      type: 'BOOLEAN',
      channelKind: 'STATE',
      direction: 'READ_WRITE',
      default: true,
    });
    assert.equal('mode' in legacyDir, false);

    const legacyKind = normalizeStreamInput({
      key: 'fan_reported',
      type: 'BOOLEAN',
      mode: 'STATE',
      direction: 'READ',
    }, 1);
    assert.deepEqual(legacyKind, {
      key: 'fan_reported',
      type: 'BOOLEAN',
      channelKind: 'STATE',
      direction: 'READ',
    });
  },
);

test('G1 stream normalization rejects incomplete, duplicate, conflicting, unknown mode and stream-level safeValue',
  /** Kiểm tra tất cả ca âm tính legacy mode và safeValue trên stream từ fixtures G1 bị từ chối rõ ràng. */
  () => {
    const invalidCases = [
      { key: 's', type: 'BOOLEAN', mode: 'READ' }, // CT-TEMPLATE-MODE-ONLY-DIRECTION
      { key: 's', type: 'BOOLEAN', mode: 'STATE' }, // CT-TEMPLATE-MODE-ONLY-KIND
      { key: 's', type: 'BOOLEAN', mode: 'READ', direction: 'READ' }, // CT-TEMPLATE-MODE-DUPLICATE-DIRECTION
      { key: 's', type: 'BOOLEAN', mode: 'STATE', channelKind: 'STATE' }, // CT-TEMPLATE-MODE-DUPLICATE-KIND
      { key: 's', type: 'BOOLEAN', mode: 'READ', channelKind: 'STATE', direction: 'READ' }, // CT-TEMPLATE-MODE-MIXED-CANONICAL
      { key: 's', type: 'BOOLEAN', mode: 'SENSOR', direction: 'READ' }, // CT-TEMPLATE-MODE-UNKNOWN
      { key: 's', type: 'BOOLEAN', direction: 'READ' }, // CT-TEMPLATE-CANONICAL-ONE-AXIS
      { key: 's', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', safeValue: 0 }, // CT-TEMPLATE-006
    ];

    for (const candidate of invalidCases) {
      assert.throws(
        () => normalizeStreamInput(candidate, 0),
        (err) => err instanceof WorkspaceApiError && err.status === 422,
      );
    }
  },
);

test('createTemplateDraftApi emits canonical fields, enforces headers and rejects body workspaceId',
  /** Kiểm tra createTemplateDraftApi gửi đúng header workspace/context/CSRF và không cho phép workspaceId trong body. */
  async () => {
    const calls = [];
    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async (url, init) => {
      calls.push({ url, init });
      return jsonResponse({
        id: TEMPLATE_ID,
        workspaceId: WORKSPACE_ID,
        status: 'DRAFT',
        schemaVersion: 1,
        revision: 1,
        latestPublishedVersionId: null,
        name: 'Room demo',
        model: 'SYNTHETIC-ROOM',
        streams: [
          { key: 'temperature', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'C', min: -20, max: 100 },
          { key: 'fan', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: true },
        ],
        commands: [{ type: 'SET_VALUE', stream: 'fan', safeValue: false }],
        createdAt: '2026-11-27T05:00:00Z',
        updatedAt: '2026-11-27T05:00:00Z',
      }, 201);
    };

    const created = await createTemplateDraftApi(CTX, buildTemplateCreatePayload({
      name: 'Room demo',
      model: 'SYNTHETIC-ROOM',
      streams: [
        { key: 'temperature', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'C', min: -20, max: 100 },
        { key: 'fan', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: true },
      ],
      commands: [{ type: 'SET_VALUE', stream: 'fan', safeValue: false }],
    }));

    assert.equal(created.id, TEMPLATE_ID);
    assert.equal(created.revision, 1);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].url, '/api/v1/templates');
    assert.equal(calls[0].init.headers['X-Workspace-Id'], WORKSPACE_ID);
    assert.equal(calls[0].init.headers['X-Auth-Context-Id'], CTX.session.contextId);
    assert.equal(calls[0].init.headers['X-CSRF-Token'], CTX.session.csrfToken);
    const sentBody = JSON.parse(calls[0].init.body);
    assert.equal('workspaceId' in sentBody, false);
    assert.equal('mode' in sentBody.streams[0], false);
  },
);

test('publishTemplateApi sends empty body with If-Match and parses TemplatePublished; recovery queries sourceRevision',
  /** Kiểm tra 006 V4: publish không gửi body, đọc đúng TemplatePublished, clone gửi sourceVersionId và recovery tìm theo sourceRevision. */
  async () => {
    const requests = [];
    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async (url, init) => {
      requests.push({ url, init });
      if (url.endsWith('/publish')) {
        return jsonResponse({
          templateId: TEMPLATE_ID,
          revision: 2,
          version: {
            id: VERSION_V1_ID,
            workspaceId: WORKSPACE_ID,
            templateId: TEMPLATE_ID,
            version: 1,
            schemaVersion: 1,
            status: 'PUBLISHED',
            name: 'Room demo',
            model: 'SYNTHETIC-ROOM',
            streams: [
              { key: 'temperature', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'C', min: -20, max: 100 },
              { key: 'fan', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: true },
            ],
            commands: [{ type: 'SET_VALUE', stream: 'fan', safeValue: false }],
            sourceRevision: 1,
            publishedAt: '2026-11-27T05:00:00Z',
          },
        }, 200);
      }
      if (url.includes('/versions?sourceRevision=3')) {
        return jsonResponse({
          items: [{
            id: VERSION_V2_ID,
            workspaceId: WORKSPACE_ID,
            templateId: TEMPLATE_ID,
            version: 2,
            schemaVersion: 1,
            status: 'PUBLISHED',
            name: 'Room demo',
            model: 'SYNTHETIC-ROOM',
            streams: [
              { key: 'temperature', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'C', min: -20, max: 100 },
              { key: 'fan', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
            ],
            commands: [{ type: 'SET_VALUE', stream: 'fan', safeValue: false }],
            sourceRevision: 3,
            publishedAt: '2026-11-27T05:05:00Z',
          }],
          nextCursor: null,
        }, 200);
      }
      if (url.endsWith(`/templates/${TEMPLATE_ID}`)) {
        return jsonResponse({
          id: TEMPLATE_ID,
          workspaceId: WORKSPACE_ID,
          status: 'PUBLISHED',
          schemaVersion: 1,
          revision: 4,
          latestPublishedVersionId: VERSION_V2_ID,
          name: 'Room demo',
          model: 'SYNTHETIC-ROOM',
          streams: [
            { key: 'temperature', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'C', min: -20, max: 100 },
            { key: 'fan', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
          ],
          commands: [{ type: 'SET_VALUE', stream: 'fan', safeValue: false }],
          createdAt: '2026-11-27T05:00:00Z',
          updatedAt: '2026-11-27T05:05:00Z',
        }, 200);
      }
      if (url.endsWith(`/templates/${TEMPLATE_ID}/draft`)) {
        return jsonResponse({
          id: TEMPLATE_ID,
          workspaceId: WORKSPACE_ID,
          status: 'DRAFT',
          schemaVersion: 1,
          revision: 5,
          latestPublishedVersionId: VERSION_V2_ID,
          name: 'Room demo',
          model: 'SYNTHETIC-ROOM',
          streams: [
            { key: 'temperature', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'C', min: -20, max: 100 },
            { key: 'fan', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
          ],
          commands: [{ type: 'SET_VALUE', stream: 'fan', safeValue: false }],
          createdAt: '2026-11-27T05:00:00Z',
          updatedAt: '2026-11-27T05:06:00Z',
        }, 200);
      }
      throw new Error(`Unexpected URL: ${url}`);
    };

    const published = await publishTemplateApi(CTX, TEMPLATE_ID, 1);
    assert.equal(published.revision, 2);
    assert.equal(published.version.id, VERSION_V1_ID);
    assert.equal(requests[0].init.method, 'POST');
    assert.equal(requests[0].init.headers['If-Match'], '"1"');
    assert.equal(requests[0].init.body, undefined);
    assert.equal(requests[0].init.headers['Content-Type'], undefined);

    const recovery = await recoverPublishBySourceRevisionApi(CTX, TEMPLATE_ID, 3);
    assert.equal(recovery.matchedVersion?.id, VERSION_V2_ID);
    assert.equal(recovery.matchedVersion?.sourceRevision, 3);
    assert.equal(recovery.rootTemplate.revision, 4);

    const cloned = await cloneTemplateDraftApi(CTX, TEMPLATE_ID, 4, VERSION_V2_ID);
    assert.equal(cloned.status, 'DRAFT');
    assert.equal(cloned.revision, 5);
    assert.deepEqual(JSON.parse(requests[3].init.body), { sourceVersionId: VERSION_V2_ID });

    const diff = computeTemplateSchemaDiff(published.version, recovery.rootTemplate);
    assert.equal(diff.hasChanges, true);
    assert.equal(diff.streamChanges.length, 1);
    assert.equal(diff.streamChanges[0].key, 'fan');
    assert.equal(diff.streamChanges[0].change, 'modified');
  },
);

test('patchTemplateDraftApi maps 412 VERSION_CONFLICT and aborts cleanly on workspace switch',
  /** Kiểm tra PATCH If-Match báo lỗi 412 đúng mã và hủy ngay request đang chạy khi đổi workspace. */
  async () => {
    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async (_url, init) => {
      if (init.headers['If-Match'] === '"1"') {
        return jsonResponse({
          error: {
            code: 'VERSION_CONFLICT',
            message: 'Synthetic conflict.',
            correlationId: '00000000-0000-4000-8000-000000000021',
            details: { currentRevision: 2 },
          },
        }, 412);
      }
      return new Promise((_resolve, reject) => {
        init.signal?.addEventListener('abort', () => reject(new DOMException('Aborted', 'AbortError')));
      });
    };

    await assert.rejects(
      () => patchTemplateDraftApi(CTX, TEMPLATE_ID, 1, { name: 'Updated' }),
      (err) => err instanceof WorkspaceApiError && err.status === 412 && err.code === 'VERSION_CONFLICT' && err.currentRevision === 2,
    );

    const controller = new AbortController();
    const pending = patchTemplateDraftApi(CTX, TEMPLATE_ID, 2, { name: 'Late' }, controller.signal);
    controller.abort();
    await assert.rejects(pending, (err) => err instanceof DOMException && err.name === 'AbortError');
  },
);

test('parsers reject malformed TemplateVersion and TemplatePublished shapes',
  /** Kiểm tra strict parser từ chối version rỗng streams hoặc TemplatePublished lệch templateId. */
  () => {
    assert.throws(
      () => parseTemplateVersionDto({
        id: VERSION_V1_ID,
        workspaceId: WORKSPACE_ID,
        templateId: TEMPLATE_ID,
        version: 1,
        schemaVersion: 1,
        status: 'PUBLISHED',
        name: 'Room',
        model: 'SYNTHETIC-ROOM',
        streams: [], // minItems: 1
        commands: [],
        sourceRevision: 1,
        publishedAt: '2026-11-27T05:00:00Z',
      }),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
    assert.throws(
      () => parseTemplateDto({
        id: TEMPLATE_ID,
        workspaceId: WORKSPACE_ID,
        status: 'DRAFT',
        schemaVersion: 1,
        revision: 1,
        latestPublishedVersionId: null,
        name: 'Room',
        model: 'SYNTHETIC-ROOM',
        streams: [],
        commands: [],
        createdAt: '2026-11-27T05:00:00Z',
        updatedAt: '2026-11-27T05:00:00Z',
        unexpectedExtra: true,
      }),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
    assert.throws(
      () => parseTemplatePublishedDto({
        templateId: TEMPLATE_ID,
        revision: 2,
        version: {
          id: VERSION_V1_ID,
          workspaceId: WORKSPACE_ID,
          templateId: '00000000-0000-4000-8000-000000000099',
          version: 1,
          schemaVersion: 1,
          status: 'PUBLISHED',
          name: 'Room',
          model: 'SYNTHETIC-ROOM',
          streams: [{ key: 't', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ' }],
          commands: [],
          sourceRevision: 1,
          publishedAt: '2026-11-27T05:00:00Z',
        },
      }),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
  },
);

test('legacy TemplateVersion with sourceRevision null parses on read and unfiltered list while rejecting invalid numbers',
  /** Kiểm tra tương thích ngược FEAT-TN-006: đọc/liệt kê snapshot lịch sử có sourceRevision null theo đúng UUID pin, vẫn từ chối 0/âm/số thực/thiếu field và filter null. */
  async () => {
    const legacySnapshot = {
      id: VERSION_V1_ID,
      workspaceId: WORKSPACE_ID,
      templateId: TEMPLATE_ID,
      version: 1,
      schemaVersion: 1,
      status: 'PUBLISHED',
      name: 'Room demo',
      model: 'SYNTHETIC-ROOM',
      streams: [{ key: 'temperature', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'C', min: -20, max: 100 }],
      commands: [],
      sourceRevision: null,
      publishedAt: '2026-11-27T05:00:00Z',
    };
    const modernSnapshot = {
      ...legacySnapshot,
      id: VERSION_V2_ID,
      version: 2,
      sourceRevision: 4,
    };

    const parsedSingle = parseTemplateVersionDto(legacySnapshot);
    assert.equal(parsedSingle.id, VERSION_V1_ID);
    assert.equal(parsedSingle.sourceRevision, null);

    const parsedPage = parseTemplateVersionPageDto({ items: [legacySnapshot, modernSnapshot], nextCursor: null });
    assert.equal(parsedPage.items.length, 2);
    assert.equal(parsedPage.items[0].sourceRevision, null);
    assert.equal(parsedPage.items[1].sourceRevision, 4);

    for (const badSourceRevision of [0, -1, 1.5, '1', Number.NaN, undefined]) {
      const candidate = { ...legacySnapshot, sourceRevision: badSourceRevision };
      if (badSourceRevision === undefined) delete candidate.sourceRevision;
      assert.throws(
        () => parseTemplateVersionDto(candidate),
        (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
      );
    }

    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async (url) => {
      if (url.endsWith(`/templates/${TEMPLATE_ID}/versions/${VERSION_V1_ID}`)) {
        return jsonResponse(legacySnapshot, 200);
      }
      if (url.endsWith(`/templates/${TEMPLATE_ID}/versions`)) {
        return jsonResponse({ items: [legacySnapshot, modernSnapshot], nextCursor: null }, 200);
      }
      throw new Error(`Unexpected URL: ${url}`);
    };

    const readLegacy = await getTemplateVersionApi(CTX, TEMPLATE_ID, VERSION_V1_ID);
    assert.equal(readLegacy.sourceRevision, null);
    const listAll = await listTemplateVersionsApi(CTX, TEMPLATE_ID);
    assert.equal(listAll.items[0].sourceRevision, null);

    await assert.rejects(
      () => listTemplateVersionsApi(CTX, TEMPLATE_ID, { sourceRevision: null }),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );
    await assert.rejects(
      () => listTemplateVersionsApi(CTX, TEMPLATE_ID, { sourceRevision: 0 }),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );
  },
);

test('parseTemplatePublishedDto and publishTemplateApi reject sourceRevision null on publish responses',
  /** Kiểm tra parser publish luôn nghiêm ngặt: phản hồi công bố mới có sourceRevision null hoặc 0 bị coi là PROTOCOL_ERROR. */
  async () => {
    const legacyVersionBody = {
      id: VERSION_V1_ID,
      workspaceId: WORKSPACE_ID,
      templateId: TEMPLATE_ID,
      version: 1,
      schemaVersion: 1,
      status: 'PUBLISHED',
      name: 'Room demo',
      model: 'SYNTHETIC-ROOM',
      streams: [{ key: 't', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ' }],
      commands: [],
      sourceRevision: null,
      publishedAt: '2026-11-27T05:00:00Z',
    };

    assert.throws(
      () => parseTemplatePublishedDto({
        templateId: TEMPLATE_ID,
        revision: 2,
        version: legacyVersionBody,
      }),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
    assert.throws(
      () => parseTemplatePublishedDto({
        templateId: TEMPLATE_ID,
        revision: 2,
        version: { ...legacyVersionBody, sourceRevision: 0 },
      }),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async () => jsonResponse({
      templateId: TEMPLATE_ID,
      revision: 2,
      version: legacyVersionBody,
    }, 200);

    await assert.rejects(
      () => publishTemplateApi(CTX, TEMPLATE_ID, 1),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
  },
);

test('recoverPublishBySourceRevisionApi never matches historical null provenance or mismatched revision items',
  /** Kiểm tra recovery theo sourceRevision chỉ khớp snapshot có đúng số nguyên dương đã submit, loại trừ bản lịch sử null và revision khác. */
  async () => {
    const rootTemplate = {
      id: TEMPLATE_ID,
      workspaceId: WORKSPACE_ID,
      status: 'PUBLISHED',
      schemaVersion: 1,
      revision: 4,
      latestPublishedVersionId: VERSION_V1_ID,
      name: 'Room demo',
      model: 'SYNTHETIC-ROOM',
      streams: [{ key: 't', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ' }],
      commands: [],
      createdAt: '2026-11-27T04:00:00Z',
      updatedAt: '2026-11-27T05:00:00Z',
    };
    const historicalItem = {
      id: VERSION_V1_ID,
      workspaceId: WORKSPACE_ID,
      templateId: TEMPLATE_ID,
      version: 1,
      schemaVersion: 1,
      status: 'PUBLISHED',
      name: 'Room demo',
      model: 'SYNTHETIC-ROOM',
      streams: [{ key: 't', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ' }],
      commands: [],
      sourceRevision: null,
      publishedAt: '2026-11-27T04:30:00Z',
    };

    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async (url) => {
      if (url.includes('/versions?sourceRevision=3')) {
        return jsonResponse({ items: [historicalItem], nextCursor: null }, 200);
      }
      if (url.endsWith(`/templates/${TEMPLATE_ID}`)) {
        return jsonResponse(rootTemplate, 200);
      }
      throw new Error(`Unexpected URL: ${url}`);
    };

    const recoveryHistoricalOnly = await recoverPublishBySourceRevisionApi(CTX, TEMPLATE_ID, 3);
    assert.equal(recoveryHistoricalOnly.matchedVersion, null);

    globalThis.fetch = async (url) => {
      if (url.includes('/versions?sourceRevision=3')) {
        return jsonResponse({ items: [{ ...historicalItem, sourceRevision: 2 }], nextCursor: null }, 200);
      }
      if (url.endsWith(`/templates/${TEMPLATE_ID}`)) {
        return jsonResponse(rootTemplate, 200);
      }
      throw new Error(`Unexpected URL: ${url}`);
    };

    const recoveryMismatchedRev = await recoverPublishBySourceRevisionApi(CTX, TEMPLATE_ID, 3);
    assert.equal(recoveryMismatchedRev.matchedVersion, null);

    const exactItem = { ...historicalItem, id: VERSION_V2_ID, version: 2, sourceRevision: 3 };
    globalThis.fetch = async (url) => {
      if (url.includes('/versions?sourceRevision=3')) {
        return jsonResponse({ items: [historicalItem, exactItem], nextCursor: null }, 200);
      }
      if (url.endsWith(`/templates/${TEMPLATE_ID}`)) {
        return jsonResponse(rootTemplate, 200);
      }
      throw new Error(`Unexpected URL: ${url}`);
    };

    const recoveryExact = await recoverPublishBySourceRevisionApi(CTX, TEMPLATE_ID, 3);
    assert.equal(recoveryExact.matchedVersion?.id, VERSION_V2_ID);
    assert.equal(recoveryExact.matchedVersion?.sourceRevision, 3);
  },
);

test('patchTemplateDraftApi supports name-only PATCH and parseTemplateDto preserves numeric enumValues and whitespace default',
  /** Kiểm tra PATCH chỉ đổi tên không gửi streams/commands, và parser giữ nguyên ENUM số lẫn default toàn khoảng trắng. */
  async () => {
    let capturedPatchBody = null;
    const storedDraft = {
      id: TEMPLATE_ID,
      workspaceId: WORKSPACE_ID,
      status: 'DRAFT',
      schemaVersion: 1,
      revision: 2,
      latestPublishedVersionId: null,
      name: 'Quạt đổi tên',
      model: 'SYNTHETIC-ROOM',
      streams: [
        {
          key: 'fan_level',
          type: 'ENUM',
          channelKind: 'STATE',
          direction: 'READ_WRITE',
          enumValues: [1, 2, 3],
        },
        {
          key: 'room_note',
          type: 'STRING',
          channelKind: 'STATE',
          direction: 'READ',
          default: '   ',
        },
      ],
      commands: [{ type: 'SET_VALUE', stream: 'fan_level', safeValue: 1 }],
      createdAt: '2026-11-27T04:00:00Z',
      updatedAt: '2026-11-27T05:00:00Z',
    };

    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async (url, init) => {
      assert.equal(init.method, 'PATCH');
      assert.ok(url.endsWith(`/templates/${TEMPLATE_ID}`));
      capturedPatchBody = JSON.parse(init.body);
      return jsonResponse(storedDraft, 200);
    };

    const patched = await patchTemplateDraftApi(CTX, TEMPLATE_ID, 1, { name: '  Quạt đổi tên  ' });
    assert.deepEqual(capturedPatchBody, { name: 'Quạt đổi tên' });
    assert.deepEqual(patched.streams[0].enumValues, [1, 2, 3]);
    assert.equal(patched.streams[1].default, '   ');
  },
);

test('INT-0508-ENUM-JSON-PRECISION: token-aware template decode preserves 2^53 vs 2^53+1, typed distinctness, rejects true decimal duplicates, and keeps writable tokens lossless',
  /** Hồi quy #150: đọc token số JSON trước khi JS Number làm tròn trên list/detail/version, phân biệt chuỗi với số, từ chối trùng decimal thực và ghi nguyên bản token writable. */
  async () => {
    const rawDraftJson = `{
      "id": "${TEMPLATE_ID}",
      "workspaceId": "${WORKSPACE_ID}",
      "status": "DRAFT",
      "schemaVersion": 1,
      "revision": 1,
      "latestPublishedVersionId": "${VERSION_V1_ID}",
      "name": "Precision Draft",
      "model": "G1_TEST_MODEL",
      "streams": [
        {
          "key": "enum_big",
          "type": "ENUM",
          "channelKind": "STATE",
          "direction": "READ_WRITE",
          "enumValues": [9007199254740992, 9007199254740993, "9007199254740992", "1", 1],
          "default": 9007199254740993
        }
      ],
      "commands": [
        { "type": "SET_VALUE", "stream": "enum_big", "safeValue": 9007199254740993 }
      ],
      "createdAt": "2026-11-27T04:00:00Z",
      "updatedAt": "2026-11-27T05:00:00Z"
    }`;
    const rawVersionJson = `{
      "id": "${VERSION_V1_ID}",
      "workspaceId": "${WORKSPACE_ID}",
      "templateId": "${TEMPLATE_ID}",
      "version": 1,
      "schemaVersion": 1,
      "status": "PUBLISHED",
      "name": "Precision Draft",
      "model": "G1_TEST_MODEL",
      "streams": [
        {
          "key": "enum_big",
          "type": "ENUM",
          "channelKind": "STATE",
          "direction": "READ_WRITE",
          "enumValues": [9007199254740992, 9007199254740993],
          "default": 9007199254740992
        }
      ],
      "commands": [
        { "type": "SET_VALUE", "stream": "enum_big", "safeValue": 9007199254740992 }
      ],
      "sourceRevision": null,
      "publishedAt": "2026-11-27T04:30:00Z"
    }`;

    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async (url) => {
      if (url === '/api/v1/templates') {
        return new Response(`{"items":[${rawDraftJson}],"nextCursor":null}`, { status: 200 });
      }
      if (url === `/api/v1/templates/${TEMPLATE_ID}`) {
        return new Response(rawDraftJson, { status: 200 });
      }
      if (url === `/api/v1/templates/${TEMPLATE_ID}/versions`) {
        return new Response(`{"items":[${rawVersionJson}],"nextCursor":null}`, { status: 200 });
      }
      if (url === `/api/v1/templates/${TEMPLATE_ID}/versions/${VERSION_V1_ID}`) {
        return new Response(rawVersionJson, { status: 200 });
      }
      throw new Error(`Unexpected URL: ${url}`);
    };

    const page = await listTemplatesApi(CTX);
    const detail = await getTemplateApi(CTX, TEMPLATE_ID);
    const versionsPage = await listTemplateVersionsApi(CTX, TEMPLATE_ID);
    const versionDetail = await getTemplateVersionApi(CTX, TEMPLATE_ID, VERSION_V1_ID);

    for (const tpl of [page.items[0], detail]) {
      assert.equal(hasLegacyNumericEnum(tpl), true);
      const descs = getStreamEnumDescriptors(tpl.streams[0]);
      assert.deepEqual(descs.map((d) => d.display), ['9007199254740992', '9007199254740993', '9007199254740992', '1', '1']);
      assert.deepEqual(descs.map((d) => d.kind), ['number', 'number', 'string', 'string', 'number']);
      assert.equal(getStreamDefaultDescriptor(tpl.streams[0])?.display, '9007199254740993');
      assert.equal(getCommandSafeValueDescriptor(tpl.commands[0]).display, '9007199254740993');
    }
    for (const ver of [versionsPage.items[0], versionDetail]) {
      assert.deepEqual(getStreamEnumDescriptors(ver.streams[0]).map((d) => d.display), ['9007199254740992', '9007199254740993']);
    }

    const diff = computeTemplateSchemaDiff(versionDetail, detail);
    assert.equal(diff.hasChanges, true);
    assert.match(diff.streamChanges[0].details.join(' '), /9007199254740992 → 9007199254740993/);
    assert.match(diff.commandChanges[0].details.join(' '), /9007199254740992 → 9007199254740993/);

    // Các bản trùng giá trị decimal thực ([1, 1.0], [0, -0], [100, 1e2], [2^53, 2^53]) phải bị từ chối với PROTOCOL_ERROR.
    for (const dupArray of ['[1, 1.0]', '[0, -0]', '[100, 1e2]', '[9007199254740992, 9007199254740992]']) {
      globalThis.fetch = async () => new Response(
        rawDraftJson.replace('[9007199254740992, 9007199254740993, "9007199254740992", "1", 1]', dupArray),
        { status: 200 },
      );
      await assert.rejects(
        () => listTemplatesApi(CTX),
        (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
      );
      await assert.rejects(
        () => getTemplateApi(CTX, TEMPLATE_ID),
        (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
      );
    }

    // Ghi dữ liệu writable NUMBER mang 9007199254740993 qua rawJsonBody không bị float64 làm tròn.
    let capturedRawPatch = '';
    globalThis.fetch = async (_url, init) => {
      capturedRawPatch = init.body;
      return new Response(rawDraftJson, { status: 200 });
    };
    const streamOut = {
      key: 'big_num',
      type: 'NUMBER',
      channelKind: 'STATE',
      direction: 'READ_WRITE',
      min: 0,
      max: 1e20,
      default: 9007199254740993,
    };
    attachExactDefaultNumberToken(streamOut, '9007199254740993');
    const cmdOut = { type: 'SET_VALUE', stream: 'big_num', safeValue: 9007199254740993 };
    attachExactSafeValueNumberToken(cmdOut, '9007199254740993');
    await patchTemplateDraftApi(CTX, TEMPLATE_ID, 1, { streams: [streamOut], commands: [cmdOut] });
    assert.equal(capturedRawPatch.includes('"default":9007199254740993'), true);
    assert.equal(capturedRawPatch.includes('"safeValue":9007199254740993'), true);
  },
);

test(
  'INT-0508-ENUM-JSON-PRECISION (1e309): accepts historical out-of-float64 decimal literals without Infinity normalization and rejects duplicates/nonnumeric inputs',
  /** Hồi quy cho token số lịch sử vượt biên float64 như 1e309: vẫn giữ danh tính decimal exact và từ chối ký hiệu trùng 10e308 hoặc input không phải số. */
  async () => {
    const rawDraftLargeExpJson = `{
      "id": "${TEMPLATE_ID}",
      "workspaceId": "${WORKSPACE_ID}",
      "status": "DRAFT",
      "schemaVersion": 1,
      "revision": 1,
      "latestPublishedVersionId": null,
      "name": "Large Exponent Draft",
      "model": "G1_TEST_MODEL",
      "streams": [
        {
          "key": "enum_exp",
          "type": "ENUM",
          "channelKind": "STATE",
          "direction": "READ_WRITE",
          "enumValues": [1e309, "1e309", 2e309],
          "default": 1e309
        }
      ],
      "commands": [
        { "type": "SET_VALUE", "stream": "enum_exp", "safeValue": 1e309 }
      ],
      "createdAt": "2026-11-27T04:00:00Z",
      "updatedAt": "2026-11-27T05:00:00Z"
    }`;
    const rawVersionLargeExpJson = `{
      "id": "${VERSION_V1_ID}",
      "workspaceId": "${WORKSPACE_ID}",
      "templateId": "${TEMPLATE_ID}",
      "version": 1,
      "schemaVersion": 1,
      "status": "PUBLISHED",
      "name": "Large Exponent Draft",
      "model": "G1_TEST_MODEL",
      "streams": [
        {
          "key": "enum_exp",
          "type": "ENUM",
          "channelKind": "STATE",
          "direction": "READ_WRITE",
          "enumValues": [1e309, "1e309", 2e309],
          "default": 1e309
        }
      ],
      "commands": [
        { "type": "SET_VALUE", "stream": "enum_exp", "safeValue": 1e309 }
      ],
      "sourceRevision": null,
      "publishedAt": "2026-11-27T04:30:00Z"
    }`;

    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async (url) => {
      if (url === '/api/v1/templates') {
        return new Response(`{"items":[${rawDraftLargeExpJson}],"nextCursor":null}`, { status: 200 });
      }
      if (url === `/api/v1/templates/${TEMPLATE_ID}`) {
        return new Response(rawDraftLargeExpJson, { status: 200 });
      }
      if (url === `/api/v1/templates/${TEMPLATE_ID}/versions`) {
        return new Response(`{"items":[${rawVersionLargeExpJson}],"nextCursor":null}`, { status: 200 });
      }
      if (url === `/api/v1/templates/${TEMPLATE_ID}/versions/${VERSION_V1_ID}`) {
        return new Response(rawVersionLargeExpJson, { status: 200 });
      }
      throw new Error(`Unexpected URL: ${url}`);
    };

    const page = await listTemplatesApi(CTX);
    const detail = await getTemplateApi(CTX, TEMPLATE_ID);
    const versionsPage = await listTemplateVersionsApi(CTX, TEMPLATE_ID);
    const versionDetail = await getTemplateVersionApi(CTX, TEMPLATE_ID, VERSION_V1_ID);

    for (const entry of [page.items[0], detail, versionsPage.items[0], versionDetail]) {
      assert.equal(hasLegacyNumericEnum(entry), true);
      const descs = getStreamEnumDescriptors(entry.streams[0]);
      assert.deepEqual(descs.map((d) => d.kind), ['number', 'string', 'number']);
      assert.deepEqual(descs.map((d) => d.identity), ['n:1e309', 's:1e309', 'n:2e309']);
      assert.deepEqual(descs.map((d) => d.display), ['1e309', '1e309', '2e309']);
      assert.equal(descs[0].kind === 'number' ? descs[0].value : 'bad', undefined);
      assert.equal(descs[2].kind === 'number' ? descs[2].value : 'bad', undefined);
      assert.equal(entry.streams[0].enumValues.includes(Infinity), false);
      assert.equal(getStreamDefaultDescriptor(entry.streams[0])?.identity, 'n:1e309');
      assert.equal(getCommandSafeValueDescriptor(entry.commands[0]).identity, 'n:1e309');
    }

    // Các bản trùng ký hiệu (1e309 vs 10e308, 0 vs -0e309), vượt biên numeric PG (1e131072), giá trị nonnumeric hoặc min/max vô hạn vẫn bị từ chối.
    const invalidPayloads = [
      rawDraftLargeExpJson.replace('[1e309, "1e309", 2e309]', '[1e309, 10e308]'),
      rawDraftLargeExpJson.replace('[1e309, "1e309", 2e309]', '[0, -0e309]'),
      rawDraftLargeExpJson.replace('[1e309, "1e309", 2e309]', '[1e131072]'),
      rawDraftLargeExpJson.replace('[1e309, "1e309", 2e309]', '[1e309, NaN]'),
      rawDraftLargeExpJson.replace('[1e309, "1e309", 2e309]', '[1e309, Infinity]'),
      rawDraftLargeExpJson.replace('"default": 1e309', '"min": 1e309, "default": 1e309'),
    ];
    for (const badBody of invalidPayloads) {
      globalThis.fetch = async () => new Response(badBody, { status: 200 });
      await assert.rejects(
        () => listTemplatesApi(CTX),
        (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
      );
    }

    // Read token hoặc Infinity không thể rò vào serialize request ghi.
    const decodedRead = parseTemplateJsonText(rawDraftLargeExpJson);
    assert.throws(
      () => serializeTemplateRequestJson(decodedRead),
      (err) => err instanceof WorkspaceApiError && err.code === 'VALIDATION_ERROR',
    );
    assert.throws(
      () => serializeTemplateRequestJson({ name: 'x', model: 'm', streams: [{ min: Infinity }], commands: [] }),
      (err) => err instanceof WorkspaceApiError && err.code === 'VALIDATION_ERROR',
    );

    // Đổi tên thuần túy bản nháp chứa 1e309 chỉ gửi {"name":...} với If-Match và đọc lại nguyên vẹn.
    let capturedRenameBody = null;
    let capturedIfMatch = null;
    globalThis.fetch = async (_url, init) => {
      capturedRenameBody = JSON.parse(init.body);
      capturedIfMatch = init.headers['if-match'] ?? init.headers['If-Match'];
      return new Response(rawDraftLargeExpJson.replace('"Large Exponent Draft"', '"Renamed 1e309 Draft"').replace('"revision": 1', '"revision": 2'), { status: 200 });
    };
    const renamed = await patchTemplateDraftApi(CTX, TEMPLATE_ID, 1, { name: 'Renamed 1e309 Draft' });
    assert.equal(capturedIfMatch, '"1"');
    assert.deepEqual(capturedRenameBody, { name: 'Renamed 1e309 Draft' });
    assert.equal(renamed.revision, 2);
    assert.deepEqual(getStreamEnumDescriptors(renamed.streams[0]).map((d) => d.identity), ['n:1e309', 's:1e309', 'n:2e309']);
  },
);

test('createTemplateDraftApi classifies mid-stream 201 body read failure as NETWORK_ERROR(0) without retrying POST or calling decoder, while preserving AbortError and PROTOCOL_ERROR',
  /** Hồi quy PR7 interrupted body: stream/text lỗi sau header 201 phải thành NETWORK_ERROR(0), external abort vẫn là AbortError, lỗi decode/422 giữ nguyên và không POST lại. */
  async () => {
    globalThis.window = { setTimeout, clearTimeout };

    // 1. Stream reset sau khi đã nhận header 201 -> NETWORK_ERROR(0), chỉ 1 POST, không đọc body lần hai.
    let postCount = 0;
    let jsonFallbackCalls = 0;
    globalThis.fetch = async () => {
      postCount += 1;
      const stream = new ReadableStream({
        start(controller) {
          controller.enqueue(new TextEncoder().encode(`{"id":"${TEMPLATE_ID}"`));
          controller.error(new TypeError('stream reset after 201 headers'));
        },
      });
      const res = new Response(stream, { status: 201, headers: { 'Content-Type': 'application/json' } });
      const origJson = res.json.bind(res);
      res.json = async () => {
        jsonFallbackCalls += 1;
        return origJson();
      };
      return res;
    };

    const validInput = buildTemplateCreatePayload({
      name: 'Room demo',
      model: 'SYNTHETIC-ROOM',
      streams: [{ key: 'temperature', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ' }],
      commands: [],
    });

    await assert.rejects(
      () => createTemplateDraftApi(CTX, validInput),
      (err) => err instanceof WorkspaceApiError && err.code === 'NETWORK_ERROR' && err.status === 0,
    );
    assert.equal(postCount, 1);
    assert.equal(jsonFallbackCalls, 0);

    // 2. External signal abort sau khi nhận 201 headers, kể cả khi body stream reject bằng TypeError -> AbortError.
    const externalController = new AbortController();
    globalThis.fetch = async () => ({
      ok: true,
      status: 201,
      text: async () => {
        externalController.abort();
        throw new TypeError('aborted stream read');
      },
      json: async () => {
        jsonFallbackCalls += 1;
        return {};
      },
    });

    await assert.rejects(
      () => createTemplateDraftApi(CTX, validInput, externalController.signal),
      (err) => err instanceof DOMException && err.name === 'AbortError',
    );
    assert.equal(jsonFallbackCalls, 0);

    // 3. Nội bộ timeout (external signal KHÔNG aborted) khi đọc body sau 201 -> NETWORK_ERROR(0).
    globalThis.fetch = async () => ({
      ok: true,
      status: 201,
      text: async () => {
        throw new DOMException('The operation was aborted.', 'AbortError');
      },
      json: async () => ({}),
    });

    await assert.rejects(
      () => createTemplateDraftApi(CTX, validInput),
      (err) => err instanceof WorkspaceApiError && err.code === 'NETWORK_ERROR' && err.status === 0,
    );

    // 4. Body 201 đầy đủ nhưng malformed JSON -> vẫn là PROTOCOL_ERROR với status 201 (hoặc PROTOCOL_ERROR từ parser).
    globalThis.fetch = async () => new Response('{"id":', { status: 201, headers: { 'Content-Type': 'application/json' } });
    await assert.rejects(
      () => createTemplateDraftApi(CTX, validInput),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    // 5. Phản hồi lỗi HTTP 422 giữ nguyên phân loại lỗi contract.
    globalThis.fetch = async () => jsonResponse({
      error: {
        code: 'STREAM_INVALID',
        message: 'Invalid stream.',
        details: { fieldErrors: [{ path: '/name', code: 'FORMAT' }] },
      },
    }, 422);
    await assert.rejects(
      () => createTemplateDraftApi(CTX, validInput),
      (err) => err instanceof WorkspaceApiError && err.status === 422 && err.code === 'STREAM_INVALID',
    );

    // 6. Kiểm tra trực tiếp workspaceRequest: decoder không được gọi khi đọc stream lỗi và 204 không đọc body.
    let decoderCalls = 0;
    let bodyReads204 = 0;
    globalThis.fetch = async (url) => {
      if (url === '/api/v1/noop-204') {
        return {
          ok: true,
          status: 204,
          text: async () => {
            bodyReads204 += 1;
            return '';
          },
          json: async () => {
            bodyReads204 += 1;
            return null;
          },
        };
      }
      return {
        ok: true,
        status: 201,
        text: async () => {
          throw new TypeError('connection dropped mid-body');
        },
        json: async () => {
          jsonFallbackCalls += 1;
          return {};
        },
      };
    };

    await assert.rejects(
      () => workspaceRequest('/templates', {
        method: 'POST',
        workspaceId: WORKSPACE_ID,
        session: CTX.session,
        body: { ok: true },
        parseResponseText: (raw) => {
          decoderCalls += 1;
          return JSON.parse(raw);
        },
      }),
      (err) => err instanceof WorkspaceApiError && err.code === 'NETWORK_ERROR' && err.status === 0,
    );
    assert.equal(decoderCalls, 0);
    assert.equal(jsonFallbackCalls, 0);

    const noContent = await workspaceRequest('/noop-204', {
      method: 'POST',
      workspaceId: WORKSPACE_ID,
      session: CTX.session,
      parseResponseText: (raw) => {
        decoderCalls += 1;
        return JSON.parse(raw);
      },
    });
    assert.equal(noContent.status, 204);
    assert.equal(noContent.body, null);
    assert.equal(bodyReads204, 0);
    assert.equal(decoderCalls, 0);
  },
);

test('liveFieldPathToElementId maps supported API JSON Pointers to live controls and falls back for unsupported fields',
  /** Hồi quy WB-03 422 focus: giữ field path legacy/được hỗ trợ đúng với control thật và không trỏ nhầm cho field không thuộc contract. */
  () => {
    assert.equal(liveFieldPathToElementId('/name'), 'tpl-field-name');
    assert.equal(liveFieldPathToElementId('/model'), 'tpl-field-model');
    assert.equal(liveFieldPathToElementId('/streams/0/mode'), 'tpl-stream-0-direction');
    assert.equal(liveFieldPathToElementId('/streams/0/direction'), 'tpl-stream-0-direction');
    assert.equal(liveFieldPathToElementId('/streams/0/safeValue'), 'tpl-error-summary');
    assert.equal(liveFieldPathToElementId('/streams/1'), 'tpl-stream-1-key');
    assert.equal(liveFieldPathToElementId('/streams/0/enumValues/2'), 'tpl-stream-0-enumValues-2');
    assert.equal(liveFieldPathToElementId('/commands/0/type'), 'tpl-error-summary');
    assert.equal(liveFieldPathToElementId('/commands/1'), 'tpl-command-1-stream');
    assert.equal(liveFieldPathToElementId('/commands/0/stream'), 'tpl-command-0-stream');
    assert.equal(liveFieldPathToElementId('/commands/0/safeValue'), 'tpl-command-0-safeValue');
    assert.equal(liveFieldPathToElementId(''), 'tpl-error-summary');
    assert.equal(liveFieldPathToElementId('/'), 'tpl-error-summary');
  },
);

test('PR18-001: rebaseLocalDraftOntoServerRoot preserves concurrent remote stream default on 412 rename reapply and omits unchanged streams from PATCH',
  /** Hồi quy PR18-001: khi Tab A chỉ đổi tên N0 -> N1 còn Tab B sửa stream default true -> false lên R+1, hòa giải 412 giữ N1, nhận false từ server và PATCH reapply không ghi đè streams. */
  async () => {
    const prevRoot = parseTemplateDto({
      id: TEMPLATE_ID,
      workspaceId: WORKSPACE_ID,
      status: 'DRAFT',
      schemaVersion: 1,
      revision: 1,
      latestPublishedVersionId: null,
      name: 'N0',
      model: 'SYNTHETIC-ROOM',
      streams: [
        { key: 'temperature', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'C', min: -20, max: 100 },
        { key: 'fan', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: true },
      ],
      commands: [{ type: 'SET_VALUE', stream: 'fan', safeValue: false }],
      createdAt: '2026-11-27T05:00:00Z',
      updatedAt: '2026-11-27T05:00:00Z',
    });

    // Tab A chỉ đổi tên từ N0 -> N1, giữ nguyên streams/commands từ R=1.
    const tabAForm = { ...liveDtoToForm(prevRoot), name: 'N1' };
    const tabADefaults = extractStreamDefaults(prevRoot);

    // Tab B đổi boolean default của stream fan từ true -> false và lưu lên R=2.
    const serverR2 = parseTemplateDto({
      ...prevRoot,
      revision: 2,
      updatedAt: '2026-11-27T05:01:00Z',
      streams: [
        { key: 'temperature', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'C', min: -20, max: 100 },
        { key: 'fan', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
      ],
    });

    const rebased = rebaseLocalDraftOntoServerRoot(prevRoot, serverR2, tabAForm, tabADefaults);
    assert.equal(rebased.form.name, 'N1');
    assert.equal(rebased.form.revision, 2);
    assert.deepEqual(rebased.streamDefaults['live-stream-1-fan'], { present: true, text: 'false' });
    assert.notEqual(serializeDraftStateKey(rebased.form, rebased.streamDefaults), rebased.baselineKey);

    const reapplyPatch = buildLiveDraftPatchPayload(serverR2, rebased.form, rebased.streamDefaults);
    assert.deepEqual(reapplyPatch, { name: 'N1' });
    assert.equal('streams' in reapplyPatch, false);

    let capturedIfMatch = null;
    let capturedBody = null;
    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async (_url, init) => {
      capturedIfMatch = init.headers['If-Match'] ?? init.headers['if-match'];
      capturedBody = JSON.parse(init.body);
      return jsonResponse({
        ...serverR2,
        name: 'N1',
        revision: 3,
        updatedAt: '2026-11-27T05:02:00Z',
      }, 200);
    };

    const updated = await patchTemplateDraftApi(CTX, TEMPLATE_ID, rebased.form.revision, reapplyPatch);
    assert.equal(capturedIfMatch, '"2"');
    assert.deepEqual(capturedBody, { name: 'N1' });
    assert.equal(updated.name, 'N1');
    assert.equal(updated.revision, 3);
    assert.equal(updated.streams[1].default, false);

    // Chiều ngược lại và xung đột liên tiếp R2 -> R3: giữ phần local đã sửa, nhận phần remote chưa sửa.
    const tabAStreamForm = liveDtoToForm(prevRoot);
    const tabAStreamDefaults = {
      ...extractStreamDefaults(prevRoot),
      'live-stream-1-fan': { present: true, text: 'false' },
    };
    const serverRenamedR2 = parseTemplateDto({
      ...prevRoot,
      revision: 2,
      name: 'N2',
      updatedAt: '2026-11-27T05:01:30Z',
    });
    const rebasedStreamEdit = rebaseLocalDraftOntoServerRoot(prevRoot, serverRenamedR2, tabAStreamForm, tabAStreamDefaults);
    assert.equal(rebasedStreamEdit.form.name, 'N2');
    assert.deepEqual(rebasedStreamEdit.streamDefaults['live-stream-1-fan'], { present: true, text: 'false' });
    const streamPatch = buildLiveDraftPatchPayload(serverRenamedR2, rebasedStreamEdit.form, rebasedStreamEdit.streamDefaults);
    assert.equal('name' in streamPatch, false);
    assert.equal(streamPatch.streams?.[1].default, false);

    const serverCmdChangedR3 = parseTemplateDto({
      ...serverR2,
      revision: 3,
      commands: [{ type: 'SET_VALUE', stream: 'fan', safeValue: true }],
      updatedAt: '2026-11-27T05:02:30Z',
    });
    const rebasedSecond = rebaseLocalDraftOntoServerRoot(serverR2, serverCmdChangedR3, rebased.form, rebased.streamDefaults);
    assert.equal(rebasedSecond.form.name, 'N1');
    assert.equal(rebasedSecond.form.commands[0].safeValueText, 'true');
    assert.deepEqual(buildLiveDraftPatchPayload(serverCmdChangedR3, rebasedSecond.form, rebasedSecond.streamDefaults), { name: 'N1' });

    // PR18-001 canonical metadata: chỉnh sửa chỉ gồm khoảng trắng hoặc tương đương NFC trên name/model không tính dirty và không ghi đè rename/model concurrent.
    const nfcRoot = parseTemplateDto({
      ...prevRoot,
      name: 'Café',
      model: 'SYNTHETIC-ROOM',
    });
    const whitespaceOnlyForm = {
      ...liveDtoToForm(nfcRoot),
      name: '  Cafe\u0301  ',
      model: '  SYNTHETIC-ROOM  ',
    };
    const whitespaceDefaults = extractStreamDefaults(nfcRoot);
    assert.equal(
      serializeDraftStateKey(whitespaceOnlyForm, whitespaceDefaults),
      serializeDraftStateKey(liveDtoToForm(nfcRoot), whitespaceDefaults),
    );

    const concurrentRenameR2 = parseTemplateDto({
      ...nfcRoot,
      revision: 2,
      name: 'N2 Concurrent',
      model: 'SYNTHETIC-ROOM-V2',
      updatedAt: '2026-11-27T05:01:45Z',
    });
    const localStreamPlusWhitespace = {
      ...whitespaceOnlyForm,
    };
    const localStreamDefaults = {
      ...whitespaceDefaults,
      'live-stream-1-fan': { present: true, text: 'false' },
    };
    const rebasedWhitespace = rebaseLocalDraftOntoServerRoot(
      nfcRoot,
      concurrentRenameR2,
      localStreamPlusWhitespace,
      localStreamDefaults,
    );
    assert.equal(rebasedWhitespace.form.name, 'N2 Concurrent');
    assert.equal(rebasedWhitespace.form.model, 'SYNTHETIC-ROOM-V2');
    assert.deepEqual(rebasedWhitespace.streamDefaults['live-stream-1-fan'], { present: true, text: 'false' });
    const whitespacePatch = buildLiveDraftPatchPayload(
      concurrentRenameR2,
      rebasedWhitespace.form,
      rebasedWhitespace.streamDefaults,
    );
    assert.equal('name' in whitespacePatch, false);
    assert.equal('model' in whitespacePatch, false);
    assert.equal(whitespacePatch.streams?.[1].default, false);
  },
);

test('PR18-003: fetchVerifiedFreshTemplateRoot fetches scoped fresh state after publish between 412 and discard and rejects stale/cross-scope/permission failures without mutating',
  /** Hồi quy PR18-003: discard sau 412 phải GET tươi để thấy bản vừa bị publish, từ chối revision tụt/khác scope và giữ nguyên lỗi 403/404 mà không gửi PATCH/POST. */
  async () => {
    const requests = [];
    globalThis.window = { setTimeout, clearTimeout };

    // 1. Giữa 412 (R=2 DRAFT) và thao tác discard, writer khác đã publish lên R=3 PUBLISHED.
    globalThis.fetch = async (url, init) => {
      requests.push({ method: init.method, url, workspaceId: init.headers['X-Workspace-Id'] });
      return jsonResponse({
        id: TEMPLATE_ID,
        workspaceId: WORKSPACE_ID,
        status: 'PUBLISHED',
        schemaVersion: 1,
        revision: 3,
        latestPublishedVersionId: VERSION_V1_ID,
        name: 'Published Concurrent',
        model: 'SYNTHETIC-ROOM',
        streams: [{ key: 'temperature', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'C', min: -20, max: 100 }],
        commands: [],
        createdAt: '2026-11-27T05:00:00Z',
        updatedAt: '2026-11-27T05:03:00Z',
      }, 200);
    };

    const freshPublished = await fetchVerifiedFreshTemplateRoot(CTX, TEMPLATE_ID, WORKSPACE_ID, 2);
    assert.equal(requests.length, 1);
    assert.equal(requests[0].method, 'GET');
    assert.equal(requests[0].url, `/api/v1/templates/${TEMPLATE_ID}`);
    assert.equal(requests[0].workspaceId, WORKSPACE_ID);
    assert.equal(freshPublished.status, 'PUBLISHED');
    assert.equal(freshPublished.revision, 3);
    assert.equal(freshPublished.latestPublishedVersionId, VERSION_V1_ID);
    assert.equal(liveDtoToForm(freshPublished).status, 'PUBLISHED');

    // 2. Từ chối phản hồi tụt revision (< minKnownRevision=2) hoặc sai workspace/template identity.
    const invalidFreshPayloads = [
      {
        id: TEMPLATE_ID,
        workspaceId: WORKSPACE_ID,
        status: 'DRAFT',
        schemaVersion: 1,
        revision: 1,
        latestPublishedVersionId: null,
        name: 'Stale R1',
        model: 'SYNTHETIC-ROOM',
        streams: [],
        commands: [],
        createdAt: '2026-11-27T05:00:00Z',
        updatedAt: '2026-11-27T05:00:00Z',
      },
      {
        id: TEMPLATE_ID,
        workspaceId: '00000000-0000-4000-8000-000000000099',
        status: 'DRAFT',
        schemaVersion: 1,
        revision: 3,
        latestPublishedVersionId: null,
        name: 'Other Workspace',
        model: 'SYNTHETIC-ROOM',
        streams: [],
        commands: [],
        createdAt: '2026-11-27T05:00:00Z',
        updatedAt: '2026-11-27T05:03:00Z',
      },
    ];
    for (const badPayload of invalidFreshPayloads) {
      globalThis.fetch = async (_url, init) => {
        requests.push({ method: init.method, url: _url, workspaceId: init.headers['X-Workspace-Id'] });
        return jsonResponse(badPayload, 200);
      };
      await assert.rejects(
        () => fetchVerifiedFreshTemplateRoot(CTX, TEMPLATE_ID, WORKSPACE_ID, 2),
        (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
      );
    }

    // 3. Bảo toàn phân loại lỗi 403/404 và không tự ghi/retry khi discard thất bại.
    for (const [status, code] of [[403, 'FORBIDDEN'], [404, 'RESOURCE_NOT_FOUND']]) {
      globalThis.fetch = async (_url, init) => {
        requests.push({ method: init.method, url: _url, workspaceId: init.headers['X-Workspace-Id'] });
        return jsonResponse({ error: { code, message: code, details: {} } }, status);
      };
      await assert.rejects(
        () => fetchVerifiedFreshTemplateRoot(CTX, TEMPLATE_ID, WORKSPACE_ID, 2),
        (err) => err instanceof WorkspaceApiError && err.status === status && err.code === code,
      );
    }
    assert.equal(requests.every((r) => r.method === 'GET'), true);
  },
);

test('PR18-004: rebaseLocalDraftOntoServerRoot merges commands and streams by row intent so local command B preserves remote ENUM->BOOLEAN safeValue on A',
  /** Hồi quy PR18-004: khi local chỉ sửa command B còn remote đổi stream A từ ENUM safeValue "true" sang BOOLEAN safeValue false, rebase giữ command A=false từ server, giữ command B local, hỗ trợ thêm/xóa/thứ tự và không ép kiểu sai "true" -> true. */
  async () => {
    const prevRoot = parseTemplateDto({
      id: TEMPLATE_ID,
      workspaceId: WORKSPACE_ID,
      status: 'DRAFT',
      schemaVersion: 1,
      revision: 1,
      latestPublishedVersionId: null,
      name: 'Multi Stream Draft',
      model: 'SYNTHETIC-ROOM',
      streams: [
        { key: 'a', type: 'ENUM', channelKind: 'STATE', direction: 'READ_WRITE', enumValues: ['true', 'false'], default: 'true' },
        { key: 'b', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: true },
      ],
      commands: [
        { type: 'SET_VALUE', stream: 'a', safeValue: 'true' },
        { type: 'SET_VALUE', stream: 'b', safeValue: true },
      ],
      createdAt: '2026-11-27T05:00:00Z',
      updatedAt: '2026-11-27T05:00:00Z',
    });

    // Local chỉ sửa safeValue của command b (true -> false), không chạm stream nào và không chạm command a.
    const localForm = liveDtoToForm(prevRoot);
    localForm.commands = localForm.commands.map((cmd) => (
      cmd.stream === 'b' ? { ...cmd, safeValueText: 'false' } : cmd
    ));
    const localDefaults = extractStreamDefaults(prevRoot);

    // Remote đổi stream a từ ENUM ("true") sang BOOLEAN (false) và cập nhật command a -> false tại R=2.
    const serverR2 = parseTemplateDto({
      ...prevRoot,
      revision: 2,
      updatedAt: '2026-11-27T05:01:00Z',
      streams: [
        { key: 'a', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
        { key: 'b', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: true },
      ],
      commands: [
        { type: 'SET_VALUE', stream: 'a', safeValue: false },
        { type: 'SET_VALUE', stream: 'b', safeValue: true },
      ],
    });

    const rebased = rebaseLocalDraftOntoServerRoot(prevRoot, serverR2, localForm, localDefaults);
    assert.equal(rebased.form.streams[0].type, 'BOOLEAN');
    assert.deepEqual(rebased.streamDefaults['live-stream-0-a'], { present: true, text: 'false' });
    assert.equal(rebased.form.commands.length, 2);
    assert.equal(rebased.form.commands[0].stream, 'a');
    assert.equal(rebased.form.commands[0].safeValueText, 'false');
    assert.equal(rebased.form.commands[1].stream, 'b');
    assert.equal(rebased.form.commands[1].safeValueText, 'false');

    const patch = buildLiveDraftPatchPayload(serverR2, rebased.form, rebased.streamDefaults);
    assert.equal('streams' in patch, false);
    assert.deepEqual(patch.commands, [
      { type: 'SET_VALUE', stream: 'a', safeValue: false },
      { type: 'SET_VALUE', stream: 'b', safeValue: false },
    ]);
    assert.strictEqual(patch.commands?.[0].safeValue, false);
    assert.strictEqual(patch.commands?.[1].safeValue, false);
    assert.equal(serializeTemplateRequestJson(patch).includes('"safeValue":true'), false);

    // Nhánh đối xứng trên streams + thêm/xóa/đảo thứ tự: local sửa default b + thêm kênh d/cmd d + xóa cmd b trên bản remote đảo [b, a] và thêm c.
    const serverReorderedR2 = parseTemplateDto({
      ...prevRoot,
      revision: 2,
      updatedAt: '2026-11-27T05:02:00Z',
      streams: [
        { key: 'b', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: true },
        { key: 'a', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
        { key: 'c', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'C', min: 0, max: 50 },
      ],
      commands: [
        { type: 'SET_VALUE', stream: 'b', safeValue: true },
        { type: 'SET_VALUE', stream: 'a', safeValue: false },
      ],
    });

    const localEditedStreamsAndAdded = liveDtoToForm(prevRoot);
    const bStream = localEditedStreamsAndAdded.streams.find((s) => s.key === 'b');
    assert.ok(bStream);
    const localAddedDefaults = {
      ...extractStreamDefaults(prevRoot),
      [bStream.localId]: { present: true, text: 'false' },
      'stream-new-d': { present: true, text: '10' },
    };
    localEditedStreamsAndAdded.streams = [
      ...localEditedStreamsAndAdded.streams,
      {
        localId: 'stream-new-d',
        key: 'd',
        type: 'NUMBER',
        channelKind: 'STATE',
        direction: 'READ_WRITE',
        unit: '%',
        minText: '0',
        maxText: '100',
        enumValues: [],
      },
    ];
    localEditedStreamsAndAdded.commands = [
      ...localEditedStreamsAndAdded.commands.filter((cmd) => cmd.stream !== 'b'),
      {
        localId: 'cmd-new-d',
        type: 'SET_VALUE',
        stream: 'd',
        safeValueText: '0',
      },
    ];

    const rebasedMixed = rebaseLocalDraftOntoServerRoot(
      prevRoot,
      serverReorderedR2,
      localEditedStreamsAndAdded,
      localAddedDefaults,
    );
    assert.deepEqual(rebasedMixed.form.streams.map((s) => s.key), ['b', 'a', 'c', 'd']);
    const mergedAStream = rebasedMixed.form.streams.find((s) => s.key === 'a');
    const mergedBStream = rebasedMixed.form.streams.find((s) => s.key === 'b');
    assert.ok(mergedAStream && mergedBStream);
    assert.equal(mergedAStream.type, 'BOOLEAN');
    assert.deepEqual(rebasedMixed.streamDefaults[mergedAStream.localId], { present: true, text: 'false' });
    assert.deepEqual(rebasedMixed.streamDefaults[mergedBStream.localId], { present: true, text: 'false' });
    assert.deepEqual(rebasedMixed.streamDefaults['stream-new-d'], { present: true, text: '10' });
    assert.deepEqual(
      rebasedMixed.form.commands.map((c) => [c.stream, c.safeValueText]),
      [['a', 'false'], ['d', '0']],
    );

    const mixedPatch = buildLiveDraftPatchPayload(serverReorderedR2, rebasedMixed.form, rebasedMixed.streamDefaults);
    assert.deepEqual(mixedPatch.commands, [
      { type: 'SET_VALUE', stream: 'a', safeValue: false },
      { type: 'SET_VALUE', stream: 'd', safeValue: 0 },
    ]);
    assert.equal(mixedPatch.streams?.find((s) => s.key === 'a')?.default, false);
    assert.equal(mixedPatch.streams?.find((s) => s.key === 'b')?.default, false);
    assert.equal(mixedPatch.streams?.find((s) => s.key === 'c')?.unit, 'C');
    assert.equal(mixedPatch.streams?.find((s) => s.key === 'd')?.default, 10);

    // Chiều ngược lại của PR18-004: base A là BOOLEAN true; local đổi A sang ENUM ['true','false'] giữ safeValue "true" + sửa B; remote đổi boolean safeValue A true -> false.
    const boolPrevRoot = parseTemplateDto({
      ...prevRoot,
      streams: [
        { key: 'a', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE' },
        { key: 'b', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE' },
      ],
      commands: [
        { type: 'SET_VALUE', stream: 'a', safeValue: true },
        { type: 'SET_VALUE', stream: 'b', safeValue: true },
      ],
    });
    const localBoolToEnumForm = liveDtoToForm(boolPrevRoot);
    localBoolToEnumForm.streams = localBoolToEnumForm.streams.map((s) => (
      s.key === 'a'
        ? { ...s, type: 'ENUM', enumValues: ['true', 'false'] }
        : s
    ));
    localBoolToEnumForm.commands = localBoolToEnumForm.commands.map((cmd) => (
      cmd.stream === 'b' ? { ...cmd, safeValueText: 'false' } : cmd
    ));
    const remoteBoolChangedR2 = parseTemplateDto({
      ...boolPrevRoot,
      revision: 2,
      updatedAt: '2026-11-27T05:03:00Z',
      commands: [
        { type: 'SET_VALUE', stream: 'a', safeValue: false },
        { type: 'SET_VALUE', stream: 'b', safeValue: true },
      ],
    });

    const rebasedReverse = rebaseLocalDraftOntoServerRoot(
      boolPrevRoot,
      remoteBoolChangedR2,
      localBoolToEnumForm,
      extractStreamDefaults(boolPrevRoot),
    );
    assert.equal(rebasedReverse.form.streams[0].type, 'ENUM');
    assert.deepEqual(rebasedReverse.form.streams[0].enumValues, ['true', 'false']);
    assert.deepEqual(
      rebasedReverse.form.commands.map((c) => [c.stream, c.safeValueText]),
      [['a', 'true'], ['b', 'false']],
    );
    const reversePatch = buildLiveDraftPatchPayload(
      remoteBoolChangedR2,
      rebasedReverse.form,
      rebasedReverse.streamDefaults,
    );
    assert.equal(reversePatch.streams?.[0].type, 'ENUM');
    assert.deepEqual(reversePatch.commands, [
      { type: 'SET_VALUE', stream: 'a', safeValue: 'true' },
      { type: 'SET_VALUE', stream: 'b', safeValue: false },
    ]);
    assert.strictEqual(reversePatch.commands?.[0].safeValue, 'true');
    assert.strictEqual(reversePatch.commands?.[1].safeValue, false);
  },
);

test('PR18-005: rebaseLocalDraftOntoServerRoot deduplicates local rename a->b against concurrent remote add b in both [a,b] and [b,a] orders',
  /** Hồi quy PR18-005: khi local đổi tên a -> b còn remote giữ a và thêm b, merge giữ đúng một intent b bất kể server trả [a, b] hay [b, a] (cho cả stream lẫn command). */
  () => {
    const prevReadOnly = parseTemplateDto({
      id: TEMPLATE_ID,
      workspaceId: WORKSPACE_ID,
      status: 'DRAFT',
      schemaVersion: 1,
      revision: 1,
      latestPublishedVersionId: null,
      name: 'Rename Collision Draft',
      model: 'SYNTHETIC-ROOM',
      streams: [
        { key: 'a', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'C' },
      ],
      commands: [],
      createdAt: '2026-11-27T05:00:00Z',
      updatedAt: '2026-11-27T05:00:00Z',
    });

    const localRenamed = liveDtoToForm(prevReadOnly);
    localRenamed.streams = localRenamed.streams.map((s) => (
      s.key === 'a' ? { ...s, key: 'b', unit: 'K' } : s
    ));
    const localDefaults = extractStreamDefaults(prevReadOnly);

    for (const order of [['a', 'b'], ['b', 'a']]) {
      const serverStreams = order.map((key) => ({
        key,
        type: 'NUMBER',
        channelKind: 'TELEMETRY',
        direction: 'READ',
        unit: 'C',
      }));
      const serverR2 = parseTemplateDto({
        ...prevReadOnly,
        revision: 2,
        updatedAt: '2026-11-27T05:01:00Z',
        streams: serverStreams,
      });

      const rebased = rebaseLocalDraftOntoServerRoot(prevReadOnly, serverR2, localRenamed, localDefaults);
      assert.deepEqual(rebased.form.streams.map((s) => s.key), ['b']);
      assert.equal(rebased.form.streams[0].unit, 'K');

      const patch = buildLiveDraftPatchPayload(serverR2, rebased.form, rebased.streamDefaults);
      assert.deepEqual(patch.streams?.map((s) => [s.key, s.unit]), [['b', 'K']]);
    }

    // Kiểm tra tương tự cho stream ghi được + command đổi từ a -> b khi remote giữ a và thêm b ở cả hai thứ tự.
    const prevWritable = parseTemplateDto({
      ...prevReadOnly,
      streams: [
        { key: 'a', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE' },
      ],
      commands: [{ type: 'SET_VALUE', stream: 'a', safeValue: false }],
    });
    const localWritableRenamed = liveDtoToForm(prevWritable);
    localWritableRenamed.streams = localWritableRenamed.streams.map((s) => ({ ...s, key: 'b' }));
    localWritableRenamed.commands = localWritableRenamed.commands.map((c) => ({
      ...c,
      stream: 'b',
      safeValueText: 'true',
    }));

    for (const order of [['a', 'b'], ['b', 'a']]) {
      const serverWritableR2 = parseTemplateDto({
        ...prevWritable,
        revision: 2,
        streams: order.map((key) => ({
          key,
          type: 'BOOLEAN',
          channelKind: 'STATE',
          direction: 'READ_WRITE',
        })),
        commands: order.map((stream) => ({ type: 'SET_VALUE', stream, safeValue: false })),
      });
      const rebasedWritable = rebaseLocalDraftOntoServerRoot(
        prevWritable,
        serverWritableR2,
        localWritableRenamed,
        extractStreamDefaults(prevWritable),
      );
      assert.deepEqual(rebasedWritable.form.streams.map((s) => s.key), ['b']);
      assert.deepEqual(
        rebasedWritable.form.commands.map((c) => [c.stream, c.safeValueText]),
        [['b', 'true']],
      );
      const writablePatch = buildLiveDraftPatchPayload(
        serverWritableR2,
        rebasedWritable.form,
        rebasedWritable.streamDefaults,
      );
      assert.deepEqual(writablePatch.streams?.map((s) => s.key), ['b']);
      assert.deepEqual(writablePatch.commands, [{ type: 'SET_VALUE', stream: 'b', safeValue: true }]);
    }
  },
);

test('PR18-004 (source-type and domain conflict): 412 reapply refuses silent coercion from ENUM string to BOOLEAN, blocks invalid save, and preserves deliberate typed resolution',
  /** Hồi quy PR18-004: khi local sửa ENUM safeValue "true" còn remote đổi kênh sang BOOLEAN/false (hoặc thu hẹp enum/miền số), hòa giải xóa safeValue xung đột, phát sinh conflict tường minh, chặn PATCH sai kiểu cho tới khi người dùng chọn lại tường minh. */
  async () => {
    const prevRoot = parseTemplateDto({
      id: TEMPLATE_ID,
      workspaceId: WORKSPACE_ID,
      status: 'DRAFT',
      schemaVersion: 1,
      revision: 1,
      latestPublishedVersionId: null,
      name: 'Base Name',
      model: 'SYNTHETIC-ROOM',
      streams: [
        { key: 'a', type: 'ENUM', channelKind: 'STATE', direction: 'READ_WRITE', enumValues: ['false', 'true'], default: 'false' },
        { key: 'b', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'C', min: 0, max: 100, default: 10 },
      ],
      commands: [{ type: 'SET_VALUE', stream: 'a', safeValue: 'false' }],
      createdAt: '2026-11-27T05:00:00Z',
      updatedAt: '2026-11-27T05:00:00Z',
    });

    // Local đổi name (thay đổi không liên quan) và đổi command a sang ENUM string "true".
    const localForm = { ...liveDtoToForm(prevRoot), name: 'Local Name' };
    localForm.commands = localForm.commands.map((cmd) => (
      cmd.stream === 'a' ? { ...cmd, safeValueText: 'true' } : cmd
    ));

    // Remote đổi kênh a từ ENUM sang BOOLEAN với safeValue false tại R=2.
    const serverR2 = parseTemplateDto({
      ...prevRoot,
      revision: 2,
      updatedAt: '2026-11-27T05:01:00Z',
      streams: [
        { key: 'a', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
        prevRoot.streams[1],
      ],
      commands: [{ type: 'SET_VALUE', stream: 'a', safeValue: false }],
    });

    const rebased = rebaseLocalDraftOntoServerRoot(prevRoot, serverR2, localForm, extractStreamDefaults(prevRoot));
    assert.equal(rebased.form.name, 'Local Name');
    assert.equal(rebased.form.streams[0].type, 'BOOLEAN');
    assert.equal(rebased.form.commands.length, 1);
    assert.equal(rebased.form.commands[0].safeValueText, '');
    assert.equal(rebased.conflicts.length, 1);
    assert.equal(rebased.conflicts[0].kind, 'safe_value_type_mismatch');
    assert.equal(rebased.conflicts[0].sourceStreamType, 'ENUM');
    assert.equal(rebased.conflicts[0].conflictingSafeValueText, 'true');
    assert.equal(rebased.conflicts[0].mergedStreamType, 'BOOLEAN');
    assert.equal(rebased.conflicts[0].serverSafeValueText, 'false');

    // Chặn tuyệt đối mọi PATCH ngầm khi xung đột chưa được xử lý.
    const errorsBeforeResolve = validateLiveDraftBeforeSubmit(rebased.form, rebased.conflicts);
    assert.equal(errorsBeforeResolve.length, 1);
    assert.equal(errorsBeforeResolve[0].path, '/commands/0/safeValue');
    assert.throws(
      () => buildLiveDraftPatchPayload(serverR2, rebased.form, rebased.streamDefaults),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );

    let fetchCalls = 0;
    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async () => {
      fetchCalls += 1;
      return jsonResponse(serverR2, 200);
    };
    await assert.rejects(
      () => patchTemplateDraftApi(CTX, TEMPLATE_ID, rebased.form.revision, {
        streams: [{ key: 'a', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE' }],
        commands: [{ type: 'SET_VALUE', stream: 'a', safeValue: '' }],
      }),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );
    assert.equal(fetchCalls, 0);

    // Nhánh chọn lại tường minh giá trị BOOLEAN false từ máy chủ -> chỉ giữ thay đổi hợp lệ không liên quan (`name`).
    const chooseServerForm = {
      ...rebased.form,
      commands: rebased.form.commands.map((c) => ({ ...c, safeValueText: 'false' })),
    };
    assert.deepEqual(validateLiveDraftBeforeSubmit(chooseServerForm), []);
    assert.deepEqual(buildLiveDraftPatchPayload(serverR2, chooseServerForm, rebased.streamDefaults), {
      name: 'Local Name',
    });

    // Nhánh chọn lại tường minh BOOLEAN true -> gửi boolean `true` thật thay vì ép ngầm từ chuỗi ENUM.
    const chooseExplicitTrueForm = {
      ...rebased.form,
      commands: rebased.form.commands.map((c) => ({ ...c, safeValueText: 'true' })),
    };
    assert.deepEqual(validateLiveDraftBeforeSubmit(chooseExplicitTrueForm), []);
    const explicitTruePatch = buildLiveDraftPatchPayload(serverR2, chooseExplicitTrueForm, rebased.streamDefaults);
    assert.equal(explicitTruePatch.name, 'Local Name');
    assert.strictEqual(explicitTruePatch.commands?.[0].safeValue, true);

    // Bắt thêm xung đột miền khi server bỏ option ENUM đang chọn cục bộ hoặc thu hẹp [min, max].
    const enumRemovedServerR2 = parseTemplateDto({
      ...prevRoot,
      revision: 2,
      streams: [
        { key: 'a', type: 'ENUM', channelKind: 'STATE', direction: 'READ_WRITE', enumValues: ['false', 'auto'] },
        prevRoot.streams[1],
      ],
      commands: [{ type: 'SET_VALUE', stream: 'a', safeValue: 'auto' }],
    });
    const rebasedDomain = rebaseLocalDraftOntoServerRoot(
      prevRoot,
      enumRemovedServerR2,
      localForm,
      extractStreamDefaults(prevRoot),
    );
    assert.equal(rebasedDomain.form.commands[0].safeValueText, '');
    assert.equal(rebasedDomain.conflicts[0].kind, 'safe_value_domain_mismatch');
    assert.equal(rebasedDomain.conflicts[0].conflictingSafeValueText, 'true');
    assert.equal(rebasedDomain.conflicts[0].serverSafeValueText, 'auto');
  },
);

test('Command/stream coupling on 412 reapply exposes resolvable conflict without silent drop or dangling PATCH across deletion, inverse add, and read-only changes',
  /** Hồi quy oracle orphan command: xóa/đổi sang chỉ đọc ở remote hoặc xóa ở local khi bên kia thêm/sửa command phải phơi dòng cần xử lý tường minh, không phục sinh kênh đã xóa, chặn gửi lệnh mồ côi, và cho phép gỡ hoặc gán sang kênh ghi được khác. */
  async () => {
    const base = parseTemplateDto({
      id: TEMPLATE_ID,
      workspaceId: WORKSPACE_ID,
      status: 'DRAFT',
      schemaVersion: 1,
      revision: 1,
      latestPublishedVersionId: null,
      name: 'Base Coupled',
      model: 'SYNTHETIC-ROOM',
      streams: [
        { key: 'temp', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'C', min: 0, max: 100 },
        { key: 'fan', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
        { key: 'relay', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
      ],
      commands: [
        { type: 'SET_VALUE', stream: 'fan', safeValue: false },
      ],
      createdAt: '2026-11-27T05:00:00Z',
      updatedAt: '2026-11-27T05:00:00Z',
    });

    // 1. Local sửa `name` + sửa command `fan` -> true; remote xóa hợp lệ stream `fan` + command `fan`.
    const localEdited = { ...liveDtoToForm(base), name: 'Updated Locally' };
    localEdited.commands = localEdited.commands.map((cmd) => (
      cmd.stream === 'fan' ? { ...cmd, safeValueText: 'true' } : cmd
    ));
    const remoteRemovedFan = parseTemplateDto({
      ...base,
      revision: 2,
      streams: [base.streams[0], base.streams[2]],
      commands: [],
    });

    const rebasedDrop = rebaseLocalDraftOntoServerRoot(
      base,
      remoteRemovedFan,
      localEdited,
      extractStreamDefaults(base),
    );
    // Kênh `fan` không bị phục sinh; dòng command mồ côi được phơi ra để người dùng tự gỡ hoặc gán lại và bị chặn lưu.
    assert.deepEqual(rebasedDrop.form.streams.map((s) => s.key), ['temp', 'relay']);
    assert.equal(rebasedDrop.form.commands.length, 1);
    assert.equal(rebasedDrop.form.commands[0].stream, 'fan');
    assert.equal(rebasedDrop.conflicts.length, 1);
    assert.equal(rebasedDrop.conflicts[0].kind, 'stream_dropped');
    assert.equal(rebasedDrop.conflicts[0].commandLocalId, rebasedDrop.form.commands[0].localId);
    assert.throws(
      () => buildLiveDraftPatchPayload(remoteRemovedFan, rebasedDrop.form, rebasedDrop.streamDefaults),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );

    // Chặn gửi trực tiếp payload có command mồ côi hoặc command trên kênh READ ở ranh giới patchTemplateDraftApi.
    let sentCalls = 0;
    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async () => {
      sentCalls += 1;
      return jsonResponse(remoteRemovedFan, 200);
    };
    await assert.rejects(
      () => patchTemplateDraftApi(CTX, TEMPLATE_ID, 2, {
        streams: [{ key: 'temp', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ' }],
        commands: [{ type: 'SET_VALUE', stream: 'fan', safeValue: true }],
      }),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );
    assert.equal(sentCalls, 0);

    // Xử lý A (gỡ tường minh capability mồ côi): chỉ còn PATCH hợp lệ với thay đổi không liên quan `name`.
    const removedCmdForm = {
      ...rebasedDrop.form,
      commands: [],
    };
    assert.deepEqual(validateLiveDraftBeforeSubmit(removedCmdForm), []);
    assert.deepEqual(
      buildLiveDraftPatchPayload(remoteRemovedFan, removedCmdForm, rebasedDrop.streamDefaults),
      { name: 'Updated Locally' },
    );

    // Xử lý B (rebind sang kênh ghi được `relay` + chọn `safeValue`): giữ cả `name` lẫn command mới hợp lệ.
    const reboundForm = {
      ...rebasedDrop.form,
      commands: [{ ...rebasedDrop.form.commands[0], stream: 'relay', safeValueText: 'true' }],
    };
    assert.deepEqual(validateLiveDraftBeforeSubmit(reboundForm), []);
    assert.deepEqual(
      buildLiveDraftPatchPayload(remoteRemovedFan, reboundForm, rebasedDrop.streamDefaults),
      {
        name: 'Updated Locally',
        commands: [{ type: 'SET_VALUE', stream: 'relay', safeValue: true }],
      },
    );

    // 2. Chiều nghịch: base chưa có command cho `fan`; local xóa stream `fan`, còn remote thêm command `fan`.
    const baseNoCmd = parseTemplateDto({ ...base, commands: [] });
    const localDeletedFan = liveDtoToForm(baseNoCmd);
    localDeletedFan.streams = localDeletedFan.streams.filter((s) => s.key !== 'fan');
    const remoteAddedCmdFan = parseTemplateDto({
      ...baseNoCmd,
      revision: 2,
      commands: [{ type: 'SET_VALUE', stream: 'fan', safeValue: false }],
    });
    const rebasedInverse = rebaseLocalDraftOntoServerRoot(
      baseNoCmd,
      remoteAddedCmdFan,
      localDeletedFan,
      extractStreamDefaults(baseNoCmd),
    );
    assert.deepEqual(rebasedInverse.form.streams.map((s) => s.key), ['temp', 'relay']);
    assert.equal(rebasedInverse.conflicts.length, 1);
    assert.equal(rebasedInverse.conflicts[0].kind, 'stream_dropped');
    assert.throws(
      () => buildLiveDraftPatchPayload(remoteAddedCmdFan, rebasedInverse.form, rebasedInverse.streamDefaults),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );

    // 3. Remote chuyển `fan` sang READ trong khi local sửa command `fan` -> gắn xung đột `stream_not_writable` và chặn PATCH.
    const remoteReadOnlyFan = parseTemplateDto({
      ...base,
      revision: 2,
      streams: [
        base.streams[0],
        { ...base.streams[1], direction: 'READ' },
        base.streams[2],
      ],
      commands: [],
    });
    const rebasedReadOnly = rebaseLocalDraftOntoServerRoot(
      base,
      remoteReadOnlyFan,
      localEdited,
      extractStreamDefaults(base),
    );
    assert.equal(rebasedReadOnly.conflicts.length, 1);
    assert.equal(rebasedReadOnly.conflicts[0].kind, 'stream_not_writable');
    assert.throws(
      () => buildLiveDraftPatchPayload(remoteReadOnlyFan, rebasedReadOnly.form, rebasedReadOnly.streamDefaults),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );
  },
);

test('ARCHIVED template root preserves ARCHIVED status in editor/conflict projection without mislabeling as PUBLISHED',
  /** Kiểm tra root trạng thái ARCHIVED giữ nguyên `status: 'ARCHIVED'` thay vì bị ép thành PUBLISHED khi mở hoặc hiển thị xung đột 412. */
  () => {
    const archivedRoot = parseTemplateDto({
      id: TEMPLATE_ID,
      workspaceId: WORKSPACE_ID,
      status: 'ARCHIVED',
      schemaVersion: 1,
      revision: 4,
      latestPublishedVersionId: VERSION_V1_ID,
      name: 'Archived Sensor',
      model: 'SYNTHETIC-ROOM',
      streams: [{ key: 'temperature', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ' }],
      commands: [],
      createdAt: '2026-11-27T05:00:00Z',
      updatedAt: '2026-11-27T05:04:00Z',
    });

    assert.equal(liveTemplateToEditorDto(archivedRoot).status, 'ARCHIVED');
    assert.equal(liveDtoToForm(archivedRoot).status, 'ARCHIVED');
  },
);

test('Restored writable stream A with remotely deleted unchanged SET_VALUE surfaces explicit conflict, blocks 422 PATCH, and supports restore or accept deletion while keeping B',
  /** Hồi quy PR18 inverse pairing: local sửa default của kênh ghi được A và safeValue của B trong khi remote xóa A cùng SET_VALUE của A; hòa giải không cho gửi PATCH thiếu capability A, giữ B hợp lệ và cho phép khôi phục capability A hoặc chấp nhận xóa A. */
  async () => {
    const baseRoot = parseTemplateDto({
      id: TEMPLATE_ID,
      workspaceId: WORKSPACE_ID,
      status: 'DRAFT',
      schemaVersion: 1,
      revision: 1,
      latestPublishedVersionId: null,
      name: 'Paired Writable Draft',
      model: 'SYNTHETIC-ROOM',
      streams: [
        { key: 'a', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: true },
        { key: 'b', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
      ],
      commands: [
        { type: 'SET_VALUE', stream: 'a', safeValue: false },
        { type: 'SET_VALUE', stream: 'b', safeValue: true },
      ],
      createdAt: '2026-11-27T05:00:00Z',
      updatedAt: '2026-11-27T05:00:00Z',
    });

    // Đầu vào local hợp lệ: đổi default A (true -> false), đổi safeValue B (true -> false), giữ nguyên SET_VALUE của A.
    const localForm = liveDtoToForm(baseRoot);
    const localStreamA = localForm.streams.find((s) => s.key === 'a');
    assert.ok(localStreamA);
    const localDefaults = {
      ...extractStreamDefaults(baseRoot),
      [localStreamA.localId]: { present: true, text: 'false' },
    };
    localForm.commands = localForm.commands.map((cmd) => (
      cmd.stream === 'b' ? { ...cmd, safeValueText: 'false' } : cmd
    ));
    assert.deepEqual(validateLiveDraftBeforeSubmit(localForm), []);

    // Đầu vào remote hợp lệ tại R=2: xóa kênh A cùng capability của A, giữ nguyên B.
    const serverDeletedAR2 = parseTemplateDto({
      ...baseRoot,
      revision: 2,
      updatedAt: '2026-11-27T05:01:00Z',
      streams: [baseRoot.streams[1]],
      commands: [baseRoot.commands[1]],
    });

    const rebased = rebaseLocalDraftOntoServerRoot(baseRoot, serverDeletedAR2, localForm, localDefaults);
    assert.deepEqual(rebased.form.streams.map((s) => s.key), ['b', 'a']);
    const restoredStreamA = rebased.form.streams.find((s) => s.key === 'a');
    assert.ok(restoredStreamA);
    assert.deepEqual(rebased.streamDefaults[restoredStreamA.localId], { present: true, text: 'false' });
    assert.deepEqual(
      rebased.form.commands.map((c) => [c.stream, c.safeValueText]),
      [['b', 'false']],
    );

    assert.equal(rebased.conflicts.length, 1);
    assert.equal(rebased.conflicts[0].kind, 'writable_stream_missing_command');
    assert.equal(rebased.conflicts[0].streamKey, 'a');
    assert.equal(rebased.conflicts[0].conflictingSafeValueText, 'false');

    // Chặn gửi PATCH thiếu safeValue khi chưa chọn khôi phục capability A hay chấp nhận xóa A.
    const errorsDefault = validateLiveDraftBeforeSubmit(rebased.form);
    assert.equal(errorsDefault.length, 1);
    assert.equal(errorsDefault[0].code, 'REBASE_CONFLICT_UNRESOLVED');
    assert.throws(
      () => buildLiveDraftPatchPayload(serverDeletedAR2, rebased.form, rebased.streamDefaults),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );
    assert.throws(
      () => buildLiveDraftPatchPayload(serverDeletedAR2, { ...rebased.form }, rebased.streamDefaults),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );

    let networkCalls = 0;
    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async () => {
      networkCalls += 1;
      return jsonResponse(serverDeletedAR2, 200);
    };
    await assert.rejects(
      () => patchTemplateDraftApi(CTX, TEMPLATE_ID, 2, {
        streams: [
          { key: 'b', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
          { key: 'a', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
        ],
        commands: [{ type: 'SET_VALUE', stream: 'b', safeValue: false }],
      }),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );
    assert.equal(networkCalls, 0);

    // Lựa chọn 1: khôi phục capability SET_VALUE cho A -> PATCH hợp lệ giữ cả A (default false + safeValue false) lẫn B (safeValue false).
    const restoredForm = {
      ...rebased.form,
      commands: [
        ...rebased.form.commands,
        { localId: 'live-cmd-restored-a', type: 'SET_VALUE', stream: 'a', safeValueText: 'false' },
      ],
    };
    assert.deepEqual(validateLiveDraftBeforeSubmit(restoredForm, []), []);
    const restoredPatch = buildLiveDraftPatchPayload(serverDeletedAR2, restoredForm, rebased.streamDefaults);
    assert.equal(restoredPatch.streams?.find((s) => s.key === 'a')?.default, false);
    assert.deepEqual(restoredPatch.commands, [
      { type: 'SET_VALUE', stream: 'b', safeValue: false },
      { type: 'SET_VALUE', stream: 'a', safeValue: false },
    ]);

    // Lựa chọn 2: chấp nhận xóa kênh A -> bỏ A + default của A, chỉ gửi sửa B (safeValue false) và không gửi lại A.
    const acceptedDefaults = { ...rebased.streamDefaults };
    delete acceptedDefaults[restoredStreamA.localId];
    const acceptedForm = {
      ...rebased.form,
      streams: rebased.form.streams.filter((s) => s.key !== 'a'),
    };
    assert.deepEqual(validateLiveDraftBeforeSubmit(acceptedForm, []), []);
    const acceptedPatch = buildLiveDraftPatchPayload(serverDeletedAR2, acceptedForm, acceptedDefaults);
    assert.equal('streams' in acceptedPatch, false);
    assert.deepEqual(acceptedPatch.commands, [{ type: 'SET_VALUE', stream: 'b', safeValue: false }]);
  },
);

test('PR18-FE-REBASE-001: remote READ A conversion + removed command keeps server READ A/default/metadata on server resolution while preserving unrelated local B',
  /** Hồi quy PR18-FE-REBASE-001: khi local sửa default A (READ_WRITE) + safeValue B còn remote chuyển A sang READ (kèm default/metadata mới) và xóa SET_VALUE của A, hòa giải tách biệt khỏi xóa kênh, chặn PATCH trước khi chọn và áp dụng chuẩn READ A của máy chủ hoặc khôi phục capability A mà vẫn giữ B. */
  async () => {
    const baseRoot = parseTemplateDto({
      id: TEMPLATE_ID,
      workspaceId: WORKSPACE_ID,
      status: 'DRAFT',
      schemaVersion: 1,
      revision: 1,
      latestPublishedVersionId: null,
      name: 'Writable To Read Draft',
      model: 'SYNTHETIC-ROOM',
      streams: [
        { key: 'a', type: 'NUMBER', channelKind: 'STATE', direction: 'READ_WRITE', unit: 'C', min: 0, max: 50, default: 10 },
        { key: 'b', type: 'BOOLEAN', channelKind: 'STATE', direction: 'READ_WRITE', default: false },
      ],
      commands: [
        { type: 'SET_VALUE', stream: 'a', safeValue: 20 },
        { type: 'SET_VALUE', stream: 'b', safeValue: true },
      ],
      createdAt: '2026-11-27T05:00:00Z',
      updatedAt: '2026-11-27T05:00:00Z',
    });

    // Đầu vào local hợp lệ: đổi default của A (10 -> 25), đổi safeValue của B (true -> false), giữ nguyên SET_VALUE của A (20).
    const localForm = liveDtoToForm(baseRoot);
    const localStreamA = localForm.streams.find((s) => s.key === 'a');
    assert.ok(localStreamA);
    const localDefaults = {
      ...extractStreamDefaults(baseRoot),
      [localStreamA.localId]: { present: true, text: '25' },
    };
    localForm.commands = localForm.commands.map((cmd) => (
      cmd.stream === 'b' ? { ...cmd, safeValueText: 'false' } : cmd
    ));
    assert.deepEqual(validateLiveDraftBeforeSubmit(localForm), []);

    // Đầu vào remote hợp lệ tại R=2: giữ kênh A nhưng chuyển sang READ với metadata/default mới, bỏ SET_VALUE của A, giữ nguyên B.
    const serverReadAR2 = parseTemplateDto({
      ...baseRoot,
      revision: 2,
      updatedAt: '2026-11-27T05:01:00Z',
      streams: [
        { key: 'a', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ', unit: 'F', min: 32, max: 122, default: 77 },
        baseRoot.streams[1],
      ],
      commands: [baseRoot.commands[1]],
    });

    const rebased = rebaseLocalDraftOntoServerRoot(baseRoot, serverReadAR2, localForm, localDefaults);
    assert.deepEqual(rebased.form.streams.map((s) => s.key), ['a', 'b']);
    const mergedStreamA = rebased.form.streams.find((s) => s.key === 'a');
    assert.ok(mergedStreamA);
    assert.equal(mergedStreamA.direction, 'READ_WRITE');
    assert.deepEqual(
      rebased.form.commands.map((c) => [c.stream, c.safeValueText]),
      [['b', 'false']],
    );

    assert.equal(rebased.conflicts.length, 1);
    const conflict = rebased.conflicts[0];
    assert.equal(conflict.kind, 'writable_stream_converted_readonly');
    assert.equal(conflict.streamKey, 'a');
    assert.equal(conflict.conflictingSafeValueText, '20');
    assert.equal(conflict.message.includes('chuyển sang chỉ đọc'), true);
    assert.equal(conflict.message.includes('xóa cùng kênh'), false);
    assert.equal(conflict.serverStreamDraft?.direction, 'READ');
    assert.equal(conflict.serverStreamDraft?.channelKind, 'TELEMETRY');
    assert.equal(conflict.serverStreamDraft?.unit, 'F');
    assert.equal(conflict.serverStreamDraft?.minText, '32');
    assert.equal(conflict.serverStreamDraft?.maxText, '122');
    assert.deepEqual(conflict.serverDefaultState, { present: true, text: '77' });

    // Chặn tuyệt đối gửi PATCH trước khi người dùng chọn hướng giải quyết tường minh.
    const errorsDefault = validateLiveDraftBeforeSubmit(rebased.form);
    assert.equal(errorsDefault.length, 1);
    assert.equal(errorsDefault[0].code, 'REBASE_CONFLICT_UNRESOLVED');
    assert.throws(
      () => buildLiveDraftPatchPayload(serverReadAR2, rebased.form, rebased.streamDefaults),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );
    assert.throws(
      () => buildLiveDraftPatchPayload(serverReadAR2, { ...rebased.form }, rebased.streamDefaults),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );

    // Lựa chọn phía máy chủ: giữ nguyên READ A (kèm default/metadata của server), bỏ command A và giữ chỉnh sửa B.
    const serverResolvedForm = {
      ...rebased.form,
      streams: rebased.form.streams.map((s) => (
        s.localId === mergedStreamA.localId && conflict.serverStreamDraft
          ? { ...conflict.serverStreamDraft, localId: s.localId }
          : s
      )),
    };
    const serverResolvedDefaults = {
      ...rebased.streamDefaults,
      [mergedStreamA.localId]: conflict.serverDefaultState,
    };
    assert.deepEqual(validateLiveDraftBeforeSubmit(serverResolvedForm, []), []);
    const readAPatch = buildLiveDraftPatchPayload(serverReadAR2, serverResolvedForm, serverResolvedDefaults);
    assert.equal('streams' in readAPatch, false);
    assert.deepEqual(readAPatch.commands, [{ type: 'SET_VALUE', stream: 'b', safeValue: false }]);

    // Lựa chọn phía cục bộ: khôi phục capability SET_VALUE cho A và vẫn giữ B hợp lệ.
    const restoredForm = {
      ...rebased.form,
      commands: [
        ...rebased.form.commands,
        { localId: 'live-cmd-restored-a', type: 'SET_VALUE', stream: 'a', safeValueText: '20' },
      ],
    };
    assert.deepEqual(validateLiveDraftBeforeSubmit(restoredForm, []), []);
    const restoredPatch = buildLiveDraftPatchPayload(serverReadAR2, restoredForm, rebased.streamDefaults);
    const patchedA = restoredPatch.streams?.find((s) => s.key === 'a');
    assert.equal(patchedA?.direction, 'READ_WRITE');
    assert.equal(patchedA?.default, 25);
    assert.deepEqual(restoredPatch.commands, [
      { type: 'SET_VALUE', stream: 'b', safeValue: false },
      { type: 'SET_VALUE', stream: 'a', safeValue: 20 },
    ]);
  },
);
