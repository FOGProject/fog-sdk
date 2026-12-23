# Changelog: @fogproject/sdk (TypeScript, API v2)

This package is a preview. FOG API v2 can change, and so can this package.

## 0.1.0-preview.1 (not published yet)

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
  answers with a secret takes no `Idempotency-Key`.
