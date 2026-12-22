# v2 client contract

Every v2 client meets every rule here. Each rule has an id, and each client has
at least one test that names the id. `docs/adr/0001` gives the reasons.

Names below are in TypeScript style. Python uses `snake_case`. PowerShell uses
parameters and `Verb-FgV2Noun`.

**Every time is in seconds**, and may have a fraction. **Every number in these
rules** (waits, limits, tolerances, the codes that act) is in
`spec/generators/v2.config.json` under `rules`. The generator writes them into
each client, so a client never repeats one by hand.

## Client

- **CL-1** One client object holds: `baseUrl`, `credential`, `timeout`,
  `connectTimeout`, `maxRetries`, `ca`, `appId`. It is set up once. A number
  that is set (`timeout`, `connectTimeout`, `maxRetries`, `tolerance`) must be
  finite and 0 or more; anything else raises `FogError`.
- **CL-2** `baseUrl` is the FOG web root (`https://fog.example.com/fog`). The
  client adds `/api/v2`. There is no default server.
- **CL-3** A `baseUrl` that is not `https` is refused, unless the caller sets
  `allowHttp`. The server refuses credentials over HTTP by default.
- **CL-4** `FOG_SDK_SERVER` and `FOG_SDK_TOKEN` fill a missing server and token.
- **CL-5** Defaults: 60 s for a request, 10 s to connect.
- **CL-6** Each call can override the timeout, `maxRetries` and extra
  headers, and can be canceled the way the language does it. A cancel also ends
  a wait before a retry and a wait for a token. A caller's `Authorization`
  header never replaces the credential's.
- **CL-7** `User-Agent` is `[appId ]fog-sdk-<lang>/<version> <runtime>/<version> (<os>)`.
- **CL-8** `request(method, path, options)` reaches any v2 path with the same
  credentials, retries and errors. The path starts with one `/`. A path with a
  control character, a backslash, a query or a fragment raises, and so does a
  path whose **parsed** URL is not under `<baseUrl>/api/v2/`. A GET or HEAD with
  a body, and a binary value inside a JSON body, raise before anything is sent.
- **CL-9** A redirect is never followed. It raises `FogConnectionError`: the
  token would go with it.
- **CL-10** A custom CA adds to the trust. No option turns verification off.
- **CL-11** The client object, its logs and its errors never show a credential.

## Credentials

- **CR-1** A credential is an interface with one operation: give the token for
  this request.
- **CR-2** `StaticToken` sends a `fog_` token as `Authorization: Bearer`, as is.
- **CR-3** `ClientCredentials(clientId, clientSecret, scope?)` posts to
  `<baseUrl>/api/v1/oauth/token`, form encoded, with HTTP Basic (RFC 6749). The
  id and the secret are form-encoded before Base64 (section 2.3.1).
- **CR-4** It refreshes `min(300 s, expires_in / 2)` before the token expires.
  The lifetime counts from when the token was asked for. `expires_in` may be a
  numeric string; with none, the token is kept until a 401. When an early
  refresh fails and the held token has not expired and was not refused, the
  held token is used. After a refused client (CR-7) there is no other refresh
  until the token expires.
- **CR-5** Calls at the same time share one refresh. One caller's cancel does
  not stop it for the others, and a late 401 on an old token does not throw the
  new one away.
- **CR-6** A 401 `auth.token_expired`, `auth.token_revoked` or
  `auth.token_invalid` gets one new token and one more attempt. A static token
  gets none.
- **CR-7** The token endpoint answers RFC 6749 errors, not problem documents.
  They raise `FogAuthenticationError` with `error` as the code. The token
  request follows RT-1 to RT-3 (429 `rate_limit.exceeded`, 503, connection
  errors), with the client's `maxRetries`. `invalid_client` and
  `rate_limit.auth_failures` are never retried: failures count toward the
  server's lockout.

## Retries

- **RT-1** Retried: 429, 503 and connection errors, a timeout included.
  Nothing else is, except RT-6. A DELETE that was sent again after a connection
  error and then answers 404 counts as deleted. A 404 on the first attempt
  raises.
- **RT-2** Two retries by default. The wait is `min(0.5 * 2^n, 8)` s, less a
  random part of up to 25%.
- **RT-3** `Retry-After` replaces the wait: digits (seconds) or an HTTP date
  (IMF-fixdate). Anything else, and a date that is not in the future, falls
  back to the RT-2 wait. Above 120 s the client raises the error and does not
  wait.
- **RT-4** A POST gets a UUID v4 `Idempotency-Key`. Every attempt sends the
  same key and the same bytes. The caller can give the key, or turn it off.
- **RT-5** A POST without a key is never retried.
- **RT-6** 409 `idempotency.in_progress` is retried: the first attempt still
  runs.
