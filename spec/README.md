# `spec/` — the machine-readable half of FogApi

FogApi's cmdlets used to be written one at a time, because someone needed one.
That produced a rich `host` family and nothing at all for the other forty-odd
FOG object classes. This directory is how the rest gets written: from FOG's own
description of itself, rather than from someone reading PHP and transcribing
field names.

It also makes the planned Python and bash ports *emitters* rather than
reimplementations. There is one spec and one set of naming rules; each language
renders them its own way.

## What is here

```
spec/
├── openapi/
│   ├── fog-v1.json        FOG's v1 OpenAPI document. Generated. Never edited.
│   └── PROVENANCE.json    Which commit it came from, with a hash and counts.
├── overlay/
│   └── fog-api-overlay.json   FogApi's decisions. Hand-maintained. Small.
├── fog-api-spec.json      The two resolved together. Generated. What emitters read.
└── tools/
    ├── dump-openapi.php          Produces the snapshot from a fogproject checkout.
    ├── check-pins                Dumps the pinned commit again and compares.
    ├── update-pins               Pins the newest FOG development commit.
    ├── check-document.mjs        Does the v2 generator know what a FOG change adds?
    ├── propose-pins              Opens the pull request of the nightly job.
    ├── Build-FogApiSpec.ps1      snapshot + overlay -> fog-api-spec.json
    ├── check-spec                Builds fog-api-spec.json again and compares.
    ├── New-FogApiFunctionFile.ps1   The PowerShell emitter.
    └── Get-FogApiCoverage.ps1    Writes docs/ApiCoverage.md.
```

The split between the two inputs is the whole design. The snapshot is
everything a server can tell us and we should never retype: every path, method,
field, SQL-derived type, string length, enum, required flag, and the permission
each operation needs. The overlay is everything a server cannot know: what
FogApi calls things, which operations earn a typed cmdlet, which functions are
hand-written and must stay that way, and where FOG 1.5 differs.

## Where the snapshot comes from

FOG serves the v1 document at `GET {webroot}/api/v1/system/openapi`. It is
OpenAPI 3.1. The server also has a 3.0 form of it, which its API page reads at
`/api/v1/system/openapi/ui`. AutoRest and openapi-generator are fed the 3.0
form.

It is built **per request**, on purpose: `Route::$validClasses` and the
sensitive-field lists are both mutated at runtime by plugin hooks, so a file
generated at build time would omit every class a plugin contributes. That is
right for a server and wrong for a code generator — generating cmdlets has to be
reproducible from a commit, reviewable as a diff, and possible on a machine with
no FOG server on it.

So the snapshot is produced by `tools/dump-openapi.php`, which calls the
document builder directly against a checkout. It starts FOG with the checkout's
own test harness (`tests/lib/fog-test-harness.php`) and its fake database, as
fogproject's own OpenAPI tests do. The output depends only on the commit and the
options.

```bash
php spec/tools/dump-openapi.php \
    --web /path/to/fogproject/packages/web \
    --api v1 \
    --version <FOG version> \
    --out spec/openapi/fog-v1.json

spec/tools/check-pins /path/to/fogproject   # exit 1 when a pin differs
```

`<FOG version>` is the version the commit itself carries. In the fogproject
checkout, `.githooks/lib/fog-version.sh working-1.9 head` prints it. Without
`head` it prints the version of the next commit.

`--api v2` writes the v2 document, and `--api v1 --oas 3.0` writes the 3.0 form.

**PSR-4 checkouts only.** An older fogproject layout has no v1 document. The 1.5
deltas are hand-recorded in the overlay's `fifteen` block.

## Regenerating

Each night, the workflow `spec update` does steps 1 and 2 with the newest
`working-*` branch of fogproject. When the API changed, it opens one pull request
to `dev` and keeps it up to date. It never publishes.

The pull request merges itself when its checks are green. It waits for a person
when an operation, a schema or a name of a v1 client went away, when the overlay
needs a decision, when the generator has other warnings, or after a commit of a
person on its branch. What a person does then:

1. Read the lists in the pull request. A removed operation, or a name that went
   away from a v1 client, can break users. The job writes the two files with
   these names, `spec/generators/surface.txt` and `python/surface.txt`.
2. If the overlay needs a decision, the pull request says which. Push it to the
   same branch. The job then leaves that branch alone.
3. Merge the pull request.

After each merge, also one without a person:

- Raise the version of each client that changed, and publish it. See
  [`docs/publishing.md`](../docs/publishing.md).

A pull request of fogproject that changes the v2 document runs
`spec/tools/check-document.mjs` of `dev`. The check does not block the merge. It
is red in two cases:

- The v2 generator refuses a new item.
- A new operation or field does not reach a client.

Teach `spec/generators/v2` here and merge that to `dev`. Then run the check
again. A gap that is merged stops the nightly job.

If a v1 build stops on changed generator warnings, the job is red and opens no
pull request. Run `spec/tools/update-pins` on a branch of your own and read the
warnings. Then accept them with
`pwsh spec/generators/Invoke-FogApiGeneration.ps1 -UpdateWarningBaseline`, and
say why in the commit.

