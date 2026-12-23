# MIT License
# Copyright (c) 2026 FOG Project

<#
.SYNOPSIS
    Writes the fogsdk-v2 wheel and sdist into dist/. It does not publish.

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

New-PythonPackage -Project $client -Pattern '^fogsdk_v2-'
