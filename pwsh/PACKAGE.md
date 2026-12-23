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
  request. The module cannot send a `$null`.

## Routes with no command

These routes send or give a file, and the module has no command for them:

- `POST /snapin/createwithfile` and `POST /storagegroup/{id}/uploadsnapinfiles`
- `GET /imagetransfer/firmware?file=<name>`. The names of the files are in
  `(Get-FgImagetransferFirmwareCache).Files.AdditionalProperties.Keys`.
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
