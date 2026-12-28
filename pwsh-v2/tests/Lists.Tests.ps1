# MIT License
# Copyright (c) 2026 FOG Project

BeforeAll { . $PSScriptRoot/Common.ps1 }

Describe 'lists' {
    BeforeEach { Start-Case }
    AfterEach { Stop-Case }

    It 'PG-1 it streams the items, and reads a page when it is needed' {
        Add-Step $stub (Get-Page @(@{ id = 1 }, @{ id = 2 }) 'c1') (Get-Page (, @{ id = 3 }))
        $asked = [System.Collections.ArrayList]::new()
        $ids = Get-FgV2Host | ForEach-Object { [void]$asked.Add($stub.Requests.Count); $_.id }
        $ids -join ',' | Should -Be '1,2,3'
        $asked -join ',' | Should -Be '1,1,2'
    }

    It 'PG-1 it stops when the pipeline stops' {
        Add-Step $stub (Get-Page @(@{ id = 1 }, @{ id = 2 }) 'c1')
        (Get-FgV2Host | Select-Object -First 2).Count | Should -Be 2
        $stub.Requests.Count | Should -Be 1
    }

    It 'PG-1 -First asks for no page after the last item that is needed' {
        Add-Step $stub (Get-Page @(@{ id = 1 }, @{ id = 2 }) 'c1') (Get-Page @(@{ id = 3 }, @{ id = 4 }) 'c2')
        @(Get-FgV2Host -First 3).id -join ',' | Should -Be '1,2,3'
        Get-FgV2Host -First 0 | Should -BeNullOrEmpty
        $stub.Requests.Count | Should -Be 2
        (Get-Raised { Get-FgV2Host -First -1 }).Exception.GetType().Name | Should -Be 'FogError'
    }

    It 'PG-1 an error of a later command goes on as it is' {
        Add-Step $stub (Get-Page (, @{ id = 1 }))
        $record = Get-Raised { Get-FgV2Host | ForEach-Object { throw [System.IO.IOException]::new('mine') } }
        $record.Exception | Should -BeOfType ([System.IO.IOException])
    }

    It 'PG-2 it follows nextCursor until it is null, past a short and an empty page' {
        Add-Step $stub (Get-Page (, @{ id = 1 }) 'a b&c') (Get-Page @() 'c2') (Get-Page (, @{ id = 2 }))
        @(Get-FgV2Host).id -join ',' | Should -Be '1,2'
        (Get-Call $stub) -join ' ' | Should -Be 'GET /api/v2/hosts GET /api/v2/hosts?cursor=a+b%26c GET /api/v2/hosts?cursor=c2'
    }

    It 'PG-2 a cursor that comes back gives that page, then raises' {
        Add-Step $stub (Get-Page (, @{ id = 1 }) 'c1') (Get-Page (, @{ id = 2 }) 'c1')
        $seen = [System.Collections.ArrayList]::new()
        $record = Get-Raised { Get-FgV2Host | ForEach-Object { [void]$seen.Add($_.id) } }
        $seen -join ',' | Should -Be '1,2'
        $record.Exception.GetType().Name | Should -Be 'FogError'
        # The cursor of the caller counts, and the case of a letter does too.
        Add-Step $stub (Get-Page (, @{ id = 1 }) 'MINE') (Get-Page (, @{ id = 1 }) 'mine')
        (Get-Raised { Get-FgV2Host -Cursor mine }).Exception.Message | Should -Match 'cursor'
        $stub.Requests.Count | Should -Be 4
    }

    It 'PG-3 -ByPage gives the pages' {
        $first = Get-Page (, @{ id = 1 }) 'c1'
        $first.Headers = @{ 'FOG-Request-Id' = 'r1' }
        Add-Step $stub $first (Get-Page @())
        $pages = @(Get-FgV2Host -ByPage)
        $pages.Count | Should -Be 2
        $pages[0].Data.Count | Should -Be 1
        $pages[0].Data[0].id | Should -Be 1
        $pages[0].Total | Should -Be 9
        $pages[0].NextCursor | Should -Be 'c1'
        $pages[0].PrevCursor | Should -BeNullOrEmpty
        $pages[0].RequestId | Should -Be 'r1'
        $pages[0].Status | Should -Be 200
        $pages[0].Headers['fog-request-id'] | Should -Be 'r1'
        $pages[1].Data.Count | Should -Be 0
    }

    It 'PG-3 a page gives the other fields of its answer' {
        $answer = Get-Page @()
        $answer.Body.serverId = 'aa'
        Add-Step $stub $answer
        $only = Get-FgV2Resource /remote-export/hosts -ByPage
        $only.Extra.serverId | Should -Be 'aa'
        $only.Extra.Keys | Should -Not -Contain 'data'
    }

    It 'PG-3 -First with -ByPage counts pages' {
        Add-Step $stub (Get-Page (, @{ id = 1 }) 'c1')
        @(Get-FgV2Host -ByPage -First 1).Count | Should -Be 1
    }

    It 'PG-4 every page sends the same query' {
        Add-Step $stub (Get-Page (, @{ id = 1 }) 'c1') (Get-Page (, @{ id = 2 }))
        $filter = @{ name = 'x' }
        $null = Get-FgV2Host -Filter $filter -Fields id, name -Sort '-id' -Limit 1 | ForEach-Object { $filter.name = 'changed' }
        $query = '?filter%5Bname%5D=x&fields=id%2Cname&sort=-id&limit=1'
        (Get-Call $stub) -join ' ' | Should -Be "GET /api/v2/hosts$query GET /api/v2/hosts$query&cursor=c1"
    }

    It 'PG-5 the filter <Name>' -ForEach @(
        @{ Name = 'equal'; Filter = @{ name = 'a&b c' }; Sent = 'filter[name]=a&b c' }
        @{ Name = 'operator'; Filter = @{ id = @{ gt = 5 } }; Sent = 'filter[id][gt]=5' }
        @{ Name = 'two operators'; Filter = @{ id = [ordered]@{ gt = 5; lt = 9 } }; Sent = 'filter[id][gt]=5|filter[id][lt]=9' }
        @{ Name = 'bool'; Filter = @{ pending = $true }; Sent = 'filter[pending]=true' }
        @{ Name = 'false'; Filter = @{ pending = $false }; Sent = 'filter[pending]=false' }
        @{ Name = 'empty text'; Filter = @{ name = '' }; Sent = 'filter[name]=' }
        @{ Name = 'a real number'; Filter = @{ x = 1.5 }; Sent = 'filter[x]=1.5' }
        @{ Name = 'the case of a name'; Filter = @{ createdAt = 'x' }; Sent = 'filter[createdAt]=x' }
        @{ Name = 'none'; Filter = @{}; Sent = '' }
    ) {
        Add-Step $stub (Get-Page @()) (Get-Page @()) (Get-Page @())
        $null = Get-FgV2Host -Filter $Filter
        $null = Get-FgV2Resource /hosts -Filter $Filter
        $null = Invoke-FgV2Request GET /hosts -Query @{ filter = $Filter }
        foreach ($request in $stub.Requests) {
            $query = $request.Target -replace '^[^?]*\??'
            @($query -split '&' | ForEach-Object { [System.Net.WebUtility]::UrlDecode($_) }) -join '|' | Should -BeExactly $Sent
        }
    }

    It 'PG-5 the query key can be written out' {
        Add-Step $stub (Get-Page @())
        $null = Invoke-FgV2Request GET /hosts -Query @{ 'filter[id][gt]' = 5 }
        [System.Net.WebUtility]::UrlDecode($stub.Requests[0].Target) | Should -Match '\?filter\[id\]\[gt\]=5$'
    }

    It 'PG-5 a filter that cannot be sent raises: <Name>' -ForEach @(
        @{ Name = 'null'; Filter = @{ name = $null } }
        @{ Name = 'a list'; Filter = @{ name = 'a', 'b' } }
        @{ Name = 'a date'; Filter = @{ name = [datetime]'2027-01-01' } }
        @{ Name = 'NaN'; Filter = @{ id = [double]::NaN } }
        @{ Name = 'no operator'; Filter = @{ id = @{} } }
        @{ Name = 'a null operand'; Filter = @{ id = @{ gt = $null } } }
        @{ Name = 'a list operand'; Filter = @{ id = @{ in = 1, 2 } } }
        @{ Name = 'brackets in a field'; Filter = @{ 'a[b' = 1 } }
        @{ Name = 'brackets in an operator'; Filter = @{ id = @{ 'gt]' = 1 } } }
        @{ Name = 'no name'; Filter = @{ '' = 1 } }
        @{ Name = 'half a character'; Filter = @{ name = "$([char]0xd800)" } }
    ) {
        foreach ($call in { Get-FgV2Host -Filter $Filter }, { Get-FgV2Resource /hosts -Filter $Filter },
            { Invoke-FgV2Request GET /hosts -Query @{ filter = $Filter } }) {
            (Get-Raised $call).Exception.GetType().Name | Should -Be 'FogError'
        }
    }

    It 'PG-5 the written-out key follows the same rules' {
        foreach ($query in @{ 'filter[id]' = $null }, @{ 'filter[id]' = 1, 2 }, @{ 'filter[]' = 1 }, @{ 'filter[a][b][c]' = 1 },
            @{ 'filter[a' = 1 }, @{ filter = 'name' }) {
            (Get-Raised { Invoke-FgV2Request GET /hosts -Query $query }).Exception.GetType().Name | Should -Be 'FogError'
        }
    }

    It 'PG-6 fields and sort are one comma list, and an empty list is not sent' {
        Add-Step $stub (Get-Page @()) (Get-Page @()) @{ Body = @{ id = 1 } }
        $null = Get-FgV2Host -Fields id, name -Sort name, '-id'
        $null = Get-FgV2Host -Fields @() -Sort @()
        $null = Get-FgV2Host -Id 1 -Fields id, name
        (Get-Call $stub) -join ' ' | Should -Be ('GET /api/v2/hosts?fields=id%2Cname&sort=name%2C-id GET /api/v2/hosts ' +
            'GET /api/v2/hosts/1?fields=id%2Cname')
    }

    It 'a list of one object keeps its id on every page, and takes a piped parent only' {
        # The pinned document has no such list yet, so the function is made here, as the generator writes it.
        & $Module {
            function script:Get-FgV2Probe {
                [CmdletBinding(PositionalBinding = $false, DefaultParameterSetName = 'List')]
                param(
                    [Parameter(Mandatory, Position = 0, ValueFromPipelineByPropertyName)] [AllowNull()] $Id,
                    [System.Collections.IDictionary] $Filter,
                    [object[]] $Sort,
                    [object[]] $Fields,
                    $First,
                    $Connection
                )
                begin { $pipe = New-FgPipe $PSCmdlet $PSBoundParameters }
                process {
                    Assert-FgPiped $PSCmdlet $PSBoundParameters $pipe @{ Object = $_ } '/storage-nodes'
                    Read-FgResource $PSCmdlet $PSBoundParameters '/storage-nodes/{id}/log-files'
                }
            }
        }
        $call = { param($Splat) & $Module { param($With) Get-FgV2Probe @With } $Splat }
        Add-Step $stub (Get-Page (, @{ path = '/a' }) 'c2') (Get-Page (, @{ path = '/b' }))
        $rows = & $call @{ Id = 12; Filter = @{ name = 'x' }; Sort = 'name'; Fields = 'name' }
        $rows.path -join ',' | Should -Be '/a,/b'
        $query = '?filter%5Bname%5D=x&fields=name&sort=name'
        $path = 'GET /api/v2/storage-nodes/12/log-files'
        (Get-Call $stub) -join ' ' | Should -Be "$path$query $path$query&cursor=c2"

        Add-Step $stub @{ Body = @{ data = @(@{ id = 7 }); page = @{ total = 1; nextCursor = $null; prevCursor = $null } } } (
            Get-Page (, @{ path = '/c' }))
        (Get-FgV2StorageNode | & { process { $_ | & $Module { process { $_ | Get-FgV2Probe } } } }).path | Should -Be '/c'
        (Get-Call $stub)[-1] | Should -Be 'GET /api/v2/storage-nodes/7/log-files'

        Add-Step $stub (Get-Page (, @{ id = 3 }))
        $computer = Get-FgV2Host
        (Get-Raised { $computer | & $Module { process { $_ | Get-FgV2Probe } } }).Exception.Message |
            Should -Match 'did not come from this module as a StorageNode'
        (Get-Raised { & $call @{ Id = 0 } }).Exception.Message | Should -Match 'An id is a whole number'
    }
}