Order matters — each step reads the previous one's output.

```powershell
# 1. Only when tracking a newer fogproject commit. Pins both documents and
#    writes PROVENANCE.json and the v2 code. It does step 2 also.
spec/tools/update-pins

# 2. After changing either input.
spec/tools/check-spec --write

# Steps 3 and 4 run in the FogApi repo. There, step 2 is
# ./spec/tools/Build-FogApiSpec.ps1.

# 3. Emit cmdlets. Omit -Class for everything the spec specifies.
./spec/tools/New-FogApiFunctionFile.ps1 -Class printer

# 4. Resync the manifest, then the coverage report.
./update-sourcemanifest.ps1
./spec/tools/Get-FogApiCoverage.ps1
```

In this repo, CI runs `spec/tools/check-spec`. It fails when `fog-api-spec.json`
is not what the builder writes. The builder also checks the function names of
FogApi. It reads them from the commit in the overlay's `fogApi` block. No client
of this repo reads `fog-api-spec.json`.

In the FogApi repo, `Tests/FogApiSpec.Tests.ps1` fails if you skip a step: it
rebuilds the spec, emits the generated cmdlets again and compares, and checks the
manifest against the files on disk.

## Terms

A handful of words appear throughout the spec, the overlay and the generated
descriptions. Defined here so nobody has to infer them from usage.

**Upsert** — update-or-insert: one operation that creates a record if it is not
there and updates it if it is, so you can run it repeatedly without checking
first and without making duplicates.

FOG already works this way one layer down. `FOGController::save()` — the single
method behind `$host->save()`, `$image->save()` and every other model write —
builds one statement for both cases:

```sql
INSERT INTO hosts (hostName, ...) VALUES (?, ...)
ON DUPLICATE KEY UPDATE hostName=VALUES(hostName), ...
```

That is why saving a model never needs to know whether it is new. Over the REST
API, `POST /group/join` is the operation that exposes the same idea: give it
names, get back an id for each, existing or newly created.

**Natural key** — the field that identifies a record when an id will not do.
An upsert cannot match on an id, because the record may not exist yet and so has
no id; it matches on something else that is unique, like a group's name. Worth
keeping distinct from the id, because the two behave differently on a retry: an
id is stable forever, a natural key changes if somebody renames the thing.

**Route class** — a name in `Route::$validClasses` (`host`, `printer`,
`snapinassociation`, …), or `webhook`, which has routes of its own. It is the
`{class}` in every generic path, and the unit the coverage matrix counts in. The
other tags of the document only group fixed routes. The overlay lists them in
`fixedRouteTags`.

**Route shape** / **route name** — the operation kind within a class, as the
router names it: `list`, `indiv`, `create`, `update`, `delete`, `search`,
`count`, `names`, `ids`, `join`, plus `task`, `cancel` and `active` on the
classes that have them. FOG's `operationId` is `Group_Action`, where the group
is the route class with a capital first letter (for example
`Macaddressassociation`) and the action is this name mapped through FOG's `_operationAction()` (`indiv` is `Get`, `ids` is `ListId`, `task` is
`CreateTask`, ...). The builder inverts that map to recover the route name.

**Folded** — an operation that becomes a *parameter* on another cmdlet rather
than a cmdlet of its own. `count`, `names` and `ids` are folded onto the list
cmdlet as `-Count`, `-NamesOnly` and `-IdsOnly`.

**Deferred** — understood, deliberately not modelled yet, with the reason
recorded in the overlay. Distinct from folded: folded means handled, deferred
means not handled. The coverage matrix scores them separately so a deferred
operation can never be counted as covered.

**L1** — the generic CRUD layer (`Get-FogObject`, `New-FogObject`,
`Update-FogObject`, `Remove-FogObject`, `Find-FogObject`). Every typed cmdlet
routes through it; only the tier-5 fixed routes and the delete of a class in the
overlay's `canonicalPathsOnly` may call `Invoke-FogApi` directly, because those
endpoints have no L1 representation.

**Emitter** — the thing that turns the resolved spec into code for one language.
`New-FogApiFunctionFile.ps1` is the PowerShell emitter; Python and bash are
planned as siblings, reading the same spec rather than reimplementing it.

## Rules

- **`fog-api-spec.json` and `openapi/fog-v1.json` are generated.** Editing
  either is a change that disappears on the next rebuild, silently. Change an
  input.
- **Generated cmdlets in `FogApi/Public/` are generated too.** The same applies,
  and the drift test will catch it.
- **The builder validates rather than warns.** Unapproved verb, name collision,
  a class in two tiers or none, an overlay entry naming a function that does not
  exist — each is a non-zero exit and no output file. A spec that builds but is
  wrong becomes two hundred wrong cmdlets, which is worth being strict about.
- **Files go flat in `Public/`.** `FogApi.psm1` globs `Public/*.ps1` without
  `-Recurse`, so a `Generated/` subfolder would be skipped at import with no
  error.
