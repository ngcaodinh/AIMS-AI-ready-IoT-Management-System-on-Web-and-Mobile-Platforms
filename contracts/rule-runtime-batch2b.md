# Batch 2B runtime and provider contract

FEAT-TN-031–038 use the existing action-runtime, manual-override, Command final-attempt, and Batch 3 read contracts. The integrated lab can explicitly enable the Batch 2B HTTP and private realtime routes.

## Predecessors

| Surface | Pin and dependency |
| --- | --- |
| Batch 1 | Migration 0036 owns the Command final-attempt boundary and terminal ledger. An automation intent carries its action lease generation and actuator epoch to the final claim. |
| Batch 2A | Integration baseline `716ea23a63bf9e191941b716c0c3ad7538372ce1`, including the rule editor and dry run. Source admission uses the Batch 2A snapshot and commits the source receipt with its execution decision. |
| Batch 3 | Migrations 0043–0044 supply Event and push diagnostic provenance and immutable push binding. The Batch 3 inbox read contract provides the recipient-only GET and mark-read routes. |

Batch 2B owns 0053–0057. Migration 0054 requires the 0031 commit wake and 0043 Event provenance. Push obligations require 0042–0044. Batch 2A reserves 0045–0049, including 0047 for device suspend.

## NOTIFY source decision

- FEAT023 and the immutable SQL publication schema allow at most one `NOTIFY` action per revision. Its published action fields are `id`, `type`, and `message`. The Rule producer records `RULE_NOTIFICATION` with fixed `WARNING`, the implementation default selected from FEAT037 §8.2. Drafts and priority supply no severity or recipient. ADR-002 DEC-04 continues to govern the shared Event severity vocabulary and Notification union.
- The producer includes that severity in the immutable creation digest with rendered text and scoped source identity. The rate diagnostic keeps its explicit WARNING policy under FEAT036. Other producers keep their own typed severity.
- Action runtime v1 describes `executionId:actionId` as the Event/Inbox episode. FEAT037 §8.3 defines the producer episode as `RULE:{workspaceId}:{ruleVersionId}:{triggerEpisodeId}`. The former is the action receipt, which proves an idempotent retry of the same action. The latter owns Event uniqueness. A retry with equal immutable digest and action identity returns the original Event/Inbox. A different payload for the same Event key is `EPISODE_CONFLICT`, including conflicting actions under the same trigger. A second NOTIFY in one published version remains invalid. Clear retains this key, and a genuinely new source episode gets a new key.
- Event mutation uses current device access if a device is present and otherwise requires the current rule owner. ACK emits only realtime. Resolve freezes webhook targets for `event.resolved`. Event handling never changes the source threshold episode or Inbox `readAt`.

## Wire compatibility

- [Execution history OpenAPI](openapi/rule-executions.v1.json) and [execution history schema](schemas/rule/execution-history.v1.json) add two authenticated reads. The keyset is signed for a specific actor, workspace, rule, authorization epochs and filter window. Detail contains frozen inputs and a committed timeline. The execution revision also fences updates, including late evidence.
- `POST /api/v1/rules/{id}/run` accepts JSON `{"versionId":"…"}` or `{}` and an `Idempotency-Key`. Successful admission returns 202 with status `ADMITTED`, `executionId`, `versionId`, `triggerId`, and `correlationId`. A skipped decision returns 202 with status `SKIPPED` and `reasonCode`. Retry the same operation with the same key and body when the commit result is unknown.
- Event ACK and resolve use the [Event mutation OpenAPI](openapi/event-mutations.v1.json), and inbox reads and mark-read use [workspace reads](openapi/batch3-workspace-reads.v1.json). The occurrence envelope ID is distinct from the stable Event or Notification ID. The [realtime schema](schemas/rule/batch2b-realtime.v1.json) and [fixtures](fixtures/rule/batch2b-runtime.v1.json) define payloads for `EXECUTION`, `EVENT`, and `NOTIFICATION` subscriptions. Clients should refetch the scoped resource after subscription acknowledgement or reconnect.
- An inbox can also subscribe to `NOTIFICATION_FEED` with its authenticated user UUID as `resourceId`. The feed can discover newly created notifications and emits the same `notification.created` and `notification.updated` frames with the actual Notification UUID. The server checks current recipient and notification visibility before every frame.

## Verification commands

- Run the domain suite with `cargo test --offline --locked -p iot-domain --test batch2b_runtime` from `backend`.
- Run shared fixtures with `python -B -m unittest discover -s contracts/tests -p 'test_*.py'`.
- Run the disposable HTTP and PostgreSQL fixture with `python -B ops/database/run_rule_draft_http_fixture.py <http_rule_draft test binary> --batch2b`. The fixture exercises RunNow replay, 20 distinct busy decisions while WAIT holds a slot, WAIT restart, Event production, execution history visibility, recipient-only read, and idempotent ACK/resolve state transitions.
