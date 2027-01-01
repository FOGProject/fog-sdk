# MIT License
# Copyright (c) 2026 FOG Project
#
# Answers that are broken or hostile, and waits.

BeforeAll {
    . $PSScriptRoot/Common.ps1
    $script:Good = @{ Status = 200; Body = @{ id = 1 } }

    # A connection to a server that answers these bytes and nothing else.
    function Connect-Raw {
        param($Raw, [hashtable] $Option = @{})
        $all = @{ BaseUrl = "http://127.0.0.1:$($Raw.Port)/fog"; AllowHttp = $true; MaxRetries = 0 }
        foreach ($name in $Option.Keys) { $all[$name] = $Option[$name] }
        if (-not $all.ContainsKey('ClientId')) { $all.Token = ConvertTo-Secret 'fog_PROBEtok' }
        Connect-FgV2Server @all
    }
}

Describe 'broken answers' {
    It 'CL-11 an answer with a broken <Kind> puts no credential in the error' -ForEach @(
        @{ Kind = 'header'; Answer = "HTTP/1.1 200 OK`r`nbad header {sent}`r`n`r`n" }
        @{ Kind = 'status'; Answer = "{sent} nope`r`n`r`n" }
        @{ Kind = 'chunk'; Answer = "HTTP/1.1 200 OK`r`nTransfer-Encoding: chunked`r`n`r`n{sent}`r`n{`"secret`":`"whsec_ONETIME`"}`r`n" }
    ) {
        $basic = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes('probe-id:probe-secret-XYZ'))
        foreach ($option in @{}, @{ ClientId = 'probe-id'; ClientSecret = ConvertTo-Secret 'probe-secret-XYZ' }) {
            $raw = New-RawServer -Answer $Answer
            try {
                $null = Connect-Raw $raw $option
                $record = Get-Raised { New-FgV2Webhook -Name a -Url 'https://example.com/' }
                $record | Should -Not -BeNullOrEmpty
                $record.Exception.InnerException | Should -BeNullOrEmpty
                foreach ($secret in 'fog_PROBEtok', 'probe-secret-XYZ', $basic, 'whsec_ONETIME') {
                    (Get-Shown $record).Contains($secret) | Should -BeFalse -Because $secret
                }
            } finally { Remove-RawServer $raw }
        }
    }

    It 'ER-7 a header with other bytes than ASCII does not hide the status' {
        $raw = New-RawServer -Answer ("HTTP/1.1 404 Not Found`r`nVia: 1.1 pr$([char]0xf6)xy$([char]0xff)`r`n" +
            "Content-Length: 0`r`nConnection: close`r`n`r`n")
        try {
            $null = Connect-Raw $raw
            (Get-Raised { Get-FgV2Host -Id 1 }).Exception.GetType().Name | Should -Be 'FogNotFoundError'
        } finally { Remove-RawServer $raw }
    }

    It 'ER-7 a redirect to <_> is one request and a refused redirect' -ForEach 'http://[zz]/', 'http://999.999.999.999/', 'http://xn--a/' {
        $raw = New-RawServer -Answer "HTTP/1.1 307 Temporary Redirect`r`nLocation: $_`r`nContent-Length: 0`r`nConnection: close`r`n`r`n"
        try {
            $null = Connect-Raw $raw @{ MaxRetries = 2 }
            $failure = (Get-Raised { New-FgV2Host -Name a }).Exception
            $failure.Message | Should -Match '307, a redirect'
            $raw.Served | Should -Be 1
        } finally { Remove-RawServer $raw }
    }
}

