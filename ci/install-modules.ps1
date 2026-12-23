# MIT License
# Copyright (c) 2026 FOG Project
#
# Installs each .nupkg of dist/ into an empty folder outside the checkout, and
# imports it in a new process that sees no other module of the user. It runs in
# Windows PowerShell 5.1 and in PowerShell 7. The repository it registers is a
# local folder, and it is only read.
[CmdletBinding()]
param([string]$Dist = (Join-Path $PSScriptRoot '../dist'))

$ErrorActionPreference = 'Stop'
Import-Module Microsoft.PowerShell.PSResourceGet -MinimumVersion 1.1.0

$Dist = (Resolve-Path -LiteralPath $Dist).Path
$work = (New-Item -ItemType Directory -Path (Join-Path ([System.IO.Path]::GetTempPath()) "fog-sdk-install-$PID")).FullName
$shell = (Get-Process -Id $PID).Path
$repository = "fog-sdk-dist-$PID"
$search = $env:PSModulePath
Register-PSResourceRepository -Name $repository -Uri $Dist -Trusted
try {
    foreach ($case in @(
            @{ Name = 'FogSdk'; Files = '^FogSdk\.\d.*\.nupkg$'; Command = 'Get-FgConnection'; Use = 'Get-FgConnection' }
            @{ Name = 'FogSdk.V2'; Files = '^FogSdk\.V2\.\d.*\.nupkg$'; Command = 'Test-FgV2KnownEvent'
                Use = "Test-FgV2KnownEvent ([pscustomobject]@{ type = 'host.created' })" }
        )) {
        $file = @(Get-ChildItem -LiteralPath $Dist -File | Where-Object Name -Match $case.Files)
        if ($file.Count -ne 1) { throw "$($case.Name): $($file.Count) packages in $Dist." }
        $version = $file[0].BaseName.Substring($case.Name.Length + 1)

        $modules = (New-Item -ItemType Directory -Path (Join-Path $work $case.Name)).FullName
        Save-PSResource -Name $case.Name -Version $version -Prerelease -Repository $repository -Path $modules -TrustRepository

        $script = Join-Path $work "$($case.Name).ps1"
        Set-Content -LiteralPath $script -Value @"
`$ErrorActionPreference = 'Stop'
`$env:PSModulePath = '$modules' + [System.IO.Path]::PathSeparator + (Join-Path `$PSHOME 'Modules')
`$env:FOG_SDK_SILENCE_PREVIEW = '1'
Import-Module $($case.Name)
`$m = Get-Module $($case.Name)
if (-not `$m.ModuleBase.StartsWith('$modules')) { throw "Loaded from `$(`$m.ModuleBase)." }
`$label = `$m.PrivateData.PSData['Prerelease']
`$found = if (`$label) { "`$(`$m.Version)-`$label" } else { "`$(`$m.Version)" }
if (`$found -ne '$version') { throw "Version `$found, expected $version." }
if (-not (Test-Path (Join-Path `$m.ModuleBase 'LICENSE'))) { throw 'No LICENSE.' }
`$null = Get-Command $($case.Command) -Module $($case.Name)
`$null = $($case.Use)
"installed and imported $($case.Name) `$found, `$((Get-Command -Module $($case.Name)).Count) commands, PowerShell `$(`$PSVersionTable.PSVersion), from `$(`$m.ModuleBase)"
"@
        $env:PSModulePath = $search
        & $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $script
        if ($LASTEXITCODE -ne 0) { throw "$($case.Name) does not import." }
    }
} finally {
    Unregister-PSResourceRepository -Name $repository
    Remove-Item -LiteralPath $work -Recurse -Force
}
