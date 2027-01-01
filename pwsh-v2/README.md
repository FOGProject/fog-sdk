# FogSdk.V2

PowerShell module for the FOG Project API v2. It needs FOG 1.9.

Windows PowerShell 5.1 (with .NET Framework 4.7.1 or later) or PowerShell 7. It
is all PowerShell: nothing is compiled, and it needs no other module. Every time
is in seconds.

To install it:

```powershell
Install-PSResource FogSdk.V2
```

To import it from a checkout of this repository:

```powershell
git clone https://github.com/FOGProject/fog-sdk
Import-Module ./fog-sdk/pwsh-v2/FogSdk.V2.psd1
```

## Sign in

```powershell
# A fog_ token from the API tab of a user:
Connect-FgV2Server https://fog.example.com/fog -Token (Read-Host 'Token' -AsSecureString)

# Or OAuth client credentials:
Connect-FgV2Server https://fog.example.com/fog -ClientId $id -ClientSecret $secureSecret

# Or from FOG_SDK_SERVER and FOG_SDK_TOKEN:
Connect-FgV2Server
```

`Connect-FgV2Server` returns the connection, and the other functions use the
last one. For several servers, give one of them to `-Connection`. A connection
also works in other runspaces of the process, such as `ForEach-Object -Parallel`.

`-CredentialProvider` takes a script block that returns the token. It gets an
object with `TokenUrl`, `GetRejectedToken()` and `Post(url, headers, body)`. Such
a connection works only in the runspace that made it.

## Use

```powershell
# List. Pages are read when they are needed.
Get-FgV2Host -Filter @{ name = @{ like = 'lab*' } } -Sort name | Select-Object -First 5 name

# Get. The object has its fields, and ETag and RequestId.
$fogHost = Get-FgV2Host -Id 5

# Create.
New-FgV2Host -Name lab01 -Macs '00:11:22:33:44:55'

# Modify: reads the object, and sends what the script block returns if nobody
# changed the object in between.
Edit-FgV2Host -Id 5 -Change { param($current) @{ description = $current.description + '!' } }

# Start a task.
Invoke-FgV2HostStartTask -Id 5 -TaskTypeId 1
```

`Set-` replaces an object, `Update-` changes the fields you give, and `Remove-`
deletes. They take `-IfMatch`, except the `Remove-` of a boot PIN and an agent
token. `Get-` with `-Id` takes `-IfNoneMatch`. Every
function that changes something on the server takes `-WhatIf` and `-Confirm`, and
`Remove-` asks first. `$WhatIfPreference` and `$ConfirmPreference` of your script or
function count too. A field that you do not give is not sent, and `$null` is
sent as null. A secret field, such as `-AdPass`, also takes a SecureString. Dates
are text, as the API writes them.

`Get-FgV2Resource /ext/widgets` and its `New-`, `Set-`, `Update-`, `Edit-` and
`Remove-` functions reach a plugin resource, and `Invoke-FgV2Request` reaches any
v2 path.

A call that gets no answer is sent again, twice by default. A POST has an
`Idempotency-Key`, so the server does the work once.

## Functions that answer with a secret

| Function | Secret property |
|---|---|
| `New-FgV2Webhook` | `secret` |
| `Invoke-FgV2WebhookRotateSecret` | `secret` |
| `New-FgV2BootPin` | `pin` |
| `New-FgV2AgentToken` | `token` |

The server shows the secret once. These calls send an `Idempotency-Key`. A lost
answer is asked for again with the same key, and FOG gives the same secret for
24 hours. A FOG older than 1.9.0-beta.1897 refuses the key (422
`idempotency.key_refused`): there, turn it off with `-NoIdempotencyKey`. A call
without a key is not sent again: check what the server holds, then decide.
The default view and the text of the object leave
the secret out; `$object.secret` reads it. `Format-List *`, `ConvertTo-Json`,
`Export-*` and `Select-Object *` show it.

The other functions for agents are `Get-` and `Remove-FgV2AgentToken`,
`Get-FgV2AgentEnrollment`, `Invoke-FgV2AgentEnrollmentApprove` and `Deny`,
`Invoke-FgV2HostRemoveAgentSeat -Id <n> -Os <os>` and `Remove-FgV2BootPin`.

## Pipeline

Every function with `-Id` takes objects from the pipeline:

```powershell
Get-FgV2Host -Filter @{ name = @{ like = 'old*' } } | Remove-FgV2Host -WhatIf
Get-FgV2Host -Filter @{ name = @{ like = 'lab*' } } | Invoke-FgV2HostStartTask -TaskTypeId 1
```

