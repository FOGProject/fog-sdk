# ADR 0001: The v2 clients follow commercial SDK conventions

Status: accepted, 2026-12-22.

## Context

FOG serves two versions of its REST API. `/api/v1` is frozen. `/api/v2` is a
preview until the maintainer freezes it, and its document is OpenAPI 3.1.

Users of a FOG SDK also use SDKs from Stripe, OpenAI, Cloudflare, Microsoft
Graph and Azure. Those SDKs behave alike: one client object, safe retries,
iterators over pages, typed errors. A FOG client that behaves differently costs
its users time.

Two facts limit how the clients can be generated:

- AutoRest is deprecated since 2026-07-01
  ([Azure/autorest#5175](https://github.com/Azure/autorest/issues/5175)), and
  its OpenAPI 3.1 request is closed as not planned
  ([#3727](https://github.com/Azure/autorest/issues/3727)). It cannot read the
  v2 document.
- No generator we studied covers PowerShell, Python and TypeScript from
  OpenAPI 3.1 with retries, OAuth client credentials and open enums.

## Decision

### Structure

1. Each v2 client has a hand-written **core** and a generated **resource
   layer**. The core holds transport, credentials, retries, paging, errors and
   webhooks. The two never share a file.
2. One generator in this repo reads the pinned v2 document and writes the
   resource layer of all three languages. Names and behavior stay equal because
   they have one source.
3. The served document stays generator-neutral. Naming, paging and retry rules
   for generation live in `spec/generators/v2.config.json`, never in an
   extension key in the document. The `x-fog-*` keys describe the server.
4. The v1 clients keep AutoRest and openapi-generator at pinned versions. v1 is
   frozen, so a frozen tool is enough.
5. v2 ships as its own packages beside v1: PowerShell `FogSdk.V2` with the noun
   prefix `FgV2`, Python `fogsdk-v2` (import `fogsdk_v2`), TypeScript
   `@fogproject/sdk`. A user can load v1 and v2 together. Microsoft Graph does
   the same with its Beta module.
6. The SDK version is independent of the FOG version. Every v2 package carries
   a prerelease version and the word "preview" until v2 is frozen.
7. **The generated v2 code is committed.** v1 output stays uncommitted. The v2
   generator is ours, small and has no dependency, so its output is stable. A
   review then shows what a new document changes in the public types, a client
   builds without running the generator, and `--check` fails when the two
   differ.
8. The numbers the rules use live in the generator configuration, so the three
   cores read them and cannot drift apart.

### Behavior

[`docs/v2-client-contract.md`](../v2-client-contract.md) lists every rule with
an id. A client passes only when each id has a test.

| Convention | Source | FOG default |
|---|---|---|
| One client object, options set once, overrides per call | [Stripe](https://github.com/stripe/stripe-python), [OpenAI](https://github.com/openai/openai-python), [Azure](https://azure.github.io/azure-sdk/general_design.html) | Same |
| Credential providers behind one interface | Azure, [Kiota](https://learn.microsoft.com/en-us/openapi/kiota/middleware) | `fog_` token; OAuth client credentials |
| Early token refresh | Azure (300 s), OpenAI (at most half the lifetime) | `min(300 s, lifetime / 2)` before expiry |
| Two retries, exponential backoff with jitter | OpenAI, [Cloudflare](https://github.com/cloudflare/cloudflare-python) | `min(0.5 * 2^n, 8)` s, less up to 25% |
| Retry on 429, 503 and connection errors | [AIP-194](https://google.aip.dev/194) retries only what is known to be safe | Those only |
| Honor `Retry-After` | OpenAI | Up to 120 s. A longer value raises the error |
| A key on every POST, the same on each attempt | Stripe, [AIP-4235](https://google.aip.dev/client-libraries/4235) | UUID v4. No key, no retry |
| Iterate items, fetch pages on demand | [AIP-4233](https://google.aip.dev/client-libraries/4233), [AIP-158](https://google.aip.dev/158), Azure | Follow `page.nextCursor` until it is null |
| Typed errors with a stable machine code | [AIP-193](https://google.aip.dev/193), Stripe, RFC 9457 | One class for each `code` family |
| Unknown enum values never fail | [Azure Python](https://azure.github.io/azure-sdk/python_design.html), [Speakeasy](https://www.speakeasy.com/docs) | Open enums; unknown fields are kept |
| ETag and `If-Match` helpers | [AIP-154](https://google.aip.dev/154), Azure | Get, change, write with `If-Match` |
| Webhook check with several signatures | [Stripe](https://github.com/stripe/stripe-node/blob/master/src/Webhooks.ts), [Standard Webhooks](https://github.com/standard-webhooks/standard-webhooks/blob/main/spec/standard-webhooks.md) | 300 s in both directions; any match passes |
| `User-Agent` | Azure | `[app ]fog-sdk-<lang>/<version> <runtime>/<version> (<os>)` |

Stainless and Speakeasy were studied through the SDKs they generate
(Cloudflare and OpenAI; Mistral).

### Where FOG differs, on purpose

- **A POST without an `Idempotency-Key` is never retried.** OpenAI and Kiota
  retry it. A FOG POST can start an imaging task, which overwrites a disk.
- **A POST can carry no key.** Where the document lists no `Idempotency-Key`
  header, the server refuses one. A FOG older than 1.9.0-beta.1897 did so where
  the answer holds a secret; the pinned document has no such POST. Such a POST
  is sent again only after a 429, or a 503 with `Retry-After`.
- **500, 502 and 504 are not retried.** The references retry them. FOG answers
  503 when a retry is safe.
- **No telemetry.** A FOG server is often on a closed network.
- **A custom CA is an option, and there is no option to skip verification.**
  Many FOG servers use their own CA. Skipping the check would expose the token.

## Alternatives

| Alternative | Why not |
|---|---|
| AutoRest for v2, from a document converted to 3.0 | A deprecated tool under a new client. Retries and typed errors would still be hand-written |
| openapi-generator for all three | Its 3.1 support is beta, its Python enums reject unknown values, and Python and PowerShell have no client credentials flow |
| Kiota | No released PowerShell target; TypeScript is a preview; no `deepObject` |
| `@hey-api/openapi-ts` for TypeScript | Good, but one language only. Its serializer throws on the nested filter |
| Speakeasy or Stainless | Commercial hosted tools. No PowerShell target |

## Consequences

- FOG owns a generator. It must stay small: resources and types only. Anything
  with behavior belongs in the core.
- A new resource in the document needs no hand work in any client.
- The core exists three times. The contract and its ids keep the three equal.
