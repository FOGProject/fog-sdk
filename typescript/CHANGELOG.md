# Changelog: @fogproject/sdk (TypeScript, API v2)

FOG API v2 is stable. FOG adds to it, and does not remove or change what is
there. This package follows [semantic versioning](https://semver.org).

## 1.0.0

The first stable version, for the API v2 of FOG 1.9.

### Breaks

- `cleanBootEntries` of an image is 0, 1 or 2. It was true or false.
- `isDefault` of a module is true or false. It was a number.
- The create and the delete of a module are gone. FOG has a fixed list of
  modules.

### Added

- Images: change the capture engine (preview, start, retry, cancel), and create
  an image from one edition of a WIM file.
- Hardware models: read and set the firmware minimums.

## 0.1.0-preview.1

First version. It follows
[the v2 client contract](https://github.com/FOGProject/fog-sdk/blob/main/docs/v2-client-contract.md).

- One client object. A `fog_` token, or OAuth client credentials.
- Retries on 429, 503 and connection errors. A POST carries an
  `Idempotency-Key`.
- One loop over all pages of a list.
- One error class for each family of FOG error codes.
- `If-Match` and `modify()` for safe changes.
- Webhook signature check.
- Webhooks, boot PINs, agent tokens and agent sign-ups. An operation that
  answers with a secret takes an `Idempotency-Key`. A FOG older than
  1.9.0-beta.1897 refuses the key.

Fixed before the first publish:

- A header with other bytes than ASCII, a `Location` that cannot be parsed, or a body that cannot be decoded keeps the status of the answer, and is not a connection error.
- The cause of a connection error is the name, the code and the redacted text of the failure, not the error of the fetch.
- A secret of any length is redacted. If the redaction fails, the whole text is `[redacted]`.
- A timeout above 300 s is honored, and needs the optional peer `undici`. A time limit of the library is a `FogTimeoutError`.
- A blank or empty `ifMatch` or `ifNoneMatch`, or such a header, is an error. Nothing is sent.
- During an early token refresh, other calls use the token that is still valid and do not wait.
- Optional options accept `undefined` under `exactOptionalPropertyTypes`.
- An error answer or a redirect whose body is cut off or too slow keeps its status. It is not a connection error.
- A `null` `ifMatch` or `ifNoneMatch` is an error. It was sent as the text `null`.
- The etag of a result is the `etag` of the body, and the `ETag` header only when the body has none. `modify()` sends it, so it works behind a web server that compresses answers.
- `modify()` takes out the `etag` that the change was given. Another `etag` raises.
- A page of a list has `extra`: the other fields of the answer.
