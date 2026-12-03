# Batch 1 v7 shared contracts

Draft G1, based on
`301a2f68749d803e729556f0db5d8775772f5db1`. Consume the versioned files from
one Git revision. The initial candidate is
`974fb08acdde9e69a2ca4e13a82f1dbf122d5a51`. The API review verified
`f36d11bc49e6bbc8da1dcb15d365b18c40c694f0` before the wire decisions
below. This revision pins OpenAPI, telemetry, command and dashboard together
at `0.1.2`. Dashboard detail keeps `schemaVersion: 1`.

| Boundary | Schema | Synthetic consumer fixtures |
| --- | --- | --- |
| FEAT-TN-012–015 | [Telemetry](schemas/telemetry/telemetry.v1.json) | [Telemetry](fixtures/api/telemetry.v1.json) |
| FEAT-TN-016–019 | [CommandDTO, requests and device messages](schemas/command/command.v1.json) | [Commands](fixtures/api/command.v1.json) |
| FEAT-TN-020-A and 021-A compatibility | [DashboardDTO](schemas/dashboard/dashboard.v1.json) | [Dashboard](fixtures/api/dashboard.v1.json) |

[Batch 1 OpenAPI](openapi/batch-1.v1.json) links those same schemas. Run
`python -B -m unittest discover -s contracts/tests -p '*.py' -v` to check
local artifact consistency. Fixture checks are synthetic evidence. They do
not exercise a provider, broker, PostgreSQL or a client app.

## Compatibility and review decisions

- Telemetry 012/013 use a strict boot/message envelope. A stored retry returns
  the committed logical receipt. Receipt scope, parser limits, pinned type
  checks and durable commit order are provider responsibilities. History 014
  uses half-open UTC ranges and separates observed, received and effective
  time. The candidate encodes empty retention intersection as
  `coverageRange: null` and absent unit as `unit: null`. CSV 015 uses the
  raw/bucket column sets, UTF-8 BOM, quote-all and `text:` escaping, with
  row count exposed in `X-Export-Row-Count`. The required coverage/retention
  headers have full, partial and empty fixtures. A zero-row export with full
  coverage and a zero-row export with no overlap are separate cases.
- Command 016 §8.4 defines one DTO across POST, GET and lookup. The admission
  response is immutable on retry. Consumers apply increasing revisions and
  treat an absent lookup as inconclusive. 017–019 keep device-reported
  evidence and manual observation separate, with `TIMED_OUT/UNKNOWN`
  preserved on ACK and late evidence. A metadata-only `command.updated`
  invalidation triggers a scoped GET under current permission when its
  generation and revision are current. This differs from the internal
  `command.result.received` event and the first-terminal
  `command.completed` webhook.
- Dashboard 020-A defines one schemaVersion 1 DTO for Web and Android,
  with six widget types, separate STATUS presence binding, sparse ordering,
  strict authoring config, and request/response cases for stale revision
  and unavailable bindings. JSON Schema checks shape. The provider must
  validate normalized names, widget ID/order uniqueness, grid sums,
  overlap, pinned capabilities, and scoped owner/Device authority on the
  complete candidate. The owner-only list pins the common
  `{items,nextCursor}` page, cursor errors, page limits, stable createdAt/id
  keys in descending order, and lost-create recovery. Detail GET is the
  canonical full DTO used by 021-A. Latest-value provider evidence for 021
  still requires 010 effectiveAt/timeBasis including SERVER_TIME.

## Wire decision log

The Batch 1 v8 draft erratum records the FEAT-TN-014 §8.3
`422 INVALID_STREAM` response for an unknown stream on a currently
authorized Device. FEAT-TN-015 §12 continues to use `VALIDATION_ERROR`
with field path `/stream` for the corresponding export request. This
erratum changes the history OpenAPI response enum and synthetic error
fixtures. The reviewed `0.1.2` success DTOs remain pinned at
`9e298ae46ed136fa93ed57bdd02098f31c7524c1`.

API/Data owns the Batch 1 draft. Independent Web (`standalone-5`) and
Android (`standalone-7`) reviews explicitly concurred on all three choices
against `f36d11bc49e6bbc8da1dcb15d365b18c40c694f0`. No reviewer
dissented. The clarifications below were incorporated before pinning.

