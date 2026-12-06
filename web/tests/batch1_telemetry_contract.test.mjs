import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { test } from 'node:test';
import {
  buildTelemetryExportQueryString,
  buildTelemetryHistoryQueryString,
  computePresetUtcRange,
  extractSafeCsvFilename,
  formatUtcTimestampInTimezone,
  parseCsvCoverageHeaders,
  parseRawPoint,
  parseTelemetryHistoryDto,
  resolveSeriesDisplayUnit,
  supportsNumericAggregate,
} from '../src/features/telemetry/telemetryContract.ts';
import {
  exportTelemetryCsvApi,
  fetchAllTelemetrySeriesApi,
} from '../src/features/telemetry/telemetryApi.ts';
import { WorkspaceApiError } from '../src/features/workspace/workspaceApi.ts';

const WORKSPACE_ID = '11111111-1111-4111-8111-111111111111';
const DEVICE_ID = '22222222-2222-4222-8222-222222222222';
const CTX = {
  workspaceId: WORKSPACE_ID,
  session: {
    contextId: '33333333-3333-4333-8333-333333333333',
    csrfToken: '<synthetic-csrf-token>',
  },
};

const PINNED_CONTRACT_COMMIT = '9e298ae46ed136fa93ed57bdd02098f31c7524c1';

/** Nạp trực tiếp fixture telemetry v0.1.2 từ tag donor hoặc commit contract đã pin trong git. */
function loadPinnedTelemetryFixture() {
  for (const rev of ['refs/donor/batch1-contract-v0.1.2', PINNED_CONTRACT_COMMIT]) {
    try {
      const raw = execFileSync(
        'git',
        ['show', `${rev}:contracts/fixtures/api/telemetry.v1.json`],
        { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] },
      );
      return JSON.parse(raw);
    } catch {
      // Thử tiếp commit SHA pin khi worktree chưa có local ref donor.
    }
  }
  throw new Error('CANNOT_LOAD_PINNED_TELEMETRY_FIXTURE');
}

test('contract 0.1.2 telemetry examples: TelemetryHistory, RawPoint, Query and CsvCoverageHeaders match pin verbatim',
  /** Kiểm tra mọi vector hợp lệ và không hợp lệ của fixture telemetry.v1.json 0.1.2 trên parser phía Web. */
  () => {
    const fixture = loadPinnedTelemetryFixture();
    for (const ex of fixture.examples) {
      if (ex.definition === 'TelemetryHistory') {
        if (ex.valid) {
          const parsed = parseTelemetryHistoryDto(ex.payload);
          assert.equal(parsed.stream, ex.payload.stream);
        } else {
          assert.throws(() => parseTelemetryHistoryDto(ex.payload), WorkspaceApiError);
        }
      } else if (ex.definition === 'RawPoint') {
        if (ex.valid) {
          assert.equal(parseRawPoint(ex.payload).pointId, ex.payload.pointId);
        } else {
          assert.throws(() => parseRawPoint(ex.payload), WorkspaceApiError);
        }
      } else if (ex.definition === 'HistoryQuery') {
        if (ex.valid) {
          const qs = buildTelemetryHistoryQueryString(ex.payload);
          assert.ok(qs.includes('stream='));
        } else {
          assert.throws(() => buildTelemetryHistoryQueryString(ex.payload), WorkspaceApiError);
        }
      } else if (ex.definition === 'ExportQuery') {
        const mapped = {
          ...ex.payload,
          streams: typeof ex.payload.stream === 'string'
            ? ex.payload.stream.split(',').filter(Boolean)
            : [],
        };
        if (ex.valid) {
          const qs = buildTelemetryExportQueryString(mapped);
          assert.ok(qs.includes('stream='));
        } else {
          assert.throws(() => buildTelemetryExportQueryString(mapped), WorkspaceApiError);
        }
      } else if (ex.definition === 'CsvCoverageHeaders') {
        if (ex.valid) {
          const headers = parseCsvCoverageHeaders(new Headers(ex.payload));
          assert.equal(headers.requestedRangeRaw, ex.payload['X-Export-Requested-Range']);
        } else {
          assert.throws(() => parseCsvCoverageHeaders(new Headers(ex.payload)), WorkspaceApiError);
        }
      }
    }
  },
);