Describe 'answers that are cut off' {
    BeforeDiscovery {
        $script:Cuts = @(
            @{ How = 'a short Content-Length'; Format = "HTTP/1.1 {0} X`r`nContent-Length: 500`r`nConnection: close`r`n`r`n{1}" }
            @{ How = 'a bad chunk'; Format = "HTTP/1.1 {0} X`r`nTransfer-Encoding: chunked`r`nConnection: close`r`n`r`n{2:x}`r`n{1}`r`nzz`r`n" }
        )
    }

    Context '<How>' -ForEach $Cuts {
        BeforeAll {
            function Get-Cut { param($Status, $Part) $Format -f $Status, $Part, $Part.Length }
        }

        It 'ER-7 an error body that is cut off keeps the status: <Status>' -ForEach @(
            @{ Status = 500; Class = 'FogServerError'; Sent = 1 }
            @{ Status = 403; Class = 'FogPermissionError'; Sent = 1 }
            @{ Status = 503; Class = 'FogServerError'; Sent = 3 }
        ) {
            $raw = New-RawServer -Answer (Get-Cut $Status '{"code":"server.broken"')
            try {
                $null = Connect-Raw $raw @{ MaxRetries = 2 }
                $failure = (Get-Raised { New-FgV2Host -Name a }).Exception
                $failure.GetType().Name | Should -Be $Class
                $failure.Status | Should -Be $Status
                $failure.Code | Should -Be ''
                # .NET can drop what it had read with the fault: after a bad chunk, and
                # in Windows PowerShell after a short body too.
                '{"code":"server.broken"'.StartsWith([string]$failure.Body) | Should -BeTrue
                if ($How -ne 'a bad chunk' -and $PSVersionTable.PSEdition -eq 'Core') { $failure.Body | Should -Be '{"code":"server.broken"' }
                $failure.IdempotencyKey | Should -Not -BeNullOrEmpty
                $raw.Served | Should -Be $Sent
            } finally { Remove-RawServer $raw }
        }

        It 'ER-7 a delete with a cut 500 does not report success' {
            $raw = New-RawServer -Answer (Get-Cut 500 'x')
            try {
                $null = Connect-Raw $raw @{ MaxRetries = 2 }
                (Get-Raised { Remove-FgV2Host -Id 1 -Confirm:$false }).Exception.GetType().Name | Should -Be 'FogServerError'
                $raw.Served | Should -Be 1
            } finally { Remove-RawServer $raw }
        }

        It 'ER-7 a token answer that is cut off keeps the status' {
            $raw = New-RawServer -Answer (Get-Cut 401 '{"error":"invalid_client"')
            try {
                $null = Connect-Raw $raw @{ MaxRetries = 2; ClientId = 'a'; ClientSecret = ConvertTo-Secret 'b' }
                $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
                $failure.Status | Should -Be 401
                $failure.Code | Should -Be ''
                $raw.Served | Should -Be 1
            } finally { Remove-RawServer $raw }
        }

        It 'ER-7 a 200 that is cut off is a lost connection, and is retried' {
            $raw = New-RawServer -Answer (Get-Cut 200 '{"id"')
            try {
                $null = Connect-Raw $raw @{ MaxRetries = 1 }
                (Get-Raised { Get-FgV2Host -Id 1 }).Exception.GetType().Name | Should -Be 'FogConnectionError'
                $raw.Served | Should -Be 2
            } finally { Remove-RawServer $raw }
        }

        It 'CL-11 the start of a secret at the end of a cut body is redacted' {
            $raw = New-RawServer -Answer (Get-Cut 500 'saw Bearer fog_PROBE')
            try {
                $null = Connect-Raw $raw @{ Token = ConvertTo-Secret 'fog_PROBEtoken' }
                $body = [string](Get-Raised { Get-FgV2Host -Id 1 }).Exception.Body
                $body | Should -Not -Match 'fog_'
                if ($How -ne 'a bad chunk' -and $PSVersionTable.PSEdition -eq 'Core') { $body | Should -Be 'saw Bearer [redacted]' }
            } finally { Remove-RawServer $raw }
        }
    }
}

