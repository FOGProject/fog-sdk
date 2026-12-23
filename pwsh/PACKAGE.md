# FogSdk

PowerShell client for the FOG Project API v1. It has one cmdlet for each
operation of the server, except for a few that send or give a file. All cmdlets use the `Fg` prefix, such as `Get-FgHost`.

It needs Windows PowerShell 5.1 (with .NET Framework 4.7.2 or later) or
PowerShell 7.

```powershell
Connect-FgServer -Server https://fog.example.com/fog -Token (Read-Host -AsSecureString)
Get-FgHost
```

`Connect-FgServer` saves the token in the credential store of your system:
Windows Credential Manager, the macOS Keychain or libsecret. Where there is
none, it uses a file that only you can read. It stores one token for each
server. The Python package `fogsdk` uses the same store.
`Get-FgConnection` shows which store is in use.

## Errors

An answer of 400 or more is a PowerShell error, and the command gives no output
for it. The script goes on, unless you say `-ErrorAction Stop` or set
`$ErrorActionPreference = 'Stop'`:

```powershell
try {
    Remove-FgHost -Id 5 -ErrorAction Stop
} catch [FogSdk.FogApiException] {
    if ($_.Exception.Status -eq 404) { 'no such host' }
    else { $_.Exception | Select-Object Status, Code, Detail, Errors, RequestId }
}
```

- `Code` is the code of the server, such as `host.not_found`. When the server
  sent none, it is the name of the status, such as `NotFound`.
  `$_.FullyQualifiedErrorId` starts with it.
- `Errors` has the fields that a validation error names.
- The error holds no token and no request body.
- A 202 (FOG took the work, which is not done yet) and a 304 (nothing changed,
  only with `-IfNoneMatch`) are not errors.
- A `-Body` with a value that the module cannot send is an error too, before the
  request. The module cannot send a `$null` for a field of the API. The message
  does not show the value. For a body in the pipeline, PowerShell keeps the piped
  object in the error, so give a body with a password as `-Body`.
- A redirect is followed only on the same server name and port, and never from
  https to http. From http to https on the default ports is the same server. Any
  other one is an error that names the other server. Nothing is sent there.
  `Connect-FgServer` to it if you trust it.
- The token is not sent again after a redirect. When the server moves http to
  https, connect to the https address. A command that needs the token fails with
  401 on the http address.

## Search

The matches are in one list for each kind of object. A kind with no match has no list:

```powershell
$found = Find-FgSystem -Q pc7
$found.host[0].Id
$found.image | Select-Object Id, Name
```

## Fields that the API document does not name

A plugin can add a field to an answer. It is a member of the object, such as
`$h.myField`. When the object has a member with that name already, or is an error,
the field is in `AdditionalProperties`, as in `$h.AdditionalProperties['myField']`.
The same is true for a name that PowerShell keeps for itself, such as `psobject`.
In an error, a secret in these fields is `[redacted]`.

Objects of one list can have different fields of this kind, so name the columns
before `Export-Csv -Append`, or use `-Force` with it:

```powershell
Get-FgHost -Id 5 | Select-Object Id, Name, myField | Export-Csv hosts.csv -Append
```

## Dates

A date and time with no zone, such as `-Deployed '2026-01-02 03:04:05'`, is the
local time of your computer, as in PowerShell. The module sends it with the offset
that your computer has on that date. A value with `Z` or an offset keeps its
moment. A field that is only a date, such as `-InstallDate 2026-01-02`, has no zone.

## Clear a value

| Field | Value | Example |
|---|---|---|
| A text | `''` | `Update-FgHost -Id 5 -Description ''` |
| The id of another object | `0` | `Update-FgHost -Id 5 -ImageId 0` |
| A date with no time | `''`, in a `-Body` | `Update-FgHostsoftware -Id 5 -Body @{ installDate = '' }` |
| A date with a time | none | |

The API v1 cannot clear a date with a time, such as `deployed` of a host. It
refuses the empty text, and a null changes nothing.

## Routes with no command

These routes send or give a file, and the module has no command for them:

- `POST /snapin/createwithfile` and `POST /storagegroup/{id}/uploadsnapinfiles`
- `GET /imagetransfer/firmware?file=<name>`. The names of the files are in
  `(Get-FgImagetransferFirmwareCache).Files.Keys`.
- `GET /agent/v1/payload/{capability}/{id}`, which only the FOG agent calls

Call one with `Invoke-WebRequest` and your token. In PowerShell 7:

```powershell
$token = Read-Host -AsSecureString
Invoke-WebRequest -Uri 'https://fog.example.com/fog/api/v1/imagetransfer/firmware?file=x.cab' `
    -Authentication Bearer -Token $token -OutFile x.cab
```

## Other modules

For API v2 there is a separate preview module, `FogSdk.V2`.

[FogApi](https://github.com/darksidemilk/FogApi) is the friendly module for
daily work. Source, changelog and issues:
<https://github.com/FOGProject/fog-sdk>.
