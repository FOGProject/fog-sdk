# fog-sdk

Generated API clients for [FOG Project](https://fogproject.org), plus the
hand-written layer they need: PowerShell and Python for API v1, and TypeScript
([`typescript/`](typescript/README.md), `@fogproject/sdk`), Python
([`python-v2/`](python-v2/README.md), `fogsdk-v2`) and PowerShell
([`pwsh-v2/`](pwsh-v2/README.md), `FogSdk.V2`) for the v2 preview.

> **Status: under construction.** Nothing here is published yet.

## The clients

| Client | Language | API | State | Install (not published yet) |
|---|---|---|---|---|
| [`FogSdk`](pwsh/PACKAGE.md) | PowerShell | v1 | 0.2.0 | `Install-PSResource FogSdk` (not published yet) |
| [`fogsdk`](python/PACKAGE.md) | Python | v1 | 0.2.0 | `pip install fogsdk` (not published yet) |
| [`FogSdk.V2`](pwsh-v2/README.md) | PowerShell | v2 | preview | `Install-PSResource FogSdk.V2 -Prerelease` (not published yet) |
| [`fogsdk-v2`](python-v2/README.md) | Python | v2 | preview | `pip install --pre fogsdk-v2` (not published yet) |
| [`@fogproject/sdk`](typescript/README.md) | TypeScript | v2 | preview | `npm install @fogproject/sdk@preview` (not published yet) |

`./make.sh --client <name> --target Package` writes the package of a client into
`dist/`. The names are `pwsh`, `python`, `pwsh-v2`, `python-v2` and
`typescript`. It does not publish. See [`docs/publishing.md`](docs/publishing.md).

## Reference designs

The v2 clients follow the conventions of commercial SDKs.
[ADR 0001](docs/adr/0001-v2-clients-follow-commercial-sdk-conventions.md) says
which, and why:

- [Azure SDK guidelines](https://azure.github.io/azure-sdk/general_introduction.html)
- [Google API Improvement Proposals](https://google.aip.dev/general)
- [Stainless](https://www.stainless.com) and
  [Speakeasy](https://www.speakeasy.com/docs), studied through the SDKs they
  generate
- [Kiota](https://learn.microsoft.com/en-us/openapi/kiota/overview)

## What this is

FOG serves its own OpenAPI document from `/fog/api/v1/system/openapi`,
describing the routes and models *that server* exposes — including any a plugin
has added. This repo pins a snapshot of that document and generates clients from
it.

```
spec/        FOG's OpenAPI document, its provenance, the overlay, generator config
pwsh/        PowerShell client (AutoRest) + the credential layer
python/      Python client (openapi-generator)
```

## What this is not

This is not `FogApi`. [FogApi](https://github.com/darksidemilk/FogApi) is the
friendly, hand-written PowerShell module people actually use day to day —
`Get-FogHost`, `Send-FogImage`, and ~227 workflow functions built on top of a
FOG server. It builds *on* this SDK.

The SDK is the raw generated surface: every operation the server exposes, one
cmdlet each, named mechanically.

## Naming: everything here is `Fg`

Every cmdlet this SDK exports uses the `Fg` noun prefix.

```powershell
Get-FgHost          # SDK: raw, generated, one operation
Get-FogHost         # FogApi: friendly, hand-written
```

That is deliberate. The SDK must be safe to import alongside FogApi, or
alongside your own integration that already defines `Get-FogHost`. Two modules
cannot both export one name, and `DefaultCommandPrefix` does not rename binary
cmdlets — so a collision cannot be resolved at import time. A distinct prefix is
the only defence, and it follows the convention generated SDKs already use:
`Az` for Az, `Mg` for Microsoft Graph.

## Authentication

FOG issues bearer API tokens from a user's API tab. They are `fog_` prefixed,
hashed at rest, shown once, and individually revocable.

```powershell
Connect-FgServer -Server https://fog.example.org -Token (Read-Host -AsSecureString)
```

The token is held as a `SecureString` and stored in the best credential store
your OS provides — Windows Credential Manager, macOS Keychain, or libsecret —
falling back to a permissioned file only where none is available.
`Get-FgConnection` reports which tier is in use and its scope.

Notes that surprise people, all of them intentional server-side behaviour:

The notes below are about the v1 clients. The v2 clients also get
and refresh OAuth tokens from a client id and secret
([`typescript/`](typescript/README.md), [`python-v2/`](python-v2/README.md),
[`pwsh-v2/`](pwsh-v2/README.md)).

- **A token can have scopes and an expiry.** Scopes narrow the token to a
  subset of its owner's permissions. With no scopes, it acts with all of them.
  An expiry is optional unless the server caps token lifetimes.
- **OAuth clients get tokens from `POST /fog/api/v1/oauth/token`** (client
  credentials grant only). A client is bound to an API-only user, names its
  scopes, and its tokens are short-lived (default one hour). There is no refresh
  token: ask for a new one.
- **There is no REST surface to manage tokens or clients.** Create and revoke
  them in the FOG UI, so that one API credential cannot mint another by hand.
- The PowerShell and Python layers here take a bearer token. They do not yet
  request one with a client id and secret.
- `Disconnect-FgServer` clears local state. It does **not** revoke anything.

**This SDK is bearer-only.** The older `fog-api-token` + `fog-user-token`
header pair still works against a FOG server, which deprecated it on
2026-12-21. The SDK is generated from the v1 document and cannot describe a 1.5
server, so carrying a second credential shape would buy nothing.
[FogApi](https://github.com/darksidemilk/FogApi) serves those users.

## Generating

The v2 output is committed (`typescript/src/generated/`,
`python-v2/src/fogsdk_v2/_generated/`, `pwsh-v2/generated/` and
`pwsh-v2/FogSdk.V2.psd1`), so a review shows what a new document changes. Its generator is `spec/generators/v2/`.

The generated v1 output is not committed — it is reproducible from `spec/` and a
pinned generator version. See `spec/generators/README.md` for the build, every
generator limit found, and why each is handled where it is.

## Licence

MIT. See [LICENSE](LICENSE).

The generator emits Microsoft-copyright runtime code and its own `license.txt`
into the scaffold; those headers are retained verbatim. The package ships
`THIRD-PARTY-NOTICES.txt` for that code, and not `license.txt`.