- **RT-7** 429 `rate_limit.auth_failures` is never retried.
- **RT-8** The caller can set the retry count to 0.

## Lists

- **PG-1** `list()` gives an iterator over items. It reads the next page when
  the caller needs it.
- **PG-2** It follows `page.nextCursor` until that is null. A short or empty
  page is not the end. A `nextCursor` equal to the cursor just sent raises
  `FogError`: the list would never end.
- **PG-3** `byPage()` gives the pages, with `total` and the cursors.
- **PG-4** Every page of one list sends the same filter, sort, fields and limit.
- **PG-5** `filter` takes `{name: 'x'}` for equal and `{id: {gt: 5}}` for an
  operator, and sends `filter[name]=x` and `filter[id][gt]=5`. A value is a
  string, a finite number or a boolean, or a non-empty map of operator to one of
  those. Any other value (a list, a date, null, an empty map) raises, in
  `resource()` and `request()` too. A filter is never dropped: the list would
  match more rows.
- **PG-6** `fields` and `sort` are sent as one comma list.

## Errors

- **ER-1** `FogError` is the base. `FogConnectionError` and its subclass
  `FogTimeoutError` mean there was no answer. `FogApiError` means there was one.
- **ER-2** `FogApiError` carries `status`, `code`, `title`, `detail`,
  `errors[]`, `requestId`, `retryAfter`, the headers and the raw body. The
  request's token is removed from the body and the headers. Every `FogError`
  from a POST carries the `idempotencyKey` that was sent, so a caller can resume
  with the same key.
- **ER-3** `requestId` is the `FOG-Request-Id` header, or the end of
  `instance` when the header is missing.
- **ER-4** The class comes from the family of `code`:

  | Code | Class |
  |---|---|
  | `auth.*` with 401 | `FogAuthenticationError` |
  | `auth.*` with 403 | `FogPermissionError` |
  | `*.not_found` | `FogNotFoundError` |
  | `validation.*` | `FogValidationError` |
  | `request.precondition_failed` | `FogPreconditionFailedError` |
  | `request.conflict`, `resource.duplicate`, `imagetransfer.*` | `FogConflictError` |
  | `idempotency.*` | `FogIdempotencyError` |
  | `rate_limit.*` | `FogRateLimitError` |
  | `server.*`, `webhook.*` | `FogServerError` |
  | `request.*`, the rest | `FogRequestError` |
  | `plugin.*` | `FogPluginError` |

- **ER-5** An unknown code, or an answer that is no problem document (a proxy's
  HTML page), gives a class from the status, and never a parse error.

## Data

- **DT-1** A field or an enum value the client does not know is kept, not
  refused.
- **DT-2** A result gives its `etag`, `requestId`, status and headers.
- **DT-3** `replace`, `patch` and `delete` take `ifMatch`. `get` takes
  `ifNoneMatch`, and a 304 gives "not changed", not an error.
- **DT-4** `modify(id, change)` reads the object, calls `change`, and patches
  with `If-Match`. On a 412 it reads the object again. If the object already
  holds every value the patch sent, that is success (the PATCH was saved and its
  answer was lost). Otherwise it raises `FogPreconditionFailedError`, or calls
  `change` on the new read when the caller asked for new tries (default 0).
  When an answer was lost, `change` is called again only if every field the
  patch sent still reads as before, so `change` never runs on top of its own
  write.
- **DT-5** `update` helpers send only fields the document calls writable.

A typed object has every property: the server sends them all. A list or a get
with `fields` gives a type whose properties, `id` apart, may be missing.

## Webhooks

- **WH-1** `verifyWebhook(rawBody, headers, secrets, {tolerance = 300})` checks
  HMAC-SHA256 over `<X-FOG-Timestamp>.<X-FOG-Delivery>.<raw body>`, the body
  as the bytes that arrived.
- **WH-2** `X-FOG-Signature` holds one or more `v1=<hex>` parts split by
  commas. Any part that matches any given secret passes. Unknown versions are
  skipped. An empty secret is not a key.
- **WH-3** Every compare takes constant time, and a match does not stop the
  others.
- **WH-4** A timestamp that is not digits, or more than the tolerance in the
  past or the future, fails.
- **WH-5** It returns the parsed event, typed from the document's `webhooks`
  (a type the client does not know is still returned, DT-1). A failure raises
  `FogWebhookSignatureError`, which says which check failed and never the
  expected signature.

## Packages

- **PK-1** The package version is the SDK's own, and is a prerelease.
- **PK-2** The package text and the first import say "preview". The import says
  it once, in the language's own warning channel, and can be silenced.
- **PK-3** The Python package ships `py.typed`; the TypeScript package ships
  its types.
