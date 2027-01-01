# v2 client contract

Every v2 client meets every rule here. Each rule has an id, and each client has
at least one test that names the id. `docs/adr/0001` gives the reasons.

The rules use TypeScript names. [Names by language](#names-by-language) gives
the names for the other languages.

**Every time is in seconds**, and may have a fraction. **Every number in these
rules** (waits, limits, tolerances, the codes that act), except
the id limit in DT-6 and the 8 tokens in CL-11, is in
`spec/generators/v2.config.json` under `rules`. The generator writes them into
each client, so a client never repeats one by hand. The error class tables are
in the same file, as `errorFamilies` and `errorStatuses`.

**Wire names are never translated.** Field names, filter field names, sort
values, header names, error codes and event types are written as the document
writes them, in every language.

"Raise" means raise `FogError`, unless a rule names another class. "Nothing is
sent" means that no request leaves the client.

## Client

- **CL-1** One client object holds: `baseUrl`, `credential`, `timeout`,
  `connectTimeout`, `maxRetries`, `ca`, `appId`, `allowHttp`. It is set up
  once. In a language that can fork, a client and a `ClientCredentials` belong
  to the process that made them. Using one in a child process raises, before any
  lock or connection is touched.
- **CL-2** `baseUrl` is the FOG web root (`https://fog.example.com/fog`).
  Trailing slashes are dropped. The client adds `/api/v2`. There is no default
  server.
- **CL-3** A `baseUrl` that is not `https` raises, unless the caller sets
  `allowHttp`. So does one with a user or a password, or one whose text holds
  `?` or `#`, even with nothing after it.
- **CL-4** `FOG_SDK_SERVER` and `FOG_SDK_TOKEN` fill a missing server and a
  missing credential. An option the caller gives wins. An empty variable counts
  as not set.
- **CL-5** Defaults: 60 s for one attempt, its answer included; 10 s to
  connect. `timeout` and `connectTimeout` must be above 0 and at most
  2147483 s. `maxRetries` must be a whole number, 0 or more. Any other value
  raises, on the client and on a call. A timeout up to the limit is honored in
  full: where a library or a runtime has a shorter limit of its own, the client
  passes it by, or raises an error that says so. A time limit of a library that
  ends an attempt is a `FogTimeoutError`.
- **CL-6** Each call can override `timeout`, `maxRetries` and add headers, and
  can be canceled the way the language does it. A token request uses the
  client's `timeout` and `maxRetries`, not the call's. A cancel also ends a wait
  before a retry and a wait for a token. A cancel raises the language's own
  cancel error, not a `FogError`. A caller's `Authorization` header never
  replaces the credential's.
- **CL-7** `User-Agent` is `[appId ]fog-sdk-<lang>/<version> <runtime>/<version> (<os>)`.
- **CL-8** `request(method, path, options)` reaches any v2 path with the same
  credentials, retries and errors. The query is an option, not part of the
  path. A generic call has no option for a task confirmation: it sends it as a
  plain header, `FOG-Task-Confirmation`. All of these raise, and nothing is sent:
  - a path that does not start with exactly one `/`;
  - a path with a control character, a backslash, `?` or `#`;
  - a path that holds `%2f`, `%5c` or `%00`, in any letter case;
  - a path whose **parsed** URL is not under `<baseUrl>/api/v2/`;
  - a method that is not an HTTP token;
  - a GET or a HEAD with a body;
  - a JSON body that holds, at any depth, a binary value (bytes, a buffer, a
    typed array, a file or blob object), NaN or an infinity. This applies to
    every method of the client, not only `request()`;
  - a JSON body that cannot be written as JSON: a cycle, a BigInt, a function,
    a set, a map or any other such type.
- **CL-9** A redirect (a 3xx other than 304) is never followed and never
  retried. It raises `FogConnectionError`: the token would go with it.
- **CL-10** A custom CA adds to the trust. No option turns verification off.
- **CL-11** The client object, its logs and its errors never show a credential:
  not the token, not the client secret, and not the Basic value made from them.
  In an error, each is replaced with `[redacted]` in the message, the body, the
  headers, the fields and `errors[]`. This holds for the token endpoint and for
  every other request. A credential that keeps a list of the tokens it gave keeps
  the last 8, expired or not, and the current one. Each character of a secret matches as it is, as a JSON
  escape (`\/` and `\u002f` included), percent encoded in any letter case, and a
  space also as `+`. The raw text is redacted, and then every string of the
  parsed JSON again, names included.
  - An error never holds the transport's own error object, which can keep the
    bytes of the request or of the answer. Its cause, when it has one, is a new
    error with that error's name, code and redacted message.
  - On the token endpoint, and on a path whose answer holds a secret (RT-9),
    the message of an HTTP protocol error is not kept: it can repeat a secret
    that the client does not know yet.
  - Redaction never fails the call. When it cannot run, the whole text is
    replaced with `[redacted]`. A secret of any length is redacted.
- **CL-12** `resource(path)` gives `list`, `get`, `create`, `replace`, `patch`,
  `modify` and `delete` for a path the package has no types for, such as
  `/ext/widgets`. `path` starts at `/api/v2` and follows CL-8 on each call. The
  item paths are `<path>/{id}`. The rules of the typed resources apply, but the
  client knows no list of writable or masked fields: `modify` refuses no field
  and treats no field as masked.

## Credentials

- **CR-1** A credential is an interface with one operation: give the token for
  this request. It gets a context: the token endpoint URL, the token the server
  just refused (if any), and a POST that uses the client's trust, `timeout`,
  user agent and retry rules. The context gives no clock. A token that is not
  printable ASCII without spaces raises. A failure of the credential that is
  not a `FogError` is raised as a `FogError` that keeps it as the cause.
  - A token that is missing, empty or not a string raises when `StaticToken` is
    made, and when any credential gives it. An empty client id or secret raises
    when `ClientCredentials` is made.
  - The context's POST redacts from its error answers what **it** sent: the
    `Authorization` value, the Basic password (as sent and form-decoded), and
    each form value named `client_secret`, `refresh_token` or `assertion`. So a
    wrapper around a credential cannot leak them.
- **CR-2** `StaticToken` sends a `fog_` token as `Authorization: Bearer`, as is.
- **CR-3** `ClientCredentials(clientId, clientSecret, scope?)` posts to
  `<baseUrl>/api/v1/oauth/token`, form encoded, with HTTP Basic (RFC 6749). The
  id and the secret are form-encoded before Base64 (section 2.3.1). The body is
  `grant_type=client_credentials`, and `scope` when it is given.
- **CR-4** Token lifetime.
  - The held token is **valid** when it has not expired and the server has not
    refused it.
  - The lifetime counts from the moment the first attempt of that token request
    was sent. `expires_in` is a
    number, or a string of digits with an optional fraction. With none, or with
    anything else, the token is kept until a 401.
  - An **early refresh** starts on the first call at or after
    `expiry - min(300 s, expires_in / 2)`, while the token is still valid. It is
    **one attempt**: no retry and no wait.
  - When an early refresh fails and the held token is still valid, the call
    uses the held token, and the client asks for no new token for 30 s from the
    failure. When the held token expired or was refused in the meantime, by any
    call, the call asks again under the rules for no valid token.
  - With **no valid token**, the token request follows CR-7 in full. A
    caller with no valid token joins a token request that already runs, and
    waits for it.
  - After `invalid_client`, the client sends no token request for 30 s. A call
    in that time that has a valid held token uses it. A call that has none
    raises the same error again.
  - Only a 200 is a success (RFC 6749 section 5.1). Any other answer, another
    2xx included, is an error. The body of another 2xx is not kept.
  - A 200 answer with no `access_token` raises `FogApiError` with status 200.
    Its body is not kept.
  - While an early refresh runs, another caller that has a valid held token
    uses it and does not wait. Only the caller that started the refresh waits.
- **CR-5** Calls at the same time share one token request. One caller's cancel
  does not stop it for the others, and a late 401 on an old token does not
  throw the new one away.
- **CR-6** A 401 `auth.token_expired`, `auth.token_revoked` or
  `auth.token_invalid` marks the token as refused.
  - **The client remembers the refused token**, for every request, a POST
    without a key included. It passes it to the credential on each later token
    request, until the credential gives a different one. A 401 on a token that
    is not the last one the credential gave changes nothing here.
  - A credential does not treat a refused token as valid.
  - The call gets one new token and one more attempt, once. That attempt does
    not count toward `maxRetries`. When the credential gives the same token
    again, the 401 is raised. A static token therefore gets no second attempt.
  - A POST without an `Idempotency-Key` gets no second attempt: it raises its
    401, and the next call gets a new token.
- **CR-7** A token error is one of two shapes, whatever its status:
  - a body with a string `error` (RFC 6749) raises `FogAuthenticationError`,
    with `error` as `code` and `error_description` as `detail`;
  - any other body is read as a problem document and gives its class by ER-4.
    FOG's 429 is one.

  The token request has no `Idempotency-Key` and is retried all the same, under
  RT-1 to RT-3 and RT-8 (429, 503, connection errors), with the client's
  `maxRetries`. `invalid_client` and `rate_limit.auth_failures` are never
  retried: failures count toward the server's lockout.

## Retries

- **RT-1** Retried, for every method (a POST only as RT-5 allows): 429, 503
  and connection errors, a timeout included. Nothing else is, except RT-6 and
  CR-6. **Every connection error counts as "the request
  may have been sent"**, even a refused connection or a failed name lookup. Such
  an error makes the answer **lost** for DT-4 and for this rule: a DELETE that
  was sent again after a lost answer counts as deleted when it answers 404 with
  a code that ends in `.not_found` and is not `route.not_found`. The result
  then has status 404 and no data. Any other 404 raises.
- **RT-2** `maxRetries` is 2 by default and counts all retries of one call. The
  wait before retry `n` (the first is `n = 0`) is `min(0.5 * 2^n, 8)` s, less a
  random part of up to 25%.
- **RT-3** `Retry-After` replaces the wait: digits (seconds) or an HTTP date
  (IMF-fixdate). Anything else, and a date that is not in the future, falls
  back to the RT-2 wait. Above 120 s the client raises the error and does not
  wait.
- **RT-4** A POST gets a UUID v4 `Idempotency-Key`. Every attempt sends the
  same key and the same bytes. The caller can give the key, as the option or as
  a header (the option wins). A given key is 1 to 255 printable ASCII
  characters, with no space at either end. Anything else raises and nothing is sent.
  Turning the option off, and RT-9, are the only ways to send no key.
- **RT-5** A POST without a key is never retried.
- **RT-6** 409 `idempotency.in_progress` is retried: the first attempt still
  runs.
- **RT-7** 429 `rate_limit.auth_failures` is never retried.
- **RT-8** The caller can set the retry count to 0.
- **RT-9** A POST that the document lists no `Idempotency-Key` header on refuses
  one (422 `idempotency.key_refused`). The pinned document has no such POST: the
  operations that answer with a secret take a key too, and the same key gives
  the same secret for 24 hours. A FOG older than 1.9.0-beta.1897 refuses the key
  on them. The client raises that 422, and the caller turns the option off. The
  rule stays for a document that has such a POST. The generator writes the list of their paths into each client, and it
  applies to `request()` and `resource()` too. On such a path:
  - the client makes no key;
  - a key the caller gives, as the option or as a header, raises and nothing is
    sent. Turning the option off raises nothing;
  - a lost connection, a timeout and a 5xx are not retried. A 429 is, and a 503
    only when it has a `Retry-After` the client can read: the server then did
    nothing. RT-7 still applies.

## Lists

- **PG-1** `list()` gives an iterator over items. It reads the next page when
  the caller needs it.
- **PG-2** It follows `page.nextCursor` until that is null. A short or empty
  page is not the end. An answer with no `nextCursor` (missing, not null) is not
  a page, and raises by ER-6. When a `nextCursor` is a cursor that this iteration has
  already sent (the caller's own `cursor` included), the client gives that page
  and then raises instead of asking for it: the list would never end.
- **PG-3** `byPage()` gives the pages: the items, `total`, `nextCursor`,
  `prevCursor`, `requestId`, status and headers. `extra` has every other field
  of the answer, such as the `serverId` of a remote export.
- **PG-4** Every page of one list sends the same filter, sort, fields and limit.
- **PG-5** `filter` takes `{name: 'x'}` for equal and `{id: {gt: 5}}` for an
  operator, and sends `filter[name]=x` and `filter[id][gt]=5`. A caller can also
  write the query key `filter[name]` itself.
  - A value is a string, a finite number or a boolean, or a non-empty map of
    operator to one of those. An operator name that holds `[` or `]` raises. A boolean is sent as
    `true` or `false`. A number
    is sent as JSON writes it.
  - Every other value raises and nothing is sent: a missing value (null or
    undefined), a list, a date object, an empty operator map, and a field name
    that holds `[` or `]`. This applies to both spellings, in typed resources,
    `resource()` and `request()`. A filter is never dropped: the list would
    match more rows.
  - No `filter`, or an empty one (`{}`), means no filter.
  - A date is a string. Which operators a field takes is in its filter type.
- **PG-6** `fields` and `sort` are sent as one comma list. An empty list is not
  sent.

## Errors

- **ER-1** `FogError` is the base. `FogConnectionError` and its subclass
  `FogTimeoutError` mean there was no answer. `FogApiError` means there was one.
- **ER-2** `FogApiError` carries `status`, `code`, `title`, `detail`,
  `errors[]`, `requestId`, `retryAfter`, the headers and the raw body, redacted
  by CL-11. **A POST that fails or is canceled always carries the
  `idempotencyKey` that was sent**, so a caller can resume with the same key.
  This holds for every `FogError` and for the language's cancel error. A POST
  with the key turned off carries none, and so does a call that raises before a
  key is made (invalid arguments).
- **ER-3** `requestId` is the `FOG-Request-Id` header, or the end of
  `instance` (`urn:fog:request:<id>`) when the header is missing.
- **ER-4** The class of an answer is chosen in this order.

  First, the family of `code`. The first row that matches wins. `x.*` matches a
  code that starts with `x.`, and `*.x` one that ends with `.x`.

  | Code | With status | Class |
  |---|---|---|
  | `auth.*` | 401 | `FogAuthenticationError` |
  | `auth.*` | 403 | `FogPermissionError` |
  | `*.not_found` | any | `FogNotFoundError` |
  | `validation.*` | any | `FogValidationError` |
  | `request.precondition_failed` | any | `FogPreconditionFailedError` |
  | `request.conflict` | any | `FogConflictError` |
  | `resource.duplicate` | any | `FogConflictError` |
  | `imagetransfer.*` | any | `FogConflictError` |
  | `snapintransfer.*` | any | `FogConflictError` |
  | `storage_pool.conflict` | any | `FogConflictError` |
  | `storage_pool.invalid` | any | `FogRequestError` |
  | `task.active_conflict` | any | `FogConflictError` |
  | `task.confirmation_changed` | any | `FogConflictError` |
  | `idempotency.*` | any | `FogIdempotencyError` |
  | `rate_limit.*` | any | `FogRateLimitError` |
  | `server.*` | any | `FogServerError` |
  | `webhook.*` | any | `FogServerError` |
  | `*.unavailable` | any | `FogServerError` |
  | `request.*` | any | `FogRequestError` |
  | `plugin.*` | any | `FogPluginError` |

  Second, when no row matches (an `auth.*` code with another status included),
  the status:

  | Status | Class |
  |---|---|
  | 401 | `FogAuthenticationError` |
  | 403 | `FogPermissionError` |
  | 404 | `FogNotFoundError` |
  | 409 | `FogConflictError` |
  | 412 | `FogPreconditionFailedError` |
  | 422 | `FogValidationError` |
  | 429 | `FogRateLimitError` |
  | any other 4xx | `FogRequestError` |
  | any 5xx | `FogServerError` |
  | anything else | `FogApiError` |

- **ER-5** An unknown code, or an answer that is no problem document (a proxy's
  HTML page), gives a class by ER-4, and never a parse error.
- **ER-6** A success answer whose body is not empty and not JSON raises
  `FogApiError` with that status. So does a list answer that is not a page.
- **ER-7** The status of an answer comes first. A header with bytes other than
  ASCII, a `Location` that cannot be parsed, or a body that cannot be decoded (a
  wrong `Content-Encoding`) does not turn an answer with a status into a
  connection error, and causes no retry. An error answer whose body cannot be
  decoded raises by its status, and may have an empty body. A success whose body
  cannot be decoded raises `FogApiError` with that status. A client does not
  read the `Location` of a redirect.
  - A client reads the headers first. When the status is 400 or more and the
    body does not arrive in full (cut off, a bad chunk, or too slow for the
    time of the attempt), the client raises the error of that status. Its body
    is the raw text that arrived, as far as the HTTP library gives it, redacted,
    and it has no code. The client
    retries it only by the rule for that status. This holds on the token
    endpoint too. When such a text ends with the start of a secret, that end is
    redacted.
  - A redirect is refused whatever happens to its body.
  - A 2xx whose body does not arrive in full is a lost connection, or a
    timeout, with the usual retry rules.

## Data

- **DT-1** A field or an enum value the client does not know is kept, not
  refused.
- **DT-2** A result gives its `etag`, `requestId`, status and headers. The
  `etag` is the field `etag` of the body when that is a string that is not empty.
  Else it is the `ETag` header as it arrived: the client never takes off `W/` or
  `-gzip`. A web server that compresses an answer changes the header, and the
  strong compare of FOG then refuses it. No web server changes the body.
- **DT-3** `replace`, `patch` and `delete` take `ifMatch`. `get` takes
  `ifNoneMatch`, and a 304 gives "not changed", not an error. The option wins
  over a header of the caller. An `If-Match` or
  `If-None-Match` that is empty or blank, as the option or as a header, raises
  and nothing is sent: the server reads a blank one as none, so a write would
  have no guard. `null` in TypeScript and PowerShell raises too. A value that
  says "not given" (`undefined` in TypeScript, `None` in Python) sends no
  header. The cancel of a task takes `taskConfirmation`, which is sent as
  `FOG-Task-Confirmation`, by the same rules. The reason for a blank one
  differs: FOG does not read it as none, and answers 409
  `task.confirmation_changed`. It is never a confirmation, so the client raises
  before it sends.
- **DT-4** `modify(id, change, {preconditionRetries})` changes an object safely.
  1. A caller's `If-Match` or `If-None-Match` header, in any letter case,
     raises and nothing is sent: `modify` owns them. Read the object. Call
     `change` with a copy of it.
  2. `change` returns a map of **only the fields to change**. Anything that is
     not a map raises. An `etag` in it that equals the field `etag` of the read
     is taken out: `If-Match` sends the tag already, and the server reads a tag
     in a body as an `If-Match` too. Any other `etag` raises.
  3. An empty map sends nothing. The result is the read of step 1. A field whose
     value is undefined is not in the map. A field set to null is.
  4. A field that is not writable raises. It is not dropped.
  5. A read with no ETag raises. Else send a PATCH with `If-Match`.
  6. On a 412 when **no** earlier attempt of this PATCH lost its answer: while
     new tries remain (`preconditionRetries`, default 0, a whole number), go to
     step 1 again. Else raise `FogPreconditionFailedError`. The client does not
     compare anything.
  7. On a 412 when an earlier attempt of this PATCH **did** lose its answer
     (RT-1; a 429 or a 503 is not a lost answer), `change` is never called
     again, whatever `preconditionRetries` says. The client reads the object
     once (that read has its own retries). If every sent field reads back as sent (equal as JSON values:
     `true` is not `1`, `1` equals `1.0`, key order does not count; a field that
     the read does not have is not equal), the result of that read is
     the result of `modify`. Else raise the 412, and say in its message that the
     change may have been saved. So a value the server normalized (trimmed text,
     the case of a MAC address) raises, and so does a failed read.
  8. A patch that holds a masked or write-only field (`x-fog-sensitive` or
     `writeOnly` in the document) cannot be confirmed: in step 7 the client does
     not read, and raises.
- **DT-5** The writable fields of a resource are the fields of its patch body
  that the object does not mark read-only. Typed request bodies leave read-only
  fields out. The object marks `etag` read-only, so it is in none of them:
  `ifMatch` is the way to give a tag.
- **DT-6** An id is a whole number from 1 to 9007199254740991 (2^53 - 1).
  Anything else raises and nothing is sent.
- **DT-7** A multipart upload takes a map of field name to value. A file is a
  file or blob object, or a pair of a file name and its content
  (`{name, data}`). `data` is a string, bytes (every form the language has) or a
  file or blob object. A list sends the field once for each entry. A string is
  sent as it is, a number or a boolean as JSON writes it. An undefined value is
  not sent. Anything else raises, null and bytes without a name included, and
  nothing is sent. The field names are the
  document's: for snapin files, `snapinFiles` takes one file and `snapinFiles[]`
  takes a list. The document allows one of the two in a call. The typed bodies
  say so, and the client does not check it at run time.

- **DT-8** A field of an answer that holds a secret (`format: password` in the
  document) stays a field of the data, and the text form of the data does not show
  it. The client never writes it to a log. An answer that is not JSON on such a
  path keeps no body in its error. A serializer such as `JSON.stringify`,
  `json.dumps` or `ConvertTo-Json` holds the secret. So does a copy in Python
  and PowerShell. In TypeScript the field is not enumerable, so a spread copy
  does not hold it.

A typed object has every property: the server sends them all. A list or a get
with `fields` gives a type whose properties, `id` apart, may be missing. In rows
that have no `id`, the properties that the document requires are always there.

## Webhooks

- **WH-1** `verifyWebhook(rawBody, headers, secrets, {tolerance = 300, now})`
  checks HMAC-SHA256 over `<X-FOG-Timestamp>.<X-FOG-Delivery>.<raw body>`, the
  body as the bytes that arrived. Header names match in any letter case. Every
  client passes the shared vectors in `spec/fixtures/webhook-vectors.json`.
- **WH-2** `X-FOG-Signature` holds one or more `v1=<hex>` parts split by
  commas. Any part that matches any given secret passes. Unknown versions are
  skipped. An empty secret is not a key.
- **WH-3** Every compare takes constant time, and a match does not stop the
  others.
- **WH-4** `now` is in seconds since the epoch, and by default the current time
  in whole seconds. `tolerance` and `now` must be
  finite and 0 or more. A timestamp that is not digits, or more than the
  tolerance in the past or the future, fails.
- **WH-5** It returns the parsed event, typed from the document's `webhooks`
  (a type the client does not know is still returned, DT-1). A failure raises
  `FogWebhookSignatureError`. Its `reason` names the first check that failed, in
  this order: `headers` (a header is missing), `secret` (no secret was given),
  `timestamp`, `signature`, `body` (the signed body is not JSON). The error
  never holds the expected signature.
- **WH-6** `isKnownEvent(event)` is true when the document names the event's
  `type`. It narrows the type where the language can. The generator writes its
  list.

The event types describe the bodies of a webhook with `apiVersion: v2`, which is
what `create` makes. A webhook with `apiVersion: v1` gets the bodies of the v1
document, and `verifyWebhook` checks its signature the same way.

## Packages

- **PK-1** The package version is the SDK's own. It is a prerelease while the pinned
  document has `x-fog-stability: preview`, and stable when it is `stable`.
- **PK-2** The package text says "preview" while the package is a prerelease.
  The first import says it while the pinned document has
  `x-fog-stability: preview`: once, in the language's own warning channel. Any
  non-empty `FOG_SDK_SILENCE_PREVIEW` silences it. A document that is `stable`
  gives no warning.
- **PK-3** The Python package ships `py.typed`; the TypeScript package ships
  its types.

## Names by language

The behavior is the same. Only the names and the idiom differ.

### TypeScript

Package `@fogproject/sdk`. The names are the ones in the rules.
`new FogClient({...})`; resources such as `fog.storageGroups`; methods `list`,
`get`, `create`, `replace`, `patch`, `modify`, `delete`, one for each action
(`startTask`), and one for each part of an object that has its own path
(`getFirmwareMinimums`). A list that belongs to one object is a resource of its
own, and the id of that object comes first: `fog.storageNodesLogFiles.list(1)`.
Also `verifyWebhook`, `isKnownEvent`. A cancel is an `AbortSignal` in
`options.signal`.

### Python

Package `fogsdk-v2`, import `fogsdk_v2`. A sync client.

- Every method, option and argument name is the TypeScript name in
  `snake_case`: `FogClient(base_url=, credential=, timeout=, connect_timeout=,
  max_retries=, ca=, app_id=, allow_http=)`, `fog.storage_groups`,
  `start_task`, `if_match`, `if_none_match`, `task_confirmation`,
  `idempotency_key` (`False` turns it off), `precondition_retries`, `verify_webhook`, `is_known_event`,
  `by_page()`.
- `StaticToken(token)`, `ClientCredentials(client_id, client_secret, scope=None)`.
  The error classes have the names in ER-4.
- The client is a context manager: `with FogClient(...) as fog:`. Leaving the
  block closes its connections.
- `list()` returns an iterator. The query is keyword arguments: `filter`,
  `fields`, `sort`, `limit`, `cursor`.
- `filter` is a dict: `{"name": {"like": "lab*"}}`. `None` as a filter value
  raises. `None` for the whole argument means not given.
- The sync client has no cancel handle. CL-6 is met by not catching
  `KeyboardInterrupt`; for a POST, the client adds `idempotency_key` to it and
  raises it on.

### PowerShell

Module `FogSdk.V2`, noun prefix `FgV2`.

- `Connect-FgV2Server -BaseUrl`, with `-Token`, or `-ClientId -ClientSecret
  [-Scope]`, or `-CredentialProvider <scriptblock>` (it returns a token); and `-TimeoutSeconds`, `-ConnectTimeoutSeconds`,
  `-MaxRetries`, `-CaCertificate`, `-AppId`, `-AllowHttp`.
- `<Noun>` is the name of the resource's object schema (`Host`). `<Action>` is
  the part of the `operationId` after `_`, or its name in `naming.operations`.
  Python action methods use the same name in `snake_case`.
- One cmdlet for each operation: `Get-FgV2<Noun>` (a list, or one object with
  `-Id`), `New-`, `Set-` (replace), `Update-` (patch), `Edit-` (modify),
  `Remove-`, and `Invoke-FgV2<Noun><Action>`. A part of one object that has its
  own path is `Get-FgV2<Noun><Part> -Id`
  (`Get-FgV2HardwareModelFirmwareMinimums`). A list that belongs to one object
  has the noun of its rows, and the id of that object: `Get-FgV2LogFile -Id`.
  A PUT of a part of an
  object is an `Invoke-` cmdlet. Its `-IfMatch` is the tag of that part, so the
  ETag of a piped object does not fill it.
  `Invoke-FgV2Request` is
  `request()`. `Test-FgV2Webhook` is `verifyWebhook`, `Test-FgV2KnownEvent` is
  `isKnownEvent`.
- A cmdlet writes the object itself to the pipeline, with the note properties
  `ETag` and `RequestId` (DT-2). `Invoke-FgV2Request` writes the whole result:
  data, ETag, request id, status and headers. A 304 writes an object with
  `NotModified = $true`.
- A list cmdlet streams the items of every page and takes `-First` (PG-1,
  PG-3): no page is asked for after the last item that is needed. It takes
  `-Filter` (a hashtable), `-Fields`, `-Sort`, `-Limit`, `-Cursor`, and
  `-ByPage` to write pages. An operation that takes no filter, fields or sort
  gives a cmdlet without that option.
- `Edit-FgV2<Noun> -Id <n> -Change { param($current) @{ description = 'x' } }`
  takes a script block that returns a hashtable, and `-PreconditionRetries`.
- Other options: `-IfMatch`, `-IfNoneMatch`, `-TaskConfirmation`,
  `-IdempotencyKey`, `-NoIdempotencyKey`, `-TimeoutSeconds`, `-MaxRetries`, `-Header`.
- An error is a terminating error whose exception has the class name in ER-4.
- The connection has `LastIdempotencyKey`, the key of the last `POST`, to resume
  with after Ctrl+C. A `POST` that sends no key sets it to `$null`.
