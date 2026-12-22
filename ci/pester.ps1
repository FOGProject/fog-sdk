# MIT License. Copyright (c) FOG Project.
# Runs the credential tests of pwsh/tests and fails when one fails.
$ErrorActionPreference = 'Stop'
Import-Module Pester -RequiredVersion 5.6.1
$config = New-PesterConfiguration
$config.Run.Path = Join-Path $PSScriptRoot '..' 'pwsh' 'tests'
$config.Run.Exit = $true
$config.Output.Verbosity = 'Detailed'
Invoke-Pester -Configuration $config