| Boundary and source | Decision and reviewer clarification |
| --- | --- |
| Dashboard list, FEAT-TN-020 §8.3, FEAT-TN-067 §8.4, handoff common REST page | Exact `DashboardListItem` is id, workspaceId, ownerId, name, schemaVersion, revision, createdAt and updatedAt. Current ACTIVE membership and owner scope are required. Descending UTC createdAt and native UUID value make the strict tuple continuation deterministic for ties. Web called out the common signed cursor's route, principal/workspace, authz fingerprint, filter/sort, last key and expiry, with current authority before decode and return. Use the common ten-minute profile and return CURSOR_INVALID for invalid tokens. Names can repeat. After a lost create, list and then read by actual ID; a name match remains inconclusive. |
| CSV, FEAT-TN-014 §8.3 and FEAT-TN-015 §8.3 | `X-Export-Requested-Range` and `X-Export-Coverage-Range` use ASCII UTC RFC3339-Z `fromZ/toZ` with half-open bounds and no whitespace. Only coverage accepts literal `none` for no readable intersection. `X-Export-Retention-Truncated` is lowercase `true` or `false`, and `X-Export-Row-Count` uses canonical decimal 0–10000. Row count does not prove completeness; the transport and save/share lifecycle still need provider/client evidence. |
| Command, FEAT-TN-016 §8.4, 017 §8.4, 019 §8.4 and 067 §8.4 | REST reported is the same command's genuine one-key typed read-back or null; provenance is DEVICE_RESULT exactly when reported exists. Android flagged that a FAILED device packet carrying only appliedAt cannot populate REST observedAt; reported/provenance/observedAt all stay null. A genuine FAILED read-back can have null observedAt if appliedAt is absent. FEAT-TN-017 §8.4 supplies the exact millisecond MQTT timestamp profile; older seconds-only examples do not control serialization. Web called out current authority at subscribe and before enqueue/send. WS `command.updated` carries command UUID as resourceId and only deviceId in data. It follows a committed visible revision and tells the client to coalesce a scoped GET under its current context. If intent identity is still unknown, use the read-only intent lookup, without attributing a new event to that intent. Internal result, timeout and resolution facts stay distinct from WS and the first-terminal webhook; late evidence does not emit a second completion. |

This concurrence covers consumer wire compatibility. The applicable owners
still need to review the exact pin, and client parity, provider tests and
G1 acceptance remain pending.

## Scoped dashboard G1 prototype evidence

Both lanes used contract `0.1.2` at
`9e298ae46ed136fa93ed57bdd02098f31c7524c1` (tree
`953b10cc14093caa74b90d188da21074cefa79af`). Both client checkouts
were based on `301a2f68749d803e729556f0db5d8775772f5db1` with local
test-only edits. The dashboard fixture `six-widgets-sparse-mobile-order`
has ID `10000000-0000-4000-8000-000000000003`, schemaVersion 1 and
revision 1. Client suites ran independently against the same fixture bytes.

