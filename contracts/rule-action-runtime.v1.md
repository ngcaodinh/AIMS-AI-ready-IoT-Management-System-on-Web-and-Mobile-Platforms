# Shared rule action contract v1

Status **Frozen for implementation** for 028-A, 031-A and 034-A. ADR-002 and FEAT-TN-028/031/033/034 §8 and §27 in the planning checkout govern the behavior. The interdependent 033-A/034-A vocabulary below is frozen as one interface. Full 033-A still owns the Command/ActionJob mapping, priority, and cancellation-outbox design and its RC-PRIO001–005 checks. This contract is internal. Existing REST, MQTT, Command and RuleDraft formats remain the source for their own payloads.

- [Action runtime JSON Schema](schemas/rule/action-runtime.v1.json)
- [G1 fixture vectors](fixtures/rule/action-runtime.v1.json)
- [Static contract check](tests/test_action_runtime_contract.py)

## 028-A — identity, state and time

- Admission atomically pins the execution version, onFailure, original server deadline (start + 900 seconds), ordered action definitions, and expectedManualEpoch per actuator. Scope joins by workspace. Create all ActionExecution rows with zero-based index and unique `(workspaceId, executionId, index)`; initialize index 0 READY, later actions BLOCKED, and create the first job. A job row is unique per action and terminal jobs are unclaimable. Only one step may be dispatchable. The action ID is the runtime UUID identity; the immutable `definition.id` belongs to FEAT023.
- Stable key v1 is the lowercase hex SHA-256 of the bytes `ASCII("aims/action/v1") || 0x00 || ruleVersionId UUID bytes || executionId UUID bytes || index as one unsigned byte || actionDefinitionHash bytes`. UUIDs are 16 bytes in network order. The inner hash is SHA-256 of the immutable validated FEAT023 action object encoded as UTF-8 in RFC 8785 canonical JSON. Use the FEAT023 typed JSON command value and preserve literal strings. Compute from the immutable snapshot and persist the key; never derive from a mutable draft or lease/attempt. Use the full stableActionId as the command idempotency key, `executionId:actionId` for the NOTIFY event/inbox episode, and actionId for WAIT. [RFC 8785](https://www.rfc-editor.org/rfc/rfc8785).
- The ActionExecution and ActionJob status enum is shared. BLOCKED becomes READY only once its predecessor is decided and the current guard permits it. READY SET_VALUE commits an intent, final claim moves it to DISPATCHING, and the action awaits the terminal Command ledger. READY WAIT becomes WAITING, with dueAt equal to the durable WAIT entry time plus `seconds`; time spent waiting for the predecessor is excluded. WAIT is 5–600 seconds per step, at most 600 seconds in total, and cannot move the absolute deadline. A restart reloads dueAt. WAIT ends at the original due time or cancels at the deadline. READY NOTIFY succeeds only when event/inbox commit. Admission, transport ACK and firmware ACCEPTED leave SET_VALUE nonterminal.
- Lease CAS uses workspaceId, jobId, status and lease epoch. Renewal increments the epoch. A stale worker is a no-op, and duplicate results cannot advance twice. Commit intent before network. Recover via the existing stable key and ledger; possible send without terminal evidence remains uncertainty and settles to UNKNOWN at Command expiry, without a new command. Preserve action status, reason, group, phase and Command evidence as separate axes.

## 031-A — guard, final claim and 033 serialization

| Action | Minimum authoritative checks |
| --- | --- |
| All | Scoped current job/lease and predecessor, ACTIVE account and membership, ACTIVE workspace, ENABLED rule with current pinned version, and deadline still open. |
| SET_VALUE | Same-workspace object policy (USER owns the target, ADMIN has workspace scope), ACTIVE Device, compatible capability/value, ONLINE and current readiness, maintenance NONE, no Wi-Fi reconfigure or cleanup guard, valid actuator state/no conflict and unchanged expectedManualEpoch. |
| WAIT | The common gates also apply when the WAIT becomes due. Connectivity and actuator state do not gate the WAIT itself. |
| NOTIFY | The rule owner is the recipient. Check current account, membership and Event resource scope. Inbox commitment does not depend on push preferences, provider, or device connectivity. |

Read current truth under the applicable User/actor → Workspace/Membership → RuleRuntime/Execution → Device → ActuatorState locks, with actuator keys ordered. An obsolete lease or foreign binding produces a no-op before business mutation. authzVersion change forces a fresh object-policy evaluation. If still permitted, update the version fence by CAS under the live lease. Permission loss is an execution-wide barrier. The final publisher claim repeats all applicable checks under these fences. The FinalDispatchGate receipt binds Command, action, stable key and live lease. CLAIMED carries the winning authzVersion/manualEpoch and authoritative claim time; DENIED carries the classified result for the existing intent. Revoke before final claim cancels pending intent with zero MQTT. A revoke or crash after final claim can race physical send. Record uncertainty/evidence against the same Command and preserve terminal results already committed. Release SQL locks before network.

033-A consumes the shared actuator domain `(workspaceId, deviceId, stream)` where stream is the Command actuator key. An accepted new manual/integration intent increments manualEpoch once and writes cancellation coordination in the same transaction. Before an automatic final claim its stale epoch blocks the old pending action even when the cancel worker has not materialized it. A manual request after the automatic claim reached DISPATCHING sees DEVICE_BUSY and keeps the epoch. The cancellation worker uses the established lock order and only materializes pending actions for the affected actuator, including those without a job. The handoff never acquires a RuleRuntime lock after ActuatorState or rewrites dispatched history. The immutable epoch captured before WAIT still applies afterward. Command 016/019 controls Command state, outcome and resolution, including HTTP precedence and authorized replay; priority never bypasses guards.

## 034-A — failure scope and terminal results

| Classification | Action status, scope and policy |
| --- | --- |
| SUCCEEDED | SUCCEEDED, NONE. Advance one step under fresh guards. |
| FAILED_KNOWN | FAILED, TARGET or ACTION. A new attempt can be declined for OFFLINE/BUSY/MAINTENANCE/capability before send. An authenticated rejection or expiry before dispatch is also known. STOP cancels later BLOCKED actions and ends FAILED. CONTINUE may advance under fresh guards. |
| CANCELLED_GUARD, target | CANCELLED, TARGET. Manual epoch change or an effective lifecycle invalidation cancels pending actions for that target. STOP cancels remaining BLOCKED actions and ends CANCELLED. CONTINUE can advance independent authorized steps. |
| CANCELLED_GUARD, execution | CANCELLED, EXECUTION. Permission/workspace/rule loss stops every pending action, including NOTIFY. |
| CANCELLED_DEADLINE | CANCELLED, EXECUTION. Absolute execution deadline stops progression. Preserve prior results. |
| UNKNOWN | NEEDS_ATTENTION, EXECUTION. A send may have occurred without terminal proof; never auto-resume, undo, or generate a fresh command. |

Persist pending invalidation as CANCELLED_TARGET_UNAVAILABLE with cause; a fresh command guard on the same offline target records DEVICE_OFFLINE as FAILED_KNOWN, with phase captured. Both target and guard provenance must survive the mapping. A NOTIFY render overflow is known MESSAGE_INVALID before the inbox write. Propagated STOP cancellation is represented by CANCELLED_POLICY_STOP on the blocked action, preserving the causal failed/cancelled action for aggregation. Global cancellation carries its global cause. UNKNOWN leaves unreleased successors ineligible, including after late resolution.

At terminal CAS choose NEEDS_ATTENTION for UNKNOWN, then CANCELLED for global guard/deadline. For STOP select the causal failed/cancelled action and exclude POLICY_PROPAGATION rows from choosing the execution outcome. CONTINUE with successes and any known failure or target cancellation is PARTIAL. Without successes, any known failure gives FAILED and a timeline of only target cancellations gives CANCELLED. All actions succeeded gives SUCCEEDED. Persist the winning reason and its action index. For mixed failures and target cancellations use the known failure as the reason when either qualifies in the winning class. Within the same class use the earliest action index. Successful execution leaves both terminal fields null. Retain prior results and release quota once.

A result received at or after Command expiresAt is late even when the watchdog has yet to execute. Atomically settle TIMED_OUT/UNKNOWN before appending late evidence. FEAT019 may update resolutionStatus to DEVICE_CONFIRMED_LATE or record ACKNOWLEDGED_UNKNOWN with actor/time/note. A timely result that wins the terminal CAS makes the timeout a no-op. A committed UNKNOWN remains NEEDS_ATTENTION when Command resolution later improves. History carries lateEvidence through the linked FEAT019 Command projection and keeps the action outcome and summary intact. The canonical Command schema at the integration reference is `57ed7779008940b7cddf315b99f1c9092a4fe900:contracts/schemas/command/command.v1.json`.

## Verification boundary

| Task | Fixture coverage | Runtime evidence still required |
| --- | --- | --- |
| 028-A | CT-WAIT-002, RC-WAIT-001/002/003/006 and shared target/phase vectors for RC-WAIT-004/005 | DB/lease races, WAIT restart and single durable NOTIFY. |
| 031-A | RC-AUTHRUN-001–004 | Transaction races and every actual publisher's final-claim-to-send window. |
| 034-A | RC-FAIL-001–006 | Real result ledger and CAS/timeout, late evidence and one quota release. |
| 033-A shared dependency | RC-PRIO-002/003/005 vocabulary, manual vs DISPATCHING, revoke before final claim and target-specific WAIT | Full 033-A mapping/outbox details, RC-PRIO-001 lock-order proof, RC-PRIO-004 016 HTTP precedence/replay vectors and integrated 033-B onward. |

G1 scope here is the schema, static checks and expected synthetic decisions. Database transactions, real dispatch and workload acceptance require their owning runtime tests.
