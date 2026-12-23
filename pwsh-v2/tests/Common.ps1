# MIT License
# Copyright (c) 2026 FOG Project
#
# What every test file loads: the module with a clock that does not wait, and
# the stub server.

$env:FOG_SDK_SILENCE_PREVIEW = '1'
. $PSScriptRoot/Stub.ps1
$script:ModulePath = [System.IO.Path]::GetFullPath("$PSScriptRoot/../FogSdk.V2.psd1")
Import-Module $script:ModulePath -Force -Verbose:$false
$script:Module = Get-Module FogSdk.V2
$script:Now = 1800000000.0
$script:TokenText = 'fog_s3cret/token'
foreach ($name in 'FOG_SDK_SERVER', 'FOG_SDK_TOKEN', 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy',
    'all_proxy') { [System.Environment]::SetEnvironmentVariable($name, $null) }

function ConvertTo-Secret {
    param([string] $Text)
    $secret = [securestring]::new()
    foreach ($char in $Text.ToCharArray()) { $secret.AppendChar($char) }
    $secret
}

# The clock of the module: Time moves on with each sleep, and Sleeps lists them.
function Set-FakeClock {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param()
    $clock = [hashtable]::Synchronized(@{
            Time = $script:Now; Sleeps = [System.Collections.ArrayList]::Synchronized([System.Collections.ArrayList]::new())
            OnSleep = $null; Random = 0.0
        })
    & $script:Module {
        param($Fake)
        $script:Fake = $Fake
        $script:Clock = @{
            Now    = { $script:Fake.Time }
            Sleep  = {
                param($Seconds)
                [void]$script:Fake.Sleeps.Add($Seconds)
                $script:Fake.Time += $Seconds
                if ($script:Fake.OnSleep) { & $script:Fake.OnSleep $Seconds }
            }
            Random = { $script:Fake.Random }
        }
    } $clock
    $clock
}

function Add-Step {
    param($Stub)
    foreach ($step in $args) { $Stub.Steps.Enqueue($step) }
}

function Get-Problem {
    param([int] $Status, [string] $Code, [hashtable] $Headers = @{}, [hashtable] $More = @{})
    $body = @{ type = 'about:blank'; title = 'Title'; status = $Status; code = $Code } + $More
    @{ Status = $Status; Body = $body; Headers = @{ 'Content-Type' = 'application/problem+json' } + $Headers }
}

function Get-Page {
    param([object[]] $Items, $Cursor = $null, [hashtable] $More = @{})
    @{ Status = 200; Body = @{ data = $Items; page = @{ total = 9; nextCursor = $Cursor; prevCursor = $null } + $More } }
}

function Get-TokenAnswer {
    param([string] $Token = 'at1', [hashtable] $More = @{})
    @{ Status = 200; Body = @{ access_token = $Token; token_type = 'Bearer' } + $More }
}

# The error a script block raises, or $null.
function Get-Raised {
    param([scriptblock] $Script)
    try {
        $null = & $Script
        $null
    } catch { $_ }
}

# Each request as "METHOD /target", without the web root.
function Get-Call {
    param($Stub)
    foreach ($request in $Stub.Requests) { "$($request.Method) $($request.Target -replace '^/fog')" }
}

# The token of each request, '' for a token request.
function Get-Bearer {
    param($Stub)
    foreach ($request in $Stub.Requests) {
        $sent = [string]$request.Headers['Authorization']
        if ($sent.StartsWith('Bearer ')) { $sent.Substring(7) } else { '' }
    }
}

# Everything an error record shows, in every way a user can print it.
function Get-Shown {
    param($Record)
    $exception = $Record.Exception
    @(
        $Record | Out-String
        $Record | Format-List * -Force | Out-String -Width 400
        $exception | Format-List * -Force | Out-String -Width 400
        $exception.ToString()
        if ($exception -is [FogApiError]) {
            $exception.Headers | Out-String -Width 400
            $exception.Errors | ConvertTo-Json -Depth 9
        }
        $Record.InvocationInfo.BoundParameters | Out-String -Width 400
        "$($Record.TargetObject)"
    ) -join "`n"
}

function Wait-Until {
    param([scriptblock] $Condition)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not (& $Condition)) {
        if ($watch.Elapsed.TotalSeconds -gt 15) { throw "it never happened: $Condition" }
        Start-Sleep -Milliseconds 5
    }
}

# Runs a script in a runspace of its own, with the module and its real clock.
function Start-Background {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([scriptblock] $Script, [object[]] $With = @())
    $shell = [powershell]::Create()
    # One script: PowerShell can crash when a shell with several is disposed.
    [void]$shell.AddScript(('param($Path, $With) $ErrorActionPreference = "Stop"; Import-Module $Path; & {{ {0} }} @With' -f $Script))
    [void]$shell.AddArgument($script:ModulePath).AddArgument($With)
    @{ Shell = $shell; Handle = $shell.BeginInvoke() }
}

# What it wrote. An error it did not catch is raised.
function Receive-Background {
    param($Job)
    try { Receive-Shell $Job.Shell $Job.Handle } finally {
        Stop-Shell $Job.Shell
        $Job.Shell.Dispose()
    }
}

# What a test has: $stub, $clock and $fog, a connection with a static token.
function Start-Case {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param()
    $script:stub = New-Stub
    $script:clock = Set-FakeClock
    $script:fog = Connect-Stub
}

# Another connection to the stub. The options are the ones of Connect-FgV2Server.
function Connect-Stub {
    param([hashtable] $Option = @{})
    $all = @{ BaseUrl = $script:stub.Url; AllowHttp = $true }
    foreach ($name in $Option.Keys) { $all[$name] = $Option[$name] }
    if (-not $all.ContainsKey('ClientId') -and -not $all.ContainsKey('CredentialProvider') -and
        -not $all.ContainsKey('Token')) { $all.Token = ConvertTo-Secret $script:TokenText }
    Connect-FgV2Server @all
}

function Connect-Client {
    param([hashtable] $Option = @{})
    $all = @{ ClientId = 'cid'; ClientSecret = ConvertTo-Secret 's3cr3t' }
    foreach ($name in $Option.Keys) { $all[$name] = $Option[$name] }
    Connect-Stub $all
}

function Stop-Case {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param()
    Remove-Stub $script:stub
    Disconnect-FgV2Server $script:fog -ErrorAction SilentlyContinue
    # A request with no step, or a step that no request took.
    $script:stub.Unexpected | Should -BeNullOrEmpty
    $script:stub.Steps.Count | Should -Be 0
}
