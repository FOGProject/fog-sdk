# MIT License
# Copyright (c) 2026 FOG Project

BeforeAll { . $PSScriptRoot/Common.ps1 }

Describe 'the client' {
    BeforeEach { Start-Case }
    AfterEach { Stop-Case }

    It 'CL-1 one connection holds the options, and every function uses the last one' {
        Add-Step $stub @{ Body = @{ id = 1 } } @{ Body = @{ id = 2 } }
        (Get-FgV2Host -Id 1).id | Should -Be 1
        $other = Connect-Stub @{ MaxRetries = 5; TimeoutSeconds = 7 }
        $other.MaxRetries | Should -Be 5
        $other.TimeoutSeconds | Should -Be 7
        (Get-FgV2Connection) | Should -Be $other
        (Get-FgV2Host -Id 2 -Connection $fog).id | Should -Be 2
    }

    It 'CL-1 a call with no connection raises, and so does an object that is none' {
        Disconnect-FgV2Server
        Get-FgV2Connection | Should -BeNullOrEmpty
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception | Should -BeOfType ([FogError])
        (Get-Raised { Get-FgV2Host -Id 1 -Connection $fog }).Exception.Message | Should -Match 'closed'
        (Get-Raised { Get-FgV2Host -Id 1 -Connection ([pscustomobject]@{ BaseUrl = 'x' }) }).Exception |
            Should -BeOfType ([FogError])
    }

    It 'CL-1 disconnecting ends a call of another runspace with a FogError' {
        $gate = [System.Threading.ManualResetEventSlim]::new($false)
        Add-Step $stub @{ Gate = $gate }
        $job = Start-Background { param($Fog) try { New-FgV2Host -Name a -Connection $Fog } catch { $_.Exception } } $fog
        Wait-Until { $stub.Requests.Count -eq 1 }
        Disconnect-FgV2Server $fog
        $failure = Receive-Background $job
        $gate.Set()
        $failure.GetType().Name | Should -Be 'FogError'
        $failure.Message | Should -Match 'closed'
        $failure.IdempotencyKey | Should -Be $stub.Requests[0].Headers['Idempotency-Key']
    }

    It 'CL-1 disconnecting ends a call before its next attempt' {
        Add-Step $stub (Get-Problem 503 'server.unavailable')
        $clock.OnSleep = { Disconnect-FgV2Server $fog }
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.Message | Should -Match 'closed'
        $clock.OnSleep = $null
    }

    It 'CL-1 several runspaces can use one connection' {
        Add-Step $stub @{ Body = @{ id = 1 } } @{ Body = @{ id = 1 } } @{ Body = @{ id = 1 } }
        $jobs = 1..3 | ForEach-Object { Start-Background { param($Fog) (Get-FgV2Host -Id 1 -Connection $Fog).id } $fog }
        ($jobs | ForEach-Object { Receive-Background $_ }) -join ' ' | Should -Be '1 1 1'
    }

    It 'CL-2 slashes at the end are dropped, and /api/v2 is added' {
        Add-Step $stub @{ Body = @{ id = 1 } }
        $slashes = Connect-Stub @{ BaseUrl = "$($stub.Url)//" }
        $slashes.BaseUrl | Should -Be $stub.Url
        $null = Get-FgV2Host -Id 1
        $stub.Requests[0].Target | Should -Be '/fog/api/v2/hosts/1'
    }

    It 'CL-2 there is no default server' {
        (Get-Raised { Connect-FgV2Server -Token (ConvertTo-Secret 'x') }).Exception | Should -BeOfType ([FogError])
    }

    It 'CL-3 a base URL that is not plain https raises: <_>' -ForEach @(
        'http://fog.example.com', 'ftp://fog.example.com', 'fog.example.com', '', 'https://', 'https://u@h/fog',
        'https://u:p@h/fog', 'https://@h/fog', 'https://h/fog?', 'https://h/fog?a=1', 'https://h/fog#', 'https://h/fog#a'
    ) {
        $given = $_
        $record = Get-Raised { Connect-FgV2Server $given -Token (ConvertTo-Secret 'x') }
        $record.Exception.GetType().Name | Should -Be 'FogError'
    }

    It 'CL-3 -AllowHttp allows only http' {
        (Connect-FgV2Server http://fog.example.com -AllowHttp -Token (ConvertTo-Secret 'x')).BaseUrl |
            Should -Be 'http://fog.example.com'
        (Get-Raised { Connect-FgV2Server ftp://h -AllowHttp -Token (ConvertTo-Secret 'x') }).Exception |
            Should -BeOfType ([FogError])
        (Get-Raised { Connect-FgV2Server http://h/? -AllowHttp -Token (ConvertTo-Secret 'x') }).Exception |
            Should -BeOfType ([FogError])
    }

    Context 'the environment' {
        AfterEach { $env:FOG_SDK_SERVER = $env:FOG_SDK_TOKEN = $null }

        It 'CL-4 fills what is missing, and an option wins' {
            $env:FOG_SDK_SERVER = $stub.Url
            $env:FOG_SDK_TOKEN = 'fog_env'
            Add-Step $stub @{ Body = @{ id = 1 } } @{ Body = @{ id = 1 } }
            $null = Connect-FgV2Server -AllowHttp
            $null = Get-FgV2Host -Id 1
            $null = Connect-FgV2Server -AllowHttp -Token (ConvertTo-Secret 'fog_given')
            $null = Get-FgV2Host -Id 1
            (Get-Bearer $stub) -join ' ' | Should -Be 'fog_env fog_given'
            (Connect-FgV2Server https://given.example.com).BaseUrl | Should -Be 'https://given.example.com'
        }

        It 'CL-4 an empty variable is not set' {
            $env:FOG_SDK_SERVER = ''
            $env:FOG_SDK_TOKEN = ''
            (Get-Raised { Connect-FgV2Server }).Exception.Message | Should -Match 'no server'
            (Get-Raised { Connect-FgV2Server https://h }).Exception.Message | Should -Match 'no credential'
        }
    }

    It 'CL-5 the defaults' {
        $fog.TimeoutSeconds | Should -Be 60
        $fog.ConnectTimeoutSeconds | Should -Be 10
        $fog.MaxRetries | Should -Be 2
    }

    It 'CL-5 a bad time raises: <_>' -ForEach @(0, -1, 2147483.5, [double]::NaN, [double]::PositiveInfinity, '5', $true) {
        $given = $_
        foreach ($name in 'TimeoutSeconds', 'ConnectTimeoutSeconds') {
            $option = @{ $name = $given }
            (Get-Raised { Connect-Stub $option }).Exception.GetType().Name | Should -Be 'FogError'
        }
        (Get-Raised { Get-FgV2Host -Id 1 -TimeoutSeconds $given }).Exception.GetType().Name | Should -Be 'FogError'
    }

    It 'CL-5 a bad count raises: <_>' -ForEach @(-1, 1.5, 2.0, '2', $true) {
        $given = $_
        (Get-Raised { Connect-Stub @{ MaxRetries = $given } }).Exception.GetType().Name | Should -Be 'FogError'
        (Get-Raised { Get-FgV2Host -Id 1 -MaxRetries $given }).Exception.GetType().Name | Should -Be 'FogError'
    }

    It 'CL-5 the largest timeout is allowed' {
        Add-Step $stub @{ Body = @{ id = 1 } }
        (Get-FgV2Host -Id 1 -TimeoutSeconds 2147483).id | Should -Be 1
    }

    It 'CL-5 the timeout covers a server that never answers' {
        $gate = [System.Threading.ManualResetEventSlim]::new($false)
        Add-Step $stub @{ Gate = $gate }
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $failure = (Get-Raised { Get-FgV2Host -Id 1 -TimeoutSeconds 0.3 -MaxRetries 0 }).Exception
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 5
        $gate.Set()
        $failure | Should -BeOfType ([FogTimeoutError])
        $failure.Message | Should -Match '0\.3 s'
    }

    It 'CL-5 the timeout covers a slow body' {
        Add-Step $stub @{ Body = @{ text = 'x' * 200 }; Drip = 50 }
        $failure = (Get-Raised { Get-FgV2Host -Id 1 -TimeoutSeconds 0.5 -MaxRetries 0 }).Exception
        $failure | Should -BeOfType ([FogTimeoutError])
    }

    It 'CL-5 a timed-out upload never arrives complete' {
        $raw = New-RawServer -Delay
        try {
            # Not localhost: Windows tries ::1 first, which takes 2 s to fail.
            $null = Connect-FgV2Server "http://127.0.0.1:$($raw.Port)/fog" -AllowHttp -Token (ConvertTo-Secret 'x')
            $big = @{ name = 'big.bin'; data = [byte[]]::new(30MB) }
            $failure = (Get-Raised { Invoke-FgV2StorageGroupUploadSnapinFiles -Id 1 -SnapinFiles $big -TimeoutSeconds 1 -MaxRetries 0 }).Exception
            $failure | Should -BeOfType ([FogTimeoutError])
            $raw.Started | Should -Be 1 -Because 'the request must have reached the server before the timeout'
            $raw.Go.Set()
            Wait-Until { $raw.Finished -ge 1 }
            $raw.Complete | Should -BeFalse -Because "$($raw.Bytes) bytes arrived"
            $raw.Started | Should -Be 1
        } finally { Remove-RawServer $raw }
    }

    It 'CL-5 the connect timeout is its own' {
        # An address that is reserved for documents: nothing answers there.
        $null = Connect-FgV2Server https://192.0.2.1/fog -ConnectTimeoutSeconds 0.3 -MaxRetries 0 -Token (ConvertTo-Secret 'x')
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 10
        # A machine with no route refuses at once.
        $failure | Should -BeOfType ([FogConnectionError])
    }

    It 'CL-5 the first connection of Windows PowerShell has the connect timeout' {
        & $Module { $script:OwnConnectTimeout = $true }
        try {
            Add-Step $stub @{ Body = @{ id = 1 } }
            (Get-FgV2Host -Id 1).id | Should -Be 1
            # A task that never ends stands for a server that takes no connection.
            & $Module {
                param($State)
                $attempt = @{
                    Failure = $null; Probe = [System.Net.Sockets.TcpClient]::new(); Message = @{}; Timeout = 60
                    Task = [System.Threading.Tasks.TaskCompletionSource[object]]::new().Task
                    Cancel = [System.Threading.CancellationTokenSource]::new()
                    Watch = [System.Diagnostics.Stopwatch]::StartNew()
                }
                $State.ConnectTimeout = 0.2
                Test-FgAttempt $State $attempt | Should -BeFalse
                Start-Sleep -Milliseconds 250
                Test-FgAttempt $State $attempt | Should -BeTrue
                (Receive-FgAnswer $State $attempt).Failure | Should -BeOfType ([FogTimeoutError])
            } (& $Module { param($Fog) Get-FgHidden $Fog } $fog)
            $free = New-RawServer
            Remove-RawServer $free
            $null = Connect-FgV2Server "http://localhost:$($free.Port)" -AllowHttp -MaxRetries 0 -Token (ConvertTo-Secret 'x')
            $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
            $failure.GetType().Name | Should -Be 'FogConnectionError'
        } finally { & $Module { $script:OwnConnectTimeout = $script:Desktop } }
    }

    It 'CL-5 the first connection reaches a server on <Server> by <Name>' -ForEach @(
        @{ Server = '127.0.0.1'; Name = '127.0.0.1' }
        @{ Server = '127.0.0.1'; Name = 'localhost' }
        @{ Server = '::1'; Name = '[::1]' }
        @{ Server = '::1'; Name = 'localhost' }
    ) {
        $both = @([System.Net.Dns]::GetHostAddresses('localhost') | ForEach-Object { "$_" })
        if ($Name -eq 'localhost' -and $both -notcontains $Server) {
            Set-ItResult -Skipped -Because "localhost has no address $Server here"
            return
        }
        $raw = New-RawServer -Address ([System.Net.IPAddress]::Parse($Server))
        & $Module { $script:OwnConnectTimeout = $true }
        try {
            $null = Connect-FgV2Server "http://${Name}:$($raw.Port)/fog" -AllowHttp -MaxRetries 0 -Token (ConvertTo-Secret 'x')
            (Get-FgV2Host -Id 1).id | Should -Be 1
            $raw.Accepted | Should -Be 2
        } finally {
            & $Module { $script:OwnConnectTimeout = $script:Desktop }
            Remove-RawServer $raw
        }
    }

    It 'CL-6 a call overrides the connection, and adds headers' {
        Add-Step $stub (Get-Problem 503 'server.unavailable') @{ Body = @{ id = 1 } }
        $null = Connect-Stub @{ MaxRetries = 0 }
        $null = Get-FgV2Host -Id 1 -MaxRetries 1 -Header @{ 'X-Trace' = ' abc ' }
        $stub.Requests[1].Headers['X-Trace'] | Should -Be 'abc'
    }

    It 'CL-6 a token request uses the values of the connection, not of the call' {
        $null = Connect-Client @{ MaxRetries = 1 }
        Add-Step $stub (Get-Problem 503 'server.unavailable') (Get-TokenAnswer) @{ Body = @{ id = 1 } }
        (Get-FgV2Host -Id 1 -MaxRetries 0).id | Should -Be 1
    }

    It 'CL-6 a header of the caller never replaces the credential' {
        Add-Step $stub @{ Body = @{ id = 1 } }
        $null = Get-FgV2Host -Id 1 -Header @{ authorization = 'Basic abc' }
        $stub.Requests[0].Headers['Authorization'] | Should -Be "Bearer $TokenText"
    }

    It 'CL-6 a header that cannot be sent raises and never shows its value' {
        foreach ($header in @{ 'X-A' = "s3cr3t`r`nX: y" }, @{ 'X A' = 's3cr3t' }, @{ 'X-A' = 5 }, @{ 'X-A' = "s3cr3t$([char]0xe9)" }) {
            $record = Get-Raised { Get-FgV2Host -Id 1 -Header $header }
            $record.Exception.GetType().Name | Should -Be 'FogError'
            $record.Exception.ToString() | Should -Not -Match 's3cr3t'
        }
    }

    It 'CL-6 Ctrl+C ends a running request, and ER-2 the connection has the key' {
        $gate = [System.Threading.ManualResetEventSlim]::new($false)
        Add-Step $stub @{ Gate = $gate }
        $job = Start-Background { param($Fog) try { New-FgV2Host -Name a -Connection $Fog } finally { 'stopped' } } $fog
        Wait-Until { $stub.Requests.Count -eq 1 }
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        Stop-Shell $job.Shell
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 5
        $gate.Set()
        $job.Shell.InvocationStateInfo.State | Should -Be 'Stopped'
        $fog.LastIdempotencyKey | Should -Be $stub.Requests[0].Headers['Idempotency-Key']
        $job.Shell.Dispose()
    }

    It 'CL-6 Ctrl+C drops the connection, so an upload does not go on' {
        $raw = New-RawServer -Delay
        try {
            $other = Connect-FgV2Server "http://localhost:$($raw.Port)/fog" -AllowHttp -Token (ConvertTo-Secret 'x')
            $job = Start-Background {
                param($Fog)
                $big = @{ name = 'big.bin'; data = [byte[]]::new(30MB) }
                Invoke-FgV2StorageGroupUploadSnapinFiles -Id 1 -SnapinFiles $big -Connection $Fog
            } $other
            Wait-Until { $raw.Started -eq 1 }
            Stop-Shell $job.Shell
            $raw.Go.Set()
            Wait-Until { $raw.Finished -ge 1 }
            $raw.Complete | Should -BeFalse -Because "$($raw.Bytes) bytes arrived"
            $job.Shell.Dispose()
        } finally { Remove-RawServer $raw }
    }

    It 'CL-6 Ctrl+C ends a wait before a retry' {
        Add-Step $stub (Get-Problem 503 'server.unavailable' @{ 'Retry-After' = '60' })
        $job = Start-Background { param($Fog) Get-FgV2Host -Id 1 -Connection $Fog } $fog
        Wait-Until { $stub.Requests.Count -eq 1 }
        Start-Sleep -Milliseconds 300
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        Stop-Shell $job.Shell
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 5
        $job.Shell.Dispose()
    }

    It 'CL-7 the user agent' {
        Add-Step $stub @{ Body = @{ id = 1 } } @{ Body = @{ id = 1 } }
        $null = Get-FgV2Host -Id 1
        $null = Connect-Stub @{ AppId = 'my-app/2' }
        $null = Get-FgV2Host -Id 1
        $own = 'fog-sdk-powershell/\d+\.\d+\.\d+(-[a-z0-9]+)? PowerShell/[0-9.]+\S* \((windows|linux|macos)\)$'
        $stub.Requests[0].Headers['User-Agent'] | Should -Match "^$own"
        $stub.Requests[1].Headers['User-Agent'] | Should -Match "^my-app/2 $own"
        (Get-Raised { Connect-Stub @{ AppId = "a`nb" } }).Exception | Should -BeOfType ([FogError])
    }

    It 'CL-8 request reaches any path, and writes the whole result' {
        Add-Step $stub @{ Status = 201; Body = @{ a = 1 }; Headers = @{ ETag = '"1"'; 'FOG-Request-Id' = 'r1' } }
        $result = Invoke-FgV2Request post /ext/widgets -Query @{ limit = 5 } -Body @{ Name = 'x'; list = , 1 }
        $result.Data.a | Should -Be 1
        $result.ETag | Should -Be '"1"'
        $result.RequestId | Should -Be 'r1'
        $result.Status | Should -Be 201
        $result.Headers['etag'] | Should -Be '"1"'
        $result.NotModified | Should -BeFalse
        Get-Call $stub | Should -Be 'POST /api/v2/ext/widgets?limit=5'
        ($stub.Requests[0].Text | ConvertFrom-Json).list.GetType().BaseType.Name | Should -Be 'Array'
        $stub.Requests[0].Text | Should -MatchExactly '"Name":"x"'
        $stub.Requests[0].Headers['Content-Type'] | Should -Be 'application/json'
    }

    It 'CL-8 a path that can leave the API raises: <_>' -ForEach @(
        'hosts', '', '//evil/hosts', "/a`nb", '/a\b', '/a?b=1', '/a#b', '/a%2fb', '/a%2Fb', '/a%5cb', '/a%5Cb', '/a%00',
        '/../v1/hosts', '/%2e%2e/v1/hosts', '/a/%2E./../../v1', "/a$([char]0x85)b"
    ) {
        $path = $_
        (Get-Raised { Invoke-FgV2Request DELETE $path }).Exception.GetType().Name | Should -Be 'FogError'
    }

    It 'CL-8 a GET or a HEAD with a body raises' {
        foreach ($method in 'GET', 'head') {
            (Get-Raised { Invoke-FgV2Request $method /hosts -Body @{ a = 1 } }).Exception.Message | Should -Match 'body'
        }
    }

    It 'CL-8 a method that is no HTTP token raises' {
        foreach ($method in 'GE T', "GET`n", 'G(T') {
            (Get-Raised { Invoke-FgV2Request $method /hosts }).Exception.GetType().Name | Should -Be 'FogError'
        }
    }

    It 'CL-8 a body that is not JSON raises, at any depth, on every function: <Name>' -ForEach @(
        @{ Name = 'bytes'; Value = [byte[]](1, 2) }
        @{ Name = 'NaN'; Value = [double]::NaN }
        @{ Name = 'infinity'; Value = [double]::NegativeInfinity }
        @{ Name = 'a date'; Value = [datetime]'2027-01-01' }
        @{ Name = 'a script block'; Value = { 1 } }
        @{ Name = 'a set'; Value = [System.Collections.Generic.HashSet[int]]::new() }
        @{ Name = 'a stream'; Value = [System.IO.MemoryStream]::new() }
        @{ Name = 'a file'; Value = [System.IO.FileInfo]::new('x') }
        @{ Name = 'a key that is no text'; Value = @{ 1 = 'a' } }
    ) {
        $bad = $Value
        (Get-Raised { Invoke-FgV2Request POST /x -Body @{ a = @(@{ b = $bad }) } }).Exception.GetType().Name | Should -Be 'FogError'
        (Get-Raised { New-FgV2Host -Name $bad }).Exception.GetType().Name | Should -Be 'FogError'
    }

    It 'CL-8 a body that holds itself raises' {
        $loop = @{ }
        $loop.self = $loop
        (Get-Raised { Invoke-FgV2Request POST /x -Body $loop }).Exception.GetType().Name | Should -Be 'FogError'
    }

    It 'CL-8 a body arrives as it was given: deep, wide numbers, one-element lists, UTF-8 with no BOM' {
        Add-Step $stub @{ Status = 204 }
        $body = [ordered]@{
            deep = @{ a = @{ b = @{ c = @{ d = @{ e = , 'x' } } } } }
            big = 4294967296; huge = [bigint]::Parse('123456789012345678901234567890'); real = 1.5; no = $null; yes = $true
            text = "Caf$([char]0xe9) `"q`" \ / `n"; empty = @(); object = [pscustomobject]@{ A = 1 }; none = @{}
        }
        $null = Invoke-FgV2Request POST /x -Body $body
        $stub.Requests[0].Bytes[0] | Should -Be 123
        $stub.Requests[0].Text | Should -BeExactly ('{"deep":{"a":{"b":{"c":{"d":{"e":["x"]}}}}},"big":4294967296,' +
            '"huge":123456789012345678901234567890,"real":1.5,"no":null,"yes":true,"text":"Caf' + [char]0xe9 +
            ' \"q\" \\ / \u000a","empty":[],"object":{"A":1},"none":{}}')
    }

    It 'CL-9 a redirect is never followed and never retried: <_>' -ForEach @(301, 302, 307, 308, 300) {
        Add-Step $stub @{ Status = $_; Headers = @{ Location = "$($stub.Url)/api/v2/hosts/2" } }
        $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
        $failure.GetType().Name | Should -Be 'FogConnectionError'
        $failure.Message | Should -Match 'redirect'
        $clock.Sleeps.Count | Should -Be 0
    }

    It 'CL-9 a redirect of a token request is not followed' {
        $null = Connect-Client
        Add-Step $stub @{ Status = 307; Headers = @{ Location = "$($stub.Url)/x" } }
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.GetType().Name | Should -Be 'FogConnectionError'
    }

    It 'CL-12 a resource with no functions' {
        Add-Step $stub (Get-Page @(@{ id = 1 }, @{ id = 2 })) @{ Body = @{ id = 1 } } @{ Status = 201; Body = @{ id = 3 } } `
            @{ Body = @{ id = 1 } } @{ Body = @{ id = 1 } } @{ Body = @{ id = 1; adPass = '****' }; Headers = @{ ETag = '"1"' } } `
            @{ Body = @{ id = 1 } } @{ Status = 204 }
        (Get-FgV2Resource /ext/widgets).Count | Should -Be 2
        (Get-FgV2Resource /ext/widgets 1).id | Should -Be 1
        (New-FgV2Resource /ext/widgets -Body @{ any = 1 }).id | Should -Be 3
        $null = Set-FgV2Resource /ext/widgets 1 -Body @{ a = 1 } -IfMatch '"1"'
        $null = Update-FgV2Resource /ext/widgets 1 -Body @{ a = 1 }
        $null = Edit-FgV2Resource /ext/widgets 1 -Change { @{ anything = 1; adPass = 'x' } }
        Remove-FgV2Resource /ext/widgets 1 -Confirm:$false | Should -BeNullOrEmpty
        (Get-Call $stub) -join ',' | Should -Be ('GET /api/v2/ext/widgets,GET /api/v2/ext/widgets/1,POST /api/v2/ext/widgets,' +
            'PUT /api/v2/ext/widgets/1,PATCH /api/v2/ext/widgets/1,GET /api/v2/ext/widgets/1,PATCH /api/v2/ext/widgets/1,' +
            'DELETE /api/v2/ext/widgets/1')
        $stub.Requests[3].Headers['If-Match'] | Should -Be '"1"'
    }

    It 'CL-8 a body that is $null is sent as null, and no -Body sends none' {
        Add-Step $stub @{ Body = @{ id = 1 } } @{ Body = @{ id = 1 } }
        $null = Invoke-FgV2Request POST /ext/widgets -Body $null
        $null = Invoke-FgV2Request POST /ext/widgets
        $stub.Requests[0].Text | Should -BeExactly 'null'
        $stub.Requests[0].Headers['Content-Type'] | Should -Be 'application/json'
        $stub.Requests[1].Text | Should -BeExactly ''
        (Get-Raised { Invoke-FgV2Request GET /ext/widgets -Body $null }).Exception.GetType().Name | Should -Be 'FogError'
    }

    It 'CL-12 the path follows the same rules, and a body is needed' {
        foreach ($path in 'ext', '/a?b', '/../x') {
            (Get-Raised { Get-FgV2Resource $path 1 }).Exception.GetType().Name | Should -Be 'FogError'
            (Get-Raised { Remove-FgV2Resource $path 1 -Confirm:$false }).Exception.GetType().Name | Should -Be 'FogError'
        }
        (Get-Raised { New-FgV2Resource /ext/widgets -Body $null }).Exception.GetType().Name | Should -Be 'FogError'
    }
}

Describe 'TLS' {
    BeforeAll {
        $null = Set-FakeClock
        # A CA,and certificates for localhost: one of the CA, one that has ended,
        # one for another name, and one of a CA nobody trusts.
        $rsa = [System.Security.Cryptography.RSA]
        $sha = [System.Security.Cryptography.HashAlgorithmName]::SHA256
        $pad = [System.Security.Cryptography.RSASignaturePadding]::Pkcs1
        $x509 = 'System.Security.Cryptography.X509Certificates'
        $start = [System.DateTimeOffset]::UtcNow.AddDays(-30)
        $script:NewCa = {
            param($Name)
            $request = (New-Object "$x509.CertificateRequest" "CN=$Name", $rsa::Create(2048), $sha, $pad)
            $request.CertificateExtensions.Add((New-Object "$x509.X509BasicConstraintsExtension" $true, $false, 0, $true))
            $request.CreateSelfSigned($start, $start.AddDays(60))
        }
        $script:NewLeaf = {
            param($Ca, $Name, $Days)
            $key = $rsa::Create(2048)
            $request = (New-Object "$x509.CertificateRequest" "CN=$Name", $key, $sha, $pad)
            $names = New-Object "$x509.SubjectAlternativeNameBuilder"
            $names.AddDnsName($Name)
            $request.CertificateExtensions.Add($names.Build())
            $made = $request.Create($Ca, $start, $start.AddDays($Days), [byte[]](1, 2, 3, $Days))
            $both = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::CopyWithPrivateKey($made, $key)
            # Through PKCS 12: Windows cannot use a key that is only in memory.
            [System.Security.Cryptography.X509Certificates.X509Certificate2]::new($both.Export('Pfx', ''), '')
        }
        $script:Pem = { param($Certificate) "-----BEGIN CERTIFICATE-----`n$([Convert]::ToBase64String($Certificate.RawData, 'InsertLineBreaks'))`n-----END CERTIFICATE-----`n" }
        $script:Ca = & $NewCa 'Test CA'
        $script:OtherCa = & $NewCa 'Other CA'
        $script:Try = {
            param($Leaf, $Trusted)
            $raw = New-RawServer -Certificate $Leaf
            try {
                $option = @{ BaseUrl = "https://localhost:$($raw.Port)/fog"; Token = ConvertTo-Secret 'x'; MaxRetries = 0 }
                if ($Trusted) { $option.CaCertificate = $Trusted }
                $null = Connect-FgV2Server @option
                $record = Get-Raised { Get-FgV2Host -Id 1 }
                if ($record) { $record.Exception.GetType().Name } else { 'trusted' }
                $raw.Served | Should -Be $(if ($record) { 0 } else { 1 })
            } finally { Remove-RawServer $raw }
        }
    }

    It 'CL-10 a custom CA adds to the trust' {
        $leaf = & $NewLeaf $Ca localhost 60
        & $Try $leaf $null | Should -Be 'FogConnectionError'
        & $Try $leaf (& $Pem $Ca) | Should -Be 'trusted'
        & $Try $leaf $Ca | Should -Be 'trusted'
        & $Try $leaf ((& $Pem $OtherCa) + (& $Pem $Ca)) | Should -Be 'trusted'
    }

    It 'CL-10 a custom CA lets nothing else pass' {
        & $Try (& $NewLeaf $OtherCa localhost 59) (& $Pem $Ca) | Should -Be 'FogConnectionError' -Because 'another CA signed it'
        & $Try (& $NewLeaf $Ca localhost 10) (& $Pem $Ca) | Should -Be 'FogConnectionError' -Because 'it has ended'
        & $Try (& $NewLeaf $Ca elsewhere 58) (& $Pem $Ca) | Should -Be 'FogConnectionError' -Because 'the name is wrong'
        # The same name as the CA, but not its key.
        & $Try (& $NewLeaf (& $NewCa 'Test CA') localhost 57) (& $Pem $Ca) | Should -Be 'FogConnectionError'
    }

    It 'CL-10 no value of -CaCertificate turns the check off' {
        foreach ($given in '', 'x', $false, @(), "-----BEGIN CERTIFICATE-----`nAAAA`n-----END CERTIFICATE-----", $null) {
            (Get-Raised { Connect-FgV2Server https://h -Token (ConvertTo-Secret 'x') -CaCertificate $given }).Exception.GetType().Name |
                Should -Be 'FogError'
        }
        (Get-Command Connect-FgV2Server).Parameters.Keys -match 'skip|insecure|verify' | Should -BeNullOrEmpty
    }

    It 'CL-10 Windows PowerShell gets TLS 1.2 for this client only' {
        $before = [System.Net.ServicePointManager]::SecurityProtocol
        & $Module { $script:Desktop = $true }
        try {
            $http = & $Module { Get-FgHttp @{ ConnectTimeout = 5; UseProxy = $true } (, $args[0]) } $Ca
        } finally { & $Module { $script:Desktop = $PSVersionTable.PSEdition -ne 'Core' } }
        $handler = & {
            $type = [System.Net.Http.HttpMessageInvoker]
            foreach ($name in '_handler', 'handler') {
                $field = $type.GetField($name, [System.Reflection.BindingFlags]'NonPublic, Instance')
                if ($field) { $field.GetValue($http) }
            }
        }
        "$($handler.SslProtocols)" | Should -Be 'Tls12'
        $handler.MaxConnectionsPerServer | Should -Be ([int]::MaxValue)
        $handler.ServerCertificateCustomValidationCallback | Should -Not -BeNullOrEmpty
        $handler.AllowAutoRedirect | Should -BeFalse
        $handler.UseCookies | Should -BeFalse
        [System.Net.ServicePointManager]::SecurityProtocol | Should -Be $before
    }
}
