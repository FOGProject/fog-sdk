# The build steps that change generated files stop when they do not find the place.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'builders' 'buildFunctions.psm1') -Force
}

Describe 'Set-FogApiSafeRetry' {
    BeforeEach {
        $file = Join-Path $TestDrive 'ISendAsync.cs'
        $loop = 'while (shouldRetryError(response) && count++ < retryCount)'
    }

    It 'changes the loop once, and a second run changes nothing' {
        Set-Content -LiteralPath $file -Value "before`n$loop`nafter"
        InModuleScope buildFunctions -Parameters @{ File = $file } { Set-FogApiSafeRetry -Path $File }
        $first = Get-Content -Raw -LiteralPath $file
        $first | Should -Match 'cloneRequest\.Method\.Method != "POST"'
        $first | Should -Not -Match ([regex]::Escape($loop))
        InModuleScope buildFunctions -Parameters @{ File = $file } { Set-FogApiSafeRetry -Path $File }
        Get-Content -Raw -LiteralPath $file | Should -BeExactly $first
    }

    It 'stops when the loop is there <_> times' -ForEach 0, 2 {
        Set-Content -LiteralPath $file -Value "before`n$("$loop`n" * $_)after"
        { InModuleScope buildFunctions -Parameters @{ File = $file } { Set-FogApiSafeRetry -Path $File } } |
            Should -Throw '*does not have the one retry loop*'
    }
}

Describe 'Add-FogApiCallerPreference' {
    It 'stops when it finds no proxy' {
        $path = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'exports')
        Set-Content -LiteralPath (Join-Path $path 'Get-X.ps1') -Value 'function Get-X { [CmdletBinding()] param() }'
        { InModuleScope buildFunctions -Parameters @{ Path = "$path" } { Add-FogApiCallerPreference -Path $Path } } |
            Should -Throw 'No proxy in *'
    }
}