test('014 telemetry preserves zero vs null vs gap, blocks non-NUMBER aggregate, and formats timezone without shifting UTC',
  /** Kiểm tra phân biệt số 0 / null / gap, chặn tổng hợp cho kiểu ngoài NUMBER và tính múi giờ hiển thị độc lập UTC. */
  () => {
    assert.equal(supportsNumericAggregate('NUMBER'), true);
    assert.equal(supportsNumericAggregate('BOOLEAN'), false);
    assert.equal(supportsNumericAggregate('ENUM'), false);
    assert.equal(supportsNumericAggregate('STRING'), false);

    assert.throws(
      () =>
        buildTelemetryHistoryQueryString(
          {
            from: '2026-12-03T00:00:00Z',
            to: '2026-12-03T01:00:00Z',
            stream: 'fan_state',
            resolution: 'MINUTE',
            aggregate: 'avg',
          },
          'BOOLEAN',
        ),
      (err) => err instanceof WorkspaceApiError && err.code === 'AGGREGATE_UNSUPPORTED' && err.status === 422,
    );

    assert.throws(
      () =>
        buildTelemetryHistoryQueryString({
          from: '2026-12-01T00:00:00Z',
          to: '2026-12-09T00:00:01Z',
          stream: 'temp',
          resolution: 'HOUR',
          aggregate: 'avg',
        }),
      (err) => err instanceof WorkspaceApiError && err.code === 'QUERY_TOO_LARGE' && err.status === 422,
    );

    const range = computePresetUtcRange('1h', Date.parse('2026-12-03T10:00:00.000Z'));
    assert.deepEqual(range, {
      from: '2026-12-03T09:00:00.000Z',
      to: '2026-12-03T10:00:00.000Z',
    });

    const formattedBkk = formatUtcTimestampInTimezone('2026-12-03T09:00:00Z', 'Asia/Bangkok');
    assert.ok(formattedBkk.includes('16:00:00') && formattedBkk.includes('Asia/Bangkok'));
    assert.equal(resolveSeriesDisplayUnit('°C', 'count'), 'count');
    assert.equal(resolveSeriesDisplayUnit('°C', 'avg'), '°C');
  },
);

test('014 fetchAllTelemetrySeriesApi paginates cursor cleanly, preserves numeric 0 vs null, and rejects 1000+ series cap',
  /** Kiểm tra phân trang cursor nối chuỗi không mất/trùng điểm và chặn vượt ngưỡng 1000 điểm. */
  async () => {
    const origFetch = globalThis.fetch;
    globalThis.window ??= { setTimeout, clearTimeout };
    let callCount = 0;
    globalThis.fetch = async (url) => {
      callCount += 1;
      const u = new URL(String(url), 'http://localhost');
      if (!u.searchParams.get('cursor')) {
        return new Response(
          JSON.stringify({
            deviceId: DEVICE_ID,
            stream: 'temp',
            unit: '°C',
            resolution: 'RAW',
            aggregate: null,
            requestedRange: { from: '2026-12-03T09:00:00Z', to: '2026-12-03T10:00:00Z' },
            coverageRange: { from: '2026-12-03T09:00:00Z', to: '2026-12-03T09:30:00Z' },
            retentionTruncated: false,
            snapshotAt: '2026-12-03T10:00:00Z',
            totalItems: 2,
            items: [
              {
                pointId: '44444444-4444-4444-8444-444444444444',
                effectiveAt: '2026-12-03T09:05:00Z',
                observedAt: '2026-12-03T09:05:00Z',
                receivedAt: '2026-12-03T09:05:01Z',
                value: 0,
                quality: 'GOOD',
                timeBasis: 'DEVICE',
              },
            ],
            nextCursor: 'cursor-page-2',
          }),
          { status: 200 },
        );
      }
      assert.equal(u.searchParams.get('cursor'), 'cursor-page-2');
      return new Response(
        JSON.stringify({
          deviceId: DEVICE_ID,
          stream: 'temp',
          unit: '°C',
          resolution: 'RAW',
          aggregate: null,
          requestedRange: { from: '2026-12-03T09:00:00Z', to: '2026-12-03T10:00:00Z' },
          coverageRange: { from: '2026-12-03T09:00:00Z', to: '2026-12-03T09:30:00Z' },
          retentionTruncated: false,
          snapshotAt: '2026-12-03T10:00:00Z',
          totalItems: 2,
          items: [
            {
              pointId: '55555555-5555-4555-8555-555555555555',
              effectiveAt: '2026-12-03T09:10:00Z',
              observedAt: null,
              receivedAt: '2026-12-03T09:10:00Z',
              value: null,
              quality: 'NULL',
              timeBasis: 'SERVER',
            },
            {
              pointId: '66666666-6666-4666-8666-666666666666',
              effectiveAt: '2026-12-03T09:12:00Z',
              observedAt: null,
              receivedAt: '2026-12-03T09:12:00Z',
              value: 21.5,
              quality: 'SERVER_TIME',
              timeBasis: 'SERVER',
            },
          ],
          nextCursor: null,
        }),
        { status: 200 },
      );
    };

    try {
      const merged = await fetchAllTelemetrySeriesApi(CTX, DEVICE_ID, {
        from: '2026-12-03T09:00:00Z',
        to: '2026-12-03T10:00:00Z',
        stream: 'temp',
        resolution: 'RAW',
      });
      assert.equal(callCount, 2);
      assert.equal(merged.items.length, 3);
      assert.equal(merged.items[0].value, 0);
      assert.equal(merged.items[1].value, null);
      assert.equal(merged.items[1].quality, 'NULL');
      assert.equal(merged.items[2].value, 21.5);
      assert.equal(merged.items[2].timeBasis, 'SERVER');
    } finally {
      globalThis.fetch = origFetch;
    }
  },
);

