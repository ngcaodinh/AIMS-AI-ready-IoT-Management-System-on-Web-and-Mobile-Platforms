# Batch 2B runtime and provider contract

FEAT-TN-031–038 use the existing action-runtime, manual-override, Command final-attempt, and Batch 3 read contracts. Execution and Event mutation routes are limited to the integrated lab composition pending provider verification.

## Predecessors

| Surface | Pin and dependency |
| --- | --- |
| Base | `1c389aa18b1dfd6f92b87f3e47bf04949bca7418` |
| Batch 1 | `a7d96d5c2402d5552cab1a1f48a43425f04ad5e4` for 0036 and issuer-backed manual admission, final command claim, terminal ledger and MQTT. The migration check used successor `556fa5de4c3ff4838cebb4d993d07b0d46496667`. Automation requires its own current action/lease proof before the shared 0036 final-attempt boundary. |
| Batch 2A | `de0743cb1c6c76803d3e6146a265a57694aab47c` for 0037–0038 and known source-decision evidence. `f07e8033d8efd982df0a68243e244d789d1e6568` adds inactive publication and dry-run replay. TRUE returns `RequiresAdmission` while the source transaction rolls back. Batch 2B must compose both decisions in one transaction before committing the source lease; a second independent writer is unsafe. |
| Batch 3 | PR #36 QA pin `c36cca0fc1e1e45b0e2b7bdfd9c9c0fa1fd8fdd4`, including 0043 Event and push diagnostic provenance and 0044 immutable push binding snapshot. Recipient READ and active-device/session guards are shared. QA 536 reproduced 404 on both FEAT035 reads and both FEAT038 Event mutation routes. |

0053–0055 are the initial Batch 2B migrations. 0054 requires the 0031 transaction-commit wake function and 0043 Event provenance. Its push writer additionally requires 0042–0044. The Batch 2A lane owns 0045–0049.

## NOTIFY source decision

- FEAT023 and the immutable SQL publication schema allow at most one `NOTIFY` action per revision. Its published action fields are `id`, `type`, and `message`. The Rule producer records `RULE_NOTIFICATION` with fixed `WARNING`, the implementation default selected from FEAT037 §8.2. Drafts and priority supply no severity or recipient. ADR-002 DEC-04 continues to govern the shared Event severity vocabulary and Notification union.
- The producer includes that severity in the immutable creation digest with rendered text and scoped source identity. The rate diagnostic keeps its explicit WARNING policy under FEAT036. Other producers keep their own typed severity.
- Action runtime v1 describes `executionId:actionId` as the Event/Inbox episode. FEAT037 §8.3 defines the producer episode as `RULE:{workspaceId}:{ruleVersionId}:{triggerEpisodeId}`. The former is the action receipt, which proves an idempotent retry of the same action. The latter owns Event uniqueness. A retry with equal immutable digest and action identity returns the original Event/Inbox. A different payload for the same Event key is `EPISODE_CONFLICT`, including conflicting actions under the same trigger. A second NOTIFY in one published version remains invalid. Clear retains this key, and a genuinely new source episode gets a new key.
- Event mutation uses current device access if a device is present and otherwise requires the current rule owner. ACK emits only realtime. Resolve freezes webhook targets for `event.resolved`. Event handling never changes the source threshold episode or Inbox `readAt`.

## Wire compatibility

- [Execution history OpenAPI](openapi/rule-executions.v1.json) and [execution history schema](schemas/rule/execution-history.v1.json) add two authenticated reads. The keyset is signed for a specific actor, workspace, rule, authorization epochs and filter window. Detail contains frozen inputs and a committed timeline. The execution revision also fences updates, including late evidence.
- [Event mutation OpenAPI at the Batch 3 pin](https://github.com/ngcaodinh/AIMS-AI-ready-IoT-Management-System-on-Web-and-Mobile-Platforms/blob/c36cca0fc1e1e45b0e2b7bdfd9c9c0fa1fd8fdd4/contracts/openapi/event-mutations.v1.json) remains the HTTP response contract. The occurrence envelope ID is distinct from the stable Event or Notification ID. The [realtime schema](schemas/rule/batch2b-realtime.v1.json) and [fixtures](fixtures/rule/batch2b-runtime.v1.json) pin payload and audience cases.

## Bounded checkout verification

- `cargo check --offline --locked --jobs 1 --features integrated-lab --lib` passed. The staged admission and Event producer still report unused code until their source hooks are connected.
- `cargo test --offline --locked --jobs 1 -p iot-domain --test batch2b_runtime` passed 6 of 6. `python -B -m unittest discover -s contracts/tests -p 'test_*.py'` passed 85 of 85.
- Owned PostgreSQL 17.11 applied 44 migrations in numeric order, including 0045–0047, replayed all 16 predecessor and candidate migrations without ledger or catalog drift, and prepared 57 adapter SQL statements against that schema. Container removal was verified. This exercised migration and query preparation. Live HTTP authorization, source/lease settlement, concurrent action and Event production, and scoped socket delivery still require provider evidence.
- The demo scope is Batch 1 PR #37, Batch 2A, and Batch 3 PR #36. The Batch 2B candidate remains local. Its runtime source hooks, automation final claim, and realtime consumer wiring remain open.
