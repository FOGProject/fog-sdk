<#
.SYNOPSIS
    Generate the Python client from the committed OpenAPI snapshot.

.DESCRIPTION
    Pins the generator version, because the generated surface is not committed
    and an unpinned run is the one thing that can change the shipped package
    without changing a tracked file.

    Rough draft. openapi-generator's Python output is a working urllib3 client
    and nothing more -- it has no FOG-specific naming, no credential handling,
    and no opinion about how anyone would want to use it. Those come later, if
    at all.

.PARAMETER Document
    The OpenAPI document. Defaults to the 3.0 form of the pinned v1 document,
    spec/build/fog-v1-oas30.json, which `./make.ps1 -Target Document` writes.

.PARAMETER OutputFolder
    Where to write the client. Defaults to python/src, which is gitignored.

.PARAMETER GeneratorVersion
    The openapi-generator version, pinned. Change it together with
    -GeneratorSha256.

.PARAMETER GeneratorSha256
    The SHA-256 of the generator JAR. The build stops on another file.
#>
[CmdletBinding()]
param(
    [string]$Document,
    [string]$OutputFolder,
    [string]$GeneratorVersion = '7.28.0',
    [string]$GeneratorSha256 = '5790e99b92fb0d3c423aebe524222fbb7b835e7088bafcc4f241f93f73845b00'
)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
if (-not $Document)     { $Document     = Join-Path $repoRoot 'spec/build/fog-v1-oas30.json' }
if (-not $OutputFolder) { $OutputFolder = Join-Path $repoRoot 'python/src' }
$config = Join-Path $repoRoot 'spec/generators/openapi-generator-config.json'

foreach ($p in @($Document, $config)) {
    if (-not (Test-Path -LiteralPath $p)) { throw "Missing: $p" }
}
if (-not (Get-Command java -CommandType Application -ErrorAction SilentlyContinue)) {
    throw 'java not found. openapi-generator is a JAR, so a JRE is required -- this is the one hard prerequisite the PowerShell client does not share.'
}

Write-Host "openapi-generator $GeneratorVersion" -ForegroundColor DarkGray
Write-Host "  document : $Document" -ForegroundColor DarkGray
Write-Host "  output   : $OutputFolder" -ForegroundColor DarkGray

# The README this folder replaces is preserved: python/src/ is gitignored except
# for its README, which explains what the folder is to anyone who checks out the
# repo without running a build.
$readme = Join-Path $OutputFolder 'README.md'
$keep = if (Test-Path -LiteralPath $readme) { Get-Content -Raw -LiteralPath $readme } else { $null }

$log = Join-Path ([System.IO.Path]::GetTempPath()) "fogsdk-python-generate.log"

# Kept between builds, because Maven Central limits how often a shared address
# may download. FOG_SDK_CACHE moves the folder.
$cache = if ($env:FOG_SDK_CACHE) { $env:FOG_SDK_CACHE } else { Join-Path $HOME '.cache/fog-sdk' }
$jar = Join-Path $cache "openapi-generator-cli-$GeneratorVersion.jar"
if (-not (Test-Path -LiteralPath $jar)) {
    $null = New-Item -ItemType Directory -Path $cache -Force
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -OutFile "$jar.part" -Uri "https://repo1.maven.org/maven2/org/openapitools/openapi-generator-cli/$GeneratorVersion/openapi-generator-cli-$GeneratorVersion.jar"
    # A bad download is not kept, so the next build downloads it again.
    if ((Get-FileHash -LiteralPath "$jar.part" -Algorithm SHA256).Hash -ne $GeneratorSha256) {
        Remove-Item -LiteralPath "$jar.part"
        throw "The download of openapi-generator $GeneratorVersion does not match the pinned SHA-256."
    }
    Move-Item -LiteralPath "$jar.part" -Destination $jar -Force
}
if ((Get-FileHash -LiteralPath $jar -Algorithm SHA256).Hash -ne $GeneratorSha256) {
    throw "$jar does not match the pinned SHA-256. Remove it, or change -GeneratorSha256 with the version."
}

# The calls of an earlier client keep working: see v1compat.py.
$compat = Join-Path ([System.IO.Path]::GetTempPath()) "fogsdk-python-$PID.json"
& python (Join-Path $PSScriptRoot 'v1compat.py') $Document $compat
if ($LASTEXITCODE -ne 0) { throw "v1compat.py failed (exit $LASTEXITCODE)." }

& java -jar $jar generate `
    -i $compat `
    -g python `
    -o $OutputFolder `
    -c $config `
    *>&1 | Tee-Object -FilePath $log
if ($LASTEXITCODE -ne 0) { throw "openapi-generator failed (exit $LASTEXITCODE). Log: $log" }

# Check for the artifact too. A generator that
# reports success and produced nothing has happened in this repo before.
$pkg = Join-Path $OutputFolder 'fogsdk/__init__.py'
if (-not (Test-Path -LiteralPath $pkg)) {
    throw "No package at $pkg. The generator reported success but produced nothing usable. Log: $log"
}

if ($keep) { Set-Content -LiteralPath $readme -Value $keep -NoNewline }

$apis   = @(Get-ChildItem -Path (Join-Path $OutputFolder 'fogsdk/api')   -Filter *.py -EA SilentlyContinue)
$models = @(Get-ChildItem -Path (Join-Path $OutputFolder 'fogsdk/models') -Filter *.py -EA SilentlyContinue)

Write-Host ''
Write-Host "  api modules   : $($apis.Count)"   -ForegroundColor Green
Write-Host "  model modules : $($models.Count)" -ForegroundColor Green
Write-Host "  log           : $log"             -ForegroundColor DarkGray
