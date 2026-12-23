# Contributing to fog-sdk

Thanks for considering a contribution.

This repository follows the FOG Project's general contribution guidelines. Read
those first: https://github.com/FOGProject/fogproject/blob/master/CONTRIBUTING.md

What follows is only what is different about this repo.

## What this repo is

`fog-sdk` owns three things:

1. **`spec/`** — the pinned snapshot of FOG's OpenAPI document, its provenance
   record, the overlay, and the generator configuration.
2. **The generated clients** — for v1, PowerShell (AutoRest) and Python
   (openapi-generator); for v2, TypeScript (`typescript/`), Python (`python-v2/`)
   and PowerShell (`pwsh-v2/`) from `spec/generators/v2/`, with its output
   committed.
3. **The hand-written credential and authentication layer** the generated
   clients cannot produce for themselves.

`FogApi` builds on this SDK. It is a consumer, not a co-owner.

## The generated code is not committed

Generated client output is gitignored. Only the generator configuration, build
scripts, and hand-written code are tracked. Do not commit generated output, and
do not hand-edit it — a regeneration will discard the edit.

If generated output is wrong, the fix is almost always in the OpenAPI document
upstream in `FOGProject/fogproject`, not in a post-processing step here. Several
defects found while building this SDK were document defects that would have
broken any generator.

**The v2 output is the exception: it is committed**, under
`typescript/src/generated/`, `python-v2/src/fogsdk_v2/_generated/` and
`pwsh-v2/generated/`, with the manifest `pwsh-v2/FogSdk.V2.psd1`. The v2
generator is ours, small and has no dependency, so a review can see what a new
document changes in the public types. Regenerate with
`node spec/generators/v2/generate.mjs` and commit the result. It names a file in
these folders that it does not write, removes nothing, and exits 1. Never
hand-edit the output. See [ADR 0001](docs/adr/0001-v2-clients-follow-commercial-sdk-conventions.md).

## Naming: everything exports `Fg`

Every cmdlet this SDK exports — generated or hand-written — uses the `Fg` noun
prefix: `Get-FgHost`, `Connect-FgServer`.

This is deliberate and not negotiable in a PR. The SDK must never collide with
`Get-FogHost` in `FogApi` or in a user's own integration. Two modules cannot both
export one name, and `DefaultCommandPrefix` cannot rename binary cmdlets, so
there is no way to resolve a collision at import time. The prefix is the only
defence and it is fixed at generation.

## Credentials

The rules in this section are for the v1 clients, which send one Bearer token.

The v2 clients (TypeScript first) follow
[`docs/v2-client-contract.md`](docs/v2-client-contract.md) instead. There a
client can also get OAuth client credentials tokens from
`/api/v1/oauth/token` and refresh them (CR-3 to CR-7).

Changes touching the credential layer need to hold these, and there are tests
asserting each:

- No secret reaches the pipeline, a log, or `-Debug` output.
- **Bearer only.** The SDK is generated from the v1 document and cannot describe
  a 1.5 server, so it does not carry the legacy `fog-api-token` +
  `fog-user-token` pair. Those headers still work against a FOG server, which
  deprecated them on 2026-12-21 — FogApi serves those users. Do not add a second credential
  shape here without changing the Python contract to match.
- Bearer goes on the wire **raw**, not base64. The legacy headers are base64
  and bearer is not; a server-side test pins the distinction, because hex is
  itself valid base64 and the two would otherwise be indistinguishable.
- Windows Credential Manager writes use `CRED_PERSIST_LOCAL_MACHINE`, never
  `ENTERPRISE`.
- Nothing prompts in a non-interactive session. A prompt there does not fail, it
  hangs until something kills it.
- Every cmdlet the SDK exports is `Verb-Fg*`, hand-written ones included.

## Continuous integration

`.github/workflows/ci.yml` runs on every pull request. Its last job, `ci`,
passes only when all the others do, so a branch rule needs that one name.

| Job | What fails it |
|---|---|
| Pins and generated v2 code | A pinned document that differs from what the pinned FOG commit writes, or v2 code that differs from what the generator writes |
| TypeScript | A test on Linux or Windows, or an operation that the Prism mock refuses |
| Python | The same, on the oldest and the newest Python; also a lint or type error, or a wheel that does not import |
| PowerShell | The same, on PowerShell 7 and on Windows PowerShell 5.1; also a PSScriptAnalyzer finding |
| Live test | A client that does not work against the scratch FOG in `ci/scratch-fog` |
| v1 PowerShell, v1 Python | A generation or compile error, or a public name that differs from `spec/generators/surface.txt` or `python/surface.txt` |
| v1 credential layer | A test on Linux, Windows or macOS, with the keyring of that system. PowerShell and Python must read each other's token |

It publishes nothing and has no secret. A new v2 client adds its own job and
its own live test.

## Licensing

This repo is MIT. Every source file must carry a licence header, and no file may
be copied from a source without an explicit licence — attribution is not a
licence. P/Invoke declarations transcribed from Microsoft's published API
documentation are fine; cite the documentation page in the header.

Note the generator emits Microsoft-copyright runtime code and its own
`license.txt` into the scaffold. Those headers are retained verbatim.