Describe 'a secret that is cut inside a character' {
    It 'CL-11 a secret cut inside a character of <Bytes> bytes is redacted' -ForEach @(
        @{ Bytes = 2; Point = 0xF6 }
        @{ Bytes = 4; Point = 0x1F511 }
    ) {
        # By number: Windows PowerShell reads this file as ANSI.
        $character = [char]::ConvertFromUtf32($Point)
        $start = "p$([char]0xE4)ssw"
        $utf8 = [System.Text.Encoding]::UTF8
        # Half of the bytes of the character arrive. The server writes Latin-1, one byte for each.
        $part = $utf8.GetBytes("saw $start") + $utf8.GetBytes($character)[0..($Bytes / 2 - 1)]
        $text = [System.Text.Encoding]::GetEncoding(28591).GetString([byte[]]$part)
        $raw = New-RawServer -Answer "HTTP/1.1 401 X`r`nContent-Length: 500`r`nConnection: close`r`n`r`n$text"
        try {
            $secret = ConvertTo-Secret "$start${character}rd-x"
            $null = Connect-Raw $raw @{ ClientId = 'a'; ClientSecret = $secret }
            $body = [string](Get-Raised { Get-FgV2Host -Id 1 }).Exception.Body
            $body.Contains($start) | Should -BeFalse
            # Windows PowerShell can drop the text of a short body.
            if ($PSVersionTable.PSEdition -eq 'Core') { $body | Should -Be 'saw [redacted]' }
        } finally { Remove-RawServer $raw }
    }
}

