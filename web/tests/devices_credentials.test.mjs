import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import {
  assessSerialRecoveryOutcome,
  buildDeviceCreatePayload,
  canClaimUsbCredential,
  generateIdempotencyKey,
  parseActiveMembersPageDto,
  parseClaimCredentialResponse,
  parseCreateCredentialResponse,
  parseDeviceRegisteredDto,
  parseProvisioningPollResponse,
  validateCanonicalSerial,
} from '../src/features/devices/deviceContract.ts';
import {
  claimUsbCredentialApi,
  issueDeviceCredentialApi,
  listActiveOwnersForRegistrationApi,
  listPublishedVersionsForRegistrationApi,
  pollProvisioningOperationApi,
  recoverDeviceBySerialApi,
  registerDeviceApi,
} from '../src/features/devices/deviceApi.ts';
import { getCommandSafeValueDescriptor } from '../src/features/templates/templateContract.ts';
import { WorkspaceApiError } from '../src/features/workspace/workspaceApi.ts';

const WORKSPACE_ID = '00000000-0000-4000-8000-000000000001';
const VERSION_UUID = '00000000-0000-4000-8000-000000000003';
const OWNER_UUID = '00000000-0000-4000-8000-000000000005';
const DEVICE_UUID = '00000000-0000-4000-8000-000000000006';
const OP_UUID = '00000000-0000-4000-8000-000000000007';
const CRED_UUID = '00000000-0000-4000-8000-000000000013';

const CTX = {
  workspaceId: WORKSPACE_ID,
  session: {
    contextId: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
    csrfToken: '<synthetic-csrf-token>',
  },
};

const SYNTHETIC_DEVICE = {
  id: DEVICE_UUID,
  workspaceId: WORKSPACE_ID,
  ownerId: OWNER_UUID,
  templateVersionId: VERSION_UUID,
  serial: 'synthetic-room-001',
  name: 'Room device',
  model: 'SYNTHETIC-ROOM',
  room: null,
  tags: [],
  lifecycle: 'REGISTERED',
  connectivity: 'UNKNOWN',
  lastSeen: null,
  firmwareVersion: null,
  firmwareDigest: null,
  hardwareRevision: null,
  credentialStatus: 'PROVISIONING',
  maintenance: 'NONE',
  capabilities: [{ type: 'SET_VALUE', stream: 'fan', safeValue: false }],
  revision: 1,
  createdAt: '2026-11-27T05:00:00Z',
  updatedAt: '2026-11-27T05:00:00Z',
};

/** Tạo Response JSON tổng hợp trong RAM; không mở kết nối mạng thật. */
function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
  });
}

test('serial validation enforces exact ASCII pattern without trimming and buildDeviceCreatePayload pins UUID',
  /** Kiểm tra OQ-DEVICE-001 serial không tự trim và pin phải là templateVersionId UUID. */
  () => {
    assert.equal(validateCanonicalSerial('synthetic-room-001'), true);
    assert.equal(validateCanonicalSerial(' synthetic-room-001'), false);
    assert.equal(validateCanonicalSerial('synthetic-room-001 '), false);
    assert.equal(validateCanonicalSerial('thiết-bị-01'), false);

    assert.throws(
      () => buildDeviceCreatePayload({
        serial: 'synthetic-room-001',
        name: 'Room device',
        model: 'SYNTHETIC-ROOM',
        templateVersionId: '1', // CT-DEVICE-UUID-NOT-SEQUENCE
        ownerId: OWNER_UUID,
      }),
      (err) => err instanceof WorkspaceApiError && err.status === 422,
    );
  },
);

test('registerDeviceApi parses CT-DEVICE-REGISTERED and serial recovery detects intent match or conflict',
  /** Kiểm tra 007 D4: 201 REGISTERED/UNKNOWN/PROVISIONING + SELECT_SETUP_METHOD và đối soát exact serial recovery. */
  async () => {
    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async (url, init) => {
      if (init.method === 'POST' && url === '/api/v1/devices') {
        return jsonResponse({
          ...SYNTHETIC_DEVICE,
          nextStep: { type: 'SELECT_SETUP_METHOD', methods: ['USB', 'QR_BLE'] },
        }, 201);
      }
      if (init.method === 'GET' && url === '/api/v1/devices?serial=synthetic-room-001') {
        return jsonResponse({ items: [SYNTHETIC_DEVICE], nextCursor: null }, 200);
      }
      throw new Error(`Unexpected ${init.method} ${url}`);
    };

    const registered = await registerDeviceApi(CTX, {
      serial: 'synthetic-room-001',
      name: 'Room device',
      model: 'SYNTHETIC-ROOM',
      templateVersionId: VERSION_UUID,
      ownerId: OWNER_UUID,
    });
    assert.equal(registered.lifecycle, 'REGISTERED');
    assert.equal(registered.connectivity, 'UNKNOWN');
    assert.equal(registered.credentialStatus, 'PROVISIONING');
    assert.deepEqual(registered.nextStep.methods, ['USB', 'QR_BLE']);

    const page = await recoverDeviceBySerialApi(CTX, 'synthetic-room-001');
    assert.equal(page.items.length, 1);
    assert.equal(
      assessSerialRecoveryOutcome(
        { ownerId: OWNER_UUID, model: 'SYNTHETIC-ROOM', templateVersionId: VERSION_UUID },
        page.items[0],
      ),
      'MATCHES_INTENT',
    );
    assert.equal(
      assessSerialRecoveryOutcome(
        { ownerId: '00000000-0000-4000-8000-000000000099', model: 'SYNTHETIC-ROOM', templateVersionId: VERSION_UUID },
        page.items[0],
      ),
      'CONFLICTS_WITH_INTENT',
    );
  },
);

