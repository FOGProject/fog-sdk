# The preferences of the caller and the retries, on the BUILT module and against a
# stub server.
#
# The generated proxies exist only after a build, so these tests are skipped
# where there is none. CI builds the module and sets FOG_SDK_TESTS_NEED_MODULE,
# so that a missing module fails there.
#
# Run this file in a session of its own: the other files compile stand-ins for
# the types of the module.

$script:Built = Test-Path -LiteralPath (Join-Path $PSScriptRoot '..' 'src' 'FogSdk.psd1')
if ($env:FOG_SDK_TESTS_NEED_MODULE -and -not $script:Built) { throw 'The tests need the built module.' }

Describe 'The built module' -Skip:(-not $script:Built) {
    BeforeAll {
        $script:Manifest = Join-Path $PSScriptRoot '..' 'src' 'FogSdk.psd1' | Resolve-Path | Select-Object -ExpandProperty Path

        # HttpListener takes no port 0, so a free one is found first.
        $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $probe.Start()
        $port = $probe.LocalEndpoint.Port
        $probe.Stop()
        $script:Listener = [System.Net.HttpListener]::new()
        $script:Listener.Prefixes.Add("http://localhost:$port/")
        $script:Listener.Start()
        $script:Url = "http://localhost:$port/fog"
        $script:Requests = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
        $script:Times = [System.Collections.Concurrent.ConcurrentQueue[datetime]]::new()
        # The answers to give first, as 'status' or 'status Header value'. The value
        # date+3 is the time of the answer and 3 s. With no answer left, the stub
        # answers a success.
        $script:Answers = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
        $script:Done = [System.Threading.ManualResetEventSlim]::new($false)
        $script:Server = [powershell]::Create()
        # It polls: GetContext() can miss a Close() on Windows.
        [void]$script:Server.AddScript({
            param($Listener, $Requests, $Times, $Answers, $Done)
            while ($true) {
                try {
                    $next = $Listener.GetContextAsync()
                    while (-not $next.Wait(50)) { if ($Done.IsSet) { return } }
                    $context = $next.Result
                    $Requests.Enqueue("$($context.Request.HttpMethod) $($context.Request.RawUrl)")
                    $Times.Enqueue([datetime]::UtcNow)
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes('{"id":5,"name":"x"}')
                    if ($context.Request.HttpMethod -eq 'POST') { $context.Response.StatusCode = 201 }
                    if ($context.Request.HttpMethod -eq 'PUT') { $context.Response.StatusCode = 202 }
                    $answer = $null
                    if ($Answers.TryDequeue([ref]$answer)) {
                        $status, $header, $value = $answer -split ' ', 3
                        $context.Response.StatusCode = [int]$status
                        if ($value -match '^date([+-]\d+)$') { $value = [datetime]::UtcNow.AddSeconds([int]$Matches[1]).ToString('r') }
                        if ($header) { $context.Response.AddHeader($header, $value) }
                    }
                    $context.Response.ContentType = 'application/json'
                    $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                    $context.Response.Close()
                } catch { if ($Done.IsSet) { return } }
            }
        }).AddArgument($script:Listener).AddArgument($script:Requests).AddArgument($script:Times).AddArgument($script:Answers).AddArgument($script:Done)
        $script:ServerEnd = $script:Server.BeginInvoke()

        # Runs a call in a session of its own and gives the requests it sent. The
        # session has no user interface, so a question is an error.
        function script:Invoke-Caller([string]$Scope, [string]$Before, [string]$Call) {
            $line = $null
            while ($script:Requests.TryDequeue([ref]$line)) { $null = $line }
            $file = Join-Path $TestDrive 'caller.ps1'
            $text = if ($Scope -eq 'function') { "function Invoke-Own { $Before; $Call }`nInvoke-Own" } else { "$Before`n$Call" }
            Set-Content -LiteralPath $file -Value $text
            $shell = [powershell]::Create()
            [void]$shell.AddScript(@'
param($Manifest, $Url, $Scope, $File)
Import-Module $Manifest -ErrorAction Stop
Connect-FgServer -Server $Url -Token (ConvertTo-SecureString 'fog_stub' -AsPlainText -Force) -NoSave
if ($Scope -eq 'global') { . ([scriptblock]::Create((Get-Content -Raw $File))) } else { & $File }
'@)
            [void]$shell.AddArgument($script:Manifest).AddArgument($script:Url).AddArgument($Scope).AddArgument($file)
            $handle = $shell.BeginInvoke()
            if (-not $handle.AsyncWaitHandle.WaitOne(60000)) { throw 'the caller did not end in 60 s' }
            $script:Problems = @(
                try { [void]$shell.EndInvoke($handle) } catch { "$_" }
                foreach ($one in $shell.Streams.Error) { "$one" }
            )
            $shell.Dispose()
            $script:Requests.ToArray() -join ','
        }

        # Runs a call against these answers and gives the methods that arrived.
        function script:Invoke-Answered([string[]]$Answer, [string]$Call) {
            $line = $null
            while ($script:Answers.TryDequeue([ref]$line)) { $null = $line }
            foreach ($one in $Answer) { $script:Answers.Enqueue($one) }
            $time = [datetime]::MinValue
            while ($script:Times.TryDequeue([ref]$time)) { $null = $time }
            (Invoke-Caller 'script' '' $Call) -replace ' [^,]*'
            $script:Wait = if ($script:Times.Count -gt 1) { ($script:Times.ToArray()[1] - $script:Times.ToArray()[0]).TotalSeconds }
        }
    }

    AfterAll {
        if ($script:Server) {
            $script:Done.Set()
            [void]$script:ServerEnd.AsyncWaitHandle.WaitOne(10000)
            $script:Listener.Close()
        }
    }

    Context '<Name>' -ForEach @(
        @{ Name = 'a DELETE'; Call = 'Remove-FgHost -Id 5'; Sent = '^DELETE /fog/api/v1/host/5\S*$' }
        @{ Name = 'a POST'; Call = 'New-FgHost -Name x'; Sent = '^POST /fog/api/v1/host\S*$' }
        @{ Name = 'a PATCH'; Call = 'Update-FgHost -Id 5 -Name x'; Sent = '^(PATCH|PUT) /fog/api/v1/host/5\S*$' }
        @{ Name = 'a piped DELETE'; Call = '@{ Id = 5 } | Remove-FgHost'; Sent = '^DELETE /fog/api/v1/host/5\S*$' }
    ) {
        It 'sends one request with no preference' {
            Invoke-Caller 'script' '' $Call | Should -Match $Sent
            $script:Problems | Should -BeNullOrEmpty
        }

        It 'sends nothing with $WhatIfPreference in the <_> scope, and -WhatIf:$false wins' -ForEach 'script', 'function', 'global' {
            Invoke-Caller $_ '$WhatIfPreference = $true' $Call | Should -BeNullOrEmpty
            $script:Problems | Should -BeNullOrEmpty
            Invoke-Caller $_ '$WhatIfPreference = $true' "$Call -WhatIf:`$false" | Should -Match $Sent
        }

        It 'asks with $ConfirmPreference in the <_> scope, and -Confirm:$false wins' -ForEach 'script', 'function', 'global' {
            Invoke-Caller $_ '$ConfirmPreference = "Low"' $Call | Should -BeNullOrEmpty
            $script:Problems | Should -Not -BeNullOrEmpty
            Invoke-Caller $_ '$ConfirmPreference = "Low"' "$Call -Confirm:`$false" | Should -Match $Sent
        }

        It 'follows -WhatIf and -Confirm' {
            Invoke-Caller 'script' '' "$Call -WhatIf" | Should -BeNullOrEmpty
            $script:Problems | Should -BeNullOrEmpty
            Invoke-Caller 'script' '' "$Call -Confirm" | Should -BeNullOrEmpty
            $script:Problems | Should -Not -BeNullOrEmpty
        }
    }

    Context 'the retries of <Name>' -ForEach @(
        @{ Name = 'a create'; Method = 'POST'; Call = 'New-FgHost -Name x' }
        @{ Name = 'a task start'; Method = 'POST'; Call = 'New-FgHostTask -Id 5 -Body @{ taskTypeId = 1 }' }
        @{ Name = 'a PATCH'; Method = 'PATCH'; Call = 'Update-FgHost -Id 5 -Name x' }
    ) {
        It 'sends one request on <_>' -ForEach '408', '500', '502', '504' {
            Invoke-Answered $_ $Call | Should -BeExactly $Method
        }

        It 'sends it again on <_>' -ForEach '503', '429', '429 Retry-After 1' {
            Invoke-Answered $_ $Call | Should -BeExactly "$Method,$Method"
            $script:Problems | Should -BeNullOrEmpty
        }
    }

    It 'sends <Method> again on <Status>' -ForEach @(
        foreach ($status in '408', '500', '502', '503', '504', '429') {
            @{ Method = 'GET'; Status = $status; Call = 'Get-FgHost -Id 5' }
            @{ Method = 'DELETE'; Status = $status; Call = 'Remove-FgHost -Id 5' }
            @{ Method = 'PUT'; Status = $status; Call = 'Join-FgHost -Ids 5 -Description x' }
        }
    ) {
        Invoke-Answered $Status $Call | Should -BeExactly "$Method,$Method"
        $script:Problems | Should -BeNullOrEmpty
    }

    It 'does not send a <Method> again after a <Redirect> and a <Status>' -ForEach @(
        foreach ($redirect in '301', '302', '303') {
            foreach ($status in '502', '503', '429', '429 Retry-After 1') {
                @{ Method = 'POST'; Redirect = $redirect; Status = $status; Call = 'New-FgHost -Name x'; Then = 'GET' }
                @{ Method = 'PATCH'; Redirect = $redirect; Status = $status; Call = 'Update-FgHost -Id 5 -Name x'
                    Then = if ($redirect -eq '303') { 'GET' } else { 'PATCH' } }
            }
        }
    ) {
        Invoke-Answered "$Redirect Location /fog/api/v1/host/6", $Status $Call | Should -BeExactly "$Method,$Then"
    }

    It 'waits at least <Seconds> s after <Answer>' -ForEach @(
        foreach ($status in '503', '429') {
            @{ Answer = "$status Retry-After 2"; Seconds = 1.9 }
            # A date has no fraction of a second, so up to one second is lost.
            @{ Answer = "$status Retry-After date+3"; Seconds = 1.9 }
            @{ Answer = "$status Retry-After date-60"; Seconds = 0.35 }
            @{ Answer = $status; Seconds = 0.35 }
        }
        @{ Answer = '502'; Seconds = 0.35 }
    ) {
        Invoke-Answered $Answer 'Get-FgHost -Id 5' | Should -BeExactly 'GET,GET'
        $script:Wait | Should -BeGreaterThan $Seconds
        $script:Wait | Should -BeLessThan 10
    }

    It 'does not wait for more than 120 s: <_>' -ForEach '503 Retry-After 121', '429 Retry-After 121', '503 Retry-After date+300' {
        Invoke-Answered $_ 'Get-FgHost -Id 5' | Should -BeExactly 'GET'
    }

    It 'follows both retry variables' {
        try {
            $env:PS_HTTP_MAX_RETRIES = '1'
            Invoke-Answered '502', '502', '502' 'Get-FgHost -Id 5' | Should -BeExactly 'GET,GET'
            Invoke-Answered '503', '503', '503' 'New-FgHost -Name x' | Should -BeExactly 'POST,POST'
            $env:PS_HTTP_MAX_RETRIES_FOR_429 = '0'
            Invoke-Answered '429 Retry-After 1' 'New-FgHost -Name x' | Should -BeExactly 'POST'
        } finally {
            Remove-Item Env:PS_HTTP_MAX_RETRIES, Env:PS_HTTP_MAX_RETRIES_FOR_429 -ErrorAction Ignore
        }
    }

    It 'every exported command with -WhatIf reads the preferences before it calls the command inside' {
        $shell = [powershell]::Create()
        [void]$shell.AddScript(@'
param($Manifest)
Import-Module $Manifest -ErrorAction Stop
foreach ($command in Get-Command -Module FogSdk) {
    if ($command.Parameters.ContainsKey('WhatIf')) { [pscustomobject]@{ Name = $command.Name; Text = $command.Definition } }
}
'@).AddArgument($script:Manifest)
        $commands = @($shell.Invoke())
        $shell.Dispose()
        $commands.Count | Should -BeGreaterThan 300
        $commands.Name | Should -Contain 'Connect-FgServer'
        $missing = foreach ($command in $commands) {
            $call = $command.Text.IndexOf('$scriptCmd = ')
            foreach ($name in 'WhatIf', 'Confirm') {
                $line = "if (-not `$PSBoundParameters.ContainsKey('$name')) { `$${name}Preference = `$PSCmdlet.GetVariableValue('${name}Preference') }"
                $at = $command.Text.IndexOf($line)
                if ($at -lt 0 -or $at -gt $call) { "$($command.Name) $name" }
            }
        }
        $missing | Should -BeNullOrEmpty
    }
}
