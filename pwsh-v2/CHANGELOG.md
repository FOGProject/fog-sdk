# Changelog: FogSdk.V2 (PowerShell, API v2)

This module is a preview. FOG API v2 can change, and so can this module.

## 0.1.0-alpha1 (not published yet)

First version. It follows
[the v2 client contract](https://github.com/FOGProject/fog-sdk/blob/main/docs/v2-client-contract.md).

- `Connect-FgV2Server` with a `fog_` token, OAuth client credentials or a
  script block.
- Retries on 429, 503 and connection errors. A POST carries an
  `Idempotency-Key`.
- List cmdlets read all pages.
- One error class for each family of FOG error codes.
- `-IfMatch` and `Edit-FgV2<Noun>` for safe changes.
- Webhook signature check.
- Webhooks, boot PINs, agent tokens and agent sign-ups. An operation that
  answers with a secret takes an `Idempotency-Key`. A FOG older than
  1.9.0-beta.1897 refuses the key.

Fixed before the first publish:

- A blank or empty `-IfMatch` or `-IfNoneMatch`, or such a header, is an error. Nothing is sent.
- A POST with `-NoIdempotencyKey` sets `LastIdempotencyKey` to `$null`.
- During an early token refresh, other calls use the token that is still valid and do not wait.
- If the redaction of an error fails, the whole text is `[redacted]`.
- An error answer or a redirect whose body is cut off or too slow keeps its status. It is not a connection error.
- The etag of a result is the `etag` of the body, and the `ETag` header only when the body has none. `Edit-FgV2<Noun>` sends it, so it works behind a web server that compresses answers.
- `Edit-FgV2<Noun>` takes out the `etag` that the change was given. Another `etag` raises.
- A page of `-ByPage` has `Extra`: the other fields of the answer.