| Check | Web 020-A prototype (standalone-5) | Android 021-A prototype (standalone-7) |
| --- | --- | --- |
| Runner and result | Node TypeScript test, **3/3**. Existing `workspaceRequest` handled serialization, scope headers and response decoding through intercepted fetch. Dashboard author and decoder were test-local. | Flutter 3.47.5/Dart 3.13.4, **4/4** targeted widget/contract tests and clean targeted analysis. Parser and renderer were test-local. |
| Canonical detail | The request matched `valid-create`. Synthetic POST 201 and GET 200 both matched the canonical detail, including revision, widget IDs, types, layout, binding and config. Wire order was preserved. | The parser preserved the same fixture fields. The harness rendered gauge, chart, status, value, switch and button at mobileOrder 2, 4, 8, 10, 15 and 20. |
| Field semantics | Preserved streamless STATUS presence and BUTTON false. Distinguished VALUE zero, explicit null and missing. | Distinguished STATUS presence from stream, preserved BUTTON false, and rendered zero, explicit null and missing separately using the shared history fixture. |
| Boundary behavior | Test decoder rejected unsupported and malformed detail. Synthetic 422 WIDGET_INVALID / BINDING_UNAVAILABLE stayed in the transport error path. | Fifteen malformed/unsupported cases produced whole-dashboard read-only fallback. Injected denial affected both controls sharing the canonical fan binding. With distinct synthetic bindings, one widget became unavailable and five remained. |
| Local test | `web/tests/dashboard_contract_parity.test.ts`, SHA-256 `ab2ed029226856c7c6439a696d49b2a226014a271bc2563f630dda34e5f0363c`. Set `BATCH1_CONTRACT_DONOR` to the independent contract clone, then from `web/` run `node --disable-warning=ExperimentalWarning --experimental-transform-types --test tests/dashboard_contract_parity.test.ts`. | `mobile/test/contracts/dashboard_reader_parity_test.dart`, SHA-256 `12aefc21141eb8fe69452466b2a27fca2d84105f8b91fc5a8f539d4a8466a70e`. From `mobile/`, stage the two exact fixture files as described in the transcript and run `flutter --suppress-analytics test --no-pub --concurrency=2 --reporter expanded test/contracts/dashboard_reader_parity_test.dart`. |
| Preserved runner log | `020-A-web-prototype-9e298ae.tap`, SHA-256 `1a55e4537f90d72f80e1b6b907e8d53463a906ccee4d958fd159181a1295584e`. | `021-A-flutter-prototype-9e298ae.txt`, SHA-256 `c2d86ad8be8bf082cb0b498767971727ff1a5ec0d6c009a8acba1519c02ed2d3`. This transcript includes the fixture staging and analyzer commands. |

Shared fixture SHA-256 values are
`8db4dd48a46a18047ab241165c2af610bc45984f2f057416d45d9875d9b2eeb3`
for dashboard and
`2785a930c1c74d834a9696130ddf37c7a2279d090a6c49abb5b8c986ae462703`
for telemetry.

This evidence covers fixture-level prototype compatibility. The Web runner
used Node type stripping because the checkout lacked Node type declarations
for a standalone test-file check. The Flutter test exercised a widget
harness with injected denial. Production Web author/decoder and Flutter
reader/renderer parity, a real-client round trip, live provider behavior,
and full G1 owner acceptance remain unverified.

## Scoped FEAT-TN-020-A contract checkpoint

**YES for the reviewed shared contract entry dependency of FEAT-TN-021-A.**
This decision applies to contract `0.1.2` at
`9e298ae46ed136fa93ed57bdd02098f31c7524c1` (tree
`953b10cc14093caa74b90d188da21074cefa79af`). The schema and fixture
links above identify the exact artifacts when read at that pin.

- **API/contract owner (standalone-6)** accepts the 020-A schema, fixture
  and validator checkpoint. A clean Git archive of the pinned contracts
  passed **78/78** static checks.
- **Web owner (standalone-5)** explicitly accepted the exact pin for the
  scoped schema/fixture checkpoint. Its independent checks were 78/78
  static and 3/3 in the intercepted-transport prototype above.
- **Android owner (standalone-7)** explicitly accepted the exact pin for
  the same checkpoint. Its independent checks were 78/78 static and 4/4
  in the Flutter parser/widget prototype above, with clean analysis.
- **Independent API review (Astra, standalone-9)** verified the commit,
  tree and contract-only delta, found no outstanding 020-A detail contract
  issue, and traced the 020-A to 021-A ordering in both §27 plans.

FEAT-TN-020 §27 row A requires the six widget shapes, presence union,
errors, valid and invalid fixtures per type, and a trace to the source and
§22 decisions. `six-widgets-sparse-mobile-order` supplies the valid six-type
fixture. The negative cases below are verified by the pinned static
validator. Geometry, capability and range failures use its candidate checks
where the invariant crosses fields or requires a pinned stream.

| Widget | Pinned invalid example or candidate check |
| --- | --- |
| VALUE | `missing-widget-order` and `OUT_OF_GRID` |
| GAUGE | `INVALID_GAUGE_BOUNDS` |
| STATUS | `status-presence-rejects-stream`; valid stream-default is exercised separately |
| SWITCH | `switch-rejects-config-fields` and scoped `BINDING_UNAVAILABLE` |
| BUTTON | `button-rejects-null`; valid false literal is preserved |
| CHART | `chart-raw-rejects-aggregate` |