test('parseDeviceRegisteredDto rejects lastSeenAt spelling or non-REGISTERED initial state',
  /** Kiểm tra contract strict từ chối spelling sai lastSeenAt hoặc lifecycle ACTIVE giả ngay khi đăng ký. */
  () => {
    const badLastSeenAt = {
      ...SYNTHETIC_DEVICE,
      lastSeenAt: null,
      nextStep: { type: 'SELECT_SETUP_METHOD', methods: ['USB', 'QR_BLE'] },
    };
    delete badLastSeenAt.lastSeen;
    assert.throws(
      () => parseDeviceRegisteredDto(badLastSeenAt),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    assert.throws(
      () => parseDeviceRegisteredDto({
        ...SYNTHETIC_DEVICE,
        lifecycle: 'ACTIVE',
        nextStep: { type: 'SELECT_SETUP_METHOD', methods: ['USB', 'QR_BLE'] },
      }),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );
  },
);

test('provisioning poll parses explicit kind variants and rejects unknown kind or secret leakage',
  /** Kiểm tra 008 CRED-4: poll phân biệt 3 kind tường minh và fail closed với 4 rejectedResponses trong G1. */
  async () => {
    const usbAvailable = parseProvisioningPollResponse({
      kind: 'STATUS',
      operation: {
        kind: 'CREDENTIAL',
        operationId: OP_UUID,
        deviceId: DEVICE_UUID,
        deliveryMode: 'USB_ONE_TIME',
        status: 'READY',
        deliveryStatus: 'AVAILABLE',
        secretAvailable: true,
        escrowExpiresAt: '2026-11-27T05:10:00Z',
        claimedAt: null,
        errorCode: null,
        retryCount: 0,
      },
    });
    assert.equal(canClaimUsbCredential(usbAvailable.operation), true);

    const bleAvailable = parseProvisioningPollResponse({
      kind: 'STATUS',
      operation: {
        kind: 'CREDENTIAL',
        operationId: OP_UUID,
        deviceId: DEVICE_UUID,
        deliveryMode: 'ENROLLMENT_BLE',
        status: 'READY',
        deliveryStatus: 'AVAILABLE',
        secretAvailable: true,
        escrowExpiresAt: '2026-11-27T05:10:00Z',
        claimedAt: null,
        errorCode: null,
        retryCount: 0,
      },
    });
    assert.equal(canClaimUsbCredential(bleAvailable.operation), false);

    const lifecycle = parseProvisioningPollResponse({
      kind: 'STATUS',
      operation: {
        kind: 'DEVICE_LIFECYCLE',
        operationId: OP_UUID,
        deviceId: DEVICE_UUID,
        type: 'RESUME',
        status: 'PENDING',
        lifecycle: 'SUSPENDED',
        connectivity: 'UNKNOWN',
        credentialStatus: 'PROVISIONING',
        brokerStatus: 'PENDING',
        revision: 2,
      },
    });
    assert.equal(lifecycle.operation.kind, 'DEVICE_LIFECYCLE');
    assert.equal(canClaimUsbCredential(lifecycle.operation), false);

    const cleanup = parseProvisioningPollResponse({
      kind: 'STATUS',
      operation: {
        id: OP_UUID,
        kind: 'ENROLLMENT_CLEANUP',
        enrollmentId: '00000000-0000-4000-8000-000000000009',
        state: 'FAILED',
        reason: 'EXPIRED',
        applicationBlocked: true,
        escrowPurged: true,
        brokerRevocation: 'PENDING',
        boardCleanup: 'UNKNOWN',
        attempts: 1,
        nextAttemptAt: '2026-11-27T05:10:00Z',
        lastError: 'BROKER_UNAVAILABLE',
      },
    });
    assert.equal(cleanup.operation.kind, 'ENROLLMENT_CLEANUP');
    assert.equal(canClaimUsbCredential(cleanup.operation), false);

    const rejectedFixtures = [
      // UNKNOWN-OPERATION-KIND
      {
        kind: 'STATUS',
        operation: {
          kind: 'FUTURE_OPERATION',
          operationId: OP_UUID,
          deviceId: DEVICE_UUID,
          deliveryMode: 'USB_ONE_TIME',
          status: 'PENDING',
          deliveryStatus: 'PENDING',
          secretAvailable: false,
          escrowExpiresAt: '2026-11-27T05:10:00Z',
          claimedAt: null,
          errorCode: null,
          retryCount: 0,
        },
      },
      // UNEXPECTED-POLL-BUNDLE
      {
        kind: 'BUNDLE',
        operation: {
          kind: 'CREDENTIAL',
          operationId: OP_UUID,
          deviceId: DEVICE_UUID,
          deliveryMode: 'USB_ONE_TIME',
          status: 'READY',
          deliveryStatus: 'CLAIMED',
          secretAvailable: false,
          escrowExpiresAt: '2026-11-27T05:10:00Z',
          claimedAt: '2026-11-27T05:00:00Z',
          errorCode: null,
          retryCount: 0,
        },
        credential: {
          deviceId: DEVICE_UUID,
          credentialId: CRED_UUID,
          brokerHost: 'broker.example.test',
          brokerPort: 8883,
          clientId: 'synthetic-room-client',
          username: 'synthetic-username',
          password: '<synthetic-placeholder>',
          templateVersion: VERSION_UUID,
          expiresAt: '2026-11-27T05:10:00Z',
        },
      },
      // POLL-OUTER-SECRET
      {
        kind: 'STATUS',
        operation: {
          kind: 'CREDENTIAL',
          operationId: OP_UUID,
          deviceId: DEVICE_UUID,
          deliveryMode: 'USB_ONE_TIME',
          status: 'READY',
          deliveryStatus: 'CLAIMED',
          secretAvailable: false,
          escrowExpiresAt: '2026-11-27T05:10:00Z',
          claimedAt: '2026-11-27T05:00:00Z',
          errorCode: null,
          retryCount: 0,
        },
        credential: { password: '<synthetic-placeholder>' },
      },
      // POLL-NESTED-SECRET
      {
        kind: 'STATUS',
        operation: {
          kind: 'CREDENTIAL',
          operationId: OP_UUID,
          deviceId: DEVICE_UUID,
          deliveryMode: 'USB_ONE_TIME',
          status: 'READY',
          deliveryStatus: 'CLAIMED',
          secretAvailable: false,
          escrowExpiresAt: '2026-11-27T05:10:00Z',
          claimedAt: '2026-11-27T05:00:00Z',
          errorCode: null,
          retryCount: 0,
          password: '<synthetic-placeholder>',
        },
      },
    ];

    for (const payload of rejectedFixtures) {
      assert.throws(
        () => parseProvisioningPollResponse(payload),
        (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
      );
    }
  },
);

test('issueDeviceCredentialApi and claimUsbCredentialApi send empty body, Idempotency-Key and enforce one-time bundle schema',
  /** Kiểm tra create/claim gửi body rỗng + Idempotency-Key, nhận bundle có templateVersion UUID, và map 409/410 đúng mã. */
  async () => {
    const requests = [];
    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async (url, init) => {
      requests.push({ url, init });
      if (url.endsWith('/credentials')) {
        return jsonResponse({
          kind: 'PENDING',
          operation: {
            kind: 'CREDENTIAL',
            operationId: OP_UUID,
            deviceId: DEVICE_UUID,
            deliveryMode: 'USB_ONE_TIME',
            status: 'PENDING',
            deliveryStatus: 'PENDING',
            secretAvailable: false,
            escrowExpiresAt: '2026-11-27T05:10:00Z',
            claimedAt: null,
            errorCode: null,
            retryCount: 0,
          },
        }, 202);
      }
      if (url.endsWith('/claim-credential')) {
        if (init.headers['Idempotency-Key'] === 'expired-key-000001') {
          return jsonResponse({
            error: {
              code: 'CREDENTIAL_ESCROW_EXPIRED',
              message: 'Expired',
              correlationId: '00000000-0000-4000-8000-000000000021',
              details: {},
            },
          }, 410);
        }
        return jsonResponse({
          kind: 'BUNDLE',
          operation: {
            kind: 'CREDENTIAL',
            operationId: OP_UUID,
            deviceId: DEVICE_UUID,
            deliveryMode: 'USB_ONE_TIME',
            status: 'READY',
            deliveryStatus: 'CLAIMED',
            secretAvailable: false,
            escrowExpiresAt: '2026-11-27T05:10:00Z',
            claimedAt: '2026-11-27T05:00:00Z',
            errorCode: null,
            retryCount: 0,
          },
          credential: {
            deviceId: DEVICE_UUID,
            credentialId: CRED_UUID,
            brokerHost: 'broker.example.test',
            brokerPort: 8883,
            clientId: 'synthetic-room-client',
            username: 'synthetic-username',
            password: '<synthetic-placeholder>',
            templateVersion: VERSION_UUID,
            expiresAt: '2026-11-27T05:10:00Z',
          },
        }, 200);
      }
      if (url.includes('/provisioning-operations/')) {
        return jsonResponse({
          kind: 'STATUS',
          operation: {
            kind: 'CREDENTIAL',
            operationId: OP_UUID,
            deviceId: DEVICE_UUID,
            deliveryMode: 'USB_ONE_TIME',
            status: 'READY',
            deliveryStatus: 'AVAILABLE',
            secretAvailable: true,
            escrowExpiresAt: '2026-11-27T05:10:00Z',
            claimedAt: null,
            errorCode: null,
            retryCount: 0,
          },
        }, 200);
      }
      throw new Error(`Unexpected URL: ${url}`);
    };

    const key = generateIdempotencyKey();
    assert.ok(key.length >= 16 && key.length <= 128);

    const pending = await issueDeviceCredentialApi(CTX, DEVICE_UUID, key);
    assert.equal(pending.kind, 'PENDING');
    assert.equal(requests[0].init.body, undefined);
    assert.equal(requests[0].init.headers['Idempotency-Key'], key);

    const polled = await pollProvisioningOperationApi(CTX, OP_UUID);
    assert.equal(canClaimUsbCredential(polled.operation), true);

    const claimed = await claimUsbCredentialApi(CTX, OP_UUID, generateIdempotencyKey());
    assert.equal(claimed.kind, 'BUNDLE');
    if (claimed.kind === 'BUNDLE') {
      assert.equal(claimed.credential.templateVersion, VERSION_UUID);
    }

    await assert.rejects(
      () => claimUsbCredentialApi(CTX, OP_UUID, 'expired-key-000001'),
      (err) => err instanceof WorkspaceApiError && err.status === 410 && err.code === 'CREDENTIAL_ESCROW_EXPIRED',
    );
  },
);

test('create and claim parsers handle 201 bundle, 200 metadata replay and active member parsing',
  /** Kiểm tra các biến thể parser cho 201 direct bundle, 200 STATUS replay và danh sách thành viên ACTIVE. */
  () => {
    const direct = parseCreateCredentialResponse(201, {
      kind: 'BUNDLE',
      operation: {
        kind: 'CREDENTIAL',
        operationId: OP_UUID,
        deviceId: DEVICE_UUID,
        deliveryMode: 'USB_ONE_TIME',
        status: 'READY',
        deliveryStatus: 'CLAIMED',
        secretAvailable: false,
        escrowExpiresAt: '2026-11-27T05:10:00Z',
        claimedAt: '2026-11-27T05:00:00Z',
        errorCode: null,
        retryCount: 0,
      },
      credential: {
        deviceId: DEVICE_UUID,
        credentialId: CRED_UUID,
        brokerHost: 'broker.example.test',
        brokerPort: 8883,
        clientId: 'synthetic-room-client',
        username: 'synthetic-username',
        password: '<synthetic-placeholder>',
        templateVersion: VERSION_UUID,
        expiresAt: '2026-11-27T05:10:00Z',
      },
    });
    assert.equal(direct.kind, 'BUNDLE');

    const replay = parseClaimCredentialResponse({
      kind: 'STATUS',
      operation: {
        kind: 'CREDENTIAL',
        operationId: OP_UUID,
        deviceId: DEVICE_UUID,
        deliveryMode: 'USB_ONE_TIME',
        status: 'READY',
        deliveryStatus: 'CLAIMED',
        secretAvailable: false,
        escrowExpiresAt: '2026-11-27T05:10:00Z',
        claimedAt: '2026-11-27T05:00:00Z',
        errorCode: null,
        retryCount: 0,
      },
    });
    assert.equal(replay.kind, 'STATUS');

    const members = parseActiveMembersPageDto({
      items: [{
        workspaceId: WORKSPACE_ID,
        userId: OWNER_UUID,
        email: 'admin@example.test',
        alias: null,
        role: 'ADMIN',
        status: 'ACTIVE',
        authzVersion: 1,
        revision: 1,
      }],
      nextCursor: null,
    });
    assert.equal(members.items.length, 1);
    assert.equal(members.items[0].userId, OWNER_UUID);
  },
);

test('USB credential and device modules never persist secrets in storage or log to console',
  /** Kiểm tra tĩnh bảo đảm code FE mới không dùng localStorage/sessionStorage/console cho bí mật USB hoặc state. */
  () => {
    const files = [
      '../src/features/workspace/workspaceApi.ts',
      '../src/features/templates/templateContract.ts',
      '../src/features/templates/templateApi.ts',
      '../src/features/templates/TemplatePublishPanel.tsx',
      '../src/features/templates/TemplatesWorkbench.tsx',
      '../src/features/devices/deviceContract.ts',
      '../src/features/devices/deviceApi.ts',
      '../src/features/devices/DeviceRegistrationPanel.tsx',
      '../src/features/devices/UsbCredentialPanel.tsx',
      '../src/features/devices/DevicesPage.tsx',
    ];
    for (const relPath of files) {
      const source = readFileSync(new URL(relPath, import.meta.url), 'utf8');
      assert.equal(
        /(window\.)?(localStorage|sessionStorage)\s*[.\[]|console\.(log|info|debug|warn|error)\s*\(/.test(source),
        false,
        relPath,
      );
    }
  },
);

test('registration dependency loaders follow cursor pagination across later pages and exclude ARCHIVED roots while keeping DRAFT-root pins',
  /** Hồi quy INT-0508-REG-PAGINATION + INT-0508-REG-ARCHIVED-PIN: phân trang hết mọi trang cursor, bỏ qua root ARCHIVED và giữ pin lịch sử của root DRAFT/PUBLISHED. */
  async () => {
    const TPL_PAGE_1 = '00000000-0000-4000-8000-000000000011';
    const TPL_ARCHIVED = '00000000-0000-4000-8000-000000000012';
    const TPL_DRAFT_PIN = '00000000-0000-4000-8000-000000000013';
    const TPL_UNPUBLISHED_DRAFT = '00000000-0000-4000-8000-000000000014';
    const VER_P1 = '00000000-0000-4000-8000-000000000021';
    const VER_P2 = '00000000-0000-4000-8000-000000000022';
    const VER_ARCHIVED = '00000000-0000-4000-8000-000000000023';
    const VER_DRAFT_HIST = '00000000-0000-4000-8000-000000000024';
    const OWNER_P2 = '00000000-0000-4000-8000-000000000032';

    const makeTpl = (id, name, status, versionId) => ({
      id,
      workspaceId: WORKSPACE_ID,
      status,
      schemaVersion: 1,
      revision: 2,
      latestPublishedVersionId: versionId,
      name,
      model: 'SYNTHETIC-ROOM',
      streams: [{ key: 't', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ' }],
      commands: [],
      createdAt: '2026-11-27T04:00:00Z',
      updatedAt: '2026-11-27T04:00:00Z',
    });

    const makeVer = (id, tplId, version) => ({
      id,
      workspaceId: WORKSPACE_ID,
      templateId: tplId,
      version,
      schemaVersion: 1,
      status: 'PUBLISHED',
      name: `Tpl v${version}`,
      model: 'SYNTHETIC-ROOM',
      streams: [{ key: 't', type: 'NUMBER', channelKind: 'TELEMETRY', direction: 'READ' }],
      commands: [],
      sourceRevision: 1,
      publishedAt: '2026-11-27T04:00:00Z',
    });

    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async (url) => {
      if (url === '/api/v1/templates?limit=100') {
        return jsonResponse({
          items: [
            makeTpl(TPL_PAGE_1, 'One', 'PUBLISHED', VER_P1),
            makeTpl(TPL_ARCHIVED, 'Archived Family', 'ARCHIVED', VER_ARCHIVED),
          ],
          nextCursor: 'tpl-c2',
        }, 200);
      }
      if (url === '/api/v1/templates?cursor=tpl-c2&limit=100') {
        return jsonResponse({
          items: [
            makeTpl(TPL_DRAFT_PIN, 'Draft With Pin', 'DRAFT', VER_DRAFT_HIST),
            makeTpl(TPL_UNPUBLISHED_DRAFT, 'Draft Only', 'DRAFT', null),
          ],
          nextCursor: null,
        }, 200);
      }
      if (url === `/api/v1/templates/${TPL_PAGE_1}/versions?limit=100`) {
        return jsonResponse({ items: [makeVer(VER_P1, TPL_PAGE_1, 1)], nextCursor: 'ver-c2' }, 200);
      }
      if (url === `/api/v1/templates/${TPL_PAGE_1}/versions?cursor=ver-c2&limit=100`) {
        return jsonResponse({ items: [makeVer(VER_P2, TPL_PAGE_1, 2)], nextCursor: null }, 200);
      }
      if (url === `/api/v1/templates/${TPL_DRAFT_PIN}/versions?limit=100`) {
        return jsonResponse({ items: [makeVer(VER_DRAFT_HIST, TPL_DRAFT_PIN, 1)], nextCursor: null }, 200);
      }
      if (url.includes(TPL_ARCHIVED) || url.includes(TPL_UNPUBLISHED_DRAFT)) {
        throw new Error(`Must not fetch versions for ARCHIVED or unpublished template: ${url}`);
      }
      if (url === `/api/v1/workspaces/${WORKSPACE_ID}/members?status=ACTIVE&limit=100`) {
        return jsonResponse({
          items: [{
            workspaceId: WORKSPACE_ID,
            userId: OWNER_UUID,
            email: 'owner1@example.test',
            alias: 'Owner 1',
            role: 'ADMIN',
            status: 'ACTIVE',
            authzVersion: 1,
            revision: 1,
          }],
          nextCursor: 'mem-c2',
        }, 200);
      }
      if (url === `/api/v1/workspaces/${WORKSPACE_ID}/members?status=ACTIVE&limit=100&cursor=mem-c2`) {
        return jsonResponse({
          items: [{
            workspaceId: WORKSPACE_ID,
            userId: OWNER_P2,
            email: 'owner2@example.test',
            alias: 'Owner 2',
            role: 'USER',
            status: 'ACTIVE',
            authzVersion: 1,
            revision: 1,
          }],
          nextCursor: null,
        }, 200);
      }
      throw new Error(`Unexpected URL: ${url}`);
    };

    const versions = await listPublishedVersionsForRegistrationApi(CTX);
    assert.deepEqual(versions.map((v) => v.id), [VER_P1, VER_P2, VER_DRAFT_HIST]);

    const owners = await listActiveOwnersForRegistrationApi(CTX);
    assert.deepEqual(owners.map((o) => o.userId), [OWNER_UUID, OWNER_P2]);
  },
);

test('device registration and serial recovery receipts preserve exact numeric safeValue tokens without float64 rounding or extra POST retries',
  /** Hồi quy PR7 numeric precision trong device receipts: đọc raw JSON text cho 201 POST /devices và 200 GET /devices?serial=. */
  async () => {
    const rawCapabilities = `[
      {"type":"SET_VALUE","stream":"cap_a","safeValue":9007199254740992},
      {"type":"SET_VALUE","stream":"cap_b","safeValue":9007199254740993},
      {"type":"SET_VALUE","stream":"cap_str","safeValue":"9007199254740993"},
      {"type":"SET_VALUE","stream":"cap_dec","safeValue":0.1234567890123456789012345},
      {"type":"SET_VALUE","stream":"cap_exp","safeValue":1e309},
      {"type":"SET_VALUE","stream":"cap_underflow","safeValue":1e-400},
      {"type":"SET_VALUE","stream":"cap_zero","safeValue":0},
      {"type":"SET_VALUE","stream":"cap_bool","safeValue":false}
    ]`;
    const baseDeviceBody = `{
      "id":"${DEVICE_UUID}",
      "workspaceId":"${WORKSPACE_ID}",
      "ownerId":"${OWNER_UUID}",
      "templateVersionId":"${VERSION_UUID}",
      "serial":"synthetic-room-001",
      "name":"Room device",
      "model":"SYNTHETIC-ROOM",
      "room":null,
      "tags":[],
      "lifecycle":"REGISTERED",
      "connectivity":"UNKNOWN",
      "lastSeen":null,
      "firmwareVersion":null,
      "firmwareDigest":null,
      "hardwareRevision":null,
      "credentialStatus":"PROVISIONING",
      "maintenance":"NONE",
      "capabilities":${rawCapabilities},
      "revision":1,
      "createdAt":"2026-11-27T05:00:00Z",
      "updatedAt":"2026-11-27T05:00:00Z"
    }`;
    const registeredRaw = `{
      ${baseDeviceBody.slice(1, -1)},
      "nextStep":{"type":"SELECT_SETUP_METHOD","methods":["USB","QR_BLE"]}
    }`;
    const recoveryRaw = `{"items":[${baseDeviceBody}],"nextCursor":null}`;

    let postCount = 0;
    let getCount = 0;
    globalThis.window = { setTimeout, clearTimeout };
    globalThis.fetch = async (url, init) => {
      if (init.method === 'POST' && url === '/api/v1/devices') {
        postCount += 1;
        return new Response(registeredRaw, {
          status: 201,
          headers: { 'Content-Type': 'application/json' },
        });
      }
      if (init.method === 'GET' && url === '/api/v1/devices?serial=synthetic-room-001') {
        getCount += 1;
        return new Response(recoveryRaw, {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
        });
      }
      throw new Error(`Unexpected ${init.method} ${url}`);
    };

    const registered = await registerDeviceApi(CTX, {
      serial: 'synthetic-room-001',
      name: 'Room device',
      model: 'SYNTHETIC-ROOM',
      templateVersionId: VERSION_UUID,
      ownerId: OWNER_UUID,
    });
    const recoveredPage = await recoverDeviceBySerialApi(CTX, 'synthetic-room-001');

    assert.equal(postCount, 1);
    assert.equal(getCount, 1);

    for (const receipt of [registered, recoveredPage.items[0]]) {
      assert.equal(receipt.templateVersionId, VERSION_UUID);
      assert.equal(receipt.lifecycle, 'REGISTERED');
      assert.equal(receipt.connectivity, 'UNKNOWN');
      assert.equal(Number.isSafeInteger(receipt.revision), true);
      assert.equal(receipt.revision, 1);

      const dA = getCommandSafeValueDescriptor(receipt.capabilities[0]);
      const dB = getCommandSafeValueDescriptor(receipt.capabilities[1]);
      const dStr = getCommandSafeValueDescriptor(receipt.capabilities[2]);
      const dDec = getCommandSafeValueDescriptor(receipt.capabilities[3]);
      const dExp = getCommandSafeValueDescriptor(receipt.capabilities[4]);
      const dUnder = getCommandSafeValueDescriptor(receipt.capabilities[5]);
      const dZero = getCommandSafeValueDescriptor(receipt.capabilities[6]);
      const dBool = getCommandSafeValueDescriptor(receipt.capabilities[7]);

      assert.equal(dA.kind, 'number');
      assert.equal(dA.display, '9007199254740992');
      assert.equal(dA.identity, 'n:9007199254740992');
      assert.equal('value' in dA, false);

      assert.equal(dB.kind, 'number');
      assert.equal(dB.display, '9007199254740993');
      assert.equal(dB.identity, 'n:9007199254740993');
      assert.notEqual(dA.identity, dB.identity);
      assert.equal('value' in dB, false);

      assert.equal(dStr.kind, 'string');
      assert.equal(dStr.value, '9007199254740993');
      assert.equal(dStr.identity, 's:9007199254740993');
      assert.notEqual(dStr.identity, dB.identity);

      assert.equal(dDec.kind, 'number');
      assert.equal(dDec.display, '0.1234567890123456789012345');
      assert.equal(dDec.identity, 'n:1234567890123456789012345e-25');
      assert.equal('value' in dDec, false);

      assert.equal(dExp.kind, 'number');
      assert.equal(dExp.display, '1e309');
      assert.equal(dExp.identity, 'n:1e309');
      assert.equal('value' in dExp, false);

      assert.equal(dUnder.kind, 'number');
      assert.equal(dUnder.display, '1e-400');
      assert.equal(dUnder.identity, 'n:1e-400');
      assert.equal('value' in dUnder, false);

      assert.equal(dZero.kind, 'number');
      assert.equal(dZero.value, 0);
      assert.equal(dZero.display, '0');
      assert.equal(dZero.identity, 'n:0');

      assert.equal(dBool.kind, 'boolean');
      assert.equal(dBool.value, false);
      assert.equal(dBool.display, 'false');
      assert.equal(dBool.identity, 'b:false');
    }

    // Các payload sai cấu trúc, trùng key, field lạ hoặc revision ngoài safe-integer phải trả PROTOCOL_ERROR và không tự POST lại.
    const invalidPayloads = [
      registeredRaw.replace('"revision":1', '"revision":1,"revision":2'),
      registeredRaw.replace('"revision":1', '"revision":9007199254740993'),
      registeredRaw.replace('"safeValue":false', '"safeValue":false,"extra":1'),
      registeredRaw.replace('"safeValue":0', '"safeValue":01'),
    ];
    for (const badBody of invalidPayloads) {
      let calls = 0;
      globalThis.fetch = async () => {
        calls += 1;
        return new Response(badBody, { status: 201, headers: { 'Content-Type': 'application/json' } });
      };
      await assert.rejects(
        () => registerDeviceApi(CTX, {
          serial: 'synthetic-room-001',
          name: 'Room device',
          model: 'SYNTHETIC-ROOM',
          templateVersionId: VERSION_UUID,
          ownerId: OWNER_UUID,
        }),
        (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
      );
      assert.equal(calls, 1);
    }
  },
);

test('registerDeviceApi classifies interrupted 201 response body as NETWORK_ERROR(0) without retrying POST, preserves AbortError, 403/422, and malformed complete 201 PROTOCOL_ERROR',
  /** Hồi quy PR7 interrupted body cho registerDeviceApi: lỗi đọc stream sau header 201 thành NETWORK_ERROR(0), không gọi lại POST/decoder/fallback, giữ nguyên abort và protocol errors. */
  async () => {
    globalThis.window = { setTimeout, clearTimeout };
    const input = {
      serial: 'synthetic-room-001',
      name: 'Room device',
      model: 'SYNTHETIC-ROOM',
      templateVersionId: VERSION_UUID,
      ownerId: OWNER_UUID,
    };

    // 1. Stream reset sau khi đã nhận header 201 -> NETWORK_ERROR(0), chỉ 1 POST, không đọc lại body.
    let postCount = 0;
    let jsonFallbackCalls = 0;
    globalThis.fetch = async () => {
      postCount += 1;
      const stream = new ReadableStream({
        start(controller) {
          controller.enqueue(new TextEncoder().encode(`{"id":"${DEVICE_UUID}"`));
          controller.error(new TypeError('connection reset mid-body'));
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

    await assert.rejects(
      () => registerDeviceApi(CTX, input),
      (err) => err instanceof WorkspaceApiError && err.code === 'NETWORK_ERROR' && err.status === 0,
    );
    assert.equal(postCount, 1);
    assert.equal(jsonFallbackCalls, 0);

    // 2. External owner abort sau 201 headers (kể cả DOM trả TypeError hoặc AbortError) -> AbortError.
    const abortController = new AbortController();
    globalThis.fetch = async () => ({
      ok: true,
      status: 201,
      text: async () => {
        abortController.abort();
        throw new TypeError('stream aborted by caller');
      },
      json: async () => {
        jsonFallbackCalls += 1;
        return {};
      },
    });
    await assert.rejects(
      () => registerDeviceApi(CTX, input, abortController.signal),
      (err) => err instanceof DOMException && err.name === 'AbortError',
    );
    assert.equal(jsonFallbackCalls, 0);

    // 3. Body 201 đầy đủ nhưng sai JSON/contract -> PROTOCOL_ERROR.
    globalThis.fetch = async () => new Response('{"id":', { status: 201, headers: { 'Content-Type': 'application/json' } });
    await assert.rejects(
      () => registerDeviceApi(CTX, input),
      (err) => err instanceof WorkspaceApiError && err.code === 'PROTOCOL_ERROR',
    );

    // 4. Lỗi 403 giữ nguyên status 403.
    globalThis.fetch = async () => jsonResponse({
      error: { code: 'FORBIDDEN', message: 'Forbidden', details: {} },
    }, 403);
    await assert.rejects(
      () => registerDeviceApi(CTX, input),
      (err) => err instanceof WorkspaceApiError && err.status === 403 && err.code === 'FORBIDDEN',
    );
  },
);

test('assessSerialRecoveryOutcome distinguishes MATCHES_INTENT vs CONFLICTS_WITH_INTENT across owner, model, and templateVersionId',
  /** Hồi quy WB-04: xác nhận đối soát exact serial chỉ báo MATCHES_INTENT khi khớp cả templateVersionId, ownerId và model. */
  () => {
    const recovered = {
      id: DEVICE_UUID,
      workspaceId: CTX.workspaceId,
      ownerId: OWNER_UUID,
      templateVersionId: VERSION_UUID,
      serial: 'sensor-lab-01',
      name: 'Cảm biến Lab 01',
      model: 'SYNTHETIC-ROOM',
      room: null,
      tags: [],
      lifecycle: 'REGISTERED',
      connectivity: 'UNKNOWN',
      lastSeen: null,
      firmwareVersion: null,
      firmwareDigest: null,
      hardwareRevision: null,
      credentialStatus: 'ACTIVE',
      maintenance: 'NONE',
      capabilities: [],
      revision: 1,
      createdAt: '2026-11-26T00:00:00Z',
      updatedAt: '2026-11-26T00:00:00Z',
    };
    const baseIntent = {
      serial: 'sensor-lab-01',
      name: 'Cảm biến Lab 01',
      model: 'SYNTHETIC-ROOM',
      templateVersionId: VERSION_UUID,
      ownerId: OWNER_UUID,
    };
    assert.equal(assessSerialRecoveryOutcome(baseIntent, recovered), 'MATCHES_INTENT');
    assert.equal(
      assessSerialRecoveryOutcome({ ...baseIntent, ownerId: '00000000-0000-4000-8000-000000000099' }, recovered),
      'CONFLICTS_WITH_INTENT',
    );
    assert.equal(
      assessSerialRecoveryOutcome({ ...baseIntent, model: 'OTHER-MODEL' }, recovered),
      'CONFLICTS_WITH_INTENT',
    );
    assert.equal(
      assessSerialRecoveryOutcome({ ...baseIntent, templateVersionId: '00000000-0000-4000-8000-000000000088' }, recovered),
      'CONFLICTS_WITH_INTENT',
    );
  },
);
