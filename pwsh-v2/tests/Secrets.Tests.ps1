# MIT License
# Copyright (c) 2026 FOG Project
#
# The operations whose answer holds a secret, and the agent operations.

BeforeDiscovery {
    $script:Answers = @(
        @{ Path = '/webhooks'; Field = 'secret'; Call = { param($o) New-FgV2Webhook -Url 'https://example.com/in' @o } }
        @{ Path = '/webhooks/3/actions/rotate-secret'; Field = 'secret'
            Call = { param($o) Invoke-FgV2WebhookRotateSecret -Id 3 @o } }
        @{ Path = '/boot-pins'; Field = 'pin'; Call = { param($o) New-FgV2BootPin -ImageId 1 @o } }
        @{ Path = '/agent-tokens'; Field = 'token'
            Call = { param($o) New-FgV2AgentToken -Name a -ExpiresTime '2030-01-01T00:00:00Z' @o } }
        @{ Path = '/webhooks'; Field = 'secret'; Call = { param($o) (Invoke-FgV2Request POST /webhooks -Body @{ } @o).Data } }
        @{ Path = '/webhooks'; Field = 'secret'; Call = { param($o) New-FgV2Resource /webhooks -Body @{ } @o } }
    )
    # The document says which of them take no key. It can be none.
    . $PSScriptRoot/../generated/Rules.ps1
    $refused = $script:Rules.posts.keyless
    $script:Keyless = @($Answers | Where-Object { $refused -contains $_.Path.Replace('/3/', '/{id}/') })
    $script:Keyed = @($Answers | Where-Object { $refused -notcontains $_.Path.Replace('/3/', '/{id}/') })
    $functions = [ordered]@{
        'New-FgV2Webhook' = '/webhooks'; 'Invoke-FgV2WebhookRotateSecret' = '/webhooks/{id}/actions/rotate-secret'
        'New-FgV2BootPin' = '/boot-pins'; 'New-FgV2AgentToken' = '/agent-tokens'
    }
    $script:NoKey = @($functions.Keys | Where-Object { $refused -contains $functions[$_] })
}

BeforeAll {
    . $PSScriptRoot/Common.ps1
    $script:Secret = 'whsec_not_to_be_shown'
    $script:Issued = @{ Status = 201; Body = @{ id = 3; secret = $Secret; pin = $Secret; token = $Secret } }
}

