# fogsdk-v2

Python client for the FOG Project API v2. It needs FOG 1.9.

Python 3.10 or later. The one dependency is `httpx`. Every time is in seconds.

To install it:

```sh
pip install fogsdk-v2
```

To install it from a checkout of this repository:

```sh
git clone https://github.com/FOGProject/fog-sdk
pip install ./fog-sdk/python-v2
```

## Sign in

```python
from fogsdk_v2 import ClientCredentials, FogClient, StaticToken

# A fog_ token from the API tab of a user:
fog = FogClient("https://fog.example.com/fog", StaticToken(token))

# Or OAuth client credentials:
fog = FogClient("https://fog.example.com/fog", ClientCredentials(client_id, client_secret))

# Or from FOG_SDK_SERVER and FOG_SDK_TOKEN:
with FogClient() as from_environment:
    ...
```

One client can serve several threads. An object with a `get_token(context)`
method is a credential too.

Make a new client, and a new `ClientCredentials`, after a fork. The old ones
raise in the child process.

## Use

```python
# List. Pages are read when they are needed.
for host in fog.hosts.list(filter={"name": {"like": "lab*"}}, sort=["name"]):
    print(host["name"])

# Get. The result has data, etag, request_id, status and headers.
read = fog.hosts.get(5)
print(read.data["name"], read.etag)

# Create.
created = fog.hosts.create({"name": "lab01", "macs": ["00:11:22:33:44:55"]})

# Modify: reads the object, and sends what the function returns if nobody
# changed the object in between.
fog.hosts.modify(5, lambda h: {"description": h["description"] + "!"})

# Start a task.
fog.hosts.start_task(5, {"taskTypeId": 1})
```

`replace`, `patch` and `delete` take `if_match` (not the delete of a boot PIN or an
agent token), and `get` takes
`if_none_match`. `fog.resource("/ext/widgets")` reaches a plugin resource, and
`fog.request(method, path)` reaches any v2 path. The types of the objects are in
`fogsdk_v2.types`.

An `if_match` that is `None` is not given: no `If-Match` is sent, and nothing
guards the write. A blank one raises. The `etag` of a result is the one in the
body, or the `ETag` header when FOG sends none in the body. A list entry has an
`etag` only when FOG sends one in the body. If it has none, get the object first.

A call that gets no answer is sent again, twice by default. A POST has an
`Idempotency-Key`, so the server does the work once.

## Operations that answer with a secret

| Method | Secret field |
|---|---|
| `fog.webhooks.create(body)` | `secret` |
| `fog.webhooks.rotate_secret(id)` | `secret` |
| `fog.boot_pins.create(body)` | `pin` |
| `fog.agent_tokens.create(body)` | `token` |

The server shows the secret once. These calls send an `Idempotency-Key`. A lost
answer is asked for again with the same key, and FOG gives the same secret for
24 hours. A FOG older than 1.9.0-beta.1897 refuses the key (422
`idempotency.key_refused`): there, turn it off with `idempotency_key=False`. A call
without a key is not sent again: check what the server holds, then decide.
`repr()` of the data shows the field as
`[redacted]`. `json.dumps` and `dict(data)` hold it.

The other operations for agents are `fog.agent_tokens.list()` and `delete(id)`,
`fog.agent_enrollments.list()`, `approve(id)` and `deny(id)`,
`fog.hosts.remove_agent_seat(id, {"os": os})` and `fog.boot_pins.delete(id)`.

A PATCH that timed out can still reach FOG. Send `if_match`, or use `modify()`,
when another write can follow.

`close()` ends every call at once, but the background thread of a request
already sent can stay until its `timeout`. After a timeout, a server that sends
its answer headers a few bytes at a time can keep a thread busy until the
headers end.

## Errors

```python
from fogsdk_v2 import FogApiError, FogConnectionError, FogNotFoundError

try:
    fog.hosts.get(5)
except FogNotFoundError:
    print("no such host")
except FogApiError as error:
    print(error.status, error.code, error.detail, error.errors, error.request_id)
except FogConnectionError:
    print("no answer")
```

A failed POST has `error.idempotency_key`. Give it again as
`idempotency_key=` to resume the call. Ctrl+C in a POST carries it too.

## A task conflict

`start_task` with `"reportTaskConflicts": True` raises a `FogConflictError` with
the code `task.active_conflict` when a task is in the way. The confirmation of
each one is in the body, at `conflicts[].actions.cancelConfirmation`. Show the
task to the user, and cancel it only after the user agrees:

```python
import json

from fogsdk_v2 import FogConflictError


def start_or_cancel(host_id: int) -> None:
    try:
        fog.hosts.start_task(host_id, {"taskTypeId": 1, "reportTaskConflicts": True})
    except FogConflictError as error:
        if error.code != "task.active_conflict":
            raise
        for conflict in json.loads(error.body).get("conflicts", []):
            # Absent when you may not cancel.
            confirmation = conflict["actions"].get("cancelConfirmation")
            if confirmation:
                fog.tasks.cancel(conflict["existingTask"]["id"], task_confirmation=confirmation)
```

A `task_confirmation` that is `None` is not given: no `FOG-Task-Confirmation` is
sent, and the cancel runs without the check. A blank one raises. A client that
was generated from a FOG document without task conflicts does not have
`task_confirmation`.

## Webhooks

```python
from fogsdk_v2 import FogWebhookSignatureError, is_known_event, verify_webhook


def receive(raw_body: bytes, headers: dict[str, str]) -> int:
    try:
        event = verify_webhook(raw_body, headers, webhook_secret)
    except FogWebhookSignatureError:
        return 400
    if is_known_event(event) and event["type"] == "host.created":
        print(event["data"]["hostId"])
    return 204
```

Pass the bytes as they arrived, not a parsed and printed copy. The event types
are the bodies of a webhook with `apiVersion: v2`.

## A custom CA and a proxy

`FogClient(..., ca=Path("ca.pem").read_text())` trusts a CA as well as the usual
ones. No option turns verification off. Python 3.13 and later refuse a server
certificate that has no Authority Key Identifier.

The proxy variables of the environment (`HTTPS_PROXY`, `NO_PROXY`) are used for
https, through a tunnel. They are not used with `allow_http=True`: the proxy
would read the token.

The rules every FOG v2 client follows are in
[`docs/v2-client-contract.md`](https://github.com/FOGProject/fog-sdk/blob/main/docs/v2-client-contract.md).

## Develop

```sh
node ../spec/generators/v2/generate.mjs --lang py  # rewrite src/fogsdk_v2/_generated
pip install -e '.[dev]'
pytest                                             # no mock server, no Node
ruff check . && ruff format --check . && mypy && pyright
(cd ../spec/tools/prism && SCARF_ANALYTICS=false npm ci)  # Node 24.18 or later
pytest -m prism
pytest -m live tests/live                          # against ../ci/scratch-fog/up
```
