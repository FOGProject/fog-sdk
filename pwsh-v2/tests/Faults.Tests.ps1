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

Describe 'faults' {
    BeforeEach { Start-Case }
    AfterEach { Stop-Case }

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
