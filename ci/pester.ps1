# MIT License. Copyright (c) FOG Project.
# Runs the tests of pwsh/tests, or one file of them, and fails when one fails.
param([string]$File)
$ErrorActionPreference = 'Stop'
Import-Module Pester -RequiredVersion 5.6.1
$config = New-PesterConfiguration
$config.Run.Path = Join-Path $PSScriptRoot '..' 'pwsh' 'tests'
if ($File) { $config.Run.Path = Join-Path $PSScriptRoot '..' 'pwsh' 'tests' $File }
$config.Run.Exit = $true
$config.Output.Verbosity = 'Detailed'
Invoke-Pester -Configuration $config
