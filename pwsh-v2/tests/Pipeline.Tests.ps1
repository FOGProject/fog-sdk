# MIT License
# Copyright (c) 2026 FOG Project
#
# Objects from the pipeline: which id is used, and which object is refused.

BeforeAll { . $PSScriptRoot/Common.ps1 }

Describe 'the pipeline' {
    BeforeEach { Start-Case }
    AfterEach { Stop-Case }

    BeforeAll {
        function Get-One {
            param([int] $Id, [string] $ETag)
            $step = @{ Status = 200; Body = @{ id = $Id; name = "n$Id" }; Headers = @{} }
            if ($ETag) { $step.Headers.ETag = $ETag }
            $step
        }
        $script:Done = @{ Status = 204 }
    }

    It 'the objects of a list, of every page, are deleted one by one' {
        Add-Step $stub (Get-Page @(@{ id = 3 }, @{ id = 4 }) 'c1') $Done $Done (Get-Page @(, @{ id = 5 })) $Done
        Get-FgV2Host | Remove-FgV2Host -Confirm:$false | Should -BeNullOrEmpty
        (Get-Call $stub) -join ',' | Should -Match ('^GET /api/v2/hosts,DELETE /api/v2/hosts/3,DELETE /api/v2/hosts/4,' +
            'GET /api/v2/hosts\?cursor=c1,DELETE /api/v2/hosts/5$')
        foreach ($request in $stub.Requests) { $request.Headers['If-Match'] | Should -BeNullOrEmpty }
    }

    It 'the objects of a page of -ByPage bind too' {
        Add-Step $stub (Get-Page @(, @{ id = 3 })) $Done
        (Get-FgV2Host -ByPage).Data | Remove-FgV2Host -Confirm:$false
        (Get-Call $stub)[1] | Should -Be 'DELETE /api/v2/hosts/3'
    }

    It 'one object binds its id and its ETag to <Name>' -ForEach @(
        @{ Name = 'Remove'; Verb = 'DELETE'; Run = { process { $_ | Remove-FgV2Host -Confirm:$false } } }
        @{ Name = 'Update'; Verb = 'PATCH'; Run = { process { $_ | Update-FgV2Host -Description x } } }
        @{ Name = 'Set'; Verb = 'PUT'; Run = { process { $_ | Set-FgV2ImageType -Name x -Type y } }; Kind = 'ImageType' }
    ) {
        $get = if ($Kind) { "Get-FgV2$Kind" } else { 'Get-FgV2Host' }
        Add-Step $stub (Get-One 7 '"v1"') (Get-One 7 '"v2"')
        & $get -Id 7 | & $Run
        $stub.Requests[1].Method | Should -Be $Verb
        $stub.Requests[1].Target | Should -Match '/7$'
        $stub.Requests[1].Headers['If-Match'] | Should -Be '"v1"'
    }

    It 'the ETag of one object is not used for the next, and an answer with none guards nothing' {
        Add-Step $stub (Get-One 1 '"a"') (Get-One 2) (Get-One 3 '"c"') $Done $Done $Done
        $all = 1, 2, 3 | ForEach-Object { Get-FgV2Host -Id $_ }
        $all | Remove-FgV2Host -Confirm:$false
        $sent = foreach ($request in $stub.Requests) { if ($request.Method -eq 'DELETE') { "$($request.Headers['If-Match'])" } }
        $sent -join ',' | Should -Be '"a",,"c"'
    }

    It 'DT-2 a get and the pipe use the header when the etag of the body is no tag: <Etag>' -ForEach @(
        @{ Etag = $null }, @{ Etag = '' }, @{ Etag = 5 }
    ) {
        Add-Step $stub @{ Body = @{ id = 1; etag = $Etag }; Headers = @{ ETag = 'W/"1-gzip"' } } $Done
        $read = Get-FgV2Host -Id 1
        $read.ETag | Should -BeExactly 'W/"1-gzip"'
        $read | Update-FgV2Host -Description x
        $stub.Requests[1].Headers['If-Match'] | Should -BeExactly 'W/"1-gzip"'
    }

    It 'DT-2 a get and the pipe use the etag of the body before the header' {
        Add-Step $stub @{ Body = @{ id = 1; etag = '"1"' }; Headers = @{ ETag = 'W/"1-gzip"' } } $Done
        $read = Get-FgV2Host -Id 1
        $read.ETag | Should -BeExactly '"1"'
        $read | Update-FgV2Host -Description x
        $stub.Requests[1].Headers['If-Match'] | Should -BeExactly '"1"'
    }

    It 'an object of a list that has its own etag gives it' {
        Add-Step $stub (Get-Page @(@{ id = 1; etag = '"a"' }, @{ id = 2; etag = '"b"' })) $Done $Done
        Get-FgV2Host | Remove-FgV2Host -Confirm:$false
        $stub.Requests[1].Headers['If-Match'], $stub.Requests[2].Headers['If-Match'] -join ',' | Should -Be '"a","b"'
    }

    It 'the ETag of one object is not used for an object of a list, which has no property ETag' {
        Add-Step $stub (Get-Page @(@{ id = 1 }, @{ id = 2 })) (Get-One 7 '"e7"') (Get-One 9 '"e9"') $Done $Done $Done $Done
        $rows = @(Get-FgV2Host)
        $rows[0].PSObject.Properties['ETag'] | Should -BeNullOrEmpty
        $seven = Get-FgV2Host -Id 7
        $nine = Get-FgV2Host -Id 9
        $seven, $rows[0], $nine, $rows[1] | Remove-FgV2Host -Confirm:$false
        $sent = foreach ($request in $stub.Requests) {
            if ($request.Method -eq 'DELETE') { "$($request.Target -replace '.*/')=$($request.Headers['If-Match'])" }
        }
        $sent -join ',' | Should -Be '7="e7",1=,9="e9",2='
    }

    It 'an -IfMatch that was given wins over the ETag, and $null raises' {
        Add-Step $stub (Get-One 1 '"a"') $Done (Get-One 1)
        Get-FgV2Host -Id 1 | Remove-FgV2Host -IfMatch '"mine"' -Confirm:$false
        $stub.Requests[1].Headers['If-Match'] | Should -Be '"mine"'
        $one = Get-FgV2Host -Id 1
        (Get-Raised { $one | Remove-FgV2Host -IfMatch $null -Confirm:$false }).Exception.GetType().Name | Should -Be 'FogError'
        $stub.Requests.Count | Should -Be 3
    }

    It 'Get and Edit take objects, and Edit sends the ETag that it read' {
        Add-Step $stub (Get-Page @(@{ id = 3 }, @{ id = 4 })) (Get-One 3) (Get-One 4) (Get-One 3 '"new"') (Get-One 3 '"newer"')
        $read = @(Get-FgV2Host | Get-FgV2Host)
        $read.id -join ',' | Should -Be '3,4'
        ($read[0] | Edit-FgV2Host -Change { @{ description = 'x' } }).ETag | Should -Be '"newer"'
        $stub.Requests[4].Headers['If-Match'] | Should -Be '"new"'
    }

    It 'nothing in the pipeline calls nothing, and is not a list' {
        @() | Get-FgV2Host | Should -BeNullOrEmpty
        @() | Remove-FgV2Host -Confirm:$false | Should -BeNullOrEmpty
        $stub.Requests.Count | Should -Be 0
    }

    It 'an object of another kind is refused before anything is sent: <Name>' -ForEach @(
        @{ Name = 'Remove'; Run = { $args[0] | Remove-FgV2Image -Confirm:$false } }
        @{ Name = 'Remove with -Id'; Run = { $args[0] | Remove-FgV2Image -Id 9 -Confirm:$false } }
        @{ Name = 'Remove -WhatIf'; Run = { $args[0] | Remove-FgV2Image -WhatIf } }
        @{ Name = 'Update'; Run = { $args[0] | Update-FgV2Image -Name x } }
        @{ Name = 'Edit'; Run = { $args[0] | Edit-FgV2Image -Change { throw 'called' } } }
        @{ Name = 'Get'; Run = { $args[0] | Get-FgV2Image } }
        @{ Name = 'an action'; Run = { $args[0] | Invoke-FgV2ImageVerify } }
        @{ Name = 'a path'; Run = { $args[0] | Remove-FgV2Resource /images -Confirm:$false } }
        @{ Name = 'a path of a plugin'; Run = { $args[0] | Remove-FgV2Resource /ext/widgets -Confirm:$false } }
    ) {
        Add-Step $stub (Get-One 5 '"a"')
        $one = Get-FgV2Host -Id 5
        $record = Get-Raised { & $Run $one }
        $record.Exception.GetType().Name | Should -Be 'FogError'
        $record.Exception.Message | Should -Match 'did not come from this module as a'
        $stub.Requests.Count | Should -Be 1
    }

    It 'an object with no kind is refused: <Name>' -ForEach @(
        @{ Name = 'an object of the user'; Make = { [pscustomobject]@{ id = 5 } } }
        @{ Name = 'a row of a CSV'; Make = { 'id', '5' | ConvertFrom-Csv } }
        @{ Name = 'a cut down object'; Make = { $args[0] | Select-Object id } }
    ) {
        Add-Step $stub (Get-One 5)
        $made = & $Make (Get-FgV2Image -Id 5)
        (Get-Raised { $made | Remove-FgV2Host -Confirm:$false }).Exception.GetType().Name | Should -Be 'FogError'
        $stub.Requests.Count | Should -Be 1
    }

    It 'an object that went through a file keeps its kind' {
        Add-Step $stub (Get-One 5 '"a"') $Done
        Get-FgV2Host -Id 5 | Export-Clixml "$TestDrive/host.xml"
        $read = Import-Clixml "$TestDrive/host.xml"
        (Get-Raised { $read | Remove-FgV2Image -Confirm:$false }).Exception.GetType().Name | Should -Be 'FogError'
        $read | Remove-FgV2Host -Confirm:$false -Connection $fog
        (Get-Call $stub)[1] | Should -Be 'DELETE /api/v2/hosts/5'
    }

    It 'the object that an action answers has its kind, and it is not the one of the path' {
        Add-Step $stub (Get-One 2) (Get-One 8) (Get-One 8)
        $delivery = Get-FgV2Webhook -Id 2 | Invoke-FgV2WebhookTest
        (Get-Raised { $delivery | Remove-FgV2Webhook -Confirm:$false }).Exception.GetType().Name | Should -Be 'FogError'
        $null = $delivery | Invoke-FgV2WebhookDeliveryRedeliver
        $stub.Requests[2].Target | Should -Match '/webhook-deliveries/8/actions/redeliver$'
    }

    It 'the functions for any path pipe among themselves and with the ones of a resource' {
        Add-Step $stub (Get-Page @(, @{ id = 3 })) (Get-One 3) (Get-One 3) (Get-One 3) $Done (Get-Page @(, @{ id = 6 })) $Done
        $widget = Get-FgV2Resource /ext/widgets
        $null = $widget | Get-FgV2Resource /ext/widgets
        $null = $widget | Set-FgV2Resource /ext/widgets -Body @{ a = 1 }
        $null = $widget | Update-FgV2Resource /ext/widgets -Body @{ a = 1 }
        $widget | Remove-FgV2Resource /ext/widgets -Confirm:$false
        Get-FgV2Resource /hosts | Remove-FgV2Host -Confirm:$false
        (Get-Call $stub) -join ',' | Should -Be ('GET /api/v2/ext/widgets,GET /api/v2/ext/widgets/3,PUT /api/v2/ext/widgets/3,' +
            'PATCH /api/v2/ext/widgets/3,DELETE /api/v2/ext/widgets/3,GET /api/v2/hosts,DELETE /api/v2/hosts/6')
    }

    It 'each object gets its own idempotency key' {
        Add-Step $stub (Get-Page @(@{ id = 3 }, @{ id = 4 })) (Get-One 1) (Get-One 1)
        $null = Get-FgV2Host | Invoke-FgV2HostStartTask -TaskTypeId 1
        $keys = $stub.Requests[1].Headers['Idempotency-Key'], $stub.Requests[2].Headers['Idempotency-Key']
        $keys | Should -Not -Contain $null
        $keys[0] | Should -Not -Be $keys[1]
    }

    It 'a key that was given is used for one object, and the second raises: <Name>' -ForEach @(
        @{ Name = '-IdempotencyKey'; Option = @{ IdempotencyKey = 'k1' } }
        @{ Name = '-Header'; Option = @{ Header = @{ 'idempotency-key' = 'k1' } } }
    ) {
        Add-Step $stub (Get-Page @(@{ id = 3 }, @{ id = 4 })) (Get-One 1)
        $hosts = @(Get-FgV2Host)
        $record = Get-Raised { $hosts | Invoke-FgV2HostStartTask -TaskTypeId 1 @Option }
        $record.Exception.Message | Should -Match 'for one request'
        $stub.Requests.Count | Should -Be 2
        $stub.Requests[1].Headers['Idempotency-Key'] | Should -Be 'k1'
    }

    It '-WhatIf names each object and sends nothing' {
        Add-Step $stub (Get-Page @(@{ id = 3 }, @{ id = 4 }))
        $file = "$TestDrive/whatif.txt"
        $hosts = @(Get-FgV2Host)
        $null = Start-Transcript $file
        try { $hosts | Remove-FgV2Host -WhatIf } finally { $null = Stop-Transcript }
        $said = [System.IO.File]::ReadAllText($file)
        $said | Should -Match '/hosts/3'
        $said | Should -Match '/hosts/4'
        $stub.Requests.Count | Should -Be 1
    }

    It 'Remove asks before it sends' {
        Add-Step $stub (Get-Page @(@{ id = 3 }, @{ id = 4 }))
        $hosts = @(Get-FgV2Host)
        # A runspace with no user interface cannot ask, so the first question is an error.
        $shell = [powershell]::Create()
        $said = ''
        try {
            [void]$shell.AddScript('param($Path, $Hosts, $Fog) Import-Module $Path; $Hosts | Remove-FgV2Host -Connection $Fog')
            [void]$shell.AddArgument($ModulePath).AddArgument($hosts).AddArgument($fog)
            try { $null = Receive-Shell $shell } catch { $said = "$_" }
            $said += $shell.Streams.Error -join "`n"
        } finally {
            Stop-Shell $shell
            $shell.Dispose()
        }
        $said | Should -Match '/hosts/3'
        $stub.Requests.Count | Should -Be 1
    }

    It 'an error of a call ends the pipeline: the objects after it are not sent' {
        Add-Step $stub (Get-Page @(@{ id = 3 }, @{ id = 4 }, @{ id = 5 })) $Done (Get-Problem 403 'auth.forbidden')
        $hosts = @(Get-FgV2Host)
        (Get-Raised { $hosts | Remove-FgV2Host -Confirm:$false }).Exception | Should -BeOfType ([FogApiError])
        $stub.Requests.Count | Should -Be 3
    }

    It 'an object with no id is a non-terminating error, and the next one is done' {
        Add-Step $stub (Get-Page @(@{ name = 'a' }, @{ id = 4 })) $Done
        $hosts = @(Get-FgV2Host)
        $Error.Clear()
        $hosts | Remove-FgV2Host -Confirm:$false -ErrorAction SilentlyContinue
        # PowerShell does not put this error in -ErrorVariable.
        @($Error | ForEach-Object { $_.FullyQualifiedErrorId }) -join ',' | Should -Be 'InputObjectNotBound,Remove-FgV2Host'
        (Get-Call $stub)[1] | Should -Be 'DELETE /api/v2/hosts/4'
    }

    It 'an object with no id ends nothing with the preference of a new session, and <Name> stops' -ForEach @(
        @{ Name = 'a caller with Stop'; Stop = '$ErrorActionPreference = "Stop"'; Option = '' }
        @{ Name = '-ErrorAction Stop'; Stop = ''; Option = '-ErrorAction Stop' }
    ) {
        Add-Step $stub (Get-Page @(@{ id = 3 }, @{ name = 'a' }, @{ id = 4 })) $Done $Done $Done
        $rows = @(Get-FgV2Host)
        # A runspace of its own: Pester sets the preference to Stop.
        $run = {
            param([string] $Before, [string] $More)
            $shell = [powershell]::Create()
            try {
                [void]$shell.AddScript("param(`$Path, `$Rows)
                    Import-Module `$Path
                    function Invoke-Caller { $Before; `$Rows | Remove-FgV2Host -Confirm:`$false $More; 'after' }
                    try { Invoke-Caller } catch { 'caught' }")
                [void]$shell.AddArgument($ModulePath).AddArgument($rows)
                (Receive-Shell $shell) -join ','
                foreach ($one in $shell.Streams.Error) { $one.FullyQualifiedErrorId }
            } finally {
                Stop-Shell $shell
                $shell.Dispose()
            }
        }
        (& $run '' '') -join ';' | Should -Be 'after;InputObjectNotBound,Remove-FgV2Host'
        ((Get-Call $stub)[1..2]) -join ',' | Should -Be 'DELETE /api/v2/hosts/3,DELETE /api/v2/hosts/4'
        @(& $run $Stop $Option)[0] | Should -Be 'caught'
        $stub.Requests.Count | Should -Be 4
    }

    It 'Test-FgV2KnownEvent takes events' {
        $events = [pscustomobject]@{ type = 'host.created' }, [pscustomobject]@{ type = 'new.event' }, @{ type = 'host.deleted' }
        ($events | Test-FgV2KnownEvent) -join ',' | Should -Be 'True,False,True'
    }

    It 'every function with -Id takes it from the pipeline, and -IfMatch the ETag' {
        $count = 0
        foreach ($function in Get-Command -Module FogSdk.V2) {
            foreach ($name in 'Id', 'IfMatch') {
                if ($function.Name -eq 'Invoke-FgV2Request' -or -not $function.Parameters.ContainsKey($name)) { continue }
                $count += 1
                $own = $function.Parameters[$name]
                @($own.ParameterSets.Values | Where-Object { $_.ValueFromPipelineByPropertyName }).Count |
                    Should -Be $own.ParameterSets.Count -Because "$function $name"
                if ($name -eq 'IfMatch') { $own.Aliases | Should -Contain 'ETag' }
            }
        }
        $count | Should -BeGreaterThan 400
    }
}

Describe 'the preferences of the caller' {
    BeforeEach {
        Start-Case
        Add-Step $stub (Get-Page @(@{ id = 3 }, @{ id = 4 }))
        $script:Rows = @(Get-FgV2Host)
        # Runs a text as a script file in a session of its own, or in a function
        # there, and gives its errors.
        function Invoke-Caller {
            param([string] $Before, [string] $Call, [string] $Scope)
            $text = "param(`$Rows)`n$Before`n$Call"
            if ($Scope -eq 'function') { $text = "param(`$Rows)`nfunction Invoke-Own { $Before; $Call }`nInvoke-Own" }
            Set-Content "$TestDrive/caller.ps1" $text
            $shell = [powershell]::Create()
            try {
                [void]$shell.AddScript('param($Path, $File, $Rows, $Fog)
                    Import-Module $Path
                    $PSDefaultParameterValues["*-FgV2*:Connection"] = $Fog
                    & $File $Rows')
                [void]$shell.AddArgument($ModulePath).AddArgument("$TestDrive/caller.ps1").AddArgument($Rows).AddArgument($fog)
                try { $null = Receive-Shell $shell } catch { "$_" }
                foreach ($one in $shell.Streams.Error) { "$one" }
            } finally {
                Stop-Shell $shell
                $shell.Dispose()
            }
        }
    }
    AfterEach { Stop-Case }

    It '$WhatIfPreference of a <Scope> counts for <Name>, and -WhatIf:$false wins' -ForEach @(
        foreach ($scope in 'script', 'function') {
            foreach ($one in @(
                    @{ Name = 'a create'; Call = 'New-FgV2Host -Name x' }
                    @{ Name = 'a change'; Call = 'Update-FgV2Host -Id 1 -Name x' }
                    @{ Name = 'a replace'; Call = 'Set-FgV2Resource /ext/widgets 1 -Body @{ a = 1 }' }
                    @{ Name = 'an edit'; Call = 'Edit-FgV2Host -Id 1 -Change { @{} }' }
                    @{ Name = 'a delete'; Call = 'Remove-FgV2Host -Id 1 -Confirm:$false' }
                    @{ Name = 'an action'; Call = 'Invoke-FgV2HostStartTask -Id 1 -TaskTypeId 1' }
                    @{ Name = 'a request'; Call = 'Invoke-FgV2Request DELETE /hosts/1' }
                    @{ Name = 'a piped change'; Call = '$Rows | Update-FgV2Host -Name x'; Count = 2 }
                    @{ Name = 'a piped delete'; Call = '$Rows | Remove-FgV2Host -Confirm:$false'; Count = 2 }
                    @{ Name = 'a piped action'; Call = '$Rows | Invoke-FgV2HostStartTask -TaskTypeId 1'; Count = 2 }
                )) { @{ Scope = $scope; Count = 1 } + @{ Name = $one.Name; Call = $one.Call; Piped = [bool]$one['Count'] } }
        }
    ) {
        $number = if ($Piped) { 2 } else { $Count }
        for ($i = 0; $i -lt $number; $i += 1) { Add-Step $stub @{ Body = @{ id = 1 }; Headers = @{ ETag = '"1"' } } }
        Invoke-Caller '$WhatIfPreference = $true' $Call $Scope | Should -BeNullOrEmpty
        $stub.Requests.Count | Should -Be 1
        Invoke-Caller '$WhatIfPreference = $true' "$Call -WhatIf:`$false" $Scope | Should -BeNullOrEmpty
        $stub.Requests.Count | Should -Be (1 + $number)
    }

    It 'the -WhatIf of a function of the user counts' {
        Invoke-Caller 'function Invoke-Mine { [CmdletBinding(SupportsShouldProcess)] param() Remove-FgV2Host -Id 1 -Confirm:$false }' (
            'Invoke-Mine -WhatIf') script | Should -BeNullOrEmpty
        $stub.Requests.Count | Should -Be 1
    }

    It '$ConfirmPreference of a <_> counts, and -Confirm wins' -ForEach 'script', 'function' {
        $answer = @{ Body = @{ id = 1 } }
        Add-Step $stub $answer $answer
        # A session with no user interface cannot ask: the question is an error.
        Invoke-Caller '$ConfirmPreference = "Low"' 'New-FgV2Host -Name x' $_ | Should -Match '/hosts'
        $stub.Requests.Count | Should -Be 1
        Invoke-Caller '$ConfirmPreference = "Low"' 'New-FgV2Host -Name x -Confirm:$false' $_ | Should -BeNullOrEmpty
        $stub.Requests.Count | Should -Be 2
        Invoke-Caller '$ConfirmPreference = "None"' 'Remove-FgV2Host -Id 1' $_ | Should -BeNullOrEmpty
        $stub.Requests.Count | Should -Be 3
        Invoke-Caller '$ConfirmPreference = "None"' 'Remove-FgV2Host -Id 1 -Confirm' $_ | Should -Match '/hosts/1'
        $stub.Requests.Count | Should -Be 3
    }
}

Describe 'two servers' {
    BeforeEach {
        Start-Case
        # The last connection is to the other server.
        $script:Other = New-Stub
        $script:Last = Connect-FgV2Server $Other.Url -AllowHttp -Token (ConvertTo-Secret 'fog_other')
        Add-Step $stub (Get-Page @(@{ id = 41 }, @{ id = 42 }))
        $script:Rows = @(Get-FgV2Host -Connection $fog)
    }
    AfterEach {
        # Nothing ever goes to the server that the objects are not of.
        $sent = $Other.Requests.Count
        Remove-Stub $Other
        Disconnect-FgV2Server $Last -ErrorAction SilentlyContinue
        Stop-Case
        $sent | Should -Be 0
    }

    It 'a piped object goes to the server it came from: <Name>' -ForEach @(
        @{ Name = 'Remove'; Verb = 'DELETE'; Run = { $args[0] | Remove-FgV2Host -Confirm:$false } }
        @{ Name = 'Update'; Verb = 'PATCH'; Run = { $args[0] | Update-FgV2Host -Name x } }
        @{ Name = 'Get'; Verb = 'GET'; Run = { $args[0] | Get-FgV2Host } }
        @{ Name = 'an action'; Verb = 'POST'; Run = { $args[0] | Invoke-FgV2HostStartTask -TaskTypeId 1 } }
        @{ Name = 'a path'; Verb = 'DELETE'; Run = { $args[0] | Remove-FgV2Resource /hosts -Confirm:$false } }
    ) {
        $answer = @{ Body = @{ id = 41 } }
        Add-Step $stub $answer $answer
        $null = & $Run $Rows
        $stub.Requests.Count | Should -Be 3
        $stub.Requests[2].Method | Should -Be $Verb
        $stub.Requests[2].Headers['Authorization'] | Should -Be "Bearer $TokenText"
    }

    It 'the object of <Name> keeps its server' -ForEach @(
        @{ Name = 'a get'; Make = { Get-FgV2Host -Id 5 -Connection $fog } }
        @{ Name = 'a create'; Make = { New-FgV2Host -Name x -Connection $fog } }
        @{ Name = 'an edit'; Make = { Edit-FgV2Host -Id 5 -Change { @{ } } -Connection $fog } }
        @{ Name = 'a page'; Make = { (Get-FgV2Host -ByPage -Connection $fog).Data }; Page = $true }
    ) {
        $answer = if ($Page) { Get-Page @(, @{ id = 5 }) } else { @{ Body = @{ id = 5 }; Headers = @{ ETag = '"1"' } } }
        Add-Step $stub $answer @{ Status = 204 }
        & $Make | Remove-FgV2Host -Confirm:$false
        (Get-Call $stub)[2] | Should -Be 'DELETE /api/v2/hosts/5'
    }

    It 'objects of two servers in one pipeline go each to their own' {
        $third = New-Stub
        try {
            $own = Connect-FgV2Server $third.Url -AllowHttp -Token (ConvertTo-Secret 'fog_third')
            Add-Step $third @{ Body = @{ id = 7 } } @{ Status = 204 }
            Add-Step $stub @{ Status = 204 } @{ Status = 204 }
            $seven = Get-FgV2Host -Id 7 -Connection $own
            $Rows[0], $seven, $Rows[1] | Remove-FgV2Host -Confirm:$false
            (Get-Call $third)[1] | Should -Be 'DELETE /api/v2/hosts/7'
            (Get-Call $stub)[1..2] -join ',' | Should -Be 'DELETE /api/v2/hosts/41,DELETE /api/v2/hosts/42'
        } finally { Remove-Stub $third }
    }

    It '-Connection to another server is refused before anything is sent, with -WhatIf too' {
        foreach ($option in @{ Confirm = $false }, @{ WhatIf = $true }) {
            $record = Get-Raised { $Rows | Remove-FgV2Host -Connection $Last @option }
            $record.Exception.GetType().Name | Should -Be 'FogError'
            $record.Exception.Message | Should -Match 'and -Connection is to'
        }
        $stub.Requests.Count | Should -Be 1
    }

    It 'another sign-in to the same server can be given' {
        $again = Connect-Stub @{ Token = ConvertTo-Secret 'fog_again' }
        Add-Step $stub @{ Status = 204 } @{ Status = 204 }
        $Rows | Remove-FgV2Host -Connection $again -Confirm:$false
        $stub.Requests[2].Headers['Authorization'] | Should -Be 'Bearer fog_again'
    }

    It 'an object of <Name> needs -Connection, and only one to its server is taken' -ForEach @(
        @{ Name = 'Import-Clixml'; Lose = {
                $args[0] | Export-Clixml "$TestDrive/lost.xml"
                Import-Clixml "$TestDrive/lost.xml"
            } }
        @{ Name = 'a job'; Lose = {
                foreach ($one in $args[0]) {
                    $text = [System.Management.Automation.PSSerializer]::Serialize($one)
                    [System.Management.Automation.PSSerializer]::Deserialize($text)
                }
            } }
        @{ Name = 'a disconnected server'; Lose = {
                $args[0]
                Disconnect-FgV2Server $fog
            } }
    ) {
        $lost = @(& $Lose $Rows)
        $lost.Count | Should -Be 2
        $record = Get-Raised { $lost | Remove-FgV2Host -Confirm:$false }
        $record.Exception.GetType().Name | Should -Be 'FogError'
        $record.Exception.Message | Should -Match 'is gone'
        (Get-Raised { $lost | Remove-FgV2Host -Connection $Last -Confirm:$false }).Exception.Message |
            Should -Match 'and -Connection is to'
        $stub.Requests.Count | Should -Be 1
        $again = Connect-Stub
        Add-Step $stub @{ Status = 204 } @{ Status = 204 }
        $lost | Remove-FgV2Host -Connection $again -Confirm:$false
        $stub.Requests.Count | Should -Be 3
    }

    It 'the connection of an object shows nowhere' {
        $Rows[0].PSObject.Properties.Name -join ',' | Should -Be 'id'
        $Rows[0] | ConvertTo-Json -Compress | Should -Be '{"id":41}'
        $Rows | Export-Clixml "$TestDrive/shown.xml"
        $Rows | Export-Csv "$TestDrive/shown.csv"
        $shown = @(
            [System.IO.File]::ReadAllText("$TestDrive/shown.xml")
            [System.IO.File]::ReadAllText("$TestDrive/shown.csv")
            $Rows | Format-List * -Force | Out-String
            $Rows | Get-Member -Force | Out-String -Width 400
        ) -join "`n"
        $shown.Contains($TokenText) | Should -BeFalse
        $shown | Should -Not -Match 'Credential'
        $Rows | Format-Table | Out-String | Should -Not -Match ([regex]::Escape($stub.Url))
    }
}
