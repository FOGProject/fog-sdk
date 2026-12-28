# MIT License
# Copyright (c) 2026 FOG Project

BeforeAll { . $PSScriptRoot/Common.ps1 }

Describe 'errors' {
    BeforeEach { Start-Case }
    AfterEach { Stop-Case }

    It 'ER-1 the classes and their parents' {
        [FogError].BaseType | Should -Be ([System.Exception])
        [FogConnectionError].BaseType | Should -Be ([FogError])
        [FogTimeoutError].BaseType | Should -Be ([FogConnectionError])
        [FogApiError].BaseType | Should -Be ([FogError])
        [FogWebhookSignatureError].BaseType | Should -Be ([FogError])
        foreach ($type in [FogAuthenticationError], [FogPermissionError], [FogNotFoundError], [FogValidationError],
            [FogPreconditionFailedError], [FogConflictError], [FogIdempotencyError], [FogRateLimitError], [FogServerError],
            [FogRequestError], [FogPluginError]) { $type.BaseType | Should -Be ([FogApiError]) }
    }

    It 'ER-1 no answer is a FogConnectionError' {
        Add-Step $stub @{ Drop = $true }
        $failure = (Get-Raised { Get-FgV2Host -Id 1 -MaxRetries 0 }).Exception
        $failure.GetType().Name | Should -Be 'FogConnectionError'
        # The text of .NET can repeat the answer, so only a code is kept (CL-11).
        $failure.Message | Should -Match '^The request did not get an answer \(\w+\)\.$'
        $failure.InnerException | Should -BeNullOrEmpty
    }

    It 'ER-1 a refused connection says so' {
        $free = New-RawServer
        Remove-RawServer $free
        $null = Connect-FgV2Server "http://127.0.0.1:$($free.Port)" -AllowHttp -MaxRetries 0 -Token (ConvertTo-Secret 'x')
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.Message | Should -Be 'The request did not get an answer (ConnectionRefused).'
    }

    It 'ER-2 what an answer gives' {
        Add-Step $stub (Get-Problem 422 'validation.failed' @{ 'FOG-Request-Id' = 'r1'; 'Retry-After' = '4' } @{
                detail = 'Bad name.'; errors = , @{ field = 'name'; message = 'long' } })
        $record = Get-Raised { New-FgV2Host -Name a }
        $failure = $record.Exception
        $failure.GetType().Name | Should -Be 'FogValidationError'
        $failure.Status | Should -Be 422
        $failure.Code | Should -Be 'validation.failed'
        $failure.Title | Should -Be 'Title'
        $failure.Detail | Should -Be 'Bad name.'
        $failure.Errors.Count | Should -Be 1
        $failure.Errors[0].field | Should -Be 'name'
        $failure.RequestId | Should -Be 'r1'
        $failure.RetryAfter | Should -Be 4
        $failure.Headers['fog-request-id'] | Should -Be 'r1'
        $failure.Body | Should -Match '"validation.failed"'
        $failure.Message | Should -Be '422 validation.failed: Bad name.'
        $record.FullyQualifiedErrorId | Should -Be 'FogValidationError:validation.failed,New-FgV2Host'
        $record.InvocationInfo.Line | Should -Match 'New-FgV2Host -Name a'
        $record.InvocationInfo.ScriptName | Should -Be $PSCommandPath
    }

    It 'ER-2 a POST that fails has the key that was sent: <Name>' -ForEach @(
        @{ Name = 'an answer'; Step = @{ Status = 500 } }
        @{ Name = 'a lost connection'; Step = @{ Drop = $true } }
        @{ Name = 'a redirect'; Step = @{ Status = 302 } }
        @{ Name = 'no JSON'; Step = @{ Body = 'x' } }
    ) {
        Add-Step $stub $Step
        $failure = (Get-Raised { New-FgV2Host -Name a -MaxRetries 0 }).Exception
        $failure.IdempotencyKey | Should -Not -BeNullOrEmpty
        $failure.IdempotencyKey | Should -Be $stub.Requests[0].Headers['Idempotency-Key']
        (Get-FgV2Connection).LastIdempotencyKey | Should -Be $failure.IdempotencyKey
    }

    It 'ER-2 a POST without a key, a bad argument and a GET have none' {
        Add-Step $stub @{ Status = 500 } @{ Status = 500 }
        (Get-Raised { New-FgV2Host -Name a -NoIdempotencyKey }).Exception.IdempotencyKey | Should -BeNullOrEmpty
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.IdempotencyKey | Should -BeNullOrEmpty
        (Get-Raised { New-FgV2Host -Name a -TimeoutSeconds 0 }).Exception.IdempotencyKey | Should -BeNullOrEmpty
    }

    It 'ER-3 the request id is the header, or the end of instance' {
        Add-Step $stub (Get-Problem 404 'host.not_found' @{} @{ instance = 'urn:fog:request:r2' }) `
            (Get-Problem 404 'host.not_found' @{ 'FOG-Request-Id' = 'r1' } @{ instance = 'urn:fog:request:r2' }) `
            (Get-Problem 404 'host.not_found' @{} @{ instance = '/hosts/1' })
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.RequestId | Should -Be 'r2'
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.RequestId | Should -Be 'r1'
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.RequestId | Should -BeNullOrEmpty
    }

    It 'ER-4 <Status> <Code> is <Class>' -ForEach @(
        @{ Status = 401; Code = 'auth.x'; Class = 'FogAuthenticationError' }
        @{ Status = 403; Code = 'auth.x'; Class = 'FogPermissionError' }
        @{ Status = 409; Code = 'auth.x'; Class = 'FogConflictError' }
        @{ Status = 400; Code = 'host.not_found'; Class = 'FogNotFoundError' }
        @{ Status = 400; Code = 'validation.x'; Class = 'FogValidationError' }
        @{ Status = 400; Code = 'request.precondition_failed'; Class = 'FogPreconditionFailedError' }
        @{ Status = 400; Code = 'request.conflict'; Class = 'FogConflictError' }
        @{ Status = 400; Code = 'resource.duplicate'; Class = 'FogConflictError' }
        @{ Status = 400; Code = 'imagetransfer.x'; Class = 'FogConflictError' }
        @{ Status = 400; Code = 'idempotency.x'; Class = 'FogIdempotencyError' }
        @{ Status = 400; Code = 'rate_limit.x'; Class = 'FogRateLimitError' }
        @{ Status = 400; Code = 'server.x'; Class = 'FogServerError' }
        @{ Status = 400; Code = 'webhook.x'; Class = 'FogServerError' }
        @{ Status = 400; Code = 'x.unavailable'; Class = 'FogServerError' }
        @{ Status = 409; Code = 'request.x'; Class = 'FogRequestError' }
        @{ Status = 400; Code = 'plugin.x'; Class = 'FogPluginError' }
        @{ Status = 401; Code = 'x.y'; Class = 'FogAuthenticationError' }
        @{ Status = 403; Code = 'x.y'; Class = 'FogPermissionError' }
        @{ Status = 404; Code = 'x.y'; Class = 'FogNotFoundError' }
        @{ Status = 409; Code = 'x.y'; Class = 'FogConflictError' }
        @{ Status = 412; Code = 'x.y'; Class = 'FogPreconditionFailedError' }
        @{ Status = 422; Code = 'x.y'; Class = 'FogValidationError' }
        @{ Status = 429; Code = 'x.y'; Class = 'FogRateLimitError' }
        @{ Status = 418; Code = 'x.y'; Class = 'FogRequestError' }
        @{ Status = 502; Code = 'x.y'; Class = 'FogServerError' }
        @{ Status = 600; Code = 'x.y'; Class = 'FogApiError' }
        @{ Status = 500; Code = 'Validation.x'; Class = 'FogServerError' }
    ) {
        Add-Step $stub (Get-Problem $Status $Code)
        (Get-Raised { Get-FgV2Host -Id 1 -MaxRetries 0 }).Exception.GetType().Name | Should -Be $Class
    }

    It 'ER-4 catch finds the class after a plain Import-Module, in a script and at the prompt' {
        $file = "$TestDrive/catch.ps1"
        Set-Content $file (@'
param($Path, $Url)
Import-Module $Path
$secret = [securestring]::new(); $secret.AppendChar('x')
$null = Connect-FgV2Server $Url -AllowHttp -Token $secret
try { Get-FgV2Host -Id 1 } catch [FogNotFoundError] { "script $($_.Exception.Code)" } catch { "wrong $_" }
'@)
        Add-Step $stub (Get-Problem 404 'host.not_found') (Get-Problem 404 'host.not_found')
        $shell = (Get-Process -Id $PID).Path
        & $shell -NoProfile -NonInteractive -File $file $ModulePath $stub.Url | Should -Be 'script host.not_found'
        $lines = @(
            "Import-Module '$ModulePath'"
            '$secret = [securestring]::new(); $secret.AppendChar("x")'
            "`$null = Connect-FgV2Server '$($stub.Url)' -AllowHttp -Token `$secret"
            'try { Get-FgV2Host -Id 1 } catch [FogNotFoundError] { "prompt $($_.Exception.Code)" } catch { "wrong $_" }'
            ''
        )
        # The prompt can add terminal codes to a line.
        "$($lines | & $shell -NoProfile -NonInteractive -Command -)" | Should -Match 'prompt host\.not_found'
    }

    It 'ER-4 the classes are the same after a second import and in another runspace' {
        $before = [FogNotFoundError]
        Import-Module $ModulePath -Force
        [FogNotFoundError] | Should -Be $before
        $script:clock = Set-FakeClock
        $job = Start-Background { [FogNotFoundError] }
        Receive-Background $job | Should -Be $before
        $script:fog = Connect-Stub
    }

    It 'ER-5 an answer that is no problem document gives a class by its status: <_>' -ForEach @(
        '<html>Bad gateway</html>', '', '[]', '5', 'null', '{"code":5,"errors":"x","title":null}', '{"code":"never.heard"}', '{'
    ) {
        Add-Step $stub @{ Status = 502; Body = $_ }
        $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
        $failure.GetType().Name | Should -Be 'FogServerError'
        $failure.Body | Should -Be $_
        $failure.Errors.Count | Should -Be 0
    }

    It 'ER-6 a success that is not JSON raises: <_>' -ForEach @(
        '<html></html>', '{"id":1', '{"id":01}', '{id:1}', "{'id':1}", '{"id":1,}', '{"id":1} x', 'NaN', '[1 2]', '"a'
    ) {
        Add-Step $stub @{ Body = $_ }
        $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
        $failure.GetType().Name | Should -Be 'FogApiError'
        $failure.Status | Should -Be 200
        $failure.Body | Should -Be $_
    }

    It 'ER-5 ER-6 an answer nested too deep to read raises a FogError' {
        $deep = { param($Levels) '{"id":1,"x":' + '[' * $Levels + ']' * $Levels + '}' }
        Add-Step $stub @{ Body = & $deep 199 } @{ Body = & $deep 200 } @{ Status = 400; Body = & $deep 5000 }
        (Get-FgV2Host -Id 1).id | Should -Be 1
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.Status | Should -Be 200
        $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
        $failure.GetType().Name | Should -Be 'FogRequestError'
        $failure.Status | Should -Be 400
    }

    It 'ER-6 a list answer that is not a page raises: <_>' -ForEach @(
        '[]', '{}', '{"data":[]}', '{"data":{},"page":{"nextCursor":null}}', '{"data":[],"page":{}}',
        '{"data":[],"page":{"nextCursor":5}}', '{"data":[],"page":[]}', 'null', ''
    ) {
        Add-Step $stub @{ Body = $_ }
        $failure = (Get-Raised { Get-FgV2Host }).Exception
        $failure.GetType().Name | Should -Be 'FogApiError'
        $failure.Status | Should -Be 200
    }

    It 'only one error is recorded for one failure' {
        Add-Step $stub (Get-Problem 404 'host.not_found')
        $Error.Clear()
        try { Get-FgV2Host -Id 1 } catch { $null = $_ }
        $Error.Count | Should -Be 1
    }
}
