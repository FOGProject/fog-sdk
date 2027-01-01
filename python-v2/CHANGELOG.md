# Changelog: fogsdk-v2 (Python, API v2)

FOG API v2 is stable. FOG adds to it, and does not remove or change what is
there. This package follows [semantic versioning](https://semver.org).

### Next version

- A part of an object that a PUT replaces has its own method, such as the
  actions. It takes `if_match` when the API does.
- The client can read a paged list that belongs to one object. The id of that
  object comes first: `list(id, ...)`.
- An action with an optional body takes it as the keyword `body`. A call without
  one does not change.
- The cancel of a task takes `task_confirmation` when the API does. It sends the
  header `FOG-Task-Confirmation`. A call without one does not change.

## 1.0.0

The first stable version, for the API v2 of FOG 1.9.

### Breaks

- These are true or false. They were a number: `protected` of an image and a
  snapin, `isDebug` of a task, `isDefault` of a module, and `default` of a PXE
  menu option.
- `success` and `failure` of an iPXE entry are true or false. They were text.
- `cleanBootEntries` of an image and `diskSelect` of a task are 0, 1 or 2. They
  were true or false.
- The filters of all these fields changed in the same way.
- FOG has a fixed list of modules. You cannot create or delete one, or change
  its `name`, `shortName` or `description`. The type `ModuleCreate` is gone.
- A replace (PUT) needs more fields: `wimFastStartupOff` for an image,
  `allowRemotePull` for a snapin, `shutdown` for a hardware model, and `order`
  and `conditions` for a hardware model rule.

### Added

- Images: change the imaging engine (preview, start, retry, cancel), and create
  an image from one edition of a WIM file. `dataState` says whether an image
  waits for data, and `captureFacts` describes its last capture.
- Hardware models: read and set the firmware minimums.

## 0.1.0a1

First version. It follows
[the v2 client contract](https://github.com/FOGProject/fog-sdk/blob/main/docs/v2-client-contract.md).

- One client object. A `fog_` token, or OAuth client credentials.
- Retries on 429, 503 and connection errors. A POST carries an
  `Idempotency-Key`.
- One loop over all pages of a list.
- One error class for each family of FOG error codes.
- `if_match` and `modify()` for safe changes.
- Webhook signature check.
- Webhooks, boot PINs, agent tokens and agent sign-ups. An operation that
  answers with a secret takes an `Idempotency-Key`. A FOG older than
  1.9.0-beta.1897 refuses the key.

Fixed before the first publish:

- A header with other bytes than ASCII, a `Location` that cannot be parsed, or a body that cannot be decoded keeps the status of the answer, and is not a connection error.
- The cause of a connection error is the name, the code and the redacted text of the failure, not the error of httpx.
- A blank or empty `if_match` or `if_none_match`, or such a header, is an error. Nothing is sent.
- During an early token refresh, other calls use the token that is still valid and do not wait.
- `dataclasses.asdict()` and `astuple()` work on a result with a one-time secret.
- An error answer or a redirect whose body is cut off or too slow keeps its status. It is not a connection error.
- A secret with a quote or a backslash is redacted in the quoted text of a failure too.
- The etag of a result is the `etag` of the body, and the `ETag` header only when the body has none. `modify()` sends it, so it works behind a web server that compresses answers.
- `modify()` takes out the `etag` that the change was given. Another `etag` raises.
- A page of a list has `extra`: the other fields of the answer.
