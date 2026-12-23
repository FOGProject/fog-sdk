# MIT License
# Copyright (c) 2026 FOG Project

BeforeDiscovery {
    $path = [System.IO.Path]::GetFullPath("$PSScriptRoot/../../spec/fixtures/webhook-vectors.json")
    # Windows PowerShell gives the list as one object, so it is unrolled.
    $script:Vectors = @(([System.IO.File]::ReadAllText($path) | ConvertFrom-Json) | ForEach-Object { $_ })
}

BeforeAll {
    . $PSScriptRoot/Common.ps1
    $null = Set-FakeClock
    $script:Body = '{"id":"d1","type":"host.created","data":{"id":5}}'

    function Get-Signature {
        param([string] $Secret, [byte[]] $Bytes = [System.Text.Encoding]::UTF8.GetBytes($Body), [string] $Time = '1800000000')
        $hash = [System.Security.Cryptography.HMACSHA256]::new([System.Text.Encoding]::UTF8.GetBytes($Secret))
        $all = [byte[]]([System.Text.Encoding]::UTF8.GetBytes("$Time.d1.") + $Bytes)
        'v1=' + -join ($hash.ComputeHash($all) | ForEach-Object { '{0:x2}' -f $_ })
    }

    function Get-Header {
        param([string] $Signature = (Get-Signature 'key'), [string] $Time = '1800000000')
        @{ 'X-FOG-Timestamp' = $Time; 'X-FOG-Delivery' = 'd1'; 'X-FOG-Signature' = $Signature }
    }

    function Get-Reason { param([scriptblock] $Script) (Get-Raised $Script).Exception.Reason }
}

