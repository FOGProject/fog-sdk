# MIT License
# Copyright (c) 2026 FOG Project
#
# What the package builders of all clients share. It writes files into dist/.
# It does not publish.

$script:Repo = Split-Path $PSScriptRoot -Parent
$script:Dist = Join-Path $script:Repo 'dist'

# dist/, without the earlier files of this package, so that no stale version stays.
function Initialize-Dist([Parameter(Mandatory)][string]$Pattern) {
    $null = New-Item -ItemType Directory -Force -Path $script:Dist
    Get-ChildItem -LiteralPath $script:Dist -File | Where-Object Name -Match $Pattern | Remove-Item -Force
    $script:Dist
}

# An empty folder outside the checkout.
function New-Stage {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) "fog-sdk-package-$([guid]::NewGuid().ToString('n'))"
    (New-Item -ItemType Directory -Path $path).FullName
}

# Copies the named files and folders of $From into $To, at the same paths.
function Copy-Into([string]$From, [string]$To, [string[]]$Path) {
    foreach ($item in $Path) {
        $target = Join-Path $To $item
        $null = New-Item -ItemType Directory -Force -Path (Split-Path $target -Parent)
        Copy-Item -LiteralPath (Join-Path $From $item) -Destination $target -Recurse
    }
}

# <stage>/<name>/ to dist/<name>.<version>.nupkg.
function New-Nupkg([Parameter(Mandatory)][string]$Module) {
    Import-Module Microsoft.PowerShell.PSResourceGet -MinimumVersion 1.1.0
    Copy-Item -LiteralPath (Join-Path $script:Repo 'LICENSE') -Destination $Module -Force
    $name = Split-Path $Module -Leaf
    $null = Initialize-Dist "^$([regex]::Escape($name))\.\d.*\.nupkg$"
    Compress-PSResource -Path $Module -DestinationPath $script:Dist
    Get-ChildItem -LiteralPath $script:Dist -Filter "$name.*.nupkg" | ForEach-Object { Write-Host "  $($_.FullName)" }
}

# A wheel and an sdist of the Python project in $Project, into dist/.
function New-PythonPackage([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Pattern) {
    $venv = Join-Path (New-Stage) 'venv'
    $python = Join-Path $venv $(if ($IsWindows -or $null -eq $IsWindows) { 'Scripts/python.exe' } else { 'bin/python' })
    try {
        & python -m venv $venv
        if ($LASTEXITCODE -ne 0) { throw 'venv creation failed.' }
        & $python -m pip install --quiet --disable-pip-version-check build==1.6.1
        if ($LASTEXITCODE -ne 0) { throw 'pip install of build failed.' }
        $dist = Initialize-Dist $Pattern
        & $python -m build --outdir $dist $Project
        if ($LASTEXITCODE -ne 0) { throw "python -m build failed for $Project." }
    } finally {
        Remove-Item -LiteralPath (Split-Path $venv -Parent) -Recurse -Force
    }
}

Export-ModuleMember -Function Initialize-Dist, New-Stage, Copy-Into, New-Nupkg, New-PythonPackage
