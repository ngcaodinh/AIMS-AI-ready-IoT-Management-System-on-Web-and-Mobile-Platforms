# Command dispatch work v1

This internal shape is exercised by the owned FEAT016/018/033 fixture. It does not grant runtime roles or enable a production dispatcher.

| Field | Value |
| --- | --- |
| Event type | `COMMAND_DISPATCH_REQUESTED` |
| Event key within a workspace | `COMMAND_DISPATCH_REQUESTED:<canonical commandId>` |
| Payload schema version | `1` |
| Payload | Exactly `{commandId,correlationId}`, both UUIDs |
| Consumption | `COMMAND_DISPATCH`, initially `PENDING` with generation `0` |

The event and consumption are created in the successful admission transaction. The event carries no authority or command parameters. The authorized claimant reloads them from the Command, the current actor and device fences, and the protected clock source. The allocator consumes the work once in the same transaction as moving that immutable admission to DISPATCHING and creating its final-attempt row. Work completion records the committed claim. Device delivery and application are tracked separately. A claimant that sees a previously completed work item or a committed attempt does not receive another send grant. An unknown final-claim response never permits a retry to send. This fixture scope stages one manual Command per authenticated actor/device, rechecks the actor's admission audit session, and uses the exact scoped issuer/boot/connection proof.

Clock maximum age and uncertainty come from the installed authority policy. Positive numerical values in the fixture apply to that fixture only. Live transport, publisher revalidation at socket delivery, real uncertain-COMMIT and installed role/restore policy are separate qualification.