Describe 'webhooks' {
    It 'WH-1 the shared vector: <_.name>' -ForEach $Vectors {
        $vector = $_
        # One body is not UTF-8, so the file holds its bytes.
        $bytes = if ($vector.PSObject.Properties['bodyBase64']) { [Convert]::FromBase64String($vector.bodyBase64) }
        else { [System.Text.Encoding]::UTF8.GetBytes($vector.body) }
        $header = @{ 'x-fog-timestamp' = "$($vector.timestamp)"; 'X-Fog-Delivery' = $vector.delivery; 'X-FOG-SIGNATURE' = $vector.signature }
        foreach ($secret in $vector.secrets) {
            (Test-FgV2Webhook -RawBody $bytes -Header $header -Secret $secret -Now $vector.timestamp).id | Should -Be $vector.delivery
        }
        (Test-FgV2Webhook -RawBody $bytes -Header $header -Secret $vector.secrets -Now $vector.timestamp).type | Should -Not -BeNullOrEmpty
        $bytes[0] = 32
        Get-Reason { Test-FgV2Webhook -RawBody $bytes -Header $header -Secret $vector.secrets -Now $vector.timestamp } |
            Should -Be 'signature'
    }

    It 'WH-1 the headers of an HttpListener, and text as the body' {
        $header = [System.Collections.Specialized.NameValueCollection]::new()
        foreach ($entry in (Get-Header).GetEnumerator()) { $header.Add($entry.Key, $entry.Value) }
        (Test-FgV2Webhook -RawBody $Body -Header $header -Secret key).data.id | Should -Be 5
    }

    It 'WH-2 any part and any secret can match, and other versions are skipped' {
        $both = "v2=abc, $(Get-Signature 'old'),$(Get-Signature 'new')"
        foreach ($secret in 'old', 'new', @('other', 'new'), (ConvertTo-Secret 'old'), @('', 'old')) {
            (Test-FgV2Webhook -RawBody $Body -Header (Get-Header $both) -Secret $secret).id | Should -Be 'd1'
        }
        foreach ($signature in 'v2=abc', 'v1=', "v1=$('0' * 64)", (Get-Signature 'key').Substring(0, 60), ((Get-Signature 'key') + '00'),
            ((Get-Signature 'key') -replace '^v1=')) {
            $given = $signature
            Get-Reason { Test-FgV2Webhook -RawBody $Body -Header (Get-Header $given) -Secret key } | Should -Be 'signature'
        }
    }

    It 'WH-2 an empty secret is not a key' {
        $header = Get-Header 'v1=x'
        foreach ($secret in '', @(), @('', $null), $null, [securestring]::new()) {
            Get-Reason { Test-FgV2Webhook -RawBody $Body -Header $header -Secret $secret } | Should -Be 'secret'
        }
    }

    It 'WH-3 a compare reads every byte, and a match does not stop the others' {
        & $Module {
            Test-FgSameByte ([byte[]](1, 2)) ([byte[]](1, 2)) | Should -BeTrue
            Test-FgSameByte ([byte[]](1, 2)) ([byte[]](1, 3)) | Should -BeFalse
            Test-FgSameByte ([byte[]](1, 2)) ([byte[]](9, 2)) | Should -BeFalse
            Test-FgSameByte ([byte[]](1, 2)) ([byte[]](1, 2, 3)) | Should -BeFalse
        }
        Mock Test-FgSameByte -ModuleName FogSdk.V2 { $true }
        $null = Test-FgV2Webhook -RawBody $Body -Header (Get-Header "$(Get-Signature 'a'),$(Get-Signature 'b')") -Secret a, b
        Should -Invoke Test-FgSameByte -ModuleName FogSdk.V2 -Times 4 -Exactly
    }

    It 'WH-4 the tolerance is for the past and for the future' {
        $check = {
            param($At, $Option = @{})
            $more = @{ Now = $At } + $Option
            Get-Reason { Test-FgV2Webhook -RawBody $Body -Header (Get-Header) -Secret key @more }
        }
        & $check 1800000300 | Should -BeNullOrEmpty
        & $check 1799999700 | Should -BeNullOrEmpty
        & $check 1800000301 | Should -Be 'timestamp'
        & $check 1799999699 | Should -Be 'timestamp'
        & $check 1800000001 @{ Tolerance = 0 } | Should -Be 'timestamp'
        & $check 1800000900 @{ Tolerance = 900.5 } | Should -BeNullOrEmpty
    }

    It 'WH-4 now is the clock in whole seconds by default' {
        $clock = Set-FakeClock
        $clock.Time = 1800000300.9
        (Test-FgV2Webhook -RawBody $Body -Header (Get-Header) -Secret key).id | Should -Be 'd1'
        $clock.Time = 1800000301
        Get-Reason { Test-FgV2Webhook -RawBody $Body -Header (Get-Header) -Secret key } | Should -Be 'timestamp'
        $null = Set-FakeClock
    }

    It 'WH-4 a timestamp that is not digits fails: <_>' -ForEach @('-1', '1e9', ' 1800000000', '1800000000.0', "1800000000`n", 'x', ('9' * 400)) {
        $time = $_
        Get-Reason { Test-FgV2Webhook -RawBody $Body -Header (Get-Header (Get-Signature key $([System.Text.Encoding]::UTF8.GetBytes($Body)) $time) $time) -Secret key } |
            Should -Be 'timestamp'
    }

    It 'WH-4 a bad -Tolerance or -Now raises a plain FogError: <_>' -ForEach @(-1, [double]::NaN, [double]::PositiveInfinity, 'x', $null, $true) {
        $bad = $_
        (Get-Raised { Test-FgV2Webhook -RawBody $Body -Header (Get-Header) -Secret key -Tolerance $bad }).Exception.GetType().Name | Should -Be 'FogError'
        (Get-Raised { Test-FgV2Webhook -RawBody $Body -Header (Get-Header) -Secret key -Now $bad }).Exception.GetType().Name | Should -Be 'FogError'
    }

    It 'WH-5 the reason is the first check that fails' {
        foreach ($name in 'X-FOG-Timestamp', 'X-FOG-Delivery', 'X-FOG-Signature') {
            $header = Get-Header 'v1=x' 'x'
            $header.Remove($name)
            Get-Reason { Test-FgV2Webhook -RawBody 'x' -Header $header -Secret '' } | Should -Be 'headers'
        }
        Get-Reason { Test-FgV2Webhook -RawBody 'x' -Header (Get-Header 'v1=x' 'x') -Secret '' } | Should -Be 'secret'
        Get-Reason { Test-FgV2Webhook -RawBody 'x' -Header (Get-Header 'v1=x' 'x') -Secret key } | Should -Be 'timestamp'
        Get-Reason { Test-FgV2Webhook -RawBody 'x' -Header (Get-Header 'v1=x') -Secret key } | Should -Be 'signature'
        $signed = Get-Header (Get-Signature key ([System.Text.Encoding]::UTF8.GetBytes('{x')))
        $record = Get-Raised { Test-FgV2Webhook -RawBody '{x' -Header $signed -Secret key }
        $record.Exception.Reason | Should -Be 'body'
        $record.Exception | Should -BeOfType ([FogWebhookSignatureError])
    }

    It 'WH-5 the error holds no secret and no expected signature' {
        $record = Get-Raised { Test-FgV2Webhook -RawBody $Body -Header (Get-Header 'v1=x') -Secret 'hook_secret' }
        $shown = Get-Shown $record
        $shown.Contains((Get-Signature 'hook_secret').Substring(3)) | Should -BeFalse
        ($record.InvocationInfo.BoundParameters.Keys) | Should -Not -Contain 'Secret'
    }

    It 'WH-6 the known events are the ones of the document' {
        Test-FgV2KnownEvent (Test-FgV2Webhook -RawBody $Body -Header (Get-Header) -Secret key) | Should -BeTrue
        foreach ($other in @{ type = 'host.Created' }, @{ type = 'new.event' }, @{ type = 5 }, @{}, $null, 'host.created') {
            Test-FgV2KnownEvent $other | Should -BeFalse
        }
        $document = [System.IO.File]::ReadAllText([System.IO.Path]::GetFullPath("$PSScriptRoot/../../spec/openapi/fog-v2.json"))
        $known = & $Module { $script:Rules.eventTypes }
        $known.Count | Should -BeGreaterThan 5
        foreach ($type in $known) { $document.Contains("`"$type`"") | Should -BeTrue }
    }
}
