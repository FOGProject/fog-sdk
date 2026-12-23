# MIT License
# Copyright (c) 2026 FOG Project

BeforeAll {
    . $PSScriptRoot/Common.ps1
    $script:Good = @{ Body = @{ id = 1 } }
    function Get-Refusal { param([string] $Code = 'auth.token_expired') Get-Problem 401 $Code }
}

Describe 'credentials' {
    BeforeEach { Start-Case }
    AfterEach { Stop-Case }

    It 'CR-1 the provider gets the endpoint, the refused token and a POST of the client' {
        $seen = [System.Collections.ArrayList]::new()
        $null = Connect-Stub @{
            AppId = 'app/1'
            CredentialProvider = {
                param($Context)
                [void]$seen.Add(@{ Url = $Context.TokenUrl; Rejected = $Context.GetRejectedToken() })
                $answer = $Context.Post($Context.TokenUrl, @{ 'X-A' = 'b' }, 'a=1')
                ($answer.GetText() | ConvertFrom-Json).access_token
            }
        }
        Add-Step $stub (Get-TokenAnswer 'one') (Get-Refusal) (Get-TokenAnswer 'two') $Good
        (Get-FgV2Host -Id 1).id | Should -Be 1
        $seen[0].Url | Should -Be "$($stub.Url)/api/v1/oauth/token"
        $seen[0].Rejected | Should -BeNullOrEmpty
        $seen[1].Rejected | Should -Be 'one'
        (Get-Bearer $stub) -join ',' | Should -Be ',one,,two'
        $stub.Requests[0].Headers['User-Agent'] | Should -Match '^app/1 fog-sdk-powershell'
        $stub.Requests[0].Headers['X-A'] | Should -Be 'b'
        $stub.Requests[0].Text | Should -Be 'a=1'
        $stub.Requests[0].Headers.ContainsKey('Idempotency-Key') | Should -BeFalse
    }

    It 'CR-1 a token that cannot go in a header raises: <Name>' -ForEach @(
        @{ Name = 'empty'; Value = '' }
        @{ Name = 'null'; Value = $null }
        @{ Name = 'a number'; Value = 5 }
        @{ Name = 'a space'; Value = 'a b' }
        @{ Name = 'a line end'; Value = "a`n" }
        @{ Name = 'not ASCII'; Value = "a$([char]0xe9)" }
    ) {
        $bad = $Value
        $null = Connect-Stub @{ CredentialProvider = { $bad } }
        $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
        $failure.GetType().Name | Should -Be 'FogError'
        if ($bad -is [string] -and $bad) {
            $null = Connect-Stub @{ Token = ConvertTo-Secret $bad }
            (Get-Raised { Get-FgV2Host -Id 1 }).Exception.GetType().Name | Should -Be 'FogError'
        }
    }

    It 'CR-1 no token, or two, raise' {
        foreach ($provider in { }, { 'a'; 'b' }) {
            $null = Connect-Stub @{ CredentialProvider = $provider }
            (Get-Raised { Get-FgV2Host -Id 1 }).Exception.Message | Should -Match 'one token'
        }
    }

    It 'CR-1 the provider can give a SecureString' {
        $null = Connect-Stub @{ CredentialProvider = { ConvertTo-Secret 'fog_secure' } }
        Add-Step $stub $Good
        $null = Get-FgV2Host -Id 1
        (Get-Bearer $stub) | Should -Be 'fog_secure'
    }

    It 'CR-1 a failure of the provider is the cause of a FogError, and a POST has its key' {
        $null = Connect-Stub @{ CredentialProvider = { throw [System.IO.IOException]::new('disk') } }
        $failure = (Get-Raised { New-FgV2Host -Name a }).Exception
        $failure.GetType().Name | Should -Be 'FogError'
        $failure.InnerException | Should -BeOfType ([System.IO.IOException])
        $failure.IdempotencyKey | Should -Not -BeNullOrEmpty
    }

    It 'CR-1 a FogError of the provider goes on as it is' {
        $null = Connect-Stub @{ MaxRetries = 0; CredentialProvider = { param($Context) $Context.Post($Context.TokenUrl, @{}, 'a=1').GetText() } }
        Add-Step $stub @{ Drop = $true }
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.GetType().Name | Should -Be 'FogConnectionError'
    }

    It 'CR-1 the error answer of the POST hides what it sent' {
        $basic = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('id:p%40ss%2Fword'))
        $null = Connect-Stub @{
            CredentialProvider = {
                param($Context)
                $answer = $Context.Post($Context.TokenUrl, @{ Authorization = "Basic $basic" },
                    'client_secret=form%2Bsecret&refresh_token=re+fresh&assertion=asser&scope=visible')
                throw $answer.Error
            }
        }
        $echo = "Basic $basic p%40ss%2Fword p@ss/word form+secret re fresh asser visible"
        Add-Step $stub @{ Status = 400; Body = @{ error = 'invalid_scope'; error_description = $echo } }
        $record = Get-Raised { Get-FgV2Host -Id 1 }
        $record.Exception.GetType().Name | Should -Be 'FogAuthenticationError'
        $shown = Get-Shown $record
        $shown | Should -Match 'visible'
        foreach ($secret in $basic, 'p%40ss', 'p@ss', 'form+secret', 're fresh', 'asser ') {
            $shown.Contains($secret) | Should -BeFalse -Because $secret
        }
    }

    It 'CR-1 the object the provider gets shows no token' {
        $shown = [System.Collections.ArrayList]::new()
        $null = Connect-Stub @{
            CredentialProvider = {
                param($Context)
                $answer = $Context.Post($Context.TokenUrl, @{}, 'a=1')
                [void]$shown.Add(($Context, $answer | Format-List * -Force | Out-String))
                [void]$shown.Add(($Context, $answer | ConvertTo-Json -Depth 5 -WarningAction Ignore))
                'fog_x'
            }
        }
        Add-Step $stub (Get-TokenAnswer 'hidden_token') $Good
        $null = Get-FgV2Host -Id 1
        "$shown" | Should -Match 'TokenUrl'
        "$shown" | Should -Not -Match 'hidden_token'
    }

    It 'CR-1 a provider works only in its own runspace' {
        $other = Connect-Stub @{ CredentialProvider = { 'x' } }
        $job = Start-Background { param($Fog) try { Get-FgV2Host -Id 1 -Connection $Fog } catch { $_.Exception.Message } } $other
        Receive-Background $job | Should -Match 'runspace'
    }

    It 'CR-1 an empty or missing secret raises when the connection is made' {
        foreach ($option in @{ Token = [securestring]::new() }, @{ Token = $null }, @{ Token = 'text' }) {
            (Get-Raised { Connect-Stub $option }).Exception.GetType().Name | Should -Be 'FogError'
        }
        foreach ($option in @{ ClientId = '' }, @{ ClientSecret = [securestring]::new() }, @{ ClientSecret = $null },
            @{ ClientSecret = 'text' }) {
            (Get-Raised { Connect-Client $option }).Exception.GetType().Name | Should -Be 'FogError'
        }
    }

    It 'CR-2 a static token is sent as it is' {
        Add-Step $stub $Good
        $null = Get-FgV2Host -Id 1
        $stub.Requests[0].Headers['Authorization'] | Should -BeExactly "Bearer $TokenText"
    }

    It 'CR-3 the client credentials grant' {
        $null = Connect-Client @{ ClientId = 'a b:c'; ClientSecret = ConvertTo-Secret 'p+/%'; Scope = 'host:read image:read' }
        Add-Step $stub (Get-TokenAnswer) $Good
        $null = Get-FgV2Host -Id 1
        $request = $stub.Requests[0]
        "$($request.Method) $($request.Target)" | Should -Be 'POST /fog/api/v1/oauth/token'
        $request.Headers['Content-Type'] | Should -Be 'application/x-www-form-urlencoded'
        $request.Text | Should -BeExactly 'grant_type=client_credentials&scope=host%3Aread+image%3Aread'
        $scheme, $basic = $request.Headers['Authorization'] -split ' '
        $scheme | Should -Be 'Basic'
        [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($basic)) | Should -BeExactly 'a+b%3Ac:p%2B%2F%25'
        (Get-Bearer $stub)[1] | Should -Be 'at1'
    }

    It 'CR-3 no scope is sent when none is given' {
        $null = Connect-Client
        Add-Step $stub (Get-TokenAnswer) $Good
        $null = Get-FgV2Host -Id 1
        $stub.Requests[0].Text | Should -BeExactly 'grant_type=client_credentials'
    }

    It 'CR-4 a token is kept until <Early> s, for expires_in <Given>' -ForEach @(
        @{ Given = 3600; Early = 3300 }
        @{ Given = 100; Early = 50 }
        @{ Given = '3600'; Early = 3300 }
        @{ Given = '100.5'; Early = 50.25 }
    ) {
        $null = Connect-Client
        Add-Step $stub (Get-TokenAnswer 'one' @{ expires_in = $Given }) $Good $Good (Get-TokenAnswer 'two') $Good
        $null = Get-FgV2Host -Id 1
        $clock.Time = $Now + $Early - 0.1
        $null = Get-FgV2Host -Id 1
        $clock.Time = $Now + $Early
        $null = Get-FgV2Host -Id 1
        (Get-Bearer $stub) -join ',' | Should -Be ',one,one,,two'
    }

    It 'CR-4 with no usable expires_in the token is kept: <_>' -ForEach @('soon', '', '1e3', "5`n", $true, $null, ('9' * 400)) {
        $null = Connect-Client
        Add-Step $stub (Get-TokenAnswer 'one' @{ expires_in = $_ }) $Good $Good
        $null = Get-FgV2Host -Id 1
        $clock.Time += 1e9
        $null = Get-FgV2Host -Id 1
        (Get-Bearer $stub) -join ',' | Should -Be ',one,one'
    }

    It 'CR-4 a call that takes over the token request of a stopped one does not use an expired token' {
        $gate = [System.Threading.ManualResetEventSlim]::new($false)
        $other = Connect-Client
        Add-Step $stub ((Get-TokenAnswer 'old' @{ expires_in = 60 }) + @{ Gate = $gate }) (Get-TokenAnswer 'new' @{ expires_in = 60 }) $Good
        $job = Start-Background { param($Fog) Get-FgV2Host -Id 1 -Connection $Fog } $other
        Wait-Until { $stub.Requests.Count -eq 1 }
        Stop-Shell $job.Shell
        $job.Shell.Dispose()
        $gate.Set()
        Start-Sleep -Milliseconds 300
        $clock = Set-FakeClock
        $clock.Time = [System.DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 7200
        $null = Get-FgV2Host -Id 1
        (Get-Bearer $stub) -join ',' | Should -Be ',,new'
    }

    It 'CR-4 a new token that has no lifetime is used once' {
        $null = Connect-Client
        Add-Step $stub (Get-TokenAnswer 'one' @{ expires_in = 0 }) $Good (Get-TokenAnswer 'two' @{ expires_in = 0 }) $Good
        $null = Get-FgV2Host -Id 1
        $null = Get-FgV2Host -Id 1
        (Get-Bearer $stub) -join ',' | Should -Be ',one,,two'
    }

    It 'CR-4 the lifetime counts from the first attempt' {
        $null = Connect-Client
        Add-Step $stub (Get-Problem 503 'server.unavailable' @{ 'Retry-After' = '40' }) (Get-TokenAnswer 'one' @{ expires_in = 100 }) `
            $Good (Get-TokenAnswer 'two') $Good
        $null = Get-FgV2Host -Id 1
        $clock.Time = $Now + 50
        $null = Get-FgV2Host -Id 1
        (Get-Bearer $stub) -join ',' | Should -Be ',,one,,two'
    }

    It 'CR-4 a failed early refresh is one attempt, uses the held token, and rests for 30 s' {
        $null = Connect-Client
        Add-Step $stub (Get-TokenAnswer 'one' @{ expires_in = 3600 }) $Good (Get-Problem 503 'server.unavailable') $Good $Good `
            (Get-TokenAnswer 'two') $Good
        $null = Get-FgV2Host -Id 1
        $clock.Time = $Now + 3400
        $null = Get-FgV2Host -Id 1
        $clock.Sleeps.Count | Should -Be 0
        $clock.Time = $Now + 3429
        $null = Get-FgV2Host -Id 1
        $clock.Time = $Now + 3430
        $null = Get-FgV2Host -Id 1
        (Get-Bearer $stub) -join ',' | Should -Be ',one,,one,one,,two'
    }

    It 'CR-4 when the held token expired during the early refresh, the full rules apply' {
        $null = Connect-Client
        Add-Step $stub (Get-TokenAnswer 'one' @{ expires_in = 100 }) $Good
        $null = Get-FgV2Host -Id 1
        $clock.Time = $Now + 99
        $gate = [System.Threading.ManualResetEventSlim]::new($false)
        Add-Step $stub ((Get-Problem 503 'server.unavailable') + @{ Gate = $gate }) (Get-Problem 503 'server.unavailable') `
            (Get-TokenAnswer 'two') $Good
        $timer = Start-Background {
            param($Stub, $Clock, $Gate)
            while ($Stub.Requests.Count -lt 3) { Start-Sleep -Milliseconds 5 }
            $Clock.Time += 5
            $Gate.Set()
        } $stub, $clock, $gate
        (Get-FgV2Host -Id 1).id | Should -Be 1
        $null = Receive-Background $timer
        (Get-Bearer $stub) -join ',' | Should -Be ',one,,,,two'
        $clock.Sleeps.Count | Should -Be 1
    }

    It 'CR-4 after invalid_client no token request is sent for 30 s' {
        $null = Connect-Client
        $refusal = @{ Status = 401; Body = @{ error = 'invalid_client'; error_description = 'No.' } }
        Add-Step $stub $refusal $refusal
        $first = (Get-Raised { New-FgV2Host -Name a }).Exception
        $clock.Time += 29
        $second = (Get-Raised { New-FgV2Host -Name a }).Exception
        $second.GetType().Name | Should -Be 'FogAuthenticationError'
        $second.Code | Should -Be 'invalid_client'
        $second.Detail | Should -Be 'No.'
        $second.IdempotencyKey | Should -Not -Be $first.IdempotencyKey
        $stub.Requests.Count | Should -Be 1
        $clock.Time += 1
        $null = Get-Raised { Get-FgV2Host -Id 1 }
        $stub.Requests.Count | Should -Be 2
    }

    It 'CR-4 invalid_client on an early refresh still uses the held token' {
        $null = Connect-Client
        Add-Step $stub (Get-TokenAnswer 'one' @{ expires_in = 100 }) $Good @{ Status = 401; Body = @{ error = 'invalid_client' } } `
            $Good $Good
        $null = Get-FgV2Host -Id 1
        $clock.Time += 60
        $null = Get-FgV2Host -Id 1
        $clock.Time += 1
        $null = Get-FgV2Host -Id 1
        (Get-Bearer $stub) -join ',' | Should -Be ',one,,one,one'
        $clock.Time += 40
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception | Should -BeOfType ([System.Exception])
        $stub.Unexpected.Clear()
    }

    It 'CR-4 only a 200 is a success, and no other body appears in the error: <_>' -ForEach @(201, 202, 206) {
        $null = Connect-Client
        Add-Step $stub @{ Status = $_; Body = @{ access_token = 'leaked_token' } }
        $record = Get-Raised { Get-FgV2Host -Id 1 }
        $record.Exception.GetType().Name | Should -Be 'FogApiError'
        $record.Exception.Status | Should -Be $_
        Get-Shown $record | Should -Not -Match 'leaked_token'
    }

    It 'CR-4 a 200 without access_token raises and keeps no body: <_>' -ForEach @(
        '{"token":"leaked_token"}', '{"access_token":5,"x":"leaked_token"}', '{"access_token":""}', 'leaked_token', '[]', ''
    ) {
        $null = Connect-Client
        Add-Step $stub @{ Body = $_; Headers = @{ 'FOG-Request-Id' = 'r9'; 'X-Echo' = 'leaked_token' } }
        $record = Get-Raised { Get-FgV2Host -Id 1 }
        $record.Exception.GetType().Name | Should -Be 'FogApiError'
        $record.Exception.Status | Should -Be 200
        $record.Exception.Body | Should -Be ''
        $record.Exception.RequestId | Should -Be 'r9'
        Get-Shown $record | Should -Not -Match 'leaked_token'
    }

    It 'CR-5 calls at the same time share one token request' {
        $other = Connect-Client
        $gate = [System.Threading.ManualResetEventSlim]::new($false)
        Add-Step $stub ((Get-TokenAnswer 'one') + @{ Gate = $gate }) $Good $Good $Good
        $jobs = 1..3 | ForEach-Object { Start-Background { param($Fog) (Get-FgV2Host -Id 1 -Connection $Fog).id } $other }
        Wait-Until { $stub.Requests.Count -eq 1 }
        Start-Sleep -Milliseconds 700
        $gate.Set()
        ($jobs | ForEach-Object { Receive-Background $_ }) -join '' | Should -Be '111'
        (Get-Bearer $stub) -join ',' | Should -Be ',one,one,one'
    }

    It 'CR-5 the caller that stops does not stop the token request for the others' {
        $other = Connect-Client
        $gate = [System.Threading.ManualResetEventSlim]::new($false)
        Add-Step $stub ((Get-TokenAnswer 'one') + @{ Gate = $gate }) $Good
        $first = Start-Background { param($Fog) Get-FgV2Host -Id 1 -Connection $Fog } $other
        Wait-Until { $stub.Requests.Count -eq 1 }
        $second = Start-Background { param($Fog) (Get-FgV2Host -Id 1 -Connection $Fog).id } $other
        Start-Sleep -Milliseconds 700
        Stop-Shell $first.Shell
        $first.Shell.Dispose()
        $gate.Set()
        Receive-Background $second | Should -Be 1
        (Get-Bearer $stub) -join ',' | Should -Be ',one'
    }

    It 'CR-5 a late 401 about an old token does not throw the new one away' {
        $other = Connect-Client
        $gate = [System.Threading.ManualResetEventSlim]::new($false)
        Add-Step $stub (Get-TokenAnswer 'one') ((Get-Refusal) + @{ Gate = $gate })
        $slow = Start-Background { param($Fog) (Get-FgV2Host -Id 1 -Connection $Fog).id } $other
        Wait-Until { $stub.Requests.Count -eq 2 }
        Add-Step $stub (Get-Refusal) (Get-TokenAnswer 'two') $Good $Good $Good
        $null = Get-FgV2Host -Id 1
        $gate.Set()
        Receive-Background $slow | Should -Be 1
        $null = Get-FgV2Host -Id 1
        (Get-Bearer $stub) -join ',' | Should -Be ',one,one,,two,two,two'
    }

    It 'CL-6 a stop ends a wait for a token' {
        $other = Connect-Client
        $gate = [System.Threading.ManualResetEventSlim]::new($false)
        Add-Step $stub ((Get-TokenAnswer 'one') + @{ Gate = $gate })
        $job = Start-Background { param($Fog) Get-FgV2Host -Id 1 -Connection $Fog } $other
        Wait-Until { $stub.Requests.Count -eq 1 }
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        Stop-Shell $job.Shell
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 5
        $job.Shell.Dispose()
        $gate.Set()
    }

    It 'CR-6 a <_> gets one new token and one more attempt, which is no retry' -ForEach @(
        'auth.token_expired', 'auth.token_revoked', 'auth.token_invalid'
    ) {
        $null = Connect-Client
        Add-Step $stub (Get-TokenAnswer 'one') (Get-Refusal $_) (Get-TokenAnswer 'two') $Good
        (Get-FgV2Host -Id 1 -MaxRetries 0).id | Should -Be 1
        (Get-Bearer $stub) -join ',' | Should -Be ',one,,two'
        $clock.Sleeps.Count | Should -Be 0
    }

    It 'CR-6 it happens once in a call' {
        $null = Connect-Client
        Add-Step $stub (Get-TokenAnswer 'one') (Get-Refusal) (Get-TokenAnswer 'two') (Get-Refusal)
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.Code | Should -Be 'auth.token_expired'
        $stub.Requests.Count | Should -Be 4
    }

    It 'CR-6 another 401 gets no new token' {
        $null = Connect-Client
        Add-Step $stub (Get-TokenAnswer 'one') (Get-Refusal 'auth.unauthenticated')
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.Code | Should -Be 'auth.unauthenticated'
    }

    It 'CR-6 a static token gets no second attempt' {
        Add-Step $stub (Get-Refusal)
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception | Should -BeOfType ([FogAuthenticationError])
    }

    It 'CR-6 a POST without a key raises its 401, and the next call gets a new token' {
        $null = Connect-Client
        Add-Step $stub (Get-TokenAnswer 'one') (Get-Refusal) (Get-TokenAnswer 'two') $Good
        (Get-Raised { New-FgV2Host -Name a -NoIdempotencyKey }).Exception.Code | Should -Be 'auth.token_expired'
        $null = Get-FgV2Host -Id 1
        (Get-Bearer $stub) -join ',' | Should -Be ',one,,two'
    }

    It 'CR-6 the refused token is remembered until the provider gives another one' {
        $rejected = [System.Collections.ArrayList]::new()
        $give = @{ Token = 'one' }
        $null = Connect-Stub @{ CredentialProvider = { param($Context) [void]$rejected.Add([string]$Context.GetRejectedToken()); $give.Token } }
        Add-Step $stub (Get-Refusal) $Good $Good
        $null = Get-Raised { Get-FgV2Host -Id 1 }
        $null = Get-FgV2Host -Id 1
        $give.Token = 'two'
        $null = Get-FgV2Host -Id 1
        Add-Step $stub $Good
        $null = Get-FgV2Host -Id 1
        $rejected -join ',' | Should -Be ',one,one,one,'
    }

    It 'CR-7 an RFC 6749 body gives a FogAuthenticationError, whatever the status: <_>' -ForEach @(400, 401, 403, 500) {
        $null = Connect-Client
        Add-Step $stub @{ Status = $_; Body = @{ error = 'invalid_grant'; error_description = 'Why.' } }
        $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
        $failure.GetType().Name | Should -Be 'FogAuthenticationError'
        $failure.Code | Should -Be 'invalid_grant'
        $failure.Detail | Should -Be 'Why.'
        $failure.Status | Should -Be $_
    }

    It 'CR-7 any other body is a problem document' {
        $null = Connect-Client
        Add-Step $stub (Get-Problem 429 'rate_limit.auth_failures' @{ 'Retry-After' = '3' })
        $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
        $failure | Should -BeOfType ([FogRateLimitError])
        $failure.RetryAfter | Should -Be 3
        $clock.Sleeps.Count | Should -Be 0
    }

    It 'CR-7 a token request is retried after a 429, a 503 and a lost connection' {
        $null = Connect-Client @{ MaxRetries = 3 }
        Add-Step $stub (Get-Problem 429 'rate_limit.exceeded') @{ Status = 503; Body = @{ error = 'temporarily_unavailable' } } `
            @{ Drop = $true } (Get-TokenAnswer) $Good
        (Get-FgV2Host -Id 1).id | Should -Be 1
        $clock.Sleeps -join ',' | Should -Be '0.5,1,2'
    }

    It 'CR-7 invalid_client is never retried, a 503 included' {
        $null = Connect-Client
        Add-Step $stub @{ Status = 503; Body = @{ error = 'invalid_client' } }
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.Code | Should -Be 'invalid_client'
        $clock.Sleeps.Count | Should -Be 0
    }

    It 'CR-5 a caller that wakes up late does not shorten the next wait of a shared token request' {
        $request = @{ Done = $false; Running = $null; Wait = 5; Attempt = 1; Message = $null }
        $clock.OnSleep = {
            if ($clock.Sleeps.Count -eq 1) {
                # Another caller made the next attempt, which failed too.
                $request.Attempt = 2
                $request.Wait = 7
            } else { $request.Done = $true }
        }
        & $Module { param($Request) Wait-FgTokenRequest $null $Request } $request
        $clock.Sleeps | Should -Be 5, 7
    }

    It 'CL-1 disconnecting ends a wait for a token and a wait before a retry' {
        foreach ($status in 'token', 'retry') {
            $gate = [System.Threading.ManualResetEventSlim]::new($false)
            if ($status -eq 'token') {
                $other = Connect-Client
                Add-Step $stub ((Get-TokenAnswer 'one') + @{ Gate = $gate })
            } else {
                $other = Connect-Stub
                Add-Step $stub (Get-Problem 503 'server.unavailable' @{ 'Retry-After' = '60' })
            }
            $before = $stub.Requests.Count
            $job = Start-Background {
                param($Fog)
                try { New-FgV2Host -Name a -Connection $Fog } catch { $_.Exception }
            } $other
            Wait-Until { $stub.Requests.Count -gt $before }
            Start-Sleep -Milliseconds 300
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            Disconnect-FgV2Server $other
            $failure = Receive-Background $job
            $watch.Elapsed.TotalSeconds | Should -BeLessThan 5 -Because $status
            $gate.Set()
            $failure.GetType().Name | Should -Be 'FogError'
            $failure.Message | Should -Match 'closed'
            $failure.IdempotencyKey | Should -Not -BeNullOrEmpty
        }
    }
}

Describe 'CL-11 secrets' {
    BeforeEach { Start-Case }
    AfterEach { Stop-Case }

    It 'the connection shows no credential in any output' {
        $clients = @($fog; Connect-Client)
        Add-Step $stub (Get-TokenAnswer 'at_hidden') $Good
        $null = Get-FgV2Host -Id 1
        $basic = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('cid:s3cr3t'))
        foreach ($one in $clients) {
            $shown = @(
                $one | Out-String
                $one | Format-List * -Force | Out-String -Width 400
                $one | Format-Custom -Depth 9 | Out-String -Width 400
                $one | ConvertTo-Json -Depth 9
                $one | Export-Csv "$TestDrive/c.csv"
                Get-Content "$TestDrive/c.csv"
                [System.Management.Automation.PSSerializer]::Serialize($one, 9)
                $one | Get-Member -Force | Out-String -Width 400
                "$one"
            ) -join "`n"
            foreach ($secret in $TokenText, 's3cr3t', $basic, 'at_hidden') { $shown.Contains($secret) | Should -BeFalse }
        }
    }

    It 'an answer that is no HTTP and echoes the credential shows it nowhere' {
        $basic = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('cid:s3cr3t'))
        foreach ($answer in "garbage {sent}`r`n`r`n", "HTTP/1.1 200 OK`r`nbad line {sent}`r`n`r`n",
            "HTTP/1.1 200 {sent}`r`nContent-Length: {sent}`r`n`r`nx") {
            $raw = New-RawServer -Answer $answer
            try {
                $url = "http://127.0.0.1:$($raw.Port)/fog"
                foreach ($option in @{ Token = ConvertTo-Secret $TokenText }, @{ ClientId = 'cid'; ClientSecret = ConvertTo-Secret 's3cr3t' }) {
                    $null = Connect-FgV2Server $url -AllowHttp -MaxRetries 0 @option
                    $Error.Clear()
                    $record = Get-Raised { Get-FgV2Host -Id 1 -Verbose 4>&1 }
                    $record.Exception | Should -BeOfType ([FogError])
                    $shown = @(Get-Shown $record; $Error | ForEach-Object { Get-Shown $_ }) -join "`n"
                    foreach ($secret in $TokenText, $basic) { $shown.Contains($secret) | Should -BeFalse -Because $answer }
                }
            } finally { Remove-RawServer $raw }
        }
    }

    It 'the verbose output shows no credential that the server echoes' {
        Add-Step $stub @{ Body = @{ id = 1 }; Headers = @{ 'FOG-Request-Id' = $TokenText } }
        $said = "$(Get-FgV2Host -Id 1 -Verbose 4>&1 | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] })"
        $said | Should -Match 'request id \[redacted\]'
        $said.Contains($TokenText) | Should -BeFalse
    }

    It 'no command gets a secret as an argument, which a module log would keep' {
        $log = "$TestDrive/binding.txt"
        $answers = @(
            (Get-TokenAnswer 'at_hidden_1' @{ expires_in = 10 }), $Good, (Get-TokenAnswer 'at_hidden_2' @{ expires_in = 1000 }), $Good
            (Get-Problem 400 'request.bad' @{} @{ detail = 'at_hidden_2' })
            (Get-Problem 400 'request.bad' @{ 'FOG-Request-Id' = $TokenText } @{ detail = $TokenText })
            @{ Body = '{"access_token":"at_hidden_3"}' }, $Good
            $Good
            @{ Body = @{ id = 1 }; Headers = @{ ETag = '"1"' } }, $Good
        )
        Add-Step $stub @answers
        $client = Connect-Client @{ MaxRetries = 0 }
        $provided = Connect-Stub @{ CredentialProvider = {
                param($Context)
                $said = $Context.Post($Context.TokenUrl, @{ Authorization = 'Basic ' + 'Y2lkOnMzY3IzdA==' }, 'client_secret=' + 's3cr3t')
                $said.GetText().Substring(17, 11)
            }
        }
        $field = ConvertTo-Secret 'f13ld_hidden'
        Trace-Command ParameterBinding -FilePath $log -Expression {
            $null = Get-FgV2Host -Id 1 -Connection $client
            $clock.Time += 100
            $null = Get-FgV2Host -Id 1 -Connection $client
            $null = Get-Raised { Get-FgV2Host -Id 1 -Connection $client }
            $null = Get-Raised { Get-FgV2Host -Id 1 -Connection $fog }
            $null = Get-FgV2Host -Id 1 -Connection $provided
            $null = Update-FgV2Host -Id 1 -AdPass $field -Connection $fog
            $null = Edit-FgV2Host -Id 1 -Change { @{ adPass = 'f13ld_' + 'hidden' } } -Connection $fog
        }
        $lines = [System.IO.File]::ReadAllLines($log)
        $lines.Count | Should -BeGreaterThan 100
        foreach ($secret in $TokenText, 's3cr3t', 'Y2lkOnMzY3IzdA==', 'at_hidden_', 'f13ld_hidden') {
            @($lines | Where-Object { $_.Contains($secret) }) | Should -BeNullOrEmpty
        }
    }

    It 'wrong headers for Post() do not show in the error' {
        $null = Connect-Stub @{ CredentialProvider = { param($Context) $Context.Post($Context.TokenUrl, 'Authorization: Basic ' + 'c4n4ry', '') } }
        $Error.Clear()
        $record = Get-Raised { Get-FgV2Host -Id 1 }
        $record.Exception.Message | Should -Match 'hashtable'
        foreach ($shown in @(Get-Shown $record) + @($Error | ForEach-Object { Get-Shown $_ })) { $shown.Contains('c4n4ry') | Should -BeFalse }
    }

    It 'a token request that ended after its caller stopped is not the answer to the next call' {
        $gate = [System.Threading.ManualResetEventSlim]::new($false)
        $other = Connect-Client @{ MaxRetries = 0 }
        Add-Step $stub ((Get-Problem 503 'server.unavailable') + @{ Gate = $gate })
        $job = Start-Background { param($Fog) Get-FgV2Host -Id 1 -Connection $Fog } $other
        Wait-Until { $stub.Requests.Count -ge 1 }
        Stop-Shell $job.Shell
        $gate.Set()
        Start-Sleep -Milliseconds 700
        Add-Step $stub (Get-TokenAnswer 'fresh') $Good
        (Get-FgV2Host -Id 1 -Connection $other).id | Should -Be 1
        $stub.Requests.Count | Should -Be 3
    }

    It 'no one of many calls gets the end of an old token request' {
        $gate = [System.Threading.ManualResetEventSlim]::new($false)
        $other = Connect-Client @{ MaxRetries = 0 }
        Add-Step $stub ((Get-Problem 503 'server.unavailable') + @{ Gate = $gate })
        $job = Start-Background { param($Fog) Get-FgV2Host -Id 1 -Connection $Fog } $other
        Wait-Until { $stub.Requests.Count -ge 1 }
        Stop-Shell $job.Shell
        $gate.Set()
        Start-Sleep -Milliseconds 700
        Add-Step $stub (Get-TokenAnswer 'fresh')
        1..10 | ForEach-Object { Add-Step $stub @{ Body = @{ id = 1 } } }
        $jobs = 1..10 | ForEach-Object {
            Start-Background { param($Fog) try { (Get-FgV2Host -Id 1 -Connection $Fog).id } catch { $_.Exception.Message } } $other
        }
        @($jobs | ForEach-Object { Receive-Background $_ }) -join ',' | Should -Be (@(1) * 10 -join ',')
        $stub.Requests.Count | Should -Be 12
    }

    It 'an error hides the token in every spelling, in every part' {
        $secret = "a/b`"\ $([char]0xe9)"
        $null = Connect-Client @{ ClientSecret = ConvertTo-Secret $secret }
        Add-Step $stub (Get-TokenAnswer 'at/1+x')
        $forms = 'at/1+x', 'at\/1+x', 'at\u002f1\u002Bx', 'at%2F1%2bx', 'a/b\"\\ \u00e9', 'a%2fb%22%5C+%C3%A9'
        $json = '{"code":"request.bad","title":"T","detail":"' + ($forms -join ' ; ') + '","errors":[{"field":"at/1+x","message":"m"}],"at/1+x":1}'
        Add-Step $stub @{ Status = 400; Body = $json; Headers = @{ 'X-Echo' = 'got at/1+x' } }
        $record = Get-Raised { Get-FgV2Host -Id 1 }
        $failure = $record.Exception
        $failure.Code | Should -Be 'request.bad'
        $failure.Headers['x-echo'] | Should -Be 'got [redacted]'
        $failure.Errors[0].field | Should -Be '[redacted]'
        $failure.Detail -replace '\[redacted\]', '#' | Should -Be '# ; # ; # ; # ; # ; #'
        $shown = Get-Shown $record
        foreach ($form in $forms + $secret) { $shown.Contains($form) | Should -BeFalse -Because $form }
    }

    It 'a spelling that only parsing shows is hidden too' {
        # The escaped backslash hides the escape of the slash from the raw text.
        Add-Step $stub @{ Status = 400; Body = '{"title":"fog_s3cret\\\/token \u0066og_s3cret/token","code":"request.bad"}' }
        $null = Connect-Stub @{ Token = ConvertTo-Secret 'fog_s3cret\/token' }
        $record = Get-Raised { Get-FgV2Host -Id 1 }
        (Get-Shown $record).Contains('fog_s3cret\/token') | Should -BeFalse
        # An escaped percent sign: "%2F" is there only after parsing.
        Add-Step $stub @{ Status = 400; Body = '{"title":"at\u00252F1","code":"request.bad"}' }
        $null = Connect-Stub @{ Token = ConvertTo-Secret 'at/1' }
        $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
        $failure.Title | Should -Be '[redacted]'
        $failure.Body | ConvertTo-Json -Depth 9 | Should -Not -Match '2F1'
    }

    It 'a credential remembers the last 8 tokens it gave' {
        $given = & $Module {
            $holder = Get-FgNewCredential Client
            foreach ($number in 1..10) { Save-FgGivenToken $holder @{ Token = "t$number" } }
            $holder.Given
        }
        $given -join ',' | Should -Be 't3,t4,t5,t6,t7,t8,t9,t10'
    }

    It 'a secret that starts with another secret is hidden whole' {
        $null = Connect-Client
        Add-Step $stub (Get-TokenAnswer 's3cr3t_and_more') (Get-Problem 400 'request.bad' @{} @{ detail = 's3cr3t_and_more s3cr3t' })
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.Detail | Should -Be '[redacted] [redacted]'
    }

    It 'a refused and a new token are both hidden' {
        $null = Connect-Client
        Add-Step $stub (Get-TokenAnswer 'token_one') (Get-Problem 401 'auth.token_expired') (Get-TokenAnswer 'token_two') `
            (Get-Problem 400 'request.bad' @{} @{ detail = 'token_one token_two s3cr3t' })
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.Detail | Should -Be '[redacted] [redacted] [redacted]'
    }

    It 'two connections with one provider hide the tokens of both' {
        $give = @{ Token = 'token_one' }
        $provider = { $give.Token }
        $one = Connect-Stub @{ CredentialProvider = $provider }
        $two = Connect-Stub @{ CredentialProvider = $provider }
        Add-Step $stub $Good (Get-Problem 400 'request.bad' @{} @{ detail = 'token_one token_two' })
        $null = Get-FgV2Host -Id 1 -Connection $one
        $give.Token = 'token_two'
        (Get-Raised { Get-FgV2Host -Id 1 -Connection $two }).Exception.Detail | Should -Be '[redacted] [redacted]'
    }

    It 'no log, transcript, trace, error list or call stack shows a secret' {
        $script = {
            param($Path, $Url, $Log)
            $server = $Url
            $ErrorActionPreference = 'Continue'
            Import-Module $Path
            $secure = { param($Text) $made = [securestring]::new(); foreach ($c in $Text.ToCharArray()) { $made.AppendChar($c) }; $made }
            $client = & $secure ('s3c' + 'r3t')
            $null = Start-Transcript $Log
            Set-PSDebug -Trace 2
            $all = & {
                $fog = Connect-FgV2Server $server -AllowHttp -ClientId cid -ClientSecret $client -MaxRetries 0 -Verbose -Debug
                $fog
                Get-FgV2Host -Id 1 -Verbose -Debug
                try { Get-FgV2Host -Id 1 -Verbose -Debug } catch { $_; $_.ScriptStackTrace }
                try { Connect-FgV2Server $server -AllowHttp -Token ('text_' + 'secret') } catch { $_; $_.InvocationInfo.BoundParameters }
            } *>&1 | Out-String -Width 400
            Set-PSDebug -Off
            $null = Stop-Transcript
            $all
            $Error | ForEach-Object { $_ | Format-List * -Force | Out-String -Width 400 }
            Get-Content $Log
        }
        Add-Step $stub (Get-TokenAnswer 'at_hidden') $Good (Get-Problem 400 'request.bad' @{} @{ detail = 'at_hidden' })
        $file = "$TestDrive/run.ps1"
        Set-Content $file $script.ToString()
        $shell = (Get-Process -Id $PID).Path
        $shown = & $shell -NoProfile -NonInteractive -File $file $ModulePath $stub.Url "$TestDrive/log.txt" 2>&1 | Out-String -Width 400
        $shown | Should -Match 'request\.bad'
        $basic = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('cid:s3cr3t'))
        foreach ($secret in 's3cr3t', $basic, 'at_hidden', 'text_secret') {
            $at = $shown.IndexOf($secret)
            $where = if ($at -ge 0) { $shown.Substring([Math]::Max(0, $at - 300), [Math]::Min(400, $shown.Length - [Math]::Max(0, $at - 300))) }
            $at | Should -Be -1 -Because "$secret is shown: $where"
        }
    }

    It 'the call stack of a script block of the user shows no secret' {
        $stacks = [System.Collections.ArrayList]::new()
        # In two parts, as a stack also holds the text of this test.
        $null = Connect-Stub @{ CredentialProvider = { [void]$stacks.Add((Get-PSCallStack | Format-List * | Out-String -Width 4000)); 'fog_from' + '_provider' } }
        Add-Step $stub (Get-Problem 401 'auth.token_expired') @{ Body = @{ id = 1 }; Headers = @{ ETag = '"1"' } }
        $null = Get-Raised { Get-FgV2Host -Id 1 }
        $null = Edit-FgV2Host -Id 1 -Change { [void]$stacks.Add((Get-PSCallStack | Format-List * | Out-String -Width 4000)); @{} }
        $stacks.Count | Should -BeGreaterThan 2
        "$stacks".Contains('fog_from_' + 'provider') | Should -BeFalse
    }
}
