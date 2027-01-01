# @fogproject/sdk

TypeScript client for the FOG Project API v2. It needs FOG 1.9.

Node 20.18.1 or later. ESM only. No runtime dependencies. Every time is in
seconds.

To install it:

```sh
npm install @fogproject/sdk
```

To build it from a checkout of this repository:

```sh
git clone https://github.com/FOGProject/fog-sdk
cd fog-sdk/typescript && npm ci && npm run build
```

```ts
import { FogClient, StaticToken } from '@fogproject/sdk';

const fog = new FogClient({
  baseUrl: 'https://fog.example.com/fog',
  credential: new StaticToken(process.env.FOG_TOKEN!),
});

for await (const host of fog.hosts.list({ filter: { name: { like: 'lab*' } }, sort: ['name'] })) {
  console.log(host.name);
}

const host = await fog.hosts.get(5); // data, etag, requestId, status, headers
await fog.hosts.patch(5, { description: 'x' }, { ifMatch: host.etag });
await fog.hosts.modify(5, (h) => ({ description: h.description + '!' }));
await fog.hosts.startTask(5, { taskTypeId: 1 });
await fog.webhooks.test(3);
```

An `ifMatch` that is `undefined` is not given: no `If-Match` is sent, and nothing
guards the write. A `null` or a blank one raises. The `etag` of a result is the
one in the body, or the `ETag` header when FOG sends none in the body. A list
entry has an `etag` only when FOG sends one in the body. If it has none, get the
object first.

## A task conflict

`startTask` with `reportTaskConflicts: true` raises a `FogConflictError` with the
code `task.active_conflict` when a task is in the way. The confirmation of each
one is in the body, at `conflicts[].actions.cancelConfirmation`. Show the task to
the user, and cancel it only after the user agrees:

```ts
try {
  await fog.hosts.startTask(5, { taskTypeId: 1, reportTaskConflicts: true });
} catch (error) {
  if (!(error instanceof FogConflictError) || error.code !== 'task.active_conflict') throw error;
  for (const { existingTask, actions } of JSON.parse(error.body).conflicts ?? []) {
    const taskConfirmation = actions.cancelConfirmation; // absent when you may not cancel
    if (taskConfirmation) await fog.tasks.cancel(existingTask.id, { taskConfirmation });
  }
}
```

A `taskConfirmation` that is `undefined` is not given: no
`FOG-Task-Confirmation` is sent, and the cancel runs without the check. A `null`
or a blank one raises. A client that was generated from a FOG document without
task conflicts does not have these options in its types.

`ClientCredentials(clientId, clientSecret, scope?)` is the other credential.
`fog.resource('/ext/widgets')` reaches a plugin resource, and
`fog.request(method, path, options)` reaches any v2 path.
`verifyWebhook(rawBody, headers, secrets)` checks a delivery and returns a
`FogEvent`. `isKnownEvent(event)` narrows it, so a check of `event.type` gives
the type of that event. The event types are the bodies of a webhook with
`apiVersion: v2`.

## Operations that answer with a secret

| Method | Secret field |
|---|---|
| `fog.webhooks.create(body)` | `secret` |
| `fog.webhooks.rotateSecret(id)` | `secret` |
| `fog.bootPins.create(body)` | `pin` |
| `fog.agentTokens.create(body)` | `token` |

The server shows the secret once. These calls send an `Idempotency-Key`. A lost
answer is asked for again with the same key, and FOG gives the same secret for
24 hours. A FOG older than 1.9.0-beta.1897 refuses the key (422
`idempotency.key_refused`): there, turn it off with `idempotencyKey: false`. A call
without a key is not sent again: check what the server holds, then decide.
The field is not enumerable: `console.log` shows it
as `[redacted]`, and `console.dir` and `console.table` leave it out.
`data.secret` and `JSON.stringify` give it. A spread copy (`{ ...data }`),
`Object.keys` and `structuredClone` do not.

The other operations for agents are `fog.agentTokens.list()` and `delete(id)`,
`fog.agentEnrollments.list()`, `approve(id)` and `deny(id)`,
`fog.hosts.removeAgentSeat(id, { os })` and `fog.bootPins.delete(id)`.

`timeout` is in seconds, for one attempt. A PATCH that timed out can still reach
FOG. Send `ifMatch`, or use `modify()`, when another write can follow.
The delete of a boot PIN and an agent token takes no `ifMatch`.

The rules every FOG v2 client follows are in
[`docs/v2-client-contract.md`](https://github.com/FOGProject/fog-sdk/blob/main/docs/v2-client-contract.md).

## A custom CA, a connect timeout or a long timeout

Node's built-in `fetch` takes none of these. Install the optional peer `undici` 7 (the
tested line); it is loaded only when `ca` or `connectTimeout` is set, or a timeout is above
300 seconds, which is the limit of the built-in `fetch`. There is no option to turn
certificate verification off.

## Develop

```sh
node ../spec/generators/v2/generate.mjs          # rewrite src/generated
node ../spec/generators/v2/generate.mjs --check  # fail if it is stale
npm ci
npm test                                          # no mock server
(cd ../spec/tools/prism && SCARF_ANALYTICS=false npm ci)  # the mock server, Node 24.18 or later
npm run test:prism
```
