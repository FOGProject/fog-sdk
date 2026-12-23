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
        $read | Remove-FgV2Host -Confirm:$false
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
            try { $null = $shell.Invoke() } catch { $said = "$_" }
            $said += $shell.Streams.Error -join "`n"
        } finally { $shell.Dispose() }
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