- **An object must be of the kind that the function works on.** A host piped to
  `Remove-FgV2Image` raises an error and sends nothing: the number of the host is
  the id of some other image. This follows Az PowerShell and Microsoft.Graph, which
  pipe into a typed `-InputObject` and not into a bare number. An object that this
  module did not make, or that `Select-Object` cut down, has no kind and is refused
  too. For one of those, give the id:
  `Import-Csv hosts.csv | ForEach-Object { Remove-FgV2Host -Id ([int]$_.id) }`.
- **An object goes to the server it came from**, as in VMware PowerCLI, and not to
  the server that you connected to last. With a `-Connection` to another server,
  the call raises an error and sends nothing. Another connection to the same
  address is fine. An object that lost its connection, by `Export-Clixml`, a job, a
  remote session or `Disconnect-FgV2Server`, needs `-Connection`.
- **An error of a call ends the pipeline**, as it is a terminating error. The
  objects before it are done, and the ones after it are not sent. To go on, call
  the function in `ForEach-Object` with `try` and `catch`. An object with no id,
  such as one that `-Fields` left without it, is the exception: PowerShell writes a
  non-terminating error, and goes on with the next object. With
  `$ErrorActionPreference = 'Stop'`, that error ends the pipeline too.
- An object of `Get-` with `-Id` has an `ETag`, and it becomes `-IfMatch`: the
  write raises an error if somebody changed the object in between. An object of a
  list has one only when FOG sends an `etag` in the body. Without it, nothing
  guards the write. An `-IfMatch` that is `$null` or blank
  raises: to send no `If-Match`, leave the option out.
- Each object gets its own idempotency key. A key that you give is for one object,
  and a second object raises an error.

## Errors

```powershell
try {
    Get-FgV2Host -Id 5
} catch [FogNotFoundError] {
    'no such host'
} catch [FogApiError] {
    $_.Exception | Select-Object Status, Code, Detail, Errors, RequestId
} catch [FogConnectionError] {
    'no answer'
}
```

`Import-Module` makes the names of the classes known everywhere in the process,
so `using module` is not needed. A script that uses them must import the module
before the line with `catch` runs.

A failed POST has `$_.Exception.IdempotencyKey`. Give it again as
`-IdempotencyKey` to resume the call. PowerShell gives a script no error for
Ctrl+C. After it, the key is in `(Get-FgV2Connection).LastIdempotencyKey`, or in the
`LastIdempotencyKey` of the connection that the call used.

## A task conflict

`Invoke-FgV2HostStartTask` with `-ReportTaskConflicts $true` raises a
`FogConflictError` with the code `task.active_conflict` when a task is in the
way. The confirmation of each one is in the body, at
`conflicts[].actions.cancelConfirmation`:

```powershell
# In "catch [FogConflictError]", when $_.Exception.Code is 'task.active_conflict':
foreach ($conflict in ($_.Exception.Body | ConvertFrom-Json).conflicts) {
    $id = $conflict.existingTask.id
    $confirmation = $conflict.actions.cancelConfirmation  # $null when you may not cancel
}
```

Show the task to the user. After the user agrees, give `$id` to
`Invoke-FgV2TaskCancel -Id`, and `$confirmation` to its `-TaskConfirmation`. A
`-TaskConfirmation` that is `$null` or blank raises. A cancel that leaves the
parameter out sends no `FOG-Task-Confirmation`, and runs without the check. A
module that was generated from a FOG document without task conflicts does not
have these two parameters.

## Webhooks

```powershell
# $context is from [System.Net.HttpListener]. $rawBody is the bytes that arrived.
try {
    $delivery = Test-FgV2Webhook -RawBody $rawBody -Header $context.Request.Headers -Secret $webhookSecret
    if ($delivery.type -eq 'host.created') { $delivery.data.hostId }
} catch [FogWebhookSignatureError] {
    $context.Response.StatusCode = 400
}
```

Pass the bytes as they arrived, not a parsed and printed copy. The event types
are the bodies of a webhook with `apiVersion: v2`.

## A custom CA and a proxy

`-CaCertificate (Get-Content ca.pem -Raw)` trusts a CA as well as the usual ones.
No option turns verification off.

The proxy of the system or of the environment is used for https, through a
tunnel. It is not used with `-AllowHttp`: the proxy would read the token.

The rules every FOG v2 client follows are in
[`docs/v2-client-contract.md`](https://github.com/FOGProject/fog-sdk/blob/main/docs/v2-client-contract.md).

## Develop

`generated/` and `FogSdk.V2.psd1` come from the generator. `core/` is written by
hand.

```powershell
node ../spec/generators/v2/generate.mjs --lang ps
# Pester 5.5 or later. No mock server, no Node:
Invoke-Pester ./tests -ExcludeTagFilter Prism, Live
Invoke-ScriptAnalyzer . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1
# After "npm ci" in ../spec/tools/prism (Node 24.18 or later):
Invoke-Pester ./tests -TagFilter Prism
Invoke-Pester ./tests -TagFilter Live   # needs ci/scratch-fog/up
```
