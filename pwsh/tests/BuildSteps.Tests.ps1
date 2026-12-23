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

Describe 'Set-FogApiUntypedValue' {
    BeforeEach {
        $path = Join-Path $TestDrive ([guid]::NewGuid())
        $null = New-Item -ItemType Directory -Path "$path/runtime/BuildTime", "$path/api/Models"
        $tag = "$path/runtime/BuildTime/PsExtensions.cs"
        $model = "$path/api/Models/Group.cs"
        Set-Content -LiteralPath $tag -Value 'var psObj = new PSObject(obj);'
        $field = 'private FogSdk.Models.IAny _count;'
        $read = '{_count = If( json?.PropertyT<FogSdk.Runtime.Json.JsonObject>("count"), out var __c) ? FogSdk.Models.Any.FromJson(__c) : _count;}'
        $get = 'public FogSdk.Models.IAny Count { get => (this._count = this._count ?? new FogSdk.Models.Any()); }'
        function Invoke-Step { InModuleScope buildFunctions -Parameters @{ Path = $path } { Set-FogApiUntypedValue -Path $Path } }
    }

    It 'makes the value an object, and a second run changes nothing' {
        Set-Content -LiteralPath $model -Value $field, $read, $get
        foreach ($run in 1, 2) {
            Invoke-Step
            Get-Content -LiteralPath $model | Should -BeExactly @(
                'private object _count;'
                '{_count = If( json?.PropertyT<FogSdk.Runtime.Json.JsonNode>("count"), out var __c) ? FogSdk.FogValue.Read(__c) : _count;}'
                'public object Count { get => this._count; }'
            )
            @((Get-Content -Raw -LiteralPath $tag) -split 'return \(PSObject\)obj').Count | Should -Be 2
        }
    }

    It 'stops, and changes nothing, when <Name>' -ForEach @(
        @{ Name = 'there is no such field'; Lines = @(); Message = '0 fields have no type*' }
        @{ Name = 'a field has no read'; Lines = 'field', 'get'; Message = '1 fields have no type and 0*' }
        @{ Name = 'Any is used in a new way'; Lines = 'field', 'read', 'new'; Message = '*does not know.' }
    ) {
        $new = 'var other = new FogSdk.Models.Any();'
        $text = @($Lines | ForEach-Object { Get-Variable $_ -ValueOnly })
        Set-Content -LiteralPath $model -Value $text
        $before = Get-Content -Raw -LiteralPath $model
        { Invoke-Step } | Should -Throw $Message
        Get-Content -Raw -LiteralPath $model | Should -BeExactly $before
    }

    It 'stops when the line of the runtime is there <_> times' -ForEach 0, 2 {
        Set-Content -LiteralPath $model -Value $field, $read, $get
        Set-Content -LiteralPath $tag -Value "before`n$("var psObj = new PSObject(obj);`n" * $_)after"
        { Invoke-Step } | Should -Throw '*does not have the one line*'
    }
}

Describe 'Set-FogApiStrictBody' {
    BeforeEach {
        $path = Join-Path $TestDrive ([guid]::NewGuid())
        $null = New-Item -ItemType Directory -Path "$path/runtime/Customizations", "$path/api/Models"
        $quiet = "#if DEBUG`ncatch (System.Exception E) { }`n#else`ncatch { }`n#endif"
        Set-Content -LiteralPath "$path/runtime/TypeConverterExtensions.cs" -Value @(
            @('(T)converter(source)', '(T)converter(each)', '(T)converter(dictionary[key])') * 2
            '(T)converter(property.Value)'
            @($quiet) * 8
        )
        Set-Content -LiteralPath "$path/runtime/Customizations/IJsonSerializable.cs" -Value 'internal static JsonNode ToJsonValue(object value) { }'
        $converter = "$path/api/Models/Group.TypeConverter.cs"
        $lines = @(
            @('global::System.Type type = sourceValue.GetType();') * 2
            'try { return Group.FromJsonString(typeof(string) == sourceValue.GetType() ? sourceValue : sourceValue.ToJsonString());; }'
            "catch {`n// Unable to use JSON pattern`n}"
            'return Group.DeserializeFromPSObject(sourceValue);'
            'return Group.DeserializeFromDictionary(sourceValue);'
        )
        Set-Content -LiteralPath $converter -Value $lines
        function Invoke-Step { InModuleScope buildFunctions -Parameters @{ Path = $path } { Set-FogApiStrictBody -Path $Path } }
        function Get-All { (Get-ChildItem -LiteralPath $path -Recurse -File | ForEach-Object { Get-Content -Raw -LiteralPath $_.FullName }) -join '' }
    }

    It 'changes each place once, and a second run changes nothing' {
        Invoke-Step
        $first = Get-All
        [regex]::Matches($first, 'FogSdk\.FogBody\.Convert\(').Count | Should -Be 7
        [regex]::Matches($first, 'FogSdk\.FogBody\.Named\(').Count | Should -Be 3
        [regex]::Matches($first, 'catch \(FogSdk\.FogBodyException\) \{ throw; \}').Count | Should -Be 9
        Invoke-Step
        Get-All | Should -BeExactly $first
    }

    It 'stops, and changes nothing, when a converter has another shape' {
        Set-Content -LiteralPath $converter -Value $lines[0..4]
        $before = Get-All
        { Invoke-Step } | Should -Throw '*has 1 places of the 2*'
        Get-All | Should -BeExactly $before
    }
}

Describe 'Add-FogApiCallerPreference' {
    It 'stops when it finds no proxy' {
        $path = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'exports')
        Set-Content -LiteralPath (Join-Path $path 'Get-X.ps1') -Value '# nothing'
        { InModuleScope buildFunctions -Parameters @{ Path = "$path" } { Add-FogApiCallerPreference -Path $Path } } |
            Should -Throw 'No proxy in *'
    }

    It 'stops when a command has another shape' {
        $path = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'other')
        Set-Content -LiteralPath (Join-Path $path 'Get-X.ps1') -Value 'function Get-X { [CmdletBinding()] param() }'
        { InModuleScope buildFunctions -Parameters @{ Path = "$path" } { Add-FogApiCallerPreference -Path $Path } } |
            Should -Throw 'Get-X in *does not have the shape of a proxy*'
    }
}
