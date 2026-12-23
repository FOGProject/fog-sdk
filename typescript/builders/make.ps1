# MIT License
# Copyright (c) 2026 FOG Project

<#
.SYNOPSIS
    Writes the @fogproject/sdk tarball into dist/. It does not publish.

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
Import-Module (Join-Path $client '../ci/Package.psm1') -Force

$dist = Initialize-Dist '^fogproject-sdk-.*\.tgz$'
Push-Location $client
try {
    & npm ci
    if ($LASTEXITCODE -ne 0) { throw 'npm ci failed.' }
    # npm pack builds first (the prepack script).
    & npm pack --pack-destination $dist
    if ($LASTEXITCODE -ne 0) { throw 'npm pack failed.' }
} finally {
    Pop-Location
}
