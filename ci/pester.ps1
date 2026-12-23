# MIT License. Copyright (c) FOG Project.
# Runs the tests of pwsh/tests, or one file of them, and fails when one fails.
# BuiltModule.Tests.ps1 runs only by name: it needs a session of its own.
#
# -Part 2 -Of 4 runs the second of four parts of the file. Together the parts run
# every test one time: each It goes to one part, with all its cases.
param([string]$File, [int]$Part, [int]$Of)
$ErrorActionPreference = 'Stop'
Import-Module Pester -RequiredVersion 5.6.1
$config = New-PesterConfiguration
$config.Run.Path = Join-Path $PSScriptRoot '..' 'pwsh' 'tests'
if ($File) { $config.Run.Path = Join-Path $PSScriptRoot '..' 'pwsh' 'tests' $File }
else { $config.Run.ExcludePath = '*BuiltModule.Tests.ps1' }
$config.Output.Verbosity = 'Detailed'
if (-not $Of) {
    $config.Run.Exit = $true
    Invoke-Pester -Configuration $config
    return
}

if (-not $File -or $Part -lt 1 -or $Part -gt $Of) { throw 'Give -File, and a -Part from 1 to -Of.' }
$list = New-PesterConfiguration
$list.Run.Path = $config.Run.Path.Value
$list.Run.SkipRun = $true
$list.Run.PassThru = $true
$list.Output.Verbosity = 'None'
$tests = @((Invoke-Pester -Configuration $list).Tests)
if ($tests.Count -eq 0) { throw "No test in $File." }

# How many tests of normal length one case of a slow test takes. This changes
# only how even the parts are.
$slow = @{
    'every exported command sends the one request*' = 65
    'gives up on a server that always answers*' = 9
    'a task start takes*' = 6
}
$blocks = foreach ($group in $tests | Group-Object StartLine) {
    $first = $group.Group[0]
    $each = 1
    foreach ($name in $slow.Keys) { if ($first.Name -like $name) { $each = $slow[$name] } }
    [pscustomobject]@{ Line = "$($first.ScriptBlock.File):$($group.Name)"; Count = $group.Count; Weight = $each * $group.Count }
}
# The heaviest first, each to the part that has the least.
$load = [int[]]::new($Of)
$mine = foreach ($block in $blocks | Sort-Object @{ Expression = 'Weight'; Descending = $true }, Line) {
    $least = 0
    for ($i = 1; $i -lt $Of; $i++) { if ($load[$i] -lt $load[$least]) { $least = $i } }
    $load[$least] += $block.Weight
    if ($least -eq $Part - 1) { $block }
}
$expected = ($mine | Measure-Object Count -Sum).Sum
"Part $Part of ${Of}: $expected of the $($tests.Count) tests of $File"

$config.Filter.Line = [string[]]$mine.Line
$config.Run.PassThru = $true
$result = Invoke-Pester -Configuration $config
$ran = $result.PassedCount + $result.FailedCount + $result.SkippedCount
if ($ran -ne $expected) { throw "$ran tests ran, not $expected." }
exit [int]($result.Result -ne 'Passed')
