# MIT License
# Copyright (c) 2026 FOG Project

BeforeAll {
    . $PSScriptRoot/Common.ps1
    $script:Good = @{ Body = @{ id = 1 } }
    $script:Busy = Get-Problem 503 'server.unavailable'
}

Describe 'retries' {
    BeforeEach { Start-Case }
    AfterEach { Stop-Case }

    It 'RT-1 <Name> is retried' -ForEach @(
        @{ Name = 'a 429'; Step = @{ Status = 429; Body = @{ code = 'rate_limit.exceeded' } } }
        @{ Name = 'a 503'; Step = @{ Status = 503 } }
        @{ Name = 'a lost connection'; Step = @{ Drop = $true } }
    ) {
        foreach ($call in { Get-FgV2Host -Id 1 }, { Update-FgV2Host -Id 1 -Name a }, { New-FgV2Host -Name a },
            { Set-FgV2Resource /hosts 1 -Body @{ name = 'a' } }) {
            Add-Step $stub $Step $Good
            (& $call).id | Should -Be 1
        }
        Add-Step $stub $Step @{ Status = 204 }
        Remove-FgV2Host -Id 1 -Confirm:$false
    }

    It 'RT-1 a timeout is retried' {
        $gate = [System.Threading.ManualResetEventSlim]::new($false)
        Add-Step $stub @{ Gate = $gate } $Good
        (Get-FgV2Host -Id 1 -TimeoutSeconds 0.5).id | Should -Be 1
        $gate.Set()
    }

    It 'RT-1 nothing else is retried: <_>' -ForEach @(400, 403, 404, 409, 412, 422, 500, 502, 504) {
        Add-Step $stub @{ Status = $_ }
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.Status | Should -Be $_
        $clock.Sleeps.Count | Should -Be 0
    }

    It 'RT-1 a DELETE that was sent again after a lost answer counts as deleted on a 404' {
        Add-Step $stub @{ Drop = $true } (Get-Problem 404 'host.not_found')
        Remove-FgV2Host -Id 1 -Confirm:$false | Should -BeNullOrEmpty
        Add-Step $stub @{ Drop = $true } (Get-Problem 404 'host.not_found')
        $result = Invoke-FgV2Request DELETE /hosts/1
        $result.Status | Should -Be 404
        $result.Data | Should -BeNullOrEmpty
    }

    It 'RT-1 any other 404 raises' {
        Add-Step $stub (Get-Problem 404 'host.not_found')
        (Get-Raised { Remove-FgV2Host -Id 1 -Confirm:$false }).Exception | Should -BeOfType ([FogNotFoundError])
        # A 503 is an answer: nothing was lost.
        Add-Step $stub $Busy (Get-Problem 404 'host.not_found')
        (Get-Raised { Remove-FgV2Host -Id 1 -Confirm:$false }).Exception | Should -BeOfType ([FogNotFoundError])
        Add-Step $stub @{ Drop = $true } (Get-Problem 404 'route.not_found')
        (Get-Raised { Remove-FgV2Host -Id 1 -Confirm:$false }).Exception.Code | Should -Be 'route.not_found'
        Add-Step $stub @{ Drop = $true } @{ Status = 404; Body = 'no code' }
        (Get-Raised { Remove-FgV2Host -Id 1 -Confirm:$false }).Exception | Should -BeOfType ([FogNotFoundError])
        Add-Step $stub @{ Drop = $true } (Get-Problem 404 'host.not_found')
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception | Should -BeOfType ([FogNotFoundError])
    }

    It 'RT-2 two retries by default, and each wait doubles up to 8 s' {
        Add-Step $stub $Busy $Busy $Busy
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception | Should -BeOfType ([FogServerError])
        $clock.Sleeps -join ',' | Should -Be '0.5,1'
        $clock.Sleeps.Clear()
        1..7 | ForEach-Object { Add-Step $stub $Busy }
        $null = Get-Raised { Get-FgV2Host -Id 1 -MaxRetries 6 }
        $clock.Sleeps -join ',' | Should -Be '0.5,1,2,4,8,8'
    }

    It 'RT-2 up to 25% less, by chance' {
        $clock.Random = 1.0
        Add-Step $stub $Busy $Good
        $null = Get-FgV2Host -Id 1
        $clock.Sleeps[0] | Should -Be 0.375
        & $Module { $script:Dice.NextDouble() } | Should -BeLessThan 1
    }

    It 'RT-2 one count for all kinds of failure in a call' {
        Add-Step $stub @{ Drop = $true } $Busy (Get-Problem 429 'rate_limit.exceeded')
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.Status | Should -Be 429
    }

    It 'RT-3 Retry-After <Value> gives <Wait>' -ForEach @(
        @{ Value = '7'; Wait = 7 }
        @{ Value = '0'; Wait = 0 }
        @{ Value = '120'; Wait = 120 }
        @{ Value = 'Fri, 15 Jan 2027 08:00:09 GMT'; Wait = 9 }
        @{ Value = 'Fri, 15 Jan 2027 08:00:00 GMT'; Wait = 0.5 }
        @{ Value = 'Fri, 15 Jan 2027 07:00:00 GMT'; Wait = 0.5 }
        @{ Value = '-5'; Wait = 0.5 }
        @{ Value = '1.5'; Wait = 0.5 }
        @{ Value = 'soon'; Wait = 0.5 }
        # HTTP dates of the older forms, which .NET would write as an IMF-fixdate.
        @{ Value = 'Friday, 15-Jan-27 08:00:09 GMT'; Wait = 0.5 }
        @{ Value = 'Fri Jan 15 08:00:09 2027'; Wait = 0.5 }
        @{ Value = '15 Jan 2027 08:00:09 +0000'; Wait = 0.5 }
    ) {
        Add-Step $stub (Get-Problem 503 'server.unavailable' @{ 'Retry-After' = $Value }) $Good
        $null = Get-FgV2Host -Id 1
        $clock.Sleeps[0] | Should -Be $Wait
    }

    It 'RT-3 an error has the Retry-After header as it arrived' {
        Add-Step $stub (Get-Problem 400 'request.bad' @{ 'Retry-After' = 'Friday, 15-Jan-27 08:00:09 GMT' })
        $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
        $failure.Headers['Retry-After'] | Should -BeExactly 'Friday, 15-Jan-27 08:00:09 GMT'
        $failure.RetryAfter | Should -BeNullOrEmpty
    }

    It 'RT-3 ER-5 a number of seconds that no number type holds is above the limit' {
        Add-Step $stub (Get-Problem 503 'server.unavailable' @{ 'Retry-After' = '9' * 400 })
        $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
        $failure.GetType().Name | Should -Be 'FogServerError'
        $failure.RetryAfter | Should -Be ([double]::PositiveInfinity)
        $clock.Sleeps.Count | Should -Be 0
    }

    It 'RT-3 above 120 s it raises, and does not wait' {
        Add-Step $stub (Get-Problem 429 'rate_limit.exceeded' @{ 'Retry-After' = '121' })
        $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
        $failure.RetryAfter | Should -Be 121
        $clock.Sleeps.Count | Should -Be 0
    }

    It 'RT-4 a POST has a UUID v4 key, and every attempt sends the same key and bytes' {
        Add-Step $stub $Busy @{ Drop = $true } $Good
        $null = New-FgV2Host -Name a
        $keys = @($stub.Requests | ForEach-Object { $_.Headers['Idempotency-Key'] } | Select-Object -Unique)
        $keys.Count | Should -Be 1
        $keys[0] | Should -Match '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
        @($stub.Requests | ForEach-Object Text | Select-Object -Unique).Count | Should -Be 1
        Add-Step $stub $Good
        $null = New-FgV2Host -Name a
        $stub.Requests[3].Headers['Idempotency-Key'] | Should -Not -Be $keys[0]
    }

    It 'RT-4 an upload is sent again with the same bytes, a stream included' {
        Add-Step $stub $Busy $Good
        $stream = [System.IO.MemoryStream]::new([byte[]](1, 2, 3))
        $null = Invoke-FgV2StorageGroupUploadSnapinFiles -Id 1 -SnapinFiles @{ name = 'a'; data = $stream }
        $stub.Requests[0].Bytes.Length | Should -BeGreaterThan 100
        [Convert]::ToBase64String($stub.Requests[0].Bytes) | Should -Be ([Convert]::ToBase64String($stub.Requests[1].Bytes))
    }

    It 'RT-4 the caller can give the key, and the option wins over the header' {
        Add-Step $stub $Good $Good $Good
        $null = New-FgV2Host -Name a -IdempotencyKey 'my key'
        $null = New-FgV2Host -Name a -Header @{ 'idempotency-key' = 'mine' }
        $null = New-FgV2Host -Name a -Header @{ 'Idempotency-Key' = 'no' } -IdempotencyKey 'yes'
        ($stub.Requests | ForEach-Object { $_.Headers['Idempotency-Key'] }) -join ',' | Should -Be 'my key,mine,yes'
    }

    It 'RT-4 a bad key raises and nothing is sent: <Name>' -ForEach @(
        @{ Name = 'empty'; Key = '' }, @{ Name = 'null'; Key = $null }, @{ Name = 'space first'; Key = ' a' }
        @{ Name = 'space last'; Key = 'a ' }, @{ Name = 'too long'; Key = 'a' * 256 }, @{ Name = 'a line end'; Key = "a`n" }
        @{ Name = 'not ASCII'; Key = "$([char]0xe9)" }, @{ Name = 'a number'; Key = 5 }, @{ Name = 'false'; Key = $false }
    ) {
        $bad = $Key
        (Get-Raised { New-FgV2Host -Name a -IdempotencyKey $bad }).Exception.GetType().Name | Should -Be 'FogError'
        (Get-Raised { New-FgV2Host -Name a -Header @{ 'Idempotency-Key' = $bad } }).Exception.GetType().Name | Should -Be 'FogError'
    }

    It 'RT-4 the longest key is allowed, and a key with -NoIdempotencyKey raises' {
        Add-Step $stub $Good
        $null = New-FgV2Host -Name a -IdempotencyKey ('a' * 255)
        (Get-Raised { New-FgV2Host -Name a -IdempotencyKey a -NoIdempotencyKey }).Exception.GetType().Name | Should -Be 'FogError'
    }

    It 'RT-4 no other method sends a key' {
        Add-Step $stub $Good $Good
        $null = Get-FgV2Host -Id 1
        $null = Update-FgV2Host -Id 1 -Name a
        $stub.Requests | ForEach-Object { $_.Headers.ContainsKey('Idempotency-Key') | Should -BeFalse }
    }

    It 'RT-5 a POST without a key is never retried' {
        foreach ($step in $Busy, (Get-Problem 429 'rate_limit.exceeded'), @{ Drop = $true }) {
            Add-Step $stub $step
            Get-Raised { New-FgV2Host -Name a -NoIdempotencyKey } | Should -Not -BeNullOrEmpty
        }
        $clock.Sleeps.Count | Should -Be 0
        $stub.Requests[0].Headers.ContainsKey('Idempotency-Key') | Should -BeFalse
    }

    It 'RT-5 .NET cannot send a request again by itself' {
        # It does that when a server closes a connection that it kept.
        Add-Step $stub $Good
        $null = Get-FgV2Host -Id 1
        $stub.Requests[0].Headers['Connection'] | Should -Be 'close'
    }

    It 'RT-6 idempotency.in_progress is retried, another 409 is not' {
        Add-Step $stub (Get-Problem 409 'idempotency.in_progress') $Good (Get-Problem 409 'idempotency.key_reused')
        (New-FgV2Host -Name a).id | Should -Be 1
        (Get-Raised { New-FgV2Host -Name a }).Exception | Should -BeOfType ([FogIdempotencyError])
    }

    It 'RT-7 rate_limit.auth_failures is never retried' {
        Add-Step $stub (Get-Problem 429 'rate_limit.auth_failures' @{ 'Retry-After' = '1' })
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.Code | Should -Be 'rate_limit.auth_failures'
        $clock.Sleeps.Count | Should -Be 0
    }

    It 'RT-8 the count can be 0' {
        Add-Step $stub $Busy $Busy
        $null = Get-Raised { Get-FgV2Host -Id 1 -MaxRetries 0 }
        $null = Connect-Stub @{ MaxRetries = 0 }
        $null = Get-Raised { Get-FgV2Host -Id 1 }
        $clock.Sleeps.Count | Should -Be 0
    }
}
