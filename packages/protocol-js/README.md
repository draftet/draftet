# protocol-js

TypeScript protocol types and helpers for operation transactions.

This package has no HTTP or WebSocket code.

## Example

```ts
import { blockPointer, nowMs, type SubmitTransactionsPayload } from "protocol-js"

const payload: SubmitTransactionsPayload = {
  requestId: crypto.randomUUID(),
  workspaceId,
  actorId,
  transactions: [
    {
      clientCommitTimeMs: nowMs(),
      operations: [
        {
          command: "set",
          pointer: blockPointer(blockId, workspaceId),
          path: [],
          args: {
            id: blockId,
            type: "text",
            alive: true,
            children: [],
            properties: {},
          },
        },
      ],
    },
  ],
}
```