Describe 'an answer with a secret' {
    BeforeEach { Start-Case }
    AfterEach { Stop-Case }

    It 'RT-4 <Path> sends a key when the document lists one' -AllowNullOrEmptyForEach -ForEach $Keyed {
        Add-Step $stub @{ Drop = $true } $Issued
        $null = & $Call @{ IdempotencyKey = 'mine' }
        @($stub.Requests | ForEach-Object { $_.Headers['Idempotency-Key'] }) | Should -Be @('mine', 'mine')
    }

    It 'RT-9 <Path> sends no key' -AllowNullOrEmptyForEach -ForEach $Keyless {
        Add-Step $stub $Issued $Issued
        $null = & $Call @{ }
        $null = & $Call @{ NoIdempotencyKey = $true }
        @(Get-Call $stub) | Should -Be @("POST /api/v2$Path", "POST /api/v2$Path")
        foreach ($request in $stub.Requests) { $request.Headers.ContainsKey('Idempotency-Key') | Should -BeFalse }
        $fog.LastIdempotencyKey | Should -BeNullOrEmpty
    }

    It 'RT-9 <Path> refuses a key, and sends nothing' -AllowNullOrEmptyForEach -ForEach $Keyless {
        (Get-Raised { & $Call @{ Header = @{ 'Idempotency-Key' = 'mine' } } }).Exception.Message |
            Should -BeLike '*takes no Idempotency-Key*'
        # A function of one operation has no parameter; a generic one refuses it.
        (Get-Raised { & $Call @{ IdempotencyKey = 'mine' } }).Exception.Message |
            Should -Match 'takes no Idempotency-Key|parameter cannot be found'
        $stub.Requests.Count | Should -Be 0
    }

    It 'RT-9 <_> has no -IdempotencyKey' -AllowNullOrEmptyForEach -ForEach $NoKey {
        (Get-Command $_).Parameters.Keys | Should -Not -Contain 'IdempotencyKey'
    }

    It '<_> has no -IfMatch: it has no version to compare' -ForEach 'Remove-FgV2BootPin', 'Remove-FgV2AgentToken' {
        (Get-Command $_).Parameters.Keys | Should -Not -Contain 'IfMatch'
        (Get-Command Remove-FgV2Host).Parameters.Keys | Should -Contain 'IfMatch'
    }

    It 'RT-9 a path with escapes is read as the server reads it' -Skip:($NoKey -notcontains 'New-FgV2Webhook') {
        $call = { Invoke-FgV2Request POST /%77ebhooks -Body @{ } -IdempotencyKey mine }
        (Get-Raised $call).Exception.Message | Should -BeLike '*takes no Idempotency-Key*'
        $stub.Requests.Count | Should -Be 0
    }

    It 'RT-9 <Path> is not sent again after a lost connection or a 5xx' -AllowNullOrEmptyForEach -ForEach $Keyless {
        $count = 0
        foreach ($failure in @{ Drop = $true }, @{ Status = 500 }, @{ Status = 503 }) {
            Add-Step $stub $failure
            (Get-Raised { & $Call @{ } }).Exception.IdempotencyKey | Should -BeNullOrEmpty
            $count += 1
            $stub.Requests.Count | Should -Be $count
        }
    }

    It 'RT-9 <Path> is sent again after a 429, and after a 503 with Retry-After' -AllowNullOrEmptyForEach -ForEach $Keyless {
        Add-Step $stub (Get-Problem 429 'rate_limit.exceeded') $Issued
        $null = & $Call @{ }
        Add-Step $stub (Get-Problem 503 'server.unavailable' @{ 'Retry-After' = '3' }) $Issued
        $null = & $Call @{ }
        $clock.Sleeps | Should -Be @(0.5, 3)
        $stub.Requests.Count | Should -Be 4
    }

    It 'DT-8 <Path> shows no secret in the view or the text of the data' -ForEach $Answers {
        Add-Step $stub @{ Status = 201; Body = @{ id = 3; $Field = $Secret } }
        $data = & $Call @{ }
        $data.$Field | Should -BeExactly $Secret
        foreach ($shown in "$data", $data.ToString(), ($data | Out-String), ($data | Format-List | Out-String),
            ($data | Format-Table | Out-String)) {
            $shown | Should -Not -BeLike "*$Secret*"
            $shown | Should -BeLike '*3*'
        }
        ($data | ConvertTo-Json) | Should -BeLike "*$Secret*"
    }

    It 'DT-8 an answer that is not JSON keeps no body' {
        Add-Step $stub @{ Status = 201; Body = "{`"secret`":`"$Secret`"" }
        $raised = Get-Raised { New-FgV2Webhook -Url 'https://example.com/in' }
        $raised.Exception.Body | Should -BeNullOrEmpty
        Get-Shown $raised | Should -Not -BeLike "*$Secret*"
    }

    It 'the agent operations reach their paths' {
        $decided = @{ Body = @{ id = 2; hostId = 5; state = 'issued' } }
        $gone = @{ Status = 204 }
        Add-Step $stub (Get-Page @(@{ id = 2 })) $decided $decided (Get-Page @(@{ id = 4 })) $gone $gone $gone
        (Get-FgV2AgentEnrollment).id | Should -Be 2
        (Invoke-FgV2AgentEnrollmentApprove -Id 2).hostId | Should -Be 5
        $null = Invoke-FgV2AgentEnrollmentDeny -Id 2
        (Get-FgV2AgentToken).id | Should -Be 4
        Remove-FgV2AgentToken -Id 4 -Confirm:$false
        Remove-FgV2BootPin -Id 6 -Confirm:$false
        Invoke-FgV2HostRemoveAgentSeat -Id 5 -Os linux
        @(Get-Call $stub) | Should -Be @(
            'GET /api/v2/agent-enrollments', 'POST /api/v2/agent-enrollments/2/actions/approve',
            'POST /api/v2/agent-enrollments/2/actions/deny', 'GET /api/v2/agent-tokens',
            'DELETE /api/v2/agent-tokens/4', 'DELETE /api/v2/boot-pins/6',
            'POST /api/v2/hosts/5/actions/remove-agent-seat')
        $stub.Requests[6].Text | Should -Be '{"os":"linux"}'
    }

    It 'a denied enrollment can be reopened with its version' {
        $version = '2:0123456789abcdef0123456789abcdef'
        $denied = Get-Page @(@{ id = 2; state = 'denied'; decisionVersion = $version })
        Add-Step $stub $denied @{ Body = @{ id = 2; hostId = 5; state = 'pending' } }
        $row = Get-FgV2AgentEnrollment -Filter @{ state = 'denied' }
        (Invoke-FgV2AgentEnrollmentAllowAgain -Id $row.id -DecisionVersion $row.decisionVersion).state | Should -Be 'pending'
        [uri]::UnescapeDataString(@(Get-Call $stub)[0]) | Should -Match 'filter\[state\]=denied'
        @(Get-Call $stub)[1] | Should -Be 'POST /api/v2/agent-enrollments/2/actions/allow-again'
        ($stub.Requests[1].Text | ConvertFrom-Json).decisionVersion | Should -Be $version
    }

    It 'RT-9 a piped new object gives its id to the next function' {
        Add-Step $stub @{ Status = 201; Body = @{ id = 3; pin = $Secret } } @{ Status = 204 }
        New-FgV2BootPin -ImageId 1 | Remove-FgV2BootPin -Confirm:$false
        @(Get-Call $stub)[-1] | Should -Be 'DELETE /api/v2/boot-pins/3'
    }
}