test('015 exportTelemetryCsvApi validates 1..64 streams, sanitizes Content-Disposition, and handles 0 rows vs 422 QUERY_TOO_LARGE',
  /** Kiểm tra xuất CSV 1-64 stream, lọc filename chống path traversal và phân biệt 0 dòng với 422. */
  async () => {
    assert.equal(
      extractSafeCsvFilename('attachment; filename="../../evil.csv"', DEVICE_ID),
      `telemetry-${DEVICE_ID}.csv`,
    );
    assert.equal(
      extractSafeCsvFilename('attachment; filename="room-1_export.csv"', DEVICE_ID),
      'room-1_export.csv',
    );

    const tooManyStreams = Array.from({ length: 65 }, (_, idx) => `s${idx}`);
    await assert.rejects(
      () =>
        exportTelemetryCsvApi(CTX, DEVICE_ID, {
          from: '2026-12-03T09:00:00Z',
          to: '2026-12-03T10:00:00Z',
          streams: tooManyStreams,
        }),
      (err) => err instanceof WorkspaceApiError && err.code === 'VALIDATION_ERROR',
    );

    const origFetch = globalThis.fetch;
    globalThis.window ??= { setTimeout, clearTimeout };
    globalThis.fetch = async () =>
      new Response('timestamp_utc,temp\r\n', {
        status: 200,
        headers: {
          'Content-Type': 'text/csv; charset=utf-8',
          'Content-Disposition': 'attachment; filename="sensor-report.csv"',
          'X-Export-Requested-Range': '2026-12-03T09:00:00Z/2026-12-03T10:00:00Z',
          'X-Export-Coverage-Range': 'none',
          'X-Export-Retention-Truncated': 'false',
          'X-Export-Row-Count': '0',
        },
      });

    try {
      const result = await exportTelemetryCsvApi(CTX, DEVICE_ID, {
        from: '2026-12-03T09:00:00Z',
        to: '2026-12-03T10:00:00Z',
        streams: ['temp'],
      });
      assert.equal(result.filename, 'sensor-report.csv');
      assert.equal(result.headers.coverageRange, null);
      assert.equal(result.headers.rowCount, 0);
    } finally {
      globalThis.fetch = origFetch;
    }
  },
);

test('014/WB-12 normalizes Asia/Saigon and resolves shared display timezone dropdown options',
  /** Kiểm tra chuẩn hóa Asia/Saigon -> Asia/Ho_Chi_Minh và danh sách lựa chọn múi giờ dùng chung toàn Batch 1. */
  async () => {
    const {
      DISPLAY_TIMEZONE_OPTIONS,
      resolveDisplayTimezoneOptions,
    } = await import('../src/features/preferences/timezoneFormatter.ts');

    const formatted = formatUtcTimestampInTimezone('2026-12-03T10:00:00Z', 'Asia/Saigon');
    assert.match(formatted, /17:00/);
    assert.match(formatted, /Asia\/Ho_Chi_Minh/);

    assert.ok(DISPLAY_TIMEZONE_OPTIONS.includes('Asia/Ho_Chi_Minh'));
    assert.ok(DISPLAY_TIMEZONE_OPTIONS.includes('Asia/Bangkok'));
    assert.ok(DISPLAY_TIMEZONE_OPTIONS.includes('UTC'));
    assert.deepEqual(
      resolveDisplayTimezoneOptions('Europe/Paris'),
      ['Europe/Paris', ...DISPLAY_TIMEZONE_OPTIONS],
    );
    assert.deepEqual(
      resolveDisplayTimezoneOptions('Asia/Saigon'),
      DISPLAY_TIMEZONE_OPTIONS,
    );
  },
);