Describe 'faults' {
    BeforeEach { Start-Case }
    AfterEach { Stop-Case }

    It 'ER-7 a <Status> body that arrives too slowly ends at the timeout' -ForEach @(
        @{ Status = 500; Class = 'FogServerError' }
        @{ Status = 200; Class = 'FogTimeoutError' }
    ) {
        Add-Step $stub @{ Status = $Status; Body = 'a' * 500; Drip = 50 }
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $failure = (Get-Raised { Get-FgV2Host -Id 1 -TimeoutSeconds 2 -MaxRetries 0 }).Exception
        $failure.GetType().Name | Should -Be $Class
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 10
    }

    It 'CL-11 a quote that is escaped with a backslash is redacted' {
        $null = Connect-Stub @{ Token = ConvertTo-Secret "fog_a'b" }
        Add-Step $stub @{ Status = 500; Body = "saw fog_a\'b" }
        (Get-Raised { Get-FgV2Host -Id 1 }).Exception.Body | Should -Be 'saw [redacted]'
    }

    It 'ER-7 a <Status> with a body that cannot be decoded keeps the status' -ForEach @(
        @{ Status = 500; Class = 'FogServerError' }
        @{ Status = 403; Class = 'FogPermissionError' }
        @{ Status = 200; Class = 'FogApiError' }
    ) {
        Add-Step $stub @{ Status = $Status; Body = '<html>not gzip</html>'; Headers = @{ 'Content-Encoding' = 'gzip' } }
        $failure = (Get-Raised { New-FgV2Host -Name a }).Exception
        $failure.GetType().Name | Should -Be $Class
        $failure.Status | Should -Be $Status
    }

    It 'CL-11 a very long token is redacted' {
        $long = 'fog_' + ('ab/cd' * 2000)
        $null = Connect-Stub @{ Token = ConvertTo-Secret $long }
        Add-Step $stub (Get-Problem 500 'server.error' @{} @{ detail = "saw Bearer $long" })
        $failure = (Get-Raised { Get-FgV2Host -Id 1 }).Exception
        $failure.GetType().Name | Should -Be 'FogServerError'
        $failure.Detail | Should -Be 'saw Bearer [redacted]'
    }

    It 'DT-3 <Name> raises, and nothing is sent' -ForEach @(
        @{ Name = 'Update- with -IfMatch empty'; Call = { Update-FgV2Host -Id 1 -Name a -IfMatch '' } }
        @{ Name = 'Remove- with a blank -IfMatch'; Call = { Remove-FgV2Host -Id 1 -IfMatch '  ' -Confirm:$false } }
        @{ Name = 'Get- with -IfNoneMatch empty'; Call = { Get-FgV2Host -Id 1 -IfNoneMatch '' } }
        @{ Name = 'a blank If-Match header'; Call = { Invoke-FgV2Request DELETE /hosts/1 -Header @{ 'If-Match' = ' ' } } }
    ) {
        (Get-Raised $Call).Exception.Message | Should -Match 'is empty'
        $stub.Requests.Count | Should -Be 0
    }

    # Through the core: the generated cancel has the parameter when the pinned document does.
    It 'DT-3 -TaskConfirmation is sent as FOG-Task-Confirmation, and <Name> raises' -ForEach @(
        @{ Name = 'a blank one'; Value = '  '; Match = 'FOG-Task-Confirmation is empty' }
        @{ Name = '$null'; Value = $null; Match = 'FOG-Task-Confirmation' }
    ) {
        $send = {
            param($Bound)
            Send-FgCall (Resolve-FgConnection $Bound) @{
                Method = 'POST'; Path = '/tasks/5/actions/cancel'; Option = Get-FgOption $Bound
            }
        }
        (Get-Raised { & $script:Module $send @{ TaskConfirmation = $Value } }).Exception.Message | Should -Match $Match
        $stub.Requests.Count | Should -Be 0
        Add-Step $stub @{ Status = 204 } @{ Status = 204 }
        $null = & $script:Module $send @{ TaskConfirmation = 'abc123' }
        $null = & $script:Module $send @{}
        $stub.Requests[0].Headers['FOG-Task-Confirmation'] | Should -Be 'abc123'
        $stub.Requests[1].Headers['FOG-Task-Confirmation'] | Should -BeNullOrEmpty
    }

    # Existing behavior that stays: an error keeps the raw body.
    It 'ER-2 the extra members of a task conflict stay in the Body of the error' {
        $extra = @{
            requestedTask = @{ typeId = 1 }; conflicts = @(@{ host = @{ id = 5 } }); targetHostIds = @(5)
            otherConflicts = $true
        }
        Add-Step $stub (Get-Problem 409 'task.active_conflict' @{} $extra)
        $failure = (Get-Raised { Invoke-FgV2HostStartTask -Id 5 -TaskTypeId 1 }).Exception
        $failure.GetType().Name | Should -Be 'FogConflictError'
        $failure.Code | Should -Be 'task.active_conflict'
        $body = $failure.Body | ConvertFrom-Json
        $body.requestedTask.typeId | Should -Be 1
        $body.conflicts[0].host.id | Should -Be 5
        $body.targetHostIds | Should -Be 5
        $body.otherConflicts | Should -BeTrue
    }

    It 'ER-2 a POST with no key clears LastIdempotencyKey' {
        Add-Step $stub $Good $Good
        $null = New-FgV2Host -Name one
        (Get-FgV2Connection).LastIdempotencyKey | Should -Not -BeNullOrEmpty
        $null = New-FgV2Host -Name two -NoIdempotencyKey
        (Get-FgV2Connection).LastIdempotencyKey | Should -BeNullOrEmpty
    }

    It 'CR-4 during an early refresh, a caller with a valid token does not wait' {
        $real = New-Stub
        $gate = [System.Threading.ManualResetEventSlim]::new($false)
        try {
            # The real clock: the two callers are in runspaces of their own.
            Import-Module $ModulePath -Force
            $connection = Connect-FgV2Server $real.Url -AllowHttp -ClientId cid -ClientSecret (ConvertTo-Secret 's3cr3t')
            Add-Step $real (Get-TokenAnswer 'one' @{ expires_in = 20 }) $Good
            $null = Get-FgV2Host -Id 1 -Connection $connection
            Start-Sleep -Seconds 11
            Add-Step $real ((Get-TokenAnswer 'two') + @{ Gate = $gate }) $Good $Good
            $starter = Start-Background { param($Connection) (Get-FgV2Host -Id 1 -Connection $Connection).id } $connection
            Wait-Until { $real.Requests.Count -eq 3 }
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $null = Get-FgV2Host -Id 1 -Connection $connection
            $watch.Elapsed.TotalSeconds | Should -BeLessThan 5
            $starter.Handle.IsCompleted | Should -BeFalse
            $gate.Set()
            Receive-Background $starter | Should -Be 1
            (Get-Bearer $real) -join ',' | Should -Be ',one,,one,two'
        } finally {
            $gate.Set()
            Remove-Stub $real
        }
    }
}
