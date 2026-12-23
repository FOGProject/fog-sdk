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
        # The body of those answers, when a test sets Text.
        $script:Reply = [hashtable]::Synchronized(@{ Text = $null; Type = 'application/json' })
        $script:Bodies = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
        $script:Done = [System.Threading.ManualResetEventSlim]::new($false)
        $script:Server = [powershell]::Create()
        # It polls: GetContext() can miss a Close() on Windows.
        [void]$script:Server.AddScript({
            param($Listener, $Requests, $Times, $Answers, $Reply, $Bodies, $Done)
            while ($true) {
                try {
                    $next = $Listener.GetContextAsync()
                    while (-not $next.Wait(50)) { if ($Done.IsSet) { return } }
                    $context = $next.Result
                    $Requests.Enqueue("$($context.Request.HttpMethod) $($context.Request.RawUrl)")
                    $Times.Enqueue([datetime]::UtcNow)
                    $Bodies.Enqueue([System.IO.StreamReader]::new($context.Request.InputStream).ReadToEnd())
                    $context.Response.ContentType = 'application/json'
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes('{"id":5,"name":"x"}')
                    if ($context.Request.HttpMethod -eq 'POST') { $context.Response.StatusCode = 201 }
                    if ($context.Request.HttpMethod -eq 'PUT') { $context.Response.StatusCode = 202 }
                    $answer = $null
                    if ($Answers.TryDequeue([ref]$answer)) {
                        $status, $header, $value = $answer -split ' ', 3
                        $context.Response.StatusCode = [int]$status
                        if ($value -match '^date([+-]\d+)$') { $value = [datetime]::UtcNow.AddSeconds([int]$Matches[1]).ToString('r') }
                        if ($header) { $context.Response.AddHeader($header, $value) }
                        if ($null -ne $Reply.Text) {
                            $context.Response.ContentType = $Reply.Type
                            $bytes = [System.Text.Encoding]::UTF8.GetBytes($Reply.Text)
                        }
                    }
                    # HttpListener refuses a body with a 304.
                    if ($context.Response.StatusCode -eq 304) { $bytes = [byte[]]::new(0) }
                    $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                    $context.Response.Close()
                } catch { if ($Done.IsSet) { return } }
            }
        }).AddArgument($script:Listener).AddArgument($script:Requests).AddArgument($script:Times).AddArgument($script:Answers).AddArgument($script:Reply).AddArgument($script:Bodies).AddArgument($script:Done)
        $script:ServerEnd = $script:Server.BeginInvoke()

        # Runs a call in a session of its own and gives the requests it sent. The
        # session has no user interface, so a question is an error.
        function script:Invoke-Caller([string]$Scope, [string]$Before, [string]$Call) {
            $line = $null
            while ($script:Requests.TryDequeue([ref]$line)) { $null = $line }
            while ($script:Bodies.TryDequeue([ref]$line)) { $null = $line }
            $file = Join-Path $TestDrive 'caller.ps1'
            $text = if ($Scope -eq 'function') { "function Invoke-Own { $Before; $Call }`nInvoke-Own" } else { "$Before`n$Call" }
            Set-Content -LiteralPath $file -Value $text
            $shell = [powershell]::Create()
            [void]$shell.AddScript(@'
param($Manifest, $Url, $Scope, $File)
Import-Module $Manifest -ErrorAction Stop
Connect-FgServer -Server $Url -Token (ConvertTo-SecureString 'fog_stub' -AsPlainText -Force) -NoSave
# Without secret-tool, the search for it leaves an entry here.
$Error.Clear()
if ($Scope -eq 'global') { . ([scriptblock]::Create((Get-Content -Raw $File))) } else { & $File }
'@)
            [void]$shell.AddArgument($script:Manifest).AddArgument($script:Url).AddArgument($Scope).AddArgument($file)
            $handle = $shell.BeginInvoke()
            if (-not $handle.AsyncWaitHandle.WaitOne(60000)) { throw 'the caller did not end in 60 s' }
            $script:Output = @()
            $script:Problems = @(
                try { $script:Output = @($shell.EndInvoke($handle)) } catch { "$_" }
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

    Context 'an error answer of the server' {
        BeforeAll {
            $env:PS_HTTP_MAX_RETRIES = '0'
            $script:Reply.Type = 'application/problem+json'
            # What a script sees after the call.
            $script:Look = @'

; $record = $Error[0]
[pscustomobject]@{
    Out = @($out).Count; Errors = $Error.Count; Id = $record.FullyQualifiedErrorId; Text = "$record"
    Category = "$($record.CategoryInfo.Category)"; Type = $record.Exception.GetType().Name
    Status = $record.Exception.Status; Code = $record.Exception.Code; Detail = $record.Exception.Detail
    RequestId = $record.Exception.RequestId; Fields = $record.Exception.Errors
}
'@
        }

        AfterEach { $script:Reply.Text = $null }

        AfterAll {
            Remove-Item Env:PS_HTTP_MAX_RETRIES -ErrorAction Ignore
            $script:Reply.Type = 'application/json'
        }

        Context 'to <Name>' -ForEach @(
            @{ Name = 'Get'; Call = 'Get-FgHost -Id 5' }
            @{ Name = 'New'; Call = 'New-FgHost -Name x' }
            @{ Name = 'Update'; Call = 'Update-FgHost -Id 5 -Name x' }
            @{ Name = 'Remove'; Call = 'Remove-FgHost -Id 5' }
            @{ Name = 'a task start'; Call = 'New-FgHostTask -Id 5 -Body @{ taskTypeID = 1 }' }
        ) {
            It '<Status> is an error with <Category>, and no output' -ForEach @(
                @{ Status = 400; Category = 'InvalidData' }
                @{ Status = 401; Category = 'AuthenticationError' }
                @{ Status = 403; Category = 'PermissionDenied' }
                @{ Status = 404; Category = 'ObjectNotFound' }
                @{ Status = 409; Category = 'ResourceExists' }
                @{ Status = 412; Category = 'ResourceExists' }
                @{ Status = 418; Category = 'InvalidOperation' }
                @{ Status = 422; Category = 'InvalidData' }
                @{ Status = 429; Category = 'LimitsExceeded' }
                @{ Status = 500; Category = 'InvalidOperation' }
                @{ Status = 503; Category = 'ResourceUnavailable' }
            ) {
                $script:Reply.Text = '{"type":"about:blank","title":"T","status":' + $Status + ',"code":"test.code","detail":"What went wrong.",' +
                    '"instance":"urn:fog:request:r1","error":"What went wrong.","errors":[{"field":"name","code":"validation.required","message":"Give a name."}]}'
                $null = Invoke-Answered "$Status FOG-Request-Id r1" "`$out = $Call$($script:Look)"
                $seen = $script:Output[0]
                $seen.Out | Should -Be 0
                $seen.Errors | Should -Be 1
                $seen.Type | Should -BeExactly 'FogApiException'
                $seen.Id | Should -BeLike 'test.code,*'
                $seen.Category | Should -BeExactly $Category
                $seen.Status | Should -Be $Status
                $seen.Code | Should -BeExactly 'test.code'
                $seen.Detail | Should -BeExactly 'What went wrong.'
                $seen.RequestId | Should -BeExactly 'r1'
                $seen.Fields[0].Field | Should -BeExactly 'name'
                $seen.Fields[0].Message | Should -BeExactly 'Give a name.'
                $seen.Text | Should -Match "$Status \(test\.code\): What went wrong\.\s+name: Give a name\."
            }

            It 'stops the script with -ErrorAction Stop' {
                $script:Reply.Text = '{"status":404,"code":"host.not_found","detail":"No such host."}'
                $null = Invoke-Answered '404' "try { $Call -ErrorAction Stop; 'went on' } catch { `"caught `$(`$_.Exception.Status) `$(`$_.FullyQualifiedErrorId)`" }"
                $script:Output | Should -HaveCount 1
                $script:Output[0] | Should -BeLike 'caught 404 host.not_found,*'
            }
        }

        It 'a pipeline goes on after an error' {
            $script:Reply.Text = '{"status":404,"code":"host.not_found","detail":"No such host."}'
            Invoke-Answered '404' '@{ Id = 4 }, @{ Id = 5 } | Remove-FgHost' | Should -BeExactly 'DELETE,DELETE'
            $script:Problems | Should -HaveCount 1
        }

        It 'a body with <Name> is an error' -ForEach @(
            @{ Name = 'nothing in it'; Body = ''; Id = 'NotFound'; Detail = $null }
            @{ Name = 'a page of a proxy'; Body = '<html>not here</html>'; Id = 'NotFound'; Detail = $null }
            @{ Name = 'a list'; Body = '[1]'; Id = 'NotFound'; Detail = $null }
            @{ Name = 'broken JSON'; Body = '{"code":'; Id = 'NotFound'; Detail = $null }
            @{ Name = 'only the legacy key'; Body = '{"error":"Old text."}'; Id = 'NotFound'; Detail = 'Old text.' }
            @{ Name = 'the reason of an agent route'; Body = '{"status":"blocked","reason":"no_match"}'; Id = 'NotFound'; Detail = 'no_match' }
            @{ Name = 'an unknown charset'; Body = '{}'; Id = 'NotFound'; Detail = $null; Type = 'text/html; charset=none' }
        ) {
            $script:Reply.Text = $Body
            if ($Type) { $script:Reply.Type = $Type }
            try {
                $null = Invoke-Answered '404' "`$out = Get-FgHost -Id 5$($script:Look)"
            } finally { $script:Reply.Type = 'application/problem+json' }
            $script:Output[0].Out | Should -Be 0
            $script:Output[0].Errors | Should -Be 1
            $script:Output[0].Status | Should -Be 404
            $script:Output[0].Id | Should -BeLike "$Id,*"
            $script:Output[0].Detail | Should -Be $Detail
            $script:Output[0].Text | Should -Not -Match 'html'
        }

        # 206 is an answer that no route describes, so the generated code writes that error.
        It 'the error of a <_> holds no token, no cookie and no request body' -ForEach '401', '500', '206' {
            $script:Reply.Text = '{"code":"test.code","detail":"What went wrong."}'
            $null = Invoke-Answered "$_ Set-Cookie PHPSESSID=cookie_stub" @'
Update-FgHost -Id 5 -AdPass 'password_stub'
$record = $Error[0]
"errors: $($Error.Count)"
$record | Format-List * -Force | Out-String -Width 4000
$record.Exception | Format-List * -Force | Out-String -Width 4000
$record.TargetObject | Format-List * -Force | Out-String -Width 4000
$record.Exception.RequestMessage | Format-List * -Force | Out-String -Width 4000
"$($record.Exception)"
'@
            $script:Bodies.ToArray()[0] | Should -Match 'password_stub'
            $script:Output[0] | Should -BeExactly 'errors: 1'
            $script:Output -join "`n" | Should -Match 'RequestMessage'
            $script:Output -join "`n" | Should -Not -Match 'fog_stub|Bearer|password_stub'
            if ($_ -ne '206') { $script:Output -join "`n" | Should -Not -Match 'cookie_stub' }
        }

        It 'a <Status> is not an error: <Call>' -ForEach @(
            @{ Status = '304'; Call = 'Get-FgHost -Id 5 -IfNoneMatch ''"x"'''; Out = 0 }
            @{ Status = '304'; Call = 'Get-FgHost -Id 5 -IfNoneMatch ''"x"'' -PassThru'; Out = 1 }
            @{ Status = '202'; Call = 'Join-FgHost -Ids 5 -Description x'; Out = 0 }
            @{ Status = '202'; Call = 'Join-FgHost -Ids 5 -Description x -PassThru'; Out = 1 }
        ) {
            Invoke-Answered $Status "@($Call).Count; `$Error.Count" | Should -Not -BeNullOrEmpty
            $script:Output | Should -Be @($Out, 0)
        }
    }

    It 'a task start takes <Name>' -ForEach @(
        @{ Name = 'parameters'; Call = 'New-FgHostTask -Id 5 -TaskTypeId 1 -Shutdown -Wol:$false -DeploySnapins -1 -ImageId 7' }
        @{ Name = 'text, as from a file'; Call = 'New-FgHostTask -Id 5 -TaskTypeId "1" -Shutdown -Wol:$false -DeploySnapins "-1" -ImageId "7"' }
        @{ Name = 'a table'; Call = 'New-FgHostTask -Id 5 -Body @{ taskTypeID = 1; shutdown = $true; wol = $false; deploySnapins = -1; imageID = 7 }' }
        @{ Name = 'JSON'; Call = 'New-FgHostTask -Id 5 -Body ''{"taskTypeID":1,"shutdown":true,"wol":false,"deploySnapins":-1,"imageID":7}''' }
    ) {
        Invoke-Answered @() $Call | Should -BeExactly 'POST'
        $script:Problems | Should -BeNullOrEmpty
        $sent = $script:Bodies.ToArray()[0] | ConvertFrom-Json
        @($sent.PSObject.Properties).Count | Should -Be 5
        $sent.taskTypeID | Should -Be 1
        $sent.shutdown | Should -BeExactly $true
        $sent.wol | Should -BeExactly $false
        $sent.deploySnapins | Should -Be -1
        $sent.imageID | Should -Be 7
    }

    It '<Call> sends its value' -ForEach @(
        @{ Call = 'New-FgMulticastsession -Name x -Image 5'; Body = '{"image":"5","name":"x"}' }
        @{ Call = 'Update-FgMulticastsession -Id 5 -Image 6'; Body = '{"image":"6"}' }
        @{ Call = 'Join-FgMulticastsession -Ids 5 -Image 6'; Body = '{"ids":[5],"image":"6"}' }
    ) {
        $null = Invoke-Answered @() $Call
        $script:Problems | Should -BeNullOrEmpty
        $sent = $script:Bodies.ToArray()[0] | ConvertFrom-Json -AsHashtable
        $want = $Body | ConvertFrom-Json -AsHashtable
        ($sent.GetEnumerator() | Sort-Object Key | ConvertTo-Json -Compress) |
            Should -BeExactly ($want.GetEnumerator() | Sort-Object Key | ConvertTo-Json -Compress)
    }

    It 'no exported command has a parameter that can hold no value' {
        $shell = [powershell]::Create()
        [void]$shell.AddScript(@'
param($Manifest)
Import-Module $Manifest -ErrorAction Stop
foreach ($command in Get-Command -Module FogSdk) {
    foreach ($parameter in $command.Parameters.Values) {
        if ($parameter.ParameterType.FullName -match '^FogSdk\.Models\.IAny\b') { "$($command.Name) -$($parameter.Name)" }
    }
}
'@).AddArgument($script:Manifest)
        $found = @($shell.Invoke())
        $shell.Dispose()
        $found | Should -BeNullOrEmpty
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
