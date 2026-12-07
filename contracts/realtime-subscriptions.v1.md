# Batch 1 realtime subscriptions v1

Applies to FEAT-TN-067 M3 §8.4, FEAT-TN-042 §8.3 and FEAT-TN-043 §8.3/§8.5. The deployed first-text-frame ticket retains its authorization, Origin, expiry and single-consume checks. FEAT-TN-067 §8.4 describes query-ticket validation before HTTP 101. The deployed upgrade authorizes the ticket in the first frame after HTTP 101 and before any application ACK or data. QA should exercise the deployed ticket cases and record the transport discrepancy in acceptance. [Ticket contract fixture](fixtures/auth/realtime-ticket-scenarios.json)

1. Obtain a fresh ticket with an empty `POST /api/v1/realtime/tickets` and the existing session, `X-Workspace-Id` and Web CSRF requirements. The deployed response is HTTP 201 with `{ticket,expiresAt}`.
2. Upgrade `/api/v1/realtime` without a query. Send the raw lower-case 64-hex ticket as the first text frame. The server answers with plain text `AUTHENTICATED`.
3. Send a JSON text message and wait for the matching subscription ACK before refetching the resources under the same session/workspace generation.

```json
{"type":"subscribe","requestId":"visible-1","resources":[{"resourceType":"DEVICE","resourceId":"00000000-0000-4000-8000-000000000201"}]}
{"type":"subscribe.ack","requestId":"visible-1","resources":[{"resourceType":"DEVICE","resourceId":"00000000-0000-4000-8000-000000000201"}]}
```

- `unsubscribe` has the same fields and returns `unsubscribe.ack`. ACK echoes the request ID and ordered resource list. Resource IDs are UUIDs other than nil. A request ID is 1–64 printable non-space ASCII bytes. A client frame is at most 8 KiB. A batch has 1–64 unique resource pairs, with at most 64 active pairs per socket. Additional fields and resource types are invalid.
- `subscribe` adds to the active set. The whole batch must pass current read authorization before the server registers it and sends ACK. `DASHBOARD` requires the dashboard owner. `DEVICE` requires a current workspace admin or device owner. `COMMAND` applies the same policy to that command's device. Subscribe to each tracked command ID explicitly, including IDs returned by read-only intent lookup after an ambiguous admission. `unsubscribe` removes the listed pairs and accepts a pair that is already absent. Repeating a valid operation is set-idempotent.
- Bad input returns `{"type":"error","requestId":null,"code":"INVALID_SUBSCRIPTION"}` with the request ID when the frame parses and the ID is valid. Unknown, foreign and unreadable resources use the same `RESOURCE_NOT_FOUND` response, with no resource details. An error leaves the active set intact. Expired or revoked authorization, binary input, unavailable delivery, or a detected gap closes the socket. The policy close code is 1008. A write timeout or transport failure can end the connection without a close frame.

Providers with the Batch 2B capability extend the resource allowlist with private execution history, Event and Notification selectors. The recipient feed uses the same ticket and subscription lifecycle. [Batch 2B selectors and payloads](rule-runtime-batch2b.md#wire-compatibility)

All committed invalidations use `{eventId,type,workspaceId,resourceId,revision,occurredAt,data}`. The workspace comes from the verified ticket. The server matches the resource pair and rechecks current authorization before delivery. Newly added pairs receive their events after ACK. A dashboard owner can receive a committed deletion invalidation for the retained tombstone.

| Event | Subscription and revision | Data |
| --- | --- | --- |
| `config.updated` | `DASHBOARD` ID, positive dashboard revision on updates and deletions | `{resourceType:"DASHBOARD",changeKind:"UPDATED"\|"DELETED"}` |
| `device.updated` | `DEVICE` ID, positive metadata revision | `{resourceType:"DEVICE",changeKind:"UPDATED",changedFields:[...]}` with field names `name`, `room`, `tags` |
| `device.presence.changed` | `DEVICE` ID, positive presence version | [Presence v1](schemas/device/device-presence-event.v1.json) |
| `telemetry.stored` | `DEVICE` ID, `revision:null` | `{}`. Dedupe by occurrence ID. Refetch the affected latest/history views. The committed 013 event supplies `receivedAt` and has no stream revision. FEAT-TN-010 §8.5 describes invalidation when a revision is unavailable. |
| `command.updated` | `COMMAND` ID, positive command revision | `{deviceId}` |

The server reads live notifications from the transactional outbox. Stable occurrence IDs come from committed rows. The feed has no cursor, replay or exactly-once guarantee. A fresh socket starts with an empty subscription set. After reconnect or a workspace switch, obtain a fresh ticket, subscribe and wait for matching ACK, then refetch the authoritative scoped snapshots. Ignore old-generation frames and coalesce invalidations observed during GET. Compare revisions only within the same event stream and resource. A pre-ACK snapshot does not satisfy the 042/043 action gate. Reconcile ambiguous commands with scoped GETs and retain existing mutation gates.

Migration `0031_realtime_outbox.sql` installs the notification trigger and restricted projection. `device.updated` uses the existing metadata outbox and `config.updated` uses the 0030 CAS producer. The adapter recognizes the Batch 1 telemetry and command contracts and FEAT-TN-009 presence projection. Product delivery for those streams depends on admitted committed producers and their runtime gates. Fixture delivery does not satisfy live-board, MQTT ingress or integrated 067/042/043 acceptance.
