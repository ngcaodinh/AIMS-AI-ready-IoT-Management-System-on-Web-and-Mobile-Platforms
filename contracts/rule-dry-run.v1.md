# FEAT029 dry-run v1 candidate

`POST /api/v1/rules/{id}/dry-run` is a proposed provider route under the existing Rule API. The [schema](schemas/rule/dry-run.v1.json) and [synthetic vectors](fixtures/rule/dry-run.v1.json) describe a local contract candidate. HTTP registration requires contract acceptance and a measured budget decision.

| Area | Plan or existing contract | Candidate choice |
| --- | --- | --- |
| Source | FEAT029 §8.3 and RC-DRY-001/002 require submitted draft XOR published version of this Rule. Draft uses quoted aggregate `If-Match`. FEAT023 supplies the typed create body and CAS conventions. | Carry `draft` as the full FEAT023 create payload, including dirty unsaved fields. Use `versionId` as the other member. Use FEAT023 `428 PRECONDITION_REQUIRED` and `412 VERSION_CONFLICT` for draft pin errors after current scope checks. |
| Scope | FEAT029 §8.3, §12 and RC-DRY-007 require current owner, same Rule and workspace, and every referenced source and target binding before reading input. | Use FEAT023 `404 RULE_NOT_FOUND` for inaccessible Rule, foreign version and revoked resource access after workspace admission. Existing session and workspace authentication failures retain their own errors. Same-workspace Admin has no owner bypass. Supplied samples never confer access. |
| Input | FEAT029 §8.3 requires samples XOR live snapshot, UTC clock, and timestamps non-decreasing in supplied order. §8.5 fixes 64 KiB and 1000 samples. | Use `liveSnapshot: true` or an ordered `samples` array of device/stream, `receivedAt`, nullable `observedAt`, telemetry quality, clock basis and typed scalar or NULL. Use effective stream schema and binding checks before normalization. Resolve `snapshotAt` and live point keys on the server. Define retained live point metadata as `pointRefs`, empty for synthetic samples. |
| Result | FEAT029 §8.4 and RC-DRY-004/005 require `simulation: true`, trigger and condition traces, warnings and a prediction timeline. FEAT024 defines the versioned DFS condition trace. | Embed that trace unchanged. Keep provenance separate from it and omit raw sample payload. Add server-derived `workspaceId`, top-level `schemaVersion`, typed trigger outcome and indexed action steps. `WOULD_WAIT` carries `waitUntil`; only logical time advances. Trigger reasons and warning codes/message keys beyond the examples still need enumeration or acceptance of the proposed token format. |
| Errors and cache | FEAT029 §8.5 and RC-DRY-003/007 specify size 413, count/type 422, budget 503 and no-store. | Use existing `VALIDATION_ERROR`/`BODY_TOO_LARGE` for 413, `SIMULATION_INPUT_INVALID` for count/type/order, `SERVICE_UNAVAILABLE` with `details.reason=SIMULATION_BUDGET_EXCEEDED` for budget. Apply `Cache-Control: no-store` to the route. |
| Effects | FEAT029 §8.4/8.5 and RC-DRY-006/008 allow optional metadata audit and prohibit execution/job/command/event/inbox/notification or network dispatch effects. | Select zero persistent audit for this candidate. Keep draft revisions, runtime, idempotency, outbox, and production ledgers unchanged. Any later audit selection requires separate approval and excludes raw samples. |

## Input hash

The domain threshold replay takes normalized samples after binding and type checks. It starts each simulation armed with no cooldown, uses each sample's receipt time as the processing clock for the FEAT025 transition, and keeps the resulting decisions in input order. It rejects an input after the selected simulation clock or an input with a decreasing receipt time. Equal receipt times keep their input order and use the existing FEAT025 identity and watermark rules. The domain replay caps the sequence at 1000 points and carries no persisted state or I/O port.

The dry-run frame reuses SHA-256 over RFC 8785 canonical JSON from the action-runtime contract. The hash identifies reproducible input and grants no authorization or idempotency rights.

Canonical frame order is `[domain, workspaceId, source, snapshotAt, simulatedAt, calendarProfile, input]`. Domain is `aims/rule-dry-run-input/v1`. Published source is `["PUBLISHED", ruleId, versionId]`. Draft source is `["DRAFT", ruleId, revisionAsDecimalString, normalizedDraft]`. The calendar field is null for definitions without time expressions and otherwise holds the immutable policy, IANA version and artifact digest tuple. Use canonical lowercase UUIDs and UTC `Z` timestamps with trailing fractional zeros removed. Encode measurement and predicate numbers as tagged normalized decimals, and encode bigint sequence counters as decimal strings. Preserve enum string content and booleans.

Open one read-only consistent snapshot and authorize the Rule, version or draft revision and current source and target bindings before collecting facts. Capture server UTC `snapshotAt` once. An optional simulated clock evaluates those same facts at `simulatedAt`. This clock cannot select historical database rows.

| Input tuple element | Ordering and provenance |
| --- | --- |
| `mode` | `SAMPLES` or `LIVE_SNAPSHOT` |
| `orderedMeasurements` | Supplied samples are processed in array order. A live record is `[deviceId, stream, templateVersionId, markerSequence, eligibleMarkerSequence, availability, envelopeId, pointIndex, receivedAt, observedAt, quality, clockBasis, eligibility, typedValue]` in binding order. Availability is `ABSENT`, `PURGED` or `RETAINED`. Retained origin fields come from the exact selected point. Hash the latest marker even if a newer NULL, SERVER or ineligible value masks an older GOOD value. A missing point that violates integrity returns an error before hashing. |
| `presenceFacts` | `[deviceId, state, lastSeenAt, trusted, presenceVersion]` sorted by Device UUID. |
| `localTimeFacts` | `[zone, localDateTime]` sorted by zone. Resolve logical time using the pinned artifact and encode the local time without an offset. |
| `targetGuardFacts` | Ordered action facts with index, Device, stream, lifecycle, connectivity, maintenance, capability/schema guard, authoritative epoch and deadline when available, and the resulting guard code. Include explicit null for unavailable inputs. |

Only exact retained origins used by LIVE reach `pointRefs`; SAMPLES references stay empty. The sample and live vectors pin canonical bytes. The live vector also pins the hash after changing just the latest marker sequence.

## Budget verification before HTTP

Use the target deployment class and fixed synthetic fixtures covering the maximum body size, 1000 samples, the largest legal condition and action trees, and both live and supplied modes. Measure request parsing, scoped snapshot acquisition and evaluation separately and together. Record warm/cold latency, CPU time, peak memory, and saturation at representative request concurrency. Inject deadline expiry and verify a single 503 with no partial result. Disconnect a separate request and verify prompt cancellation. Both cases require zero writes and dispatch. API and Ops select the bounded budget from those measurements before route activation.
