# MIT License
# Copyright (c) 2026 FOG Project

BeforeAll {
    . $PSScriptRoot/Common.ps1
    # A read with an ETag.
    function Get-Read { param([hashtable] $Data = @{}, [string] $Tag = '"1"') @{ Body = @{ id = 1 } + $Data; Headers = @{ ETag = $Tag } } }
    $script:Stale = Get-Problem 412 'request.precondition_failed'
}

Describe 'data' {
    BeforeEach { Start-Case }
    AfterEach { Stop-Case }

    It 'DT-1 an unknown field and an unknown value are kept' {
        Add-Step $stub @{ Body = '{"id":1,"newField":{"a":[1]},"biosExit":"brand_new"}' }
        $read = Get-FgV2Host -Id 1
        $read.newField.a.Count | Should -Be 1
        $read.biosExit | Should -Be 'brand_new'
        Add-Step $stub @{ Status = 204 }
        $null = Update-FgV2Host -Id 1 -BiosExit another_new
        $stub.Requests[1].Text | Should -BeExactly '{"biosExit":"another_new"}'
    }

    It 'DT-1 a value reads back as it was sent: dates, wide numbers, one-element lists, names that clash' {
        Add-Step $stub @{ Body = '{"id":4294967296,"big":123456789012345678901234567890,"at":"2027-01-01T00:00:00Z","one":[7],"none":[],"nested":[[1]],"real":1.0,"no":null,"a":1,"A":2,"PSObject":3}' }
        $read = (Invoke-FgV2Request GET /x).Data
        $read['id'] | Should -Be 4294967296
        $read['big'] | Should -Be ([bigint]::Parse('123456789012345678901234567890'))
        $read['at'] | Should -BeOfType ([string])
        $read['at'] | Should -Be '2027-01-01T00:00:00Z'
        , $read['one'] | Should -BeOfType ([array])
        $read['none'].Count | Should -Be 0
        $read['nested'][0].Count | Should -Be 1
        $read['real'] | Should -BeOfType ([double])
        $read['no'] | Should -BeNullOrEmpty
        $read['a'] | Should -Be 1
        $read['A'] | Should -Be 2
        $read['PSObject'] | Should -Be 3
    }

    It 'DT-1 text is UTF-8, and escapes are read' {
        Add-Step $stub @{ Body = '{"id":1,"name":"\u00e9 \ud83d\ude00 \"\\\/\b\f\n\r\t","raw":"' + [char]0xe9 + '"}' }
        $read = Get-FgV2Host -Id 1
        $read.name | Should -BeExactly "$([char]0xe9) $([char]::ConvertFromUtf32(0x1f600)) `"\/`b`f`n`r`t"
        $read.raw | Should -BeExactly "$([char]0xe9)"
    }

    It 'DT-2 the object has its ETag and RequestId' {
        Add-Step $stub @{ Body = @{ id = 1 }; Headers = @{ ETag = '"5"'; 'FOG-Request-Id' = 'r1' } }
        $read = Get-FgV2Host -Id 1
        $read.ETag | Should -Be '"5"'
        $read.RequestId | Should -Be 'r1'
        # A field of the server is never replaced.
        Add-Step $stub @{ Body = @{ id = 1; etag = 'mine' }; Headers = @{ ETag = '"5"' } }
        (Get-FgV2Host -Id 1).etag | Should -Be 'mine'
    }

    It 'DT-2 the ETag of the body comes first, and a header is taken as it is: <Header> <Body>' -ForEach @(
        # What a web server that compresses makes of the header.
        @{ Header = 'W/"1"'; Body = @{ etag = '"1"' }; Tag = '"1"' }
        @{ Header = '"1-gzip"'; Body = @{ etag = '"1"' }; Tag = '"1"' }
        @{ Header = 'W/"1-gzip"'; Body = @{ id = 1 }; Tag = 'W/"1-gzip"' }
        @{ Header = '"1"'; Body = @{ etag = '' }; Tag = '"1"' }
        @{ Header = '"1"'; Body = @{ etag = $null }; Tag = '"1"' }
        @{ Header = '"1"'; Body = @{ etag = 5 }; Tag = '"1"' }
    ) {
        Add-Step $stub @{ Body = $Body; Headers = @{ ETag = $Header } }
        $result = Invoke-FgV2Request GET /hosts/1
        $result.ETag | Should -BeExactly $Tag
        $result.Headers['ETag'] | Should -BeExactly $Header
    }

    It 'DT-3 the conditional headers' {
        Add-Step $stub (Get-Read) (Get-Read) @{ Status = 204 } (Get-Read) (Get-Read)
        $null = Set-FgV2Resource /hosts 1 -Body @{ a = 1 } -IfMatch '"1"'
        $null = Update-FgV2Host -Id 1 -Name a -IfMatch '"2"' -Header @{ 'if-match' = '"9"' }
        Remove-FgV2Host -Id 1 -IfMatch '"3"' -Confirm:$false
        $null = Get-FgV2Host -Id 1 -IfNoneMatch '"4"'
        $null = Update-FgV2Host -Id 1 -Name a -Header @{ 'if-match' = '"5"' }
        ($stub.Requests[0..2] | ForEach-Object { $_.Headers['If-Match'] }) -join ',' | Should -Be '"1","2","3"'
        $stub.Requests[3].Headers['If-None-Match'] | Should -Be '"4"'
        $stub.Requests[4].Headers['If-Match'] | Should -Be '"5"'
    }

    It 'DT-3 a 304 is no error' {
        Add-Step $stub @{ Status = 304; Headers = @{ ETag = '"4"' } } @{ Status = 304 }
        $read = Get-FgV2Host -Id 1 -IfNoneMatch '"4"'
        $read.NotModified | Should -BeTrue
        $read.ETag | Should -Be '"4"'
        (Invoke-FgV2Request GET /hosts/1 -IfNoneMatch '"4"').NotModified | Should -BeTrue
    }

    It 'DT-3 an ETag that is $null raises: the write would lose its guard' {
        (Get-Raised { Update-FgV2Host -Id 1 -Name a -IfMatch $null }).Exception.GetType().Name | Should -Be 'FogError'
        (Get-Raised { Remove-FgV2Host -Id 1 -IfMatch $null -Confirm:$false }).Exception.GetType().Name | Should -Be 'FogError'
    }

    It 'DT-4 it sends only what -Change returns, with If-Match' {
        Add-Step $stub (Get-Read @{ name = 'a'; description = 'old' }) (Get-Read @{ name = 'a'; description = 'a!' } '"2"')
        $result = Edit-FgV2Host -Id 1 -Change { param($current) $current.name = 'changed'; @{ description = 'a!' } }
        $result.ETag | Should -Be '"2"'
        (Get-Call $stub) -join ',' | Should -Be 'GET /api/v2/hosts/1,PATCH /api/v2/hosts/1'
        $stub.Requests[1].Headers['If-Match'] | Should -Be '"1"'
        $stub.Requests[1].Text | Should -BeExactly '{"description":"a!"}'
    }

    It 'DT-4 it sends the ETag of the body' {
        Add-Step $stub (Get-Read @{ etag = '"1"' } 'W/"1-gzip"') (Get-Read @{ etag = '"2"' } '"x"')
        (Edit-FgV2Host -Id 1 -Change { @{ name = 'b' } }).ETag | Should -Be '"2"'
        $stub.Requests[1].Headers['If-Match'] | Should -BeExactly '"1"'
    }

    It 'DT-4 the etag that -Change was given is not sent as a field' {
        # A resource with no list of fields takes the whole record back.
        $whole = { param($current) [ordered]@{ id = $current.id; etag = $current.etag; name = 'b' } }
        Add-Step $stub (Get-Read @{ etag = '"1"' }) (Get-Read @{ etag = '"2"' })
        $null = Edit-FgV2Resource /ext/widgets 1 -Change $whole
        $stub.Requests[1].Headers['If-Match'] | Should -BeExactly '"1"'
        $stub.Requests[1].Text | Should -BeExactly '{"id":1,"name":"b"}'
        # Nothing else in it: nothing to change.
        Add-Step $stub (Get-Read @{ etag = '"1"' })
        $null = Edit-FgV2Host -Id 1 -Change { param($current) @{ etag = $current.etag } }
        $stub.Requests.Count | Should -Be 3
        # The tag of the saved object is a new one, so it cannot be compared.
        Add-Step $stub (Get-Read @{ etag = '"1"' }) @{ Drop = $true } $Stale (Get-Read @{ etag = '"2"'; name = 'b' })
        (Edit-FgV2Resource /ext/widgets 1 -Change $whole).ETag | Should -Be '"2"'
    }

    It 'DT-4 another etag raises: it sends the one of its own read' {
        foreach ($read in @{ etag = '"1"' }, @{ }) {
            Add-Step $stub (Get-Read $read)
            (Get-Raised { Edit-FgV2Host -Id 1 -Change { @{ name = 'a'; etag = '"0"' } } }).Exception.Message |
                Should -Match 'etag'
        }
        $stub.Requests.Count | Should -Be 2
    }

    It 'DT-4 a header with a condition raises and nothing is sent' {
        foreach ($name in 'If-Match', 'if-none-match') {
            (Get-Raised { Edit-FgV2Host -Id 1 -Header @{ $name = '"1"' } -Change { @{ name = 'a' } } }).Exception.GetType().Name |
                Should -Be 'FogError'
        }
        (Get-Raised { Edit-FgV2Host -Id 1 -PreconditionRetries -1 -Change { @{ name = 'a' } } }).Exception.GetType().Name |
            Should -Be 'FogError'
    }

    It 'DT-4 anything that is not one map raises' {
        foreach ($change in { }, { 5 }, { 'x' }, { @{ name = 'a' }; 5 }, { [pscustomobject]@{ name = 'a' } }, { $null }) {
            Add-Step $stub (Get-Read)
            (Get-Raised { Edit-FgV2Host -Id 1 -Change $change }).Exception.GetType().Name | Should -Be 'FogError'
        }
    }

    It 'DT-4 an empty map sends nothing, and gives the read, also when -Change altered its copy' {
        Add-Step $stub (Get-Read @{ name = 'a' })
        (Edit-FgV2Host -Id 1 -Change { param($current) $current.name = 'b'; @{} }).name | Should -Be 'a'
    }

    It 'DT-4 a field set to $null is sent' {
        Add-Step $stub (Get-Read) (Get-Read)
        $null = Edit-FgV2Host -Id 1 -Change { @{ description = $null } }
        $stub.Requests[1].Text | Should -BeExactly '{"description":null}'
    }

    It 'DT-4 a field that is not writable raises, the letter case included: <_>' -ForEach @('id', 'createdTime', 'Name', 'nope') {
        $field = $_
        Add-Step $stub (Get-Read)
        (Get-Raised { Edit-FgV2Host -Id 1 -Change { @{ $field = 'a' } } }).Exception.Message | Should -Match 'Not writable'
    }

    It 'DT-4 a read without an ETag raises' {
        Add-Step $stub @{ Body = @{ id = 1 } }
        (Get-Raised { Edit-FgV2Host -Id 1 -Change { @{ name = 'a' } } }).Exception.Message | Should -Match 'ETag'
    }

    It 'DT-4 a 412 raises by default' {
        Add-Step $stub (Get-Read) $Stale
        $failure = (Get-Raised { Edit-FgV2Host -Id 1 -Change { @{ name = 'a' } } }).Exception
        $failure | Should -BeOfType ([FogPreconditionFailedError])
        $failure.Message | Should -Not -Match 'may have been saved'
    }

    It 'DT-4 a 412 calls -Change again on a new read, as often as asked' {
        Add-Step $stub (Get-Read @{ name = 'a' }) $Stale (Get-Read @{ name = 'b' } '"2"') $Stale (Get-Read @{ name = 'c' } '"3"') (Get-Read)
        $null = Edit-FgV2Host -Id 1 -PreconditionRetries 2 -Change { param($current) @{ name = "$($current.name)!" } }
        ($stub.Requests | Where-Object Method -EQ 'PATCH' | ForEach-Object Text) -join '' |
            Should -BeExactly '{"name":"a!"}{"name":"b!"}{"name":"c!"}'
        Add-Step $stub (Get-Read) $Stale (Get-Read) $Stale
        (Get-Raised { Edit-FgV2Host -Id 1 -PreconditionRetries 1 -Change { @{ name = 'a' } } }).Exception |
            Should -BeOfType ([FogPreconditionFailedError])
    }

    It 'DT-4 a 503 is no lost answer' {
        Add-Step $stub (Get-Read) (Get-Problem 503 'server.unavailable') $Stale (Get-Read @{} '"2"') (Get-Read)
        $calls = [System.Collections.ArrayList]::new()
        $null = Edit-FgV2Host -Id 1 -PreconditionRetries 1 -Change { [void]$calls.Add(1); @{ name = 'a' } }
        $calls.Count | Should -Be 2
    }

    It 'DT-4 after a lost answer, a 412 with the fields as sent is a success' {
        $sent = @{ macs = @('m'); building = 5; description = $null; name = 'a'; deployed = '2027-01-01T00:00:00Z' }
        Add-Step $stub (Get-Read) @{ Drop = $true } $Stale (Get-Read $sent '"2"')
        $calls = [System.Collections.ArrayList]::new()
        $result = Edit-FgV2Host -Id 1 -PreconditionRetries 3 -Change { [void]$calls.Add(1); $sent }
        $result.ETag | Should -Be '"2"'
        $calls.Count | Should -Be 1
    }

    It 'DT-4 after a lost answer, a field that reads back otherwise raises the 412: <Name>' -ForEach @(
        @{ Name = 'another text'; Sent = @{ name = 'a' }; Read = @{ name = 'A' } }
        @{ Name = 'missing'; Sent = @{ description = $null }; Read = @{} }
        @{ Name = 'true and 1'; Sent = @{ useAd = $true }; Read = @{ useAd = 1 } }
        @{ Name = '1 and "1"'; Sent = @{ imageId = 1 }; Read = @{ imageId = '1' } }
        @{ Name = 'a longer list'; Sent = @{ snapinIds = , 1 }; Read = @{ snapinIds = 1, 2 } }
        @{ Name = 'another order'; Sent = @{ snapinIds = 1, 2 }; Read = @{ snapinIds = 2, 1 } }
    ) {
        $change = $Sent
        Add-Step $stub (Get-Read) @{ Drop = $true } $Stale (Get-Read $Read)
        $failure = (Get-Raised { Edit-FgV2Host -Id 1 -PreconditionRetries 3 -Change { $change } }).Exception
        $failure | Should -BeOfType ([FogPreconditionFailedError])
        $failure.Message | Should -Match 'may have been saved'
        $failure.Status | Should -Be 412
        $failure.Code | Should -Be 'request.precondition_failed'
    }

    It 'DT-4 values are compared as JSON' {
        & $Module {
            Compare-FgJson 1 1.0 | Should -BeTrue
            Compare-FgJson ([pscustomobject]@{ a = 1; b = 2 }) ([pscustomobject]@{ b = 2; a = 1 }) | Should -BeTrue
            Compare-FgJson ([pscustomobject]@{ a = 1 }) ([pscustomobject]@{ a = 1; b = 2 }) | Should -BeFalse
            Compare-FgJson ([pscustomobject]@{ a = 1; b = 2 }) ([pscustomobject]@{ a = 1; c = 2 }) | Should -BeFalse
            Compare-FgJson $null $false | Should -BeFalse
            Compare-FgJson '' $null | Should -BeFalse
            Compare-FgJson 'e' "e$([char]0x200b)" | Should -BeFalse
        }
    }

    It 'DT-4 a masked field cannot be confirmed: no read' {
        Add-Step $stub (Get-Read) @{ Drop = $true } $Stale
        $failure = (Get-Raised { Edit-FgV2Host -Id 1 -Change { @{ adPass = 'x' } } }).Exception
        $failure.Message | Should -Match 'may have been saved'
        # The read, the lost PATCH and the PATCH that got the 412.
        $stub.Requests.Count | Should -Be 3
    }

    It 'DT-4 a failed read after a lost answer raises the 412' {
        Add-Step $stub (Get-Read) @{ Drop = $true } $Stale (Get-Problem 404 'host.not_found')
        (Get-Raised { Edit-FgV2Host -Id 1 -Change { @{ name = 'a' } } }).Exception.Status | Should -Be 412
    }

    It 'DT-4 an error of -Change goes on as it is' {
        Add-Step $stub (Get-Read)
        $record = Get-Raised { Edit-FgV2Host -Id 1 -Change { throw [System.IO.IOException]::new('mine') } }
        $record.Exception | Should -BeOfType ([System.IO.IOException])
        $record.Exception.Message | Should -Be 'mine'
    }

    It 'DT-5 a parameter for each writable field, and none for a read-only one' {
        foreach ($name in 'New-FgV2Host', 'Set-FgV2Host', 'Update-FgV2Host') {
            $known = (Get-Command $name).Parameters.Keys
            $known | Should -Contain 'Name'
            $known | Should -Contain 'AdPass'
            $known | Should -Not -Contain 'CreatedTime'
        }
        $mandatory = (Get-Command Update-FgV2Host).Parameters.Values | Where-Object { $_.Attributes.Mandatory -eq $true }
        $mandatory.Name | Should -Be 'Id'
    }

    It 'DT-5 only the given fields are sent, under their names, and $null is null' {
        Add-Step $stub @{ Status = 204 }
        $null = Update-FgV2Host -Id 1 -Description $null -ImageId 5 -UseAd $true -Macs (, '00:11:22:33:44:55') -Name ''
        $stub.Requests[0].Text | ConvertFrom-Json | Select-Object -ExpandProperty imageId | Should -Be 5
        $stub.Requests[0].Text | Should -Match '"description":null'
        $stub.Requests[0].Text | Should -MatchExactly '"useAd":true'
        $stub.Requests[0].Text | Should -Match '"macs":\["00:11:22:33:44:55"\]'
        $stub.Requests[0].Text | Should -Match '"name":""'
        $stub.Requests[0].Text | Should -Not -Match 'productKey'
    }

    It 'DT-5 text that looks like a number stays the text that was typed' {
        Add-Step $stub @{ Status = 204 } @{ Status = 204 }
        $null = Update-FgV2Host -Id 1 -Name 00123 -ImageId 5
        $stub.Requests[0].Text | Should -BeExactly '{"name":"00123","imageId":5}'
        $null = Update-FgV2Host -Id 1 -ImageId '7'
        $stub.Requests[1].Text | Should -BeExactly '{"imageId":7}'
    }

    It 'DT-5 a field takes a SecureString' {
        Add-Step $stub @{ Status = 204 }
        $null = Update-FgV2Host -Id 1 -AdPass (ConvertTo-Secret 'pw"1')
        $stub.Requests[0].Text | Should -BeExactly '{"adPass":"pw\"1"}'
    }

    It 'DT-5 a field that clashes with a common parameter has another name' {
        Add-Step $stub @{ Body = @{ id = 1 } }
        $null = Invoke-FgV2HostStartTask -Id 1 -TaskTypeId 1 -DebugField $true
        $stub.Requests[0].Text | Should -MatchExactly '"debug":true'
        Get-Call $stub | Should -Be 'POST /api/v2/hosts/1/tasks'
    }

    It 'DT-5 no parameter hides an automatic variable' {
        $fixed = @(Get-Variable -Scope Global | Where-Object { "$($_.Options)" -match 'ReadOnly|Constant' } | ForEach-Object Name) +
            'args', 'input', 'this', 'psitem', 'matches'
        foreach ($function in Get-Command -Module FogSdk.V2) {
            @($function.Parameters.Keys | Where-Object { $fixed -contains $_ }) | Should -BeNullOrEmpty -Because $function.Name
        }
    }

    It 'DT-6 an id that is no whole number in range raises: <_>' -ForEach @(0, -1, 9007199254740992, 1.0, '1', '1/../2', $true, $null) {
        $id = $_
        foreach ($call in { Get-FgV2Host -Id $id }, { Update-FgV2Host -Id $id -Name a }, { Remove-FgV2Host -Id $id -Confirm:$false },
            { Edit-FgV2Host -Id $id -Change { @{} } }, { Invoke-FgV2HostStartTask -Id $id -TaskTypeId 1 }, { Get-FgV2Resource /x $id }) {
            (Get-Raised $call).Exception.GetType().Name | Should -Be 'FogError'
        }
    }

    It 'DT-6 the largest id is allowed' {
        Add-Step $stub @{ Body = @{ id = 1 } }
        $null = Get-FgV2Host 9007199254740991
        Get-Call $stub | Should -Be 'GET /api/v2/hosts/9007199254740991'
    }

    It 'DT-7 the upload' {
        $file = "$TestDrive/a b.sh"
        [System.IO.File]::WriteAllText($file, 'echo a')
        Add-Step $stub @{ Body = @{ id = 1 } }
        $null = Invoke-FgV2StorageGroupUploadSnapinFiles -Id 1 -SnapinFilesList @(
            (Get-Item $file), @{ name = "q`"$([char]0xe9).bin"; data = [byte[]](0, 255, 13, 10) }, @{ name = 't'; data = 'text' },
            @{ name = 's'; data = [System.IO.MemoryStream]::new([byte[]](65, 66)) })
        $request = $stub.Requests[0]
        $request.Headers['Content-Type'] | Should -Match '^multipart/form-data; boundary=(\S+)$'
        $boundary = $request.Headers['Content-Type'] -replace '.*boundary='
        $text = [System.Text.Encoding]::GetEncoding(28591).GetString($request.Bytes)
        $name = [System.Text.Encoding]::GetEncoding(28591).GetString([System.Text.Encoding]::UTF8.GetBytes("q%22$([char]0xe9).bin"))
        $part = { param($File, $Data) "--$boundary`r`nContent-Disposition: form-data; name=`"snapinFiles[]`"; filename=`"$File`"`r`nContent-Type: application/octet-stream`r`n`r`n$Data`r`n" }
        $text | Should -BeExactly ((& $part 'a b.sh' 'echo a') + (& $part $name "$([char]0)$([char]255)`r`n") + (& $part 't' 'text') +
            (& $part 's' 'AB') + "--$boundary--`r`n")
    }

    It 'DT-7 a plain field is text, a number or a bool' {
        $upload = & $Module { ConvertTo-FgUpload ([ordered]@{ a = 'x'; b = 1.5; c = $true; d = 'y', 'z' }) }
        $text = [System.Text.Encoding]::UTF8.GetString($upload.Bytes)
        $pairs = [regex]::Matches($text, 'name="(\w)"\r\n\r\n(.*?)\r\n') | ForEach-Object { "$($_.Groups[1].Value)=$($_.Groups[2].Value)" }
        $pairs -join ',' | Should -Be 'a=x,b=1.5,c=true,d=y,d=z'
    }

    It 'DT-7 anything else raises and nothing is sent: <Name>' -ForEach @(
        @{ Name = 'null'; Value = $null }, @{ Name = 'bytes without a name'; Value = [byte[]](1, 2) }
        @{ Name = 'no data'; Value = @{ name = 'a' } }, @{ Name = 'no name'; Value = @{ data = 'a' } }
        @{ Name = 'an empty name'; Value = @{ name = ''; data = 'a' } }, @{ Name = 'a number as data'; Value = @{ name = 'a'; data = 5 } }
        @{ Name = 'a date'; Value = [datetime]'2027-01-01' }, @{ Name = 'a missing file'; Value = [System.IO.FileInfo]::new('/no/such') }
        @{ Name = 'an empty list'; Value = @() }
    ) {
        $bad = $Value
        (Get-Raised { Invoke-FgV2StorageGroupUploadSnapinFiles -Id 1 -SnapinFiles $bad }).Exception.GetType().Name | Should -Be 'FogError'
    }

    It 'an action with an optional body sends the fields that are given' {
        Add-Step $stub @{ Status = 204 } @{ Status = 204 }
        # The pinned document has no optional body yet, so the function is
        # made here, as the generator writes it.
        & $script:Module {
            function Invoke-Spin {
                [CmdletBinding()]
                param($Id, $Speed)
                Write-FgResource $PSCmdlet $PSBoundParameters 'POST' '/widgets/{id}/actions/spin' -Field 'speed'
            }
            Invoke-Spin -Id 5
            Invoke-Spin -Id 5 -Speed 3
        }
        $stub.Requests[0].Text | Should -BeExactly '{}'
        $stub.Requests[1].Text | Should -BeExactly '{"speed":3}'
    }

    It 'a function that changes something asks first' {
        New-FgV2Host -Name a -WhatIf | Should -BeNullOrEmpty
        Update-FgV2Host -Id 1 -Name a -WhatIf | Should -BeNullOrEmpty
        Remove-FgV2Host -Id 1 -WhatIf | Should -BeNullOrEmpty
        Edit-FgV2Host -Id 1 -Change { throw 'called' } -WhatIf | Should -BeNullOrEmpty
        Invoke-FgV2Request DELETE /hosts/1 -WhatIf | Should -BeNullOrEmpty
        Invoke-FgV2HostStartTask -Id 1 -TaskTypeId 1 -WhatIf | Should -BeNullOrEmpty
    }
}