Trace the widget shapes and owner/If-Match errors to 020 §8.1–8.4 and
OQ-DASH-001–007 in §22. FEAT-TN-005 supplies pinned stream capabilities,
010 supplies presence/latest semantics, 014 supplies CHART history, and
016–019 supply SWITCH/BUTTON command semantics. The reader section below
records OQ-APPDASH-001–006 from 021 §22.

The §27 row A dependency now permits Android's non-wired 021-A model/parser
and fallback with the existing fixture and malformed cases. Production
parser evidence belongs to 021-A. 020-B provider evidence, 022 CAS, live
runtime and full G1 acceptance retain their respective gates.

## FEAT-TN-021 reader compatibility

| Decision | Consumer behavior |
| --- | --- |
| OQ-APPDASH-001 | Accept schemaVersion 1. Unknown version/type/config or malformed root causes whole-dashboard read-only fallback. Runtime denial of a valid binding disables only that widget. |
| OQ-APPDASH-002 | Sort by ascending sparse mobileOrder. Missing or duplicate order or widget ID makes the configuration invalid. Preserve IDs and bindings across reordering. |
| OQ-APPDASH-003 | Use the 020 config union directly. Render enum/text literally, keep presence separate from a stream, and confirm a BUTTON target and value. VALUE preserves zero, null and missing. |
| OQ-APPDASH-004 | Track command identity outside the widget and scope pending state to the actuator/account/workspace. Resume via GET/lookup. |
| OQ-APPDASH-005 | Keep protected cache in scoped RAM for up to 15 minutes. Switch detaches the view and leaves a read-only partition; logout/revoke purges. Reauthenticate on resume. Cold offline start has no disk cache. |
| OQ-APPDASH-006 | After subscribe ACK, refetch with context generation and invalidation. Coalesce and retry within 010 bounds. Use events as invalidation only and track config, presence, latest and command revisions separately. |

## Evidence that opens subsequent work

| Work | Required evidence |
| --- | --- |
| 012 authenticated ingestion and 013 durable store | FEAT-TN-008 active issuer, broker ACL and credential-generation provenance; FEAT-TN-009 durable active boot/session, clock and presence; current lifecycle/maintenance fence from 039/068. Coordinate DB ownership, verify the existing platform tables (including boot sessions, ingestion sequence and receipt ledger) against approved transaction and projector invariants, and review any gaps before a migration. MQTT/DB tests must establish receipt-after-commit, replay, recheck under lock and failure behavior. Purge further requires proof of atomic boot-scoped sequence floor advancement and retention. |
| 014 provider history | Scoped 007/010 device and pinned stream read, 013 committed source and ingestion sequence, approved cursor signing and retention policy, and DB tests for keyset pagination, repeatable snapshot and retention rollover. |
| 015 CSV HTTP | 014 query/coverage semantics, scoped bounded materialization with cap, 040 PREPARED audit and final authority reconciliation, agreed wire headers, and complete transfer and spreadsheet evidence in the approved client environments. |
| 016 new admission and dispatch | 005 writable capability/precision, 007/010 device authority, 008 current credential issuer/ACL, 009 durable clock/presence, 039/068 lifecycle fence and current 052/055/056 reservation/readiness facts. Require a coordinated schema for ledger/idempotency/audit/outbox/actuator fence and 033 arbitration; dispatch needs broker evidence that disconnected or expired work cannot be queued for reconnect. |
| 017 result ingestion, 018 HTTP replay, and 019 recovery | One durable command/attempt identity, current scoped result provenance, result dedupe/CAS evidence, authorized 018 replay ledger and unchanged admission TTL; transactional timeout/ack/late proof, 022 CAS, 034 dependent action policy, 039/068 historical access and 060 terminal event evidence as applicable. |
| 020-B/C1 and later dashboard work | API, Web and Android review of 020-A, including six-type fixture parity. Then 020-B proves owner-only create/read and canonical revision 1; 020-C1 proves 022 CAS PATCH, 428/412, reload, full rollback and one increment on no-op. 014 provider history and 016–019 provider control evidence open C2 and C3 respectively; both open C4. 021-A uses the reviewed shared artifact and subsequent renderer/runtime evidence stays with Android. |

