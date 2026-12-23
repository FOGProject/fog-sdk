# The preferences of the caller, on the BUILT module and against a stub server.
#
# The generated proxies exist only after a build, so these tests are skipped
# where there is none. CI builds the module and sets FOG_SDK_TESTS_NEED_MODULE,
# so that a missing module fails there.
#
# Run this file in a session of its own: the other files compile stand-ins for
# the types of the module.

$script:Built = Test-Path -LiteralPath (Join-Path $PSScriptRoot '..' 'src' 'FogSdk.psd1')
if ($env:FOG_SDK_TESTS_NEED_MODULE -and -not $script:Built) { throw 'The tests need the built module.' }

Describe 'The built module follows the preferences of the caller' -Skip:(-not $script:Built) {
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
        $script:Done = [System.Threading.ManualResetEventSlim]::new($false)
        $script:Server = [powershell]::Create()
        # It polls: GetContext() can miss a Close() on Windows.
        [void]$script:Server.AddScript({
            param($Listener, $Requests, $Done)
            while ($true) {
                try {
                    $next = $Listener.GetContextAsync()
                    while (-not $next.Wait(50)) { if ($Done.IsSet) { return } }
                    $context = $next.Result
                    $Requests.Enqueue("$($context.Request.HttpMethod) $($context.Request.RawUrl)")
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes('{"id":5,"name":"x"}')
                    if ($context.Request.HttpMethod -eq 'POST') { $context.Response.StatusCode = 201 }
                    $context.Response.ContentType = 'application/json'
                    $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                    $context.Response.Close()
                } catch { if ($Done.IsSet) { return } }
            }
        }).AddArgument($script:Listener).AddArgument($script:Requests).AddArgument($script:Done)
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
