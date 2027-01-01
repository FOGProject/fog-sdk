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

        # HttpListener takes no port 0, so two free ones are found first. The second
        # one is another server for the module, and the requests to it count too.
        $probes = 1..2 | ForEach-Object { [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0) }
        $probes | ForEach-Object { $_.Start() }
        $port, $otherPort = $probes.LocalEndpoint.Port
        $probes | ForEach-Object { $_.Stop() }
        $script:Listener = [System.Net.HttpListener]::new()
        $script:Listener.Prefixes.Add("http://localhost:$port/")
        $script:Listener.Prefixes.Add("http://localhost:$otherPort/")
        $script:Listener.Start()
        $script:Here = "localhost:$port"
        $script:Other = "localhost:$otherPort"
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
                    $Reply.Authorization = $context.Request.Headers['Authorization']
                    $Reply.Sent = $context.Request.ContentType
                    # HttpListener refuses a body with these.
                    if ($context.Response.StatusCode -in 204, 304) { $bytes = [byte[]]::new(0) }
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

        $script:Document = Join-Path $PSScriptRoot '..' '..' 'spec' 'openapi' 'fog-v1.json'

        # JSON with its fields in one order, to compare a body.
        function script:Get-Sorted([string]$Json) {
            $body = $Json | ConvertFrom-Json -AsHashtable -DateKind String
            $sorted = [ordered]@{}
            foreach ($name in $body.Keys | Sort-Object) { $sorted[$name] = $body[$name] }
            $sorted | ConvertTo-Json -Depth 9 -Compress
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

    # FOG 1.8 and later send the number 2 in these fields, which the document
    # calls boolean. See the directives in spec/generators/autorest-readme.md.
    It 'shows <Value> in <Field> of <Name>' -ForEach @(
        foreach ($one in @{ Name = 'Get-FgTask'; Field = 'diskselect' }, @{ Name = 'Get-FgImageassociation'; Field = 'newest' }) {
            foreach ($value in $true, $false, 2) { $one + @{ Value = $value } }
        }
    ) {
        $script:Reply.Text = @{ id = 5; $Field = $Value } | ConvertTo-Json -Compress
        try { $null = Invoke-Answered '200' "(& $Name -Id 5).$Field" } finally { $script:Reply.Text = $null }
        $script:Problems | Should -BeNullOrEmpty
        $script:Output[-1] | Should -BeOfType $Value.GetType()
        $script:Output[-1] | Should -Be $Value
    }

    It 'sends a changed answer with a 2 in <Field>, and leaves the 2 out' -ForEach @(
        @{ Get = 'Get-FgTask'; Update = 'Update-FgTask'; Field = 'diskselect'; Change = 'Name'; Value = 'y' }
        @{ Get = 'Get-FgImageassociation'; Update = 'Update-FgImageassociation'; Field = 'newest'; Change = 'ImageId'; Value = 7 }
    ) {
        $script:Reply.Text = @{ id = 5; $Field = 2 } | ConvertTo-Json -Compress
        try {
            $sent = Invoke-Answered '200' "`$one = $Get -Id 5; `$one.$Change = '$Value'; $Update -Id 5 -Body `$one"
        } finally { $script:Reply.Text = $null }
        $script:Problems | Should -BeNullOrEmpty
        $sent | Should -Match '^GET,(PATCH|PUT)$'
        $body = $script:Bodies.ToArray()[-1] | ConvertFrom-Json -AsHashtable
        $body[$body.Keys.Where({ $_ -eq $Change })[0]] | Should -Be $Value
        $body.Keys | Should -Not -Contain $Field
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

    Context 'a redirect' {
        BeforeAll {
            # Every text of the last error, with its inner errors.
            $script:Dump = @'

; "errors: $($Error.Count)"
foreach ($record in $Error) {
    $record, $record.TargetObject, $record.Exception.RequestMessage | Format-List * -Force | Out-String -Width 4000
    "content: $($record.Exception.RequestMessage.Content)"
    for ($one = $record.Exception; $one; $one = $one.InnerException) { $one | Format-List * -Force | Out-String -Width 4000; "$one" }
}
'@
        }

        It 'a <Status> to <Where> on the same server is followed: <Method> becomes <Then>' -ForEach @(
            foreach ($where in '/fog/api/v1/host/6', 'http://{here}/fog/api/v1/host/6', '6') {
                @{ Status = 301; Where = $where; Method = 'POST'; Then = 'GET' }
                @{ Status = 302; Where = $where; Method = 'PATCH'; Then = 'PATCH' }
                @{ Status = 303; Where = $where; Method = 'PATCH'; Then = 'GET' }
                @{ Status = 307; Where = $where; Method = 'POST'; Then = 'POST' }
                @{ Status = 308; Where = $where; Method = 'PATCH'; Then = 'PATCH' }
            }
        ) {
            $call = if ($Method -eq 'POST') { 'New-FgHost -Name x' } else { 'Update-FgHost -Id 5 -Name x' }
            # A create takes only a 201 as its answer.
            $last = if ($Method -eq 'POST') { '201' } else { '200' }
            Invoke-Answered "$Status Location $($Where.Replace('{here}', $script:Here))", $last $call | Should -BeExactly "$Method,$Then"
            $script:Problems | Should -BeNullOrEmpty
            $path = if ($Where -eq '6' -and $Method -eq 'POST') { '/fog/api/v1/6' } else { '/fog/api/v1/host/6' }
            $script:Requests.ToArray()[1] | Should -BeExactly "$Then $path"
            $script:Bodies.ToArray()[1] | Should -BeExactly $(if ($Then -eq 'GET') { '' } else { $script:Bodies.ToArray()[0] })
            # The token goes only to the address of the connection.
            $script:Reply.Authorization | Should -BeNullOrEmpty
        }

        It 'a <Status> to another port gets nothing: <Call>' -ForEach @(
            foreach ($status in 301, 302, 303, 307, 308) {
                @{ Status = $status; Method = 'PATCH'; Call = 'Update-FgHost -Id 5 -AdPass "secret_stub"' }
                @{ Status = $status; Method = 'POST'; Call = 'Invoke-FgTokenOauth -ClientId ci -ClientSecret "secret_stub"' }
                @{ Status = $status; Method = 'GET'; Call = 'Get-FgHost -Id 5' }
            }
        ) {
            Invoke-Answered "$Status Location http://u:secret_stub@$($script:Other)/secret_stub?a=secret_stub" "$Call$($script:Dump)".Replace(
                '"secret_stub"', '("secret" + "_stub")') | Should -BeExactly $Method
            $script:Problems | Should -HaveCount 1
            $script:Problems[0] | Should -Match ([regex]::Escape("answered $Status with a redirect to http://$($script:Other),"))
            $script:Problems[0] | Should -Match 'Connect-FgServer'
            $script:Output[0] | Should -BeExactly 'errors: 1'
            $script:Output -join "`n" | Should -Match 'RedirectRefused'
            $script:Output -join "`n" | Should -Not -Match 'secret_stub|fog_stub|Bearer'
        }

        It 'a redirect to <Where> is an error, and names <Name>' -ForEach @(
            @{ Where = 'http://127.0.0.1:1/x'; Name = 'http://127.0.0.1:1' }
            @{ Where = '//other.invalid/x'; Name = 'http://other.invalid' }
            @{ Where = 'https://other.invalid/x'; Name = 'https://other.invalid' }
            @{ Where = 'ftp://localhost/x'; Name = 'ftp://localhost' }
        ) {
            Invoke-Answered "307 Location $Where" 'New-FgHost -Name x' | Should -BeExactly 'POST'
            $script:Problems | Should -HaveCount 1
            $script:Problems[0] | Should -Match ([regex]::Escape("a redirect to $Name,"))
        }

        It 'a chain stops at the step that leaves the server' {
            Invoke-Answered '307 Location /fog/api/v1/host/6', "307 Location http://$($script:Other)/x" 'Update-FgHost -Id 5 -Name x' |
                Should -BeExactly 'PATCH,PATCH'
            $script:Problems | Should -HaveCount 1
            $script:Problems[0] | Should -Match ([regex]::Escape($script:Other))
        }

        It 'a chain with no end stops after 50 steps' {
            $null = Invoke-Answered (@('302 Location /fog/api/v1/host/5') * 60) 'Get-FgHost -Id 5'
            $script:Requests.Count | Should -Be 51
        }

        # A stub has no TLS and no default port, so this is the rule itself.
        It 'from <From> to <To> is the same server: <Same>' -ForEach @(
            @{ From = 'http://fog'; To = 'https://FOG/x'; Same = $true }
            @{ From = 'https://fog'; To = 'http://fog'; Same = $false }
            @{ From = 'https://fog:8443'; To = 'http://fog:8443'; Same = $false }
            @{ From = 'http://fog'; To = 'https://fog:8443'; Same = $false }
            @{ From = 'http://fog:8080'; To = 'https://fog'; Same = $false }
            @{ From = 'https://fog:8443'; To = 'https://fog:8443/x'; Same = $true }
            @{ From = 'https://fog'; To = 'https://fog.example'; Same = $false }
            @{ From = 'https://[::1]'; To = 'https://[0:0:0:0:0:0:0:1]/x'; Same = $true }
        ) {
            $null = Invoke-Answered @() @"
[FogSdk.Module].Assembly.GetType('FogSdk.FogRedirect').GetMethod('IsSameHost', [Reflection.BindingFlags]'NonPublic, Static').Invoke(`$null, @([uri]'$From', [uri]'$To'))
"@
            $script:Problems | Should -BeNullOrEmpty
            $script:Output | Should -Be $Same
        }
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

    It 'gives up on a server that always answers <Status>' -ForEach @(
        @{ Status = '429 Retry-After 0'; Set = $null; Sent = 4 }
        @{ Status = '429'; Set = $null; Sent = 4 }
        @{ Status = '503 Retry-After 0'; Set = $null; Sent = 4 }
        @{ Status = '429 Retry-After 0'; Set = '6'; Sent = 7 }
    ) {
        try {
            $env:PS_HTTP_MAX_RETRIES_FOR_429 = $Set
            Invoke-Answered (@($Status) * 12) 'Get-FgHost -Id 5' | Should -BeExactly ((@('GET') * $Sent) -join ',')
            $script:Problems | Should -HaveCount 1
        } finally { Remove-Item Env:PS_HTTP_MAX_RETRIES_FOR_429 -ErrorAction Ignore }
    }

    Context '$ErrorActionPreference of a <_>' -ForEach 'script', 'function' {
        It '<Value> with <Call>' -ForEach @(
            foreach ($call in 'Get-FgHost -Id 5', 'Remove-FgHost -Id 5') {
                @{ Call = $call; Value = 'Stop'; Next = $false; Shown = 1; Kept = $null }
                @{ Call = $call; Value = 'Continue'; Next = $true; Shown = 1; Kept = 1 }
                @{ Call = $call; Value = 'SilentlyContinue'; Next = $true; Shown = 0; Kept = 1 }
                @{ Call = $call; Value = 'Ignore'; Next = $true; Shown = 0; Kept = 0 }
                @{ Call = "$call -ErrorAction Continue"; Value = 'Stop'; Next = $true; Shown = 1; Kept = 1 }
                @{ Call = "$call -ErrorAction Ignore"; Value = 'Stop'; Next = $true; Shown = 0; Kept = 0 }
                @{ Call = "$call -ErrorAction Stop"; Value = 'SilentlyContinue'; Next = $false; Shown = 1; Kept = $null }
            }
        ) {
            $line = $null
            while ($script:Answers.TryDequeue([ref]$line)) { $null = $line }
            $script:Answers.Enqueue('404')
            $null = Invoke-Caller $_ "`$ErrorActionPreference = '$Value'" "$Call; 'went on'; `$Error.Count"
            $script:Problems | Should -HaveCount $Shown
            $script:Output | Should -Be @(if ($Next) { 'went on', $Kept })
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
        @{ Name = 'parameters'; Way = { param($n, $v) "New-FgHostTask -Id 5 -$($n -replace '^debug$', 'DebugMode') $v$(if ($n -ne 'taskTypeID') { ' -TaskTypeId 14' })" } }
        @{ Name = 'a table'; Way = { param($n, $v) "New-FgHostTask -Id 5 -Body @{ $n = $v }" } }
        @{ Name = 'an object'; Way = { param($n, $v) "New-FgHostTask -Id 5 -Body ([pscustomobject]@{ $n = $v })" } }
        @{ Name = 'JSON'; Way = { param($n, $v) "New-FgHostTask -Id 5 -Body (@{ $n = $v } | ConvertTo-Json)" } }
        @{ Name = 'a table for a queued task'; Way = { param($n, $v) "New-FgTaskQueue -Id 5 -Body @{ $n = $v }" } }
    ) {
        # FOG acts on the type: true for deploySnapins is all snapins, and 1 is snapin 1.
        $schema = if ($Name -like '*queued*') { 'TaskRequest' } else { 'HostTaskRequest' }
        $fields = (Get-Content -Raw -LiteralPath $script:Document | ConvertFrom-Json -AsHashtable).components.schemas[$schema].properties
        $fields.Count | Should -BeGreaterThan 13
        $calls = [System.Collections.Generic.List[string]]::new()
        $want = [System.Collections.Generic.List[string]]::new()
        foreach ($field in $fields.GetEnumerator()) {
            foreach ($value in '"1"', '"0"', '1', '0', '$true', '$false') {
                $sent = $value.TrimStart('$')
                if ('integer' -eq $field.Value.type) {
                    if ($value[0] -eq '$') { continue }
                    $sent = $value.Trim('"')
                } elseif ($field.Value.type -is [string]) {
                    # A field for text takes a number as text, and no boolean.
                    if ($value[0] -eq '$') { continue }
                    if ($value[0] -ne '"') { $sent = "`"$value`"" }
                    if ($field.Value.enum) { $value = $sent = "`"$($field.Value.enum[0])`"" }
                }
                $call = & $Way $field.Key $value
                $calls.Add($call)
                # The task type is a mandatory parameter.
                $want.Add((Get-Sorted "{`"$($field.Key)`":$sent$(if ($call -like '*TaskTypeId 14') { ',"taskTypeID":14' })}"))
            }
        }
        $null = Invoke-Answered @() ($calls -join "`n")
        $script:Problems | Should -BeNullOrEmpty
        $script:Bodies.ToArray() | ForEach-Object { Get-Sorted $_ } | Should -BeExactly $want
    }

    It 'a body with <Body> sends <Sent>' -ForEach @(
        @{ Body = '''{"name":"x","imageID":"7"}'''; Sent = '{"name":"x","imageID":7}' }
        @{ Body = '@{ name = 5; imageID = "7" }'; Sent = '{"name":"5","imageID":7}' }
        @{ Body = '@{ name = "x"; pending = 0; enforce = $true }'; Sent = '{"name":"x","enforce":true,"pending":false}' }
        @{ Body = '@{ Name = "x"; IMAGEID = 7 }'; Sent = '{"name":"x","imageID":7}' }
        @{ Body = '@{ name = "x"; plugin = [pscustomobject]@{ a = 1.5; b = $null; c = @(1, "b") } }'; Sent = '{"name":"x","plugin":{"a":1.5,"b":null,"c":[1,"b"]}}' }
        @{ Body = '''{"name":"x","plugin":{"a":1.5,"b":null,"c":[1,"b"]}}'''; Sent = '{"name":"x","plugin":{"a":1.5,"b":null,"c":[1,"b"]}}' }
    ) {
        $null = Invoke-Answered @() "New-FgHost -Body $Body"
        $script:Problems | Should -BeNullOrEmpty
        Get-Sorted $script:Bodies.ToArray()[0] | Should -BeExactly (Get-Sorted $Sent)
    }

    It 'a body that cannot be sent is an error, and nothing is sent: <Call>' -ForEach @(
        @{ Call = 'New-FgHost -Body ''{"imageID":"secret_stub"}'''; Text = "The field 'ImageId' does not take" }
        @{ Call = 'New-FgHost -Body @{ imageID = "secret_stub" }'; Text = "The field 'ImageId' does not take" }
        @{ Call = 'New-FgHost -Body @{ imageID = 1.5 }'; Text = "The field 'ImageId' does not take" }
        @{ Call = 'New-FgHost -Body ''{"imageID":null}'''; Text = "The field 'imageID' is null" }
        @{ Call = 'New-FgHost -Body @{ pending = 7 }'; Text = "The field 'Pending' does not take" }
        @{ Call = 'New-FgHost -Body @{ name = $true }'; Text = "The field 'Name' does not take" }
        @{ Call = 'New-FgHost -Body @{ name = "a", "b" }'; Text = "The field 'Name' does not take" }
        @{ Call = 'Import-FgGroup -Body @{ version = 1; type = "group"; rows = @(); exported = "secret_stub" }'; Text = "The field 'Exported' does not take" }
        @{ Call = 'New-FgHost -Body @{ createdBy = "x" }'; Text = "The field 'createdBy' is set by the server" }
        @{ Call = 'New-FgHost -Body ''{"name":"secret_stub"'''; Text = 'The value is not a JSON object' }
        @{ Call = 'New-FgHost -Body ''["secret_stub"]'''; Text = 'The value is not a JSON object' }
        @{ Call = 'Update-FgHost -Id 5 -Body @{ deployed = "" }'; Text = "cannot clear the date and time in 'deployed'" }
        @{ Call = 'New-FgHostTask -Id 5 -Body @{ taskTypeID = 1; wool = 1 }'; Text = "The API has no field 'wool'" }
        @{ Call = 'Join-FgHost -Body @{ ids = 5, "secret_stub" }'; Text = 'An item of a list does not take' }
        @{ Call = 'Join-FgHost -Body ''{"ids":[5,"secret_stub"]}'''; Text = 'An item of a list does not take' }
    ) {
        Invoke-Answered @() $Call | Should -BeNullOrEmpty
        $script:Problems | Should -HaveCount 1
        $script:Problems[0] | Should -Match ([regex]::Escape($Text))
        $script:Problems[0] | Should -Not -Match 'secret_stub'
    }

    It 'nothing shows the value of a body that cannot be sent: <Name>' -ForEach @(
        @{ Name = 'JSON'; Call = 'Update-FgHost -Id 5 -Body $json' }
        @{ Name = 'broken JSON'; Call = 'Update-FgHost -Id 5 -Body ($json + "}")' }
        @{ Name = 'an object'; Call = 'Update-FgHost -Id 5 -Body ([pscustomobject]$table)' }
        @{ Name = 'a table'; Call = 'Update-FgHost -Id 5 -Body $table' }
        @{ Name = 'a table in the pipeline'; Call = '$table | Update-FgHost -Id 5'; Piped = $true }
        @{ Name = 'JSON in the pipeline'; Call = '$json | Update-FgHost -Id 5'; Piped = $true }
        @{ Name = 'a list'; Call = 'New-FgHost -Name x -Groups $json' }
    ) {
        # PowerShell keeps the piped object itself in the record, for every command.
        # Then only the message and the exceptions are ours.
        $record = if ($Piped) { '' } else { '$record, $record.CategoryInfo, $record.TargetObject | Format-List * -Force | Out-String -Width 4000' }
        $call = if ($Piped) { "$Call 2>&1 | ForEach-Object { `"`$_`" }" } else { "$Call *>&1" }
        # The secret is not in the text of the script, which an error shows too.
        $null = Invoke-Answered @() @"
`$table = @{ ADPass = 'secret' + '_stub'; imageID = 'x' }
`$json = `$table | ConvertTo-Json
`$VerbosePreference = `$DebugPreference = 'Continue'
@(try { $call } catch { "`$_" }) | ForEach-Object { `$_ | Format-List * -Force | Out-String -Width 4000 }
"errors: `$(`$Error.Count)"
foreach (`$record in `$Error) {
    $record
    for (`$one = `$record.Exception; `$one; `$one = `$one.InnerException) { `$one | Format-List * -Force | Out-String -Width 4000; "`$one" }
}
"@
        $script:Requests | Should -BeNullOrEmpty
        $script:Output -join "`n" | Should -Match 'errors: [1-9]'
        $script:Output -join "`n" | Should -Not -Match 'secret_stub'
    }

    It 'a null in a field that the document does not have stays a null: <Call>' -ForEach @(
        @{ Call = 'Update-FgHost -Id 5 -Body $h'; Sent = '{"name":"x","gone":null,"plugin":{"a":null,"b":[null,1,{"c":null}]}}' }
        @{ Call = 'Update-FgHost -Id 5 -Body ($h.ToJsonString() | ConvertFrom-Json -AsHashtable | ForEach-Object { $_.Remove("id"); $_ })'
            Sent = '{"name":"x","gone":null,"plugin":{"a":null,"b":[null,1,{"c":null}]}}' }
        @{ Call = 'Update-FgHost -Id 5 -Body @{ gone = $null }'; Sent = '{"gone":null}' }
        @{ Call = 'Update-FgHost -Id 5 -Body ''{"gone":null,"list":[null]}'''; Sent = '{"gone":null,"list":[null]}' }
        @{ Call = 'Join-FgHost -Body @{ ids = 5; gone = $null }'; Sent = '{"ids":[5],"gone":null}' }
    ) {
        $script:Reply.Text = '{"id":5,"name":"x","gone":null,"plugin":{"a":null,"b":[null,1,{"c":null}]}}'
        try {
            $null = Invoke-Answered '200' "`$h = Get-FgHost -Id 5; $Call; `$null -eq `$h.AdditionalProperties['plugin']['b'][0]"
        } finally { $script:Reply.Text = $null }
        $script:Problems | Should -BeNullOrEmpty
        $script:Output[-1] | Should -BeTrue
        Get-Sorted $script:Bodies.ToArray()[1] | Should -BeExactly (Get-Sorted $Sent)
    }

    It '<Call> clears the value' -ForEach @(
        @{ Call = 'Update-FgHost -Id 5 -Description ""'; Body = '{"description":""}' }
        @{ Call = 'Update-FgHost -Id 5 -Body @{ description = "" }'; Body = '{"description":""}' }
        @{ Call = 'Update-FgHost -Id 5 -ImageId 0'; Body = '{"imageID":0}' }
        @{ Call = 'Update-FgHostsoftware -Id 5 -Body @{ installDate = "" }'; Body = '{"installDate":""}' }
        @{ Call = 'Update-FgHostsoftware -Id 5 -Body ''{"installDate":""}'''; Body = '{"installDate":""}' }
        @{ Call = 'Join-FgHostsoftware -Body @{ ids = 5; installDate = "" }'; Body = '{"ids":[5],"installDate":""}' }
    ) {
        $null = Invoke-Answered @() $Call
        $script:Problems | Should -BeNullOrEmpty
        Get-Sorted $script:Bodies.ToArray()[0] | Should -BeExactly (Get-Sorted $Body)
    }

    It 'Invoke-FgTokenOauth sends the form, and no token next to it' {
        $script:Reply.Text = '{"access_token":"new_stub","token_type":"Bearer","expires_in":60,"scope":"a"}'
        try {
            Invoke-Answered '200' '(Invoke-FgTokenOauth -ClientId ci -ClientSecret "se cret&=+").AccessToken' | Should -BeExactly 'POST'
        } finally { $script:Reply.Text = $null }
        $script:Problems | Should -BeNullOrEmpty
        $script:Output | Should -Be 'new_stub'
        $script:Requests.ToArray()[0] | Should -Match '^POST /fog/api/v1/oauth/token$'
        $script:Reply.Sent | Should -BeExactly 'application/x-www-form-urlencoded'
        $script:Reply.Authorization | Should -BeNullOrEmpty
        ($script:Bodies.ToArray()[0] -split '&' | Sort-Object) -join '&' |
            Should -BeExactly 'client_id=ci&client_secret=se+cret%26%3D%2B&grant_type=client_credentials'
        $null = Invoke-Answered @() 'Get-FgHost -Id 5'
        $script:Reply.Authorization | Should -BeExactly 'Bearer fog_stub'
    }

    It 'the error of Invoke-FgTokenOauth holds no secret: <Status>' -ForEach @(
        @{ Status = '401'; Text = '{"error":"invalid_client","error_description":"Not known."}' }
        @{ Status = '400'; Text = '{"error":"invalid_scope","error_description":"Not known."}' }
        @{ Status = '206'; Text = '{}' }
    ) {
        $script:Reply.Text = $Text
        try {
            $null = Invoke-Answered $Status @'
Invoke-FgTokenOauth -ClientId ci -ClientSecret 'secret_stub'
$record = $Error[0]
"errors: $($Error.Count)"
foreach ($one in $record, $record.Exception, $record.TargetObject, $record.Exception.RequestMessage) {
    $one | Format-List * -Force | Out-String -Width 4000
}
"$($record.Exception)"
"content: $($record.Exception.RequestMessage.Content)"
'@
        } finally { $script:Reply.Text = $null }
        $script:Bodies.ToArray()[0] | Should -Match 'secret_stub'
        $script:Output[0] | Should -BeExactly 'errors: 1'
        $script:Output -join "`n" | Should -Not -Match 'secret_stub|fog_stub'
        $script:Output[-1] | Should -BeExactly 'content: '
    }

    It '<Call> sends its value' -ForEach @(
        @{ Call = 'New-FgMulticastsession -Name x -Image 5'; Body = '{"image":5,"name":"x"}' }
        @{ Call = 'Update-FgMulticastsession -Id 5 -Image 6'; Body = '{"image":6}' }
        @{ Call = 'Update-FgMulticastsession -Id 5 -Body @{ image = "6" }'; Body = '{"image":"6"}' }
        @{ Call = 'Join-FgMulticastsession -Ids 5 -Image 6'; Body = '{"ids":[5],"image":6}' }
        @{ Call = 'Invoke-FgAgentenrollSystem -CsrPem p -Identity @{ serial = "s" }'; Body = '{"csr_pem":"p","identity":{"serial":"s"},"protocol":1}' }
        @{ Call = 'Import-FgGroup -Version 1 -Type group -Rows @{ name = "a" } -Exported 2026-01-02'; Body = '{"format":"fog-export","version":1,"type":"group","rows":[{"name":"a"}],"exported":"2026-01-02T00:00:00.0000000{zone}"}' }
        @{ Call = 'Import-FgGroup -Body @{ version = 1; type = "group"; rows = @(@{ name = "a" }); exported = "2026-01-02 03:04:05" }'; Body = '{"format":"fog-export","version":1,"type":"group","rows":[{"name":"a"}],"exported":"2026-01-02T03:04:05.0000000{zone}"}' }
    ) {
        # These two routes do not answer with a 201, the default of the stub.
        $null = Invoke-Answered @(if ($Call -match '^(Import|Invoke)') { '202' }) $Call
        $script:Problems | Should -BeNullOrEmpty
        $zone = [datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Local).ToString('zzz')
        Get-Sorted $script:Bodies.ToArray()[0] | Should -BeExactly (Get-Sorted $Body.Replace('{zone}', $zone))
    }

    # .NET does not read TZ on Windows.
    It 'a date in <Zone>: <Value> goes out as <Sent>' -Skip:(-not $IsLinux) -ForEach @(
        # The summer time starts on 2026-03-08 in Chicago and on 2026-03-29 in Berlin.
        @{ Zone = 'America/Chicago'; Value = '2026-03-07 12:00:00'; Sent = '2026-03-07T12:00:00.0000000-06:00' }
        @{ Zone = 'America/Chicago'; Value = '2026-03-08 12:00:00'; Sent = '2026-03-08T12:00:00.0000000-05:00' }
        @{ Zone = 'Europe/Berlin'; Value = '2026-03-28 12:00:00'; Sent = '2026-03-28T12:00:00.0000000+01:00' }
        @{ Zone = 'Europe/Berlin'; Value = '2026-03-29 12:00:00'; Sent = '2026-03-29T12:00:00.0000000+02:00' }
        @{ Zone = 'Asia/Tokyo'; Value = '2026-01-02'; Sent = '2026-01-02T00:00:00.0000000+09:00' }
        @{ Zone = 'UTC'; Value = '2026-01-02 03:04:05'; Sent = '2026-01-02T03:04:05.0000000+00:00' }
        @{ Zone = 'America/Chicago'; Value = '2026-01-02T03:04:05Z'; Sent = '2026-01-02T03:04:05Z' }
        @{ Zone = 'Asia/Tokyo'; Value = '2026-07-02T03:04:05-04:00'; Sent = '2026-07-02T03:04:05-04:00' }
        # This hour comes two times in Berlin. The offset says which one it is.
        @{ Zone = 'Europe/Berlin'; Value = '2026-10-25T00:30:00Z'; Sent = '2026-10-25T00:30:00Z' }
        @{ Zone = 'Europe/Berlin'; Value = '2026-10-25T01:30:00Z'; Sent = '2026-10-25T01:30:00Z' }
    ) {
        $before = $env:TZ
        try {
            $env:TZ = $Zone
            [System.TimeZoneInfo]::ClearCachedData()
            $null = Invoke-Answered @() @"
Update-FgHost -Id 5 -Deployed '$Value'
Update-FgHost -Id 5 -Body @{ deployed = '$Value' }
Update-FgHost -Id 5 -Body '{"deployed":"$Value"}'
Update-FgHost -Id 5 -Body @{ deployed = [datetime]'$Value' }
Update-FgHost -Id 5 -Body @{ plugin = [datetime]'$Value' }
Update-FgHostsoftware -Id 5 -InstallDate '2026-03-08'
Update-FgHostsoftware -Id 5 -Body @{ installDate = '2026-03-08' }
"@
        } finally {
            $env:TZ = $before
            [System.TimeZoneInfo]::ClearCachedData()
        }
        $script:Problems | Should -BeNullOrEmpty
        $sentDates = $script:Bodies.ToArray() | ForEach-Object { ($_ | ConvertFrom-Json -AsHashtable -DateKind String).Values }
        $sentDates | Should -HaveCount 7
        foreach ($one in $sentDates[0..4]) {
            $one | Should -Match '(Z|[+-]\d\d:\d\d)$'
            # A date that has a zone can go out in another one. It is the same moment.
            if ($Value -notmatch 'T') { $one | Should -BeExactly $Sent }
            [datetimeoffset]::Parse($one, [cultureinfo]::InvariantCulture).UtcDateTime |
                Should -Be ([datetimeoffset]::Parse($Sent, [cultureinfo]::InvariantCulture).UtcDateTime)
        }
        $sentDates[5..6] | Should -BeExactly '2026-03-08', '2026-03-08'
    }

    It '<Call> gives the matches' -ForEach @(
        @{ Call = 'Find-FgSystem -Q x' }
        @{ Call = 'Find-FgSystemPost -Q x' }
        @{ Call = 'Find-FgSystemPath -Item x' }
        @{ Call = 'Find-FgSystemPathPost -Item x' }
    ) {
        $script:Reply.Text = '{"_query":"x","_lang":{"host":"Host"},"_results":{"host":2,"image":1},"host":[{"id":7,"name":"pc7"},{"id":8,"name":null}],"image":[{"id":9,"name":"w11"}],"zz-plugin":[]}'
        try {
            $null = Invoke-Answered '200' @"
`$found = $Call
`$found.host[0].id; `$found.Host[0].Name; `$found.host.Count; `$found.Image[0].Id; `$found.'zz-plugin'.Count; `$found.Query; `$found.Results['host']
`$found | Format-List | Out-String
`$found | ConvertTo-Json -Depth 5 -Compress
`$found.ToJsonString()
"@
        } finally { $script:Reply.Text = $null }
        $script:Problems | Should -BeNullOrEmpty
        $script:Output[0..6] | Should -Be 7, 'pc7', 2, 9, 0, 'x', 2
        $script:Output[7] | Should -Match '(?m)^host\s+: \{'
        $script:Output[7] | Should -Match '(?m)^image\s+: \{'
        foreach ($text in $script:Output[8..9]) {
            $json = $text | ConvertFrom-Json
            $json.host.id | Should -Be 7, 8
            $json.host[0].name | Should -BeExactly 'pc7'
            $json.image.id | Should -Be 9
        }
    }

    # The document says for each of these schemas that an answer can have more fields.
    It 'a field that the document does not name arrives in every object that can have one' {
        $shell = [powershell]::Create()
        [void]$shell.AddScript(@'
param($Manifest, $Url, $Document, $Answers, $Reply)
Import-Module $Manifest -ErrorAction Stop
Connect-FgServer -Server $Url -Token (ConvertTo-SecureString 'fog_stub' -AsPlainText -Force) -NoSave
# A schema with fields of its own that takes more of them, at any depth.
function Find-Open($Node, [string]$At) {
    if ($Node -is [System.Collections.IDictionary]) {
        if ($Node.properties -is [System.Collections.IDictionary] -and $Node.additionalProperties) { $At }
        foreach ($key in $Node.Keys) { Find-Open $Node[$key] "$At/$key" }
    } elseif ($Node -is [array]) {
        for ($i = 0; $i -lt $Node.Count; $i++) { Find-Open $Node[$i] "$At/$i" }
    }
}
# The answer of the stub, and how to get the object from it.
$special = @{
    '/components/schemas/Problem' = '404', '{0}', { try { Get-FgHost -Id 5 -ErrorAction Stop } catch { $_.Exception } }
    '/components/schemas/UnisearchResult' = '200', '{0}', { Find-FgSystem -Q x }
    '/paths//agent/v1/poll/post/responses/200/content/application/json/schema/properties/state' = '200', '{{"state":{0}}}', { (Invoke-FgAgentpollSystem -Body @{}).State }
}
$commands = @{}
foreach ($command in Get-Command -Module FogSdk -Verb Get | Where-Object { $_.Parameters.ContainsKey('Id') }) {
    foreach ($type in $command.OutputType.Name) { if ($type -notlike '*IProblem') { $commands[$type] = $command.Name } }
}
$plain = '{"id":5,"zz_new":{"a":1.5,"b":[{"c":null}]}}'
$matches7 = '{"id":5,"zz_new":[{"id":7,"name":"n"}]}'
foreach ($at in Find-Open (Get-Content -Raw -LiteralPath $Document | ConvertFrom-Json -AsHashtable) '') {
    $name = $at -replace '.*/'
    $class = "FogSdk.Models.$name" -as [type]
    $text = if ($name -eq 'UnisearchResult') { $matches7 } else { $plain }
    $problem = $null
    $kind = 'answer'
    try {
        if ($special[$at] -or $commands["FogSdk.Models.I$name"]) {
            $status, $format, $call = if ($special[$at]) { $special[$at] } else { '200', '{0}', { & $commands["FogSdk.Models.I$name"] -Id 5 -ErrorAction Stop } }
            $Reply.Text = $format -f $text
            $Answers.Enqueue($status)
            $got = & $call
        } else {
            # A body, which no command gives. It can also be written as JSON.
            $kind = 'body'
            $got = $class::FromJsonString($text)
        }
        $new = if ($name -eq 'Problem') { $got.AdditionalProperties['zz_new'] } else { $got.zz_new }
        if ($text -eq $matches7) { if ($new[0].Id -ne 7) { $problem = 'has no match' } }
        elseif ($new.a -ne 1.5 -or $new.b.Count -ne 1) { $problem = 'has no value' }
        if ($name -ne 'Problem' -and -not $problem) {
            if ("$($got.ToJsonString())" -notmatch '"zz_new":\s*[\[{]') { $problem = 'is not in ToJsonString' }
            elseif (($got | ConvertTo-Json -Depth 9) -notmatch '"zz_new"') { $problem = 'is not in ConvertTo-Json' }
            elseif (($got | Format-List | Out-String) -notmatch '(?m)^zz_new\s') { $problem = 'is not in Format-List' }
        }
    } catch { $problem = "$_" }
    [pscustomobject]@{ At = $at; Kind = $kind; Problem = $problem }
}
# The generator makes a second class for the body of a Join command.
foreach ($class in [FogSdk.Module].Assembly.GetTypes().Where({ $_.IsClass -and $_.Namespace -eq 'FogSdk.Models' -and $_.Name -like '*Join' })) {
    if (-not $class.GetInterfaces().Where({ $_.Name -eq 'IAssociativeArray`1' })) { continue }
    $got = $class::FromJsonString($plain)
    [pscustomobject]@{ At = $class.Name; Kind = 'join'; Problem = $(if ($got.zz_new.a -ne 1.5 -or $got.ToJsonString() -notmatch '"zz_new":\s*\{') { 'has no value' }) }
}
'@).AddArgument($script:Manifest).AddArgument($script:Url).AddArgument($script:Document).AddArgument($script:Answers).AddArgument($script:Reply)
        $line = $null
        while ($script:Answers.TryDequeue([ref]$line)) { $null = $line }
        try { $found = @($shell.Invoke()) } finally { $script:Reply.Text = $null }
        $failed = "$($shell.Streams.Error)"
        $shell.Dispose()
        $failed | Should -BeNullOrEmpty
        ($found | Where-Object Problem | ForEach-Object { "$($_.At) ($($_.Kind)): $($_.Problem)" }) | Should -BeNullOrEmpty
        @($found | Where-Object Kind -EQ 'answer').Count | Should -BeGreaterThan 75
        @($found | Where-Object Kind -EQ 'body').At | Should -Match '^/components/schemas/\w+Update$'
        @($found | Where-Object Kind -EQ 'join').Count | Should -BeGreaterThan 70
    }

    It 'a field with the name "<_>" does not lose the answer or the error' -ForEach @(
        'psobject', 'PSBase', 'psadapted', 'psextended', 'pstypenames', '', ' ', '*', 'ToString'
    ) {
        $script:Reply.Text = '{"id":5,"code":"test.code","name":"x","inventory":{"@":1},"@":"v","next":2}'.Replace('@', $_)
        try {
            $null = Invoke-Answered '200', '409' @"
`$h = Get-FgHost -Id 5
`$h.Name; `$h.next; `$h.AdditionalProperties['$_']; `$h.ToJsonString(); `$null -ne `$h.Inventory
try { Get-FgHost -Id 5 -ErrorAction Stop } catch { `$_.Exception.Status; `$_.Exception.Code; `$_.Exception.AdditionalProperties['$_'] }
"@
        } finally { $script:Reply.Text = $null }
        $script:Problems | Should -BeNullOrEmpty
        $script:Output[0..2] | Should -Be 'x', 2, 'v'
        ($script:Output[3] | ConvertFrom-Json -AsHashtable)[$_] | Should -BeExactly 'v'
        $script:Output[5..7] | Should -Be 409, 'test.code', 'v'
    }

    It 'a field of an error that the document does not name shows no secret' {
        $script:Reply.Text = '{"code":"test.code","request":{"adPass":"other_secret","body":"pw=pass\"word/stub","list":["Bearer fog_stub",4711]},"client_secret":"new_secret","fog_stub":"k","hint":"see page 3"}'
        try {
            $null = Invoke-Answered '500' @'
# Get-Error shows the line of the call, so the secrets are on another one.
$body = @{ adPass = 'pass"word/stub'; pin = 4711 }
try { Update-FgHost -Id 5 -Body $body -ErrorAction Stop } catch { $record = $_ }
$record.Exception.Status
$record.Exception.AdditionalProperties['hint']
$record.Exception.AdditionalProperties['request']['list'].Count
Get-Error -InputObject $record | Out-String -Width 4000
$record.Exception | Format-List * -Force | Out-String -Width 4000
$record.Exception.AdditionalProperties | ConvertTo-Json -Depth 9
'@
        } finally { $script:Reply.Text = $null }
        $script:Problems | Should -BeNullOrEmpty
        $script:Bodies.ToArray()[0] | Should -Match '4711'
        $script:Output[0..2] | Should -Be 500, 'see page 3', 2
        $script:Output[5] | Should -Match '\[redacted\]'
        $script:Output -join "`n" | Should -Not -Match 'other_secret|new_secret|word/stub|fog_stub|4711'
    }

    It 'the text of an error shows no secret of the request: <Name>' -ForEach @(
        @{ Name = 'a password and the token'; Status = '422'; Secret = 'pass"w/ö rd'; Call = 'Update-FgHost -Id 5 -Body @{ adPass = $secret }'
            Text = '{"code":"validation.failed","detail":"Not pass\"w/ö rd, pass\\\"w\\/\\u00F6 rd or pass%22w%2f%C3%B6+rd with fog_stub.","errors":[{"field":"adPass","code":"weak","message":"pass\"w/ö rd is weak, fog_stub"}]}'
            Detail = 'Not [redacted], [redacted] or [redacted] with [redacted].'; Errors = 'adPass|weak|[redacted] is weak, [redacted]' }
        @{ Name = 'a client secret in a form'; Status = '401'; Secret = 'client+s&cret'; Call = 'Invoke-FgTokenOauth -ClientId ci -ClientSecret $secret'
            Text = '{"error":"invalid_client","error_description":"ci with client+s&cret (client%2Bs%26cret) is not known."}'
            Detail = 'ci with [redacted] ([redacted]) is not known.'; Errors = '' }
        # Hidden where it stands alone. The words stay whole.
        @{ Name = 'a password of one character'; Status = '422'; Secret = 'a'; Call = 'Update-FgHost -Id 5 -Body @{ adPass = $secret }'
            Text = '{"code":"validation.failed","detail":"The name was already taken by another host.","errors":[{"field":"adPass","code":"weak","message":"\"a\" is a bad password"}]}'
            Detail = 'The name was already taken by another host.'; Errors = 'adPass|weak|"[redacted]" is [redacted] bad password' }
        @{ Name = 'an upload'; Status = '422'; Secret = 'unused'; Call = 'New-FgHost -Name x -HttpPipelinePrepend ([FogTest.Upload]::Step($type))'
            Text = '{"code":"validation.failed","detail":"The file came with fog_stub.","errors":[{"field":"file","code":"bad","message":"fog_stub"}],"echo":"fog_stub"}'
            Detail = 'The file came with [redacted].'; Errors = 'file|bad|[redacted]'; Upload = 'multipart/form-data' }
        @{ Name = 'a form with a password'; Status = '422'; Secret = 'unused'; Call = 'New-FgHost -Name x -HttpPipelinePrepend ([FogTest.Upload]::Step($type))'
            Text = '{"code":"validation.failed","detail":"form pass&word with fog_stub.","echo":"form pass&word"}'
            Detail = '[redacted] with [redacted].'; Errors = ''; Upload = 'application/x-www-form-urlencoded' }
    ) {
        $script:Reply.Text = $Text
        try {
            $null = Invoke-Answered $Status @"
`$secret = '$Secret'
`$type = '$Upload'
if (`$type) {
    Add-Type -ReferencedAssemblies ([FogSdk.Module].Assembly.Location), netstandard, System.Collections, System.Net.Http, System.Net.Primitives, System.Runtime -TypeDefinition @'
namespace FogTest {
    using System.Collections.Generic;
    using System.Net.Http;
    public static class Upload {
        public static FogSdk.Runtime.SendAsyncStep Step(string type) => (request, callback, next) => {
            if (type.StartsWith("multipart")) {
                var parts = new MultipartFormDataContent();
                parts.Add(new ByteArrayContent(new byte[] { 0, 255, 38, 61, 123 }), "file", "a.bin");
                request.Content = parts;
            } else {
                request.Content = new FormUrlEncodedContent(new Dictionary<string, string> { ["user"] = "x", ["password"] = "form pass&word" });
            }
            return next.SendAsync(request, callback);
        };
    }
}
'@
}
`$record = `$null
try { $Call -ErrorAction Stop } catch { `$record = `$_ }
`$record.Exception.Status
"`$(`$record.Exception.Detail)"
"`$(foreach (`$one in `$record.Exception.Errors) { `$one.Field, `$one.Code, `$one.Message -join '|' })"
`$record.Exception.Message
Get-Error -InputObject `$record | Out-String -Width 4000
`$record.Exception | Format-List * -Force | Out-String -Width 4000
"@
        } finally { $script:Reply.Text = $null }
        $script:Problems | Should -BeNullOrEmpty
        $script:Output[0] | Should -Be $Status
        if ($Upload) { $script:Reply.Sent | Should -BeLike "$Upload*" }
        $script:Output[1] | Should -BeExactly $Detail
        $script:Output[2] | Should -BeExactly $Errors
        $script:Output[3] | Should -BeLike "The FOG server answered $Status (*): $([WildcardPattern]::Escape($Detail))*"
        $all = $script:Output -join "`n"
        $all | Should -Not -Match 'fog_stub|form pass'
        if ($Secret.Length -gt 1) { $all | Should -Not -Match ([regex]::Escape($Secret)) }
    }

    It 'an error keeps its status and its code when the mask fails' {
        # The status in the text is no whole number, and reading it throws in the same step.
        $script:Reply.Text = '{"status":4.5,"code":"validation.failed","detail":"some text","errors":[{"field":"adPass","code":"weak","message":"some text"}]}'
        try {
            $null = Invoke-Answered '422' @'
try { Get-FgHost -Id 5 -ErrorAction Stop } catch { $problem = $_.Exception }
$problem.Status; $problem.Code; $problem.Errors[0].Field; $problem.Message
$problem | Format-List * -Force | Out-String -Width 4000
'@
        } finally { $script:Reply.Text = $null }
        $script:Problems | Should -BeNullOrEmpty
        $script:Output[0..2] | Should -Be 422, 'validation.failed', 'adPass'
        $script:Output -join "`n" | Should -Not -Match 'some text'
    }

    It 'an error with fields of other types is still the error' {
        $script:Reply.Text = '{"status":"x","code":7,"errors":["a",5],"error":{"a":1},"zz_new":2}'
        try {
            $null = Invoke-Answered '404' 'try { Get-FgHost -Id 5 -ErrorAction Stop } catch { $_.Exception.Status }'
        } finally { $script:Reply.Text = $null }
        $script:Problems | Should -BeNullOrEmpty
        $script:Output | Should -Be 404
    }

    It 'a field that the document does not name can be changed and sent: <Call>' -ForEach @(
        @{ Call = '$h.plugin = "new"; Update-FgHost -Id 5 -Body $h'; Sent = '{"name":"x","plugin":"new"}' }
        @{ Call = '$c = $h | Select-Object *; $c.plugin = "new"; Update-FgHost -Id 5 -Body $c'; Sent = '{"name":"x","plugin":"new"}' }
        @{ Call = '$c = $h | Select-Object *; Update-FgHost -Id 5 -Body $c'; Sent = '{"name":"x","plugin":{"a":1.5}}' }
    ) {
        $script:Reply.Text = '{"id":5,"name":"x","plugin":{"a":1.5}}'
        try { $null = Invoke-Answered '200' "`$h = Get-FgHost -Id 5; $Call" } finally { $script:Reply.Text = $null }
        $script:Problems | Should -BeNullOrEmpty
        Get-Sorted $script:Bodies.ToArray()[1] | Should -BeExactly (Get-Sorted $Sent)
    }

    It 'the culture <_> does not change a value of a field that the document does not name' -ForEach 'de-DE', 'ar-SA', '' {
        $script:Reply.Text = '{"id":5,"plugin":1234.5}'
        try {
            $null = Invoke-Answered '200' @"
[cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo('$_')
(Get-FgHost -Id 5).plugin -eq 1234.5
Update-FgHost -Id 5 -Body @{
    offset = [datetimeoffset]::new(2026, 1, 2, 3, 4, 5, [timespan]::FromHours(9)); date = [datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc)
    day = [dateonly]::new(2026, 1, 2); clock = [timeonly]::new(3, 4, 5); span = [timespan]::new(1, 2, 3, 4, 500)
    guid = [guid]'0F8FAD5B-D9CB-469F-A165-70867728950E'; version = [version]'1.9.0.4'; enum = [System.DayOfWeek]::Friday
    decimal = -1234.50d; double = -1234.5; single = [single]0.25; large = -12345678901234567890n; list = @(1.5d, [datetimeoffset]::new(2026, 1, 2, 3, 4, 5, [timespan]::Zero))
}
"@
        } finally { $script:Reply.Text = $null }
        $script:Problems | Should -BeNullOrEmpty
        $script:Output[0] | Should -BeTrue
        $body = $script:Bodies.ToArray()[1]
        foreach ($part in @(
            '"offset":"2026-01-02T03:04:05.0000000+09:00"', '"date":"2026-01-02T03:04:05.0000000Z"', '"day":"2026-01-02"', '"clock":"03:04:05.0000000"'
            '"span":"1.02:03:04.5000000"', '"guid":"0f8fad5b-d9cb-469f-a165-70867728950e"', '"version":"1.9.0.4"', '"enum":"Friday"'
            '"decimal":-1234.50', '"double":-1234.5', '"single":0.25', '"large":-12345678901234567890', '"list":[1.5,"2026-01-02T03:04:05.0000000+00:00"]'
        )) { $body.Replace(' ', '') | Should -BeLike "*$([WildcardPattern]::Escape($part))*" }
    }

    It 'a date with an offset in a field of the document keeps its moment' {
        $null = Invoke-Answered @() 'Update-FgHost -Id 5 -Body @{ deployed = [datetimeoffset]::new(2026, 1, 2, 3, 4, 5, [timespan]::FromHours(9)) }'
        $script:Problems | Should -BeNullOrEmpty
        $sent = ($script:Bodies.ToArray()[0] | ConvertFrom-Json -AsHashtable -DateKind String).deployed
        [datetimeoffset]::Parse($sent, [cultureinfo]::InvariantCulture).UtcDateTime | Should -Be ([datetime]::new(2026, 1, 1, 18, 4, 5, [System.DateTimeKind]::Utc))
    }

    It 'every body parameter keeps its value out of an error, and every dictionary shows its names' {
        $shell = [powershell]::Create()
        [void]$shell.AddScript(@'
param($Manifest)
Import-Module $Manifest -ErrorAction Stop
foreach ($command in Get-Command -Module FogSdk) {
    foreach ($one in $command.Parameters.Values) {
        $type = if ($one.ParameterType.IsArray) { $one.ParameterType.GetElementType() } else { $one.ParameterType }
        # The id of an object in the pipeline is no body.
        if ($one.Name -ne 'Body' -and ($type.Namespace -ne 'FogSdk.Models' -or $type.Name -eq 'IFogProjectApiIdentity')) { continue }
        [pscustomobject]@{ Kind = $(if ($one.Name -eq 'Body') { 'Body' } else { 'Part' }); Name = "$($command.Name) -$($one.Name)"
            Good = [bool]$one.Attributes.Where({ $_ -is [FogSdk.FogBodyTransformAttribute] }) }
    }
}
foreach ($type in [FogSdk.Module].Assembly.GetTypes().Where({ $_.IsClass -and $_.Namespace -eq 'FogSdk.Models' })) {
    $all = $type.GetInterfaces()
    if (-not $all.Where({ $_.Name -eq 'IAssociativeArray`1' })) { continue }
    # With a field of the document, it is an object that takes more fields.
    if ($all.GetProperties().Where({ $_.GetCustomAttributes([FogSdk.Runtime.InfoAttribute], $true) })) { continue }
    [pscustomobject]@{ Kind = 'Dictionary'; Name = $type.Name; Good = $type.IsSubclassOf([FogSdk.FogDictionary]) }
}
'@).AddArgument($script:Manifest)
        $found = @($shell.Invoke())
        $failed = "$($shell.Streams.Error)"
        $shell.Dispose()
        $failed | Should -BeNullOrEmpty
        @($found | Where-Object Kind -EQ 'Body').Count | Should -BeGreaterThan 200
        @($found | Where-Object Kind -EQ 'Dictionary').Count | Should -BeGreaterThan 25
        ($found | Where-Object Good -EQ $false).Name | Should -BeNullOrEmpty
    }

    It '<_> gives the text of the server' -ForEach 'Export-FgSystem', 'Get-FgSystemMetric' {
        $script:Reply.Text = "-- line 1`n'line' 2"
        $script:Reply.Type = 'text/plain; charset=utf-8'
        try { $null = Invoke-Answered '200' $_ } finally { $script:Reply.Text = $null; $script:Reply.Type = 'application/json' }
        $script:Problems | Should -BeNullOrEmpty
        $script:Output | Should -Be "-- line 1`n'line' 2"
    }

    It 'every exported command sends the one request of the document' {
        $shell = [powershell]::Create()
        [void]$shell.AddScript(@'
param($Manifest, $Url, $Document, $Requests, $Bodies, $Answers)
Import-Module $Manifest -ErrorAction Stop
Connect-FgServer -Server $Url -Token (ConvertTo-SecureString 'fog_stub' -AsPlainText -Force) -NoSave
$paths = (Get-Content -Raw -LiteralPath $Document | ConvertFrom-Json -AsHashtable).paths
$types = @{}
foreach ($type in [FogSdk.FogConnection].Assembly.GetTypes()) {
    $route = $type.GetCustomAttributes($false).Where({ $_.GetType().Name -eq 'HttpPathAttribute' })
    if ($route) { $types[$type.Name] = $route[0].Path }
}
# For a path with more than one method. Any other verb is a POST there.
$byVerb = @{ Get = 'get'; Find = 'get'; Measure = 'get'; Export = 'get'; Update = 'patch', 'post', 'put'; Join = 'put'; Remove = 'delete'; Clear = 'delete' }
$byName = @{ 'Invoke-FgAgentfeatureSystem' = 'get'; 'Join-FgGroupByName' = 'post'; 'Rename-FgImagestore' = 'patch' }

foreach ($command in Get-Command -Module FogSdk | Where-Object Definition -NotLike '*FogSdk.custom\*') {
    # An identity gives the same request as the id in it.
    foreach ($set in $command.ParameterSets | Where-Object Name -NotLike '*ViaIdentity*') {
        $problem = $null
        $template = $types["$($command.Name -replace '-')_$($set.Name)"]
        $path = $paths[$template]
        $method = @($path.Keys | Where-Object { $_ -in 'get', 'post', 'put', 'patch', 'delete' })
        if ($method.Count -gt 1) {
            $wanted = if ($byName.ContainsKey($command.Name)) { $byName[$command.Name] }
                elseif ($command.Name -like '*Post' -or -not $byVerb.ContainsKey($command.Verb)) { 'post' }
                else { $byVerb[$command.Verb] }
            # Where a path has both PATCH and PUT, the module has PATCH only.
            $method = @(@($wanted).Where({ $_ -in $method }, 'First'))
        }
        if ($method.Count -ne 1) {
            [pscustomobject]@{ Call = "$($command.Name) ($($set.Name))"; Route = $null; Problem = "$template has $($method.Count) methods for it" }
            continue
        }
        $operation = $path[$method[0]]
        $content = $operation.requestBody.content
        $example = if ($content) { @($content.Values)[0].example }

        $with = @{}
        foreach ($one in $set.Parameters | Where-Object { $_.IsMandatory -or ($_.Name -eq 'Body') }) {
            $with[$one.Name] = switch ($one.ParameterType) {
                ([int]) { 5 }
                ([int[]]) { 5, 6 }
                ([string]) { 'x' }
                ([string[]]) { 'x', 'y' }
                default { if ($one.Name -eq 'Body') { $example } else { $example.GetEnumerator().Where({ $_.Key -eq $one.Name }).Value } }
            }
        }
        $line = $null
        foreach ($queue in $Requests, $Bodies, $Answers) { while ($queue.TryDequeue([ref]$line)) { $null = $line } }
        $Answers.Enqueue(@($operation.responses.Keys -like '2*')[0])
        $Error.Clear()
        try { $null = & $command @with -ErrorAction SilentlyContinue } catch { $problem = "$_" }
        if ($Error.Count -gt 0) { $problem = "$($Error[0])" }

        $sent = $Requests.ToArray()
        $route = "$($method[0].ToUpperInvariant()) $template"
        $like = '^' + $method[0] + ' /fog/api/v1' + ([regex]::Escape($template) -replace '\\\{[^}]+\}', '[^/?]+') + '(\?|$)'
        $problem = if ($problem) { $problem }
            elseif ($sent.Count -ne 1) { "$($sent.Count) requests" }
            elseif ($sent[0] -notmatch $like) { "sent $($sent[0])" }
            elseif ($content -and -not $Bodies.ToArray()[0]) { 'sent no body' }
            elseif (-not $content -and $Bodies.ToArray()[0]) { 'sent a body' }
        [pscustomobject]@{ Call = "$($command.Name) ($($set.Name)) $($with.Keys)"; Route = $route; Problem = $problem }
    }
}
'@).AddArgument($script:Manifest).AddArgument($script:Url).AddArgument($script:Document).AddArgument($script:Requests).AddArgument($script:Bodies).AddArgument($script:Answers)
        $calls = @($shell.Invoke())
        $failed = "$($shell.Streams.Error)"
        $shell.Dispose()
        $failed | Should -BeNullOrEmpty
        $calls.Count | Should -BeGreaterThan 800
        @($calls | Where-Object Problem | ForEach-Object { "$($_.Call): $($_.Problem)" }) | Should -BeNullOrEmpty

        # And each route of the document has a command, but these. A route that is
        # not here fails, and so does one here that has a command now.
        $without = @{
            'POST /snapin/createwithfile'               = 'AutoRest writes no code that compiles for a form with a file.'
            'POST /storagegroup/{id}/uploadsnapinfiles' = 'AutoRest writes no code that compiles for a form with a file.'
            'GET /agent/v1/payload/{capability}/{id}'   = 'Only the agent calls it, with its own credential, and the answer is a file.'
            'PUT /system/userpref/{key}'                = 'POST is the same operation, and Update-FgSystemPref sends it.'
        }
        $paths = (Get-Content -Raw -LiteralPath $script:Document | ConvertFrom-Json -AsHashtable).paths
        $missing = foreach ($path in $paths.GetEnumerator()) {
            foreach ($method in $path.Value.Keys | Where-Object { $_ -in 'get', 'post', 'put', 'patch', 'delete' }) {
                # The build stops when PUT is not the same as the PATCH of its path.
                if ($method -eq 'put' -and $path.Value.patch) { continue }
                $route = "$($method.ToUpperInvariant()) $($path.Key)"
                if ($route -cnotin $calls.Route) { $route }
            }
        }
        $missing | Sort-Object | Should -BeExactly ($without.Keys | Sort-Object)

        # A script can call these by hand, so PACKAGE.md names each one. The PUT has
        # a command that does the same.
        $package = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '..' 'PACKAGE.md')
        @($without.Keys | Where-Object { $_ -ne 'PUT /system/userpref/{key}' -and -not $package.Contains("``$_``") }) | Should -BeNullOrEmpty
    }

    It '-Generation is on the task command of a host only' {
        $shell = [powershell]::Create()
        [void]$shell.AddScript(@'
param($Manifest)
Import-Module $Manifest -ErrorAction Stop
(Get-Command -Module FogSdk -Name New-Fg*Task, New-FgTaskQueue).Where({ $_.Parameters.ContainsKey('TaskTypeId') }) |
    ForEach-Object { "$($_.Name) $($_.Parameters.ContainsKey('Generation'))" }
'@).AddArgument($script:Manifest)
        $found = @($shell.Invoke())
        $shell.Dispose()
        $found.Count | Should -BeGreaterThan 7
        $found -like '* True' | Should -BeExactly 'New-FgHostTask True'
    }

    It 'an object with names of its own shows them: <Name>' -ForEach @(
        @{ Name = 'the firmware files'; Call = '(Get-FgImagetransferFirmwareCache).Files'; Key = 'a.cab'; Look = '$v["a.cab"].Size'; Want = 7
            Text = '{"files":{"a.cab":{"size":7,"mtime":1,"sha256":"x"}}}'; Json = '"a.cab":{"Mtime":1,"Sha256":"x","Size":7}' }
        @{ Name = 'the preferences of a user'; Call = '(Get-FgSystemPref).Prefs'; Key = 'a.b'; Look = '$v["a.b"]'; Want = 'c'
            Text = '{"prefs":{"a.b":"c"}}'; Json = '"a.b":"c"' }
        @{ Name = 'the target of an agent poll'; Call = '(Invoke-FgAgentpollSystem -Body @{}).DirectoryRejoinTarget'; Key = 'ou'; Look = '$v.ou'; Want = 'x'
            Text = '{"directory_rejoin":{"target":{"ou":"x","n":null}}}'; Json = '"n":null,"ou":"x"' }
        @{ Name = 'the image of an image transfer'; Call = '(Grant-FgImagetransfer -Id 5).Image'; Key = 'name'; Look = '$v["name"]'; Want = 'x'; Status = '201'
            Text = '{"image":{"name":"x","size":[1,2]}}'; Json = '"name":"x","size":[1,2]' }
        @{ Name = 'the counts of a search'; Call = '(Find-FgSystem -Q x).Results'; Key = 'host'; Look = '$v["host"]'; Want = 2
            Text = '{"_query":"x","_lang":{"host":"Host"},"_results":{"host":2}}'; Json = '"host":2' }
        @{ Name = 'a row of an export'; Call = '(Export-FgGroup).Rows[0]'; Key = 'name'; Look = '$v["name"]'; Want = 'x'
            Text = '{"rows":[{"name":"x"}]}'; Json = '"name":"x"' }
    ) {
        $script:Reply.Text = $Text
        try {
            $null = Invoke-Answered $(if ($Status) { $Status } else { '200' }) @"
`$v = $Call
"`$(`$v.Keys | Sort-Object)"; $Look; `$v.Count
`$sorted = [ordered]@{}; foreach (`$one in (`$v | ConvertTo-Json -Depth 5 | ConvertFrom-Json -AsHashtable).GetEnumerator() | Sort-Object Key) {
    `$sorted[`$one.Key] = if (`$one.Value -is [System.Collections.IDictionary]) {
        `$inner = [ordered]@{}; foreach (`$key in `$one.Value.Keys | Sort-Object) { `$inner[`$key] = `$one.Value[`$key] }; `$inner
    } else { `$one.Value }
}
`$sorted | ConvertTo-Json -Depth 5 -Compress
`$v | Format-List | Out-String
[pscustomobject]@{ Parent = `$v } | ConvertTo-Json -Depth 5
"@
        } finally { $script:Reply.Text = $null }
        $script:Problems | Should -BeNullOrEmpty
        $script:Output[0] -split ' ' | Should -Contain $Key
        $script:Output[1] | Should -Be $Want
        $script:Output[2] | Should -BeGreaterThan 0
        $script:Output[3] | Should -BeExactly "{$Json}"
        $script:Output[4] | Should -Match ([regex]::Escape($Key))
        $script:Output[5] | Should -Match ([regex]::Escape($Key))
    }

    Context 'a value with no type in the document' {
        AfterEach { $script:Reply.Text = $null }

        It 'keeps <Name>' -ForEach @(
            @{ Name = 'a number'; Json = '7'; Look = '$v -is [int]; $v -gt 5; $v + 1'; Want = $true, $true, 8 }
            @{ Name = 'a large number'; Json = '4294967296'; Look = '$v -is [long]; $v'; Want = $true, 4294967296 }
            @{ Name = 'a fraction'; Json = '1.5'; Look = '$v -is [double]; $v'; Want = $true, 1.5 }
            @{ Name = 'a text'; Json = '"a text"'; Look = '$v -is [string]; $v'; Want = $true, 'a text' }
            @{ Name = 'a text that is a number'; Json = '"07"'; Look = '$v -is [string]; $v'; Want = $true, '07' }
            @{ Name = 'true'; Json = 'true'; Look = '$v -is [bool]; $v'; Want = $true, $true }
            @{ Name = 'false'; Json = 'false'; Look = '$v -is [bool]; $v'; Want = $true, $false }
            @{ Name = 'a list'; Json = '[3,"b",null]'; Look = '$v.Count; $v[0]; $v[1]; $null -eq $v[2]'; Want = 3, 3, 'b', $true }
            @{ Name = 'a list of one'; Json = '[3]'; Look = '$v -is [array]; $v.Count'; Want = $true, 1 }
            @{ Name = 'an empty list'; Json = '[]'; Look = '$v -is [array]; $v.Count'; Want = $true, 0 }
            @{ Name = 'an object'; Json = '{"id":3,"name":"b"}'; Look = '$v.id; $v.name'; Want = 3, 'b' }
            @{ Name = 'an object in an object'; Json = '{"a":{"b":[{"c":true}]}}'; Look = '$v.a.b[0].c'; Want = , $true }
            @{ Name = 'an object with names that differ in case'; Json = '{"a":1,"A":2,"":3}'; Look = '$v["a"]; $v["A"]; $v[""]'; Want = 1, 2, 3 }
            @{ Name = 'null'; Json = 'null'; Look = '$null -eq $v'; Want = , $true }
        ) {
            $script:Reply.Text = '{"id":5,"hostcount":' + $Json + '}'
            $null = Invoke-Answered '200' "`$g = Get-FgGroup -Id 5; `$v = `$g.Hostcount; $Look; `$g | ConvertTo-Json -Depth 9; `$g.ToJsonString()"
            $script:Problems | Should -BeNullOrEmpty
            $script:Output[0..($Want.Count - 1)] | Should -Be $Want
            if ($Name -match 'case') { return }
            $sent = $Json | ConvertFrom-Json -NoEnumerate | ConvertTo-Json -Depth 9 -Compress
            ConvertTo-Json -InputObject ($script:Output[-2] | ConvertFrom-Json).Hostcount -Depth 9 -Compress | Should -BeExactly $sent
            if ($Json -ne 'null') {
                ConvertTo-Json -InputObject ($script:Output[-1] | ConvertFrom-Json).hostcount -Depth 9 -Compress | Should -BeExactly $sent
            }
        }

        It 'is null when the server does not send it' {
            $script:Reply.Text = '{"id":5}'
            $null = Invoke-Answered '200' '$null -eq (Get-FgGroup -Id 5).Hostcount'
            $script:Output | Should -Be $true
        }

        It 'shows in the default view' {
            $script:Reply.Text = '{"id":5,"hostcount":7,"grants_list":"a text"}'
            $null = Invoke-Answered '200' 'Get-FgGroup -Id 5 | Out-String'
            $script:Output[0] | Should -Match '(?m)^Hostcount +: 7\s*$'
            $script:Output[0] | Should -Match '(?m)^GrantsList +: a text\s*$'
        }

        It 'is not in what <Call> sends' -ForEach @(
            @{ Call = 'Join-FgGroup -Body $g' }
            @{ Call = '$g | Join-FgGroup' }
            @{ Call = '$g | New-FgGroup' }
            @{ Call = 'Update-FgGroup -Id 5 -Name x -Description $g.Description' }
        ) {
            $script:Reply.Text = '{"id":5,"name":"x","description":"d","hostcount":7,"members":[1],"grants":{"a":1}}'
            $null = Invoke-Answered '200' "`$g = Get-FgGroup -Id 5; $Call"
            $sent = $script:Bodies.ToArray()[1] | ConvertFrom-Json -AsHashtable
            ($sent.Keys | Sort-Object) -join ',' | Should -BeExactly 'description,name'
        }

        It 'a list of them is the output of Get-FgGroupId: <Json>' -ForEach @(
            @{ Json = '[3,4]'; Want = 3, 4 }
            @{ Json = '[3]'; Want = , 3 }
            @{ Json = '["a",null,"b"]'; Want = 'a', $null, 'b' }
        ) {
            $script:Reply.Text = '{"data":' + $Json + '}'
            $null = Invoke-Answered '200' 'Get-FgGroupId'
            $script:Problems | Should -BeNullOrEmpty
            $script:Output | Should -Be $Want
        }

        It 'a list of objects has the members of each one' {
            $script:Reply.Text = '{"data":[{"id":3,"name":"a"},{"id":4,"name":"b"}]}'
            $null = Invoke-Answered '200' '(Get-FgGroupId).name -join ","'
            $script:Output | Should -Be 'a,b'
        }

        It 'a whole answer with no type has its members' {
            $script:Reply.Text = '{"openapi":"3.0.3","paths":{"/a":{"get":1}}}'
            $null = Invoke-Answered '200' '$d = Get-FgSystemOpenapi; $d.openapi; $d.paths."/a".get'
            $script:Output | Should -Be '3.0.3', 1
        }
    }

    It 'a connect and a sign-out leave nothing in $Error, <Name>' -Skip:(-not $IsLinux) -ForEach @(
        @{ Name = 'without secret-tool'; Tool = $false }
        @{ Name = 'with secret-tool and no saved token'; Tool = $true }
    ) {
        # The PATH has only what the file store uses, and the token goes there too.
        $bin = (New-Item -ItemType Directory -Path (Join-Path $TestDrive "bin-$Tool")).FullName
        foreach ($name in 'chmod', 'stat') {
            $null = New-Item -ItemType SymbolicLink -Path (Join-Path $bin $name) -Target (Get-Command $name -CommandType Application)[0].Source
        }
        if ($Tool) {
            Set-Content -LiteralPath (Join-Path $bin 'secret-tool') -Value "#!/bin/sh`necho none >&2`n[ `"`$1`" = store ]"
            chmod 755 (Join-Path $bin 'secret-tool')
        }
        $file = Join-Path $bin 'call.ps1'
        Set-Content -LiteralPath $file -Value @'
param($Manifest, $Bin, $Tool)
Import-Module $Manifest -ErrorAction Stop
$Error.Clear()
$ConfirmPreference = 'None'
$PSNativeCommandUseErrorActionPreference = $true
$env:PATH = $Bin
$env:XDG_STATE_HOME = $Bin
if ($Tool) { $env:DBUS_SESSION_BUS_ADDRESS = 'unix:path=/none' }
Connect-FgServer -Server fog.invalid -Token (ConvertTo-SecureString 'fog_stub' -AsPlainText -Force)
"$((Get-FgConnection).Tier) $($Error.Count)"
Disconnect-FgServer -Forget -WarningAction Ignore
Disconnect-FgServer -Forget -Server fog.invalid -WarningAction Ignore
"$($Error.Count)"
'@
        $seen = & ([Environment]::ProcessPath) -NoProfile -NonInteractive -Command "& '$file' '$($script:Manifest)' '$bin' `$$Tool"
        $seen | Should -Be $(if ($Tool) { 'SecretService 0' } else { 'File 0' }), '0'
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