## Batch 1 v8 backend verification and integration

The independent integration branch starts at
`301a2f68749d803e729556f0db5d8775772f5db1`. Normal HTTP compilation, eight
focused Rust unit tests, and one integrated-lab PostgreSQL acceptance ran
at `6448823f3cb0cb3b04485b46d04361cbc49d1a84` with tree
`7c7734927f613db085b96c02b59cff8680441368` using GNU Rust 1.99.1,
locked offline Cargo, and two jobs. The Rust tests exercise input parsing,
canonical hashes, command result decisions, and telemetry ranges and buckets.

The FEAT014/015 integration test used a disposable PostgreSQL 17 instance,
the 26 checked migration ledger entries through 0027, and a direct
non-privileged `iot_runtime` connection with a temporary column allowlist.
It proved scoped raw pagination, cursor tamper rejection, foreign-workspace
denial, zero/null/gap buckets, chart cap, the distinct history/export
unknown-stream responses, and CSV headers for populated, empty covered and
empty out-of-retention queries. The custodian verified three committed
`DATA_EXPORTED` records at `EXPORT_PREPARED`. The pool, disposable
container and private build target were closed or removed and both shared
locks released. The linked test executable SHA-256 was
`609de438564d5f677203d8c70cb9cb85483726b6873c651369bbbdbb2c6d7e83`.

The earlier FEAT020-B owner create/list/detail and lost-response result
belongs to `26d5176087eef11b803e320de6ce7a1516556938` with tree
`f809a50c95dbbc4102a10a5a21c0212dd90fec30`. The approved
`0.1.2` DTO schema blobs remain at `9e298ae46ed136fa93ed57bdd02098f31c7524c1`.

| Remaining work | Exact input needed |
| --- | --- |
| 012 TELEM-3 and 013 STORE-2/3/5 | FEAT008 CRED-2/3 current broker credential provenance, FEAT009 PRESENCE-1/2 durable current boot and clock provenance, and approval of the production writer ACL and versioned digest ledger. The disposable per-Device receipt/sequence/latest/outbox transaction passed below. Purge needs the boot-scoped floor and outstanding-reference policy. |
| 016 CMD-2/3 and 018 IDEM-2/3 | FEAT033 manualEpoch arbitration under the actuator fence, live clock/credential and dispatch admission evidence, and an atomic scoped record that replays the original 202 DTO and deadline. Broker queue/expiry evidence must cover reconnect. |
| 017 RESULT-3 and 019 UNKNOWN-2/3 | A durable dispatch attempt with matching boot provenance, a serialized single TERMINAL receipt across SUCCEEDED and FAILED, and atomic timeout/ACK/late evidence, revision and compare-and-clear. Rule continuation and first-terminal event evidence remain required for their consumers. |
| 020-C1/D and C2–C4 | FEAT022-B dashboard CAS and approved storage for ASCII widget IDs and sparse order, followed by canonical VALUE reload and rollback evidence. Baseline 0003 uses a UUID widget identity and position 0–19. Read and control widgets additionally need their scoped providers. |
| 014/015 production and cross-client checks | Integrated grants/composition, real ingestion watermark and retention behavior, export capacity, revoke/audit failure and client transfer/save checks. The CSV API-key-specific error needs FEAT057/058 principal recognition. |

The read-only integration comparison used dev
`950823e93004fb7d075f1304712552f4cba5433a`
(tree `8c17d753f146dcbffef089f670cb7476de506226`). Its migration 0028
implements Device metadata CAS. A three-way check found one conflict in the
domain audit variant mapping. The PostgreSQL audit serializer merged both
Device metadata and telemetry export variants in the static check.

### Final local evidence for FEAT-TN-012–020

The last tested source commit was
`ed674851282d7bb00893f41f52b7e33901c0fb50` with tree
`3562c0960fd708bcf3f8f190655f79b4ef5b650f`. All changes belong to the
same local Batch 1 integration branch. Each result below applies to its
listed source and fixture scope.

