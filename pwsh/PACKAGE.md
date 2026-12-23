# FogSdk

PowerShell client for the FOG Project API v1. It has one cmdlet for each
operation of the server. All cmdlets use the `Fg` prefix, such as `Get-FgHost`.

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

For API v2 there is a separate preview module, `FogSdk.V2`.

[FogApi](https://github.com/darksidemilk/FogApi) is the friendly module for
daily work. Source, changelog and issues:
<https://github.com/FOGProject/fog-sdk>.
