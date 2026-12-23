# The build steps that change generated files stop when they do not find the place.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..' 'builders' 'buildFunctions.psm1') -Force
}

Describe 'Set-FogApiSafeRetry' {
    BeforeEach {
        $file = Join-Path $TestDrive 'ISendAsync.cs'
        $steps = @(
            'next = (new SendAsyncFactory(Retry429)).Create(next) ?? next;'
            '    next = (new SendAsyncFactory(RetryError)).Create(next) ?? next;'
        ) -join "`n"
    }

    It 'changes the steps once, and a second run changes nothing' {
        Set-Content -LiteralPath $file -Value "before`n$steps`nafter"
        InModuleScope buildFunctions -Parameters @{ File = $file } { Set-FogApiSafeRetry -Path $File }
        $first = Get-Content -Raw -LiteralPath $file
        $first.Trim() | Should -BeExactly "before`nnext = (new SendAsyncFactory(RetrySafely)).Create(next) ?? next;`nafter"
        InModuleScope buildFunctions -Parameters @{ File = $file } { Set-FogApiSafeRetry -Path $File }
        Get-Content -Raw -LiteralPath $file | Should -BeExactly $first
    }

    It 'stops when the steps are there <_> times' -ForEach 0, 2 {
        Set-Content -LiteralPath $file -Value "before`n$("$steps`n" * $_)after"
        { InModuleScope buildFunctions -Parameters @{ File = $file } { Set-FogApiSafeRetry -Path $File } } |
            Should -Throw '*does not have the two retry steps*'
    }
}

Describe 'Set-FogApiErrorRecord' {
    BeforeEach {
        $file = Join-Path $TestDrive 'AsyncCommandRuntime.cs'
        $method = "        public void WriteError(ErrorRecord errorRecord)`n        {`n            body;`n        }"
    }

    It 'changes the method once, and a second run changes nothing' {
        Set-Content -LiteralPath $file -Value $method -NoNewline
        foreach ($run in 1, 2) {
            InModuleScope buildFunctions -Parameters @{ File = $file } { Set-FogApiErrorRecord -Path $File }
            Get-Content -Raw -LiteralPath $file | Should -BeExactly $method.Replace(
                'body;', "errorRecord = FogSdk.FogApiException.Describe(errorRecord);`n            body;")
        }
    }

    It 'stops when the method is there <_> times' -ForEach 0, 2 {
        Set-Content -LiteralPath $file -Value "before`n$("$method`n" * $_)after"
        { InModuleScope buildFunctions -Parameters @{ File = $file } { Set-FogApiErrorRecord -Path $File } } |
            Should -Throw '*does not have the one WriteError*'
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