| Evidence | Exact pin and result |
| --- | --- |
| FEAT012–013 storage core | `ed674851282d7bb00893f41f52b7e33901c0fb50` / `3562c0960fd708bcf3f8f190655f79b4ef5b650f`. Offline GNU 1.99.1 two-job test link passed. Executable SHA-256 `4620f15ca0fc511d48af75a918497a7b360d82907e93ca18ee41c8d14392f504`. `stores_replays_and_projects_under_device_fence` passed 1/1 on disposable PostgreSQL 17 at the 26-entry ledger through 0027. Verified one commit plus one concurrent replay, late replay before time validation, conflicting hash, stale generation, invalid NUMBER input, NULL latest, stored outbox, and full rollback after an injected outbox constraint failure. The sole SQLSTATE on the passing run was the expected `23514`. The direct `iot_runtime` fixture attested one additional invoker-function `EXECUTE` grant. The test process exited, the port closed, the container and private target were removed, and both shared locks were released. |
| FEAT014–015 history and CSV | `6448823f3cb0cb3b04485b46d04361cbc49d1a84` / `7c7734927f613db085b96c02b59cff8680441368`. Normal HTTP and integrated-lab build passed, as did 8 focused Rust tests and `scoped_history_and_audited_csv_export` 1/1. Scoped PostgreSQL evidence and exact executable hash are recorded above. |
| FEAT016–019 command and 020 widget rules | `0c5229aede744abb5ab538388ed5141bf742626f` / `e7f50eee5d48e3939ac707e45806ad3d34023eb6`. Seven command-domain tests passed for replay precedence, the heartbeat boundary, fixed TTL, durable dispatch classification, stale actuator ownership, terminal/late evidence, and UNKNOWN acknowledge. The widget candidate test passed sparse order, touching rectangles, overlap, duplicate order and bounds. Three wire tests passed strict telemetry, result/intent guards, and canonical intent hashing. |
| FEAT020-A and 020-B | Reviewed DTO `0.1.2` at `9e298ae46ed136fa93ed57bdd02098f31c7524c1` / `953b10cc14093caa74b90d188da21074cefa79af`, plus the scoped owner checkpoint above. FEAT020-B disposable owner acceptance at `26d5176087eef11b803e320de6ce7a1516556938` / `f809a50c95dbbc4102a10a5a21c0212dd90fec30` proved 201/revision 1, canonical GET/ETag, owner/workspace isolation and GET-only lost-create recovery. |
| Shared contract checks | 80/80 on the local integration branch. The shared DTO schema blobs match the reviewed `0.1.2` pin. The history-only `INVALID_STREAM` erratum remains the separate draft OpenAPI/fixture delta. |

### Remaining live integration dependencies

| Boundary | Evidence required to resume |
| --- | --- |
| **Live ingest and writer** | 008 CRED-2/3 and 009 PRESENCE-1/2 must provide broker credential generation, current boot/session and clock authority. 012 TELEM-3 and 013 STORE-2/3/5 still need the approved production writer ACL, versioned receipt digest policy, ordered latest projection across ingress/commit order, presence/outbox consumer composition, and purge-floor and reference invariants. |
| **Command runtime** | 033-A/B/C must provide the actuator lock and durable `manualEpoch` arbitration for 016 CMD-2/3, with real dispatch provenance and reconnect/TTL behavior. 017 RESULT-3, 018 IDEM-2/3 and 019 UNKNOWN-2/3 still need the serialized terminal result, original admission replay, and atomic timeout/ACK/late-evidence writers. |
| **Dashboard writes** | 022-A/B and 020-C1/D require scoped dashboard CAS, approved widget storage for ASCII IDs and sparse int32 order, and two-writer/rollback, canonical reload, 428/412, and tombstone evidence. 020-C2–C4 additionally require live read/control providers. |
| **Realtime and clients** | 067 M2/M3 and RC-WSISO-009–011 require scoped subscribe/ACK, authorization before enqueue/send, and drop on revoke/generation change. 042-A/C/D and 043-A/C/E require authoritative ACK→GET refetch, scoped latest/presence and configuration invalidation, and GET-only lost-response/reconnect recovery. A metadata-only command invalidation contract is pinned. Live provider and client round-trip evidence is pending. |

The batch remains incomplete and `WAITING_DEPENDENCY` for live integration.
The independent backend and fixture work identified in the current scope
has been implemented and checked as described above.
