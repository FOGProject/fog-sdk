# The BUILT module against a scratch FOG. ci/scratch-fog/up starts one.
#
# It creates and deletes hosts, so it takes only the server that `up` wrote, and
# refuses one that is not on loopback. Set SSL_CERT_FILE to the CA of that server
# before pwsh starts: .NET reads it once.

$script:Live = [bool]$env:FOG_SDK_TESTS_SCRATCH

Describe 'The built module on a scratch FOG' -Skip:(-not $script:Live) {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '..' 'src' 'FogSdk.psd1') -ErrorAction Stop
        $server = @{}
        foreach ($line in Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' '..' 'ci' 'scratch-fog' '.work' 'scratch.env')) {
            $key, $value = $line -split '=', 2
            $server[$key] = $value
        }
        if (-not ([uri]$server.FOG_URL).IsLoopback) { throw 'FOG_URL is not a loopback address.' }
        $script:Connect = @{ Server = $server.FOG_URL; NoSave = $true }
        $script:Token = ConvertTo-SecureString $server.FOG_TOKEN -AsPlainText -Force
        Connect-FgServer @script:Connect -Token $script:Token
        $script:Name = 'v1-' + [guid]::NewGuid().ToString('N').Substring(0, 10)
        $script:HostId = (New-FgHost -Name $script:Name -ErrorAction Stop).Id
    }

    AfterAll {
        if ($script:HostId) {
            Connect-FgServer @script:Connect -Token $script:Token
            Remove-FgHost -Id $script:HostId
        }
        Disconnect-FgServer -Confirm:$false
    }

    It 'reads the host it created' {
        (Get-FgHost -Id $script:HostId -ErrorAction Stop).Name | Should -BeExactly $script:Name
    }

    It 'a host that is not there is an error with the code of the server' {
        $output = Get-FgHost -Id 999999 -ErrorAction SilentlyContinue -ErrorVariable problem
        $output | Should -BeNullOrEmpty
        $problem | Should -HaveCount 1
        $problem[0].FullyQualifiedErrorId | Should -BeLike 'host.not_found,*'
        $problem[0].Exception.Status | Should -Be 404
        $problem[0].Exception.RequestId | Should -Not -BeNullOrEmpty
        { Get-FgHost -Id 999999 -ErrorAction Stop } | Should -Throw -ExceptionType ([FogSdk.FogApiException])
    }

    It 'a second host with the name is a conflict' {
        { New-FgHost -Name $script:Name -ErrorAction Stop } | Should -Throw -ErrorId 'request.conflict,*'
    }

    It 'an empty name is an error that names the field' {
        try { $null = New-FgHost -Body '{"name":""}' -ErrorAction Stop } catch { $problem = $_ }
        $problem.Exception.Status | Should -Be 422
        $problem.Exception.Errors.Field | Should -Contain 'name'
    }

    # This route still answers with the legacy keys only.
    It 'a deploy to a host with no image has the text of the server' {
        try { $null = New-FgHostTask -Id $script:HostId -TaskTypeId 1 -ErrorAction Stop } catch { $problem = $_ }
        $problem.Exception.Status | Should -Be 400
        $problem.Exception.Detail | Should -BeExactly 'Image is not valid'
    }

    It 'starts a task' {
        # 14 is Wake-Up, which needs no image.
        $task = New-FgHostTask -Id $script:HostId -TaskTypeId 14 -ErrorAction Stop
        $task | Should -Not -BeNullOrEmpty
    }

    # A form that FOG cannot read is a 400 too, with another text.
    It 'the OAuth route reads the form' {
        try {
            $null = Invoke-FgTokenOauth -ClientId $script:Name -ClientSecret wrong -ErrorAction Stop
        } catch { $problem = $_ }
        $problem.Exception.Status | Should -Be 400
        $problem.Exception.Detail | Should -BeExactly 'Client authentication failed.'
    }

    It 'the search with a form finds the host' {
        $found = Find-FgSystemPost -Q $script:Name -ErrorAction Stop
        # Not the name: the query in the answer has it too.
        $found.host.Id | Should -Be $script:HostId
    }

    It 'an update with a body changes the host' {
        $null = Update-FgHost -Id $script:HostId -Body @{ description = 'changed' } -ErrorAction Stop
        (Get-FgHost -Id $script:HostId).Description | Should -BeExactly 'changed'
    }

    It 'a wrong token is an authentication error' {
        try {
            Connect-FgServer @script:Connect -Token (ConvertTo-SecureString 'fog_wrong' -AsPlainText -Force)
            try { $null = Get-FgHost -Id $script:HostId -ErrorAction Stop } catch { $problem = $_ }
            $problem.CategoryInfo.Category | Should -Be 'AuthenticationError'
        } finally {
            Connect-FgServer @script:Connect -Token $script:Token
        }
    }
}
