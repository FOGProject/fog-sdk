# MIT License
# Copyright (c) 2026 FOG Project

<#
.SYNOPSIS
    Writes the FogSdk.V2 package into dist/. It does not publish.

.PARAMETER Target
    Package. All means the same.
#>
[CmdletBinding()]
param(
    [ValidateSet('All', 'Package')]
    [string]$Target = 'All'
)

$ErrorActionPreference = 'Stop'
$client = Split-Path $PSScriptRoot -Parent
Write-Verbose "Target $Target writes the package."
Import-Module (Join-Path $client '../ci/Package.psm1') -Force

$stage = New-Stage
try {
    $module = Join-Path $stage 'FogSdk.V2'
    Copy-Into $client $module FogSdk.V2.psd1, FogSdk.V2.psm1, core, generated, README.md, CHANGELOG.md
    New-Nupkg $module
} finally {
    Remove-Item -LiteralPath $stage -Recurse -Force
}
