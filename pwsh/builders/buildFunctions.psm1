<#
    Build stages for the PowerShell client.

    One function per stage, each runnable on its own. make.ps1 (and make.sh,
    which delegates to it) calls them in order. Nothing here assumes it is
    being called by the orchestrator.

    Paths are resolved from $PSScriptRoot, never the working directory. Several
    of the scripts these replace used `.\something`, which worked only when the
    caller happened to be standing in the right folder.
#>

$script:BuilderRoot = $PSScriptRoot
$script:ClientRoot = Split-Path $PSScriptRoot -Parent
# <repo>/pwsh/builders -> <repo>/pwsh -> <repo>. Two levels, not three: the
# clients sit at the top of this repo rather than under FogApi-clients/ as
# they did when they lived inside FogApi.
$script:RepoRoot = Split-Path $script:ClientRoot -Parent
$script:ScaffoldPath = Join-Path $script:ClientRoot 'src'
$script:SpecPath = Join-Path $script:RepoRoot 'spec'
$script:ModuleGuid = '56e67d8d-47d5-406e-ba59-8ca9071ec033'

function Get-FogApiBuildPath {
    <#
    .SYNOPSIS
        The paths every stage works from.
    .DESCRIPTION
        Exposed so a stage run by hand, or a test, can ask where things are
        rather than recomputing the same Split-Path chain and getting it
        subtly wrong.
    #>
    [CmdletBinding()]
    param()
    [pscustomobject]@{
        RepoRoot   = $script:RepoRoot
        ClientRoot = $script:ClientRoot
        Builders   = $script:BuilderRoot
        Scaffold   = $script:ScaffoldPath
        Spec       = $script:SpecPath
        Document30 = Join-Path $script:SpecPath 'build/fog-v1-oas30.json'
        Generators = Join-Path $script:SpecPath 'generators'
        Manifest   = Join-Path $script:ScaffoldPath 'FogSdk.psd1'
        Assembly   = Join-Path $script:ScaffoldPath 'bin/FogSdk.private.dll'
        Custom     = Join-Path $script:ScaffoldPath 'custom'
        Output     = Join-Path $script:RepoRoot '_module_build/FogSdk'
    }
}

function Test-FogApiPrerequisite {
    <#
    .SYNOPSIS
        Checks the tools a given stage needs, and says which stage needs them.
    .DESCRIPTION
        Checked up front rather than letting a stage fail three minutes in
        with a message about a missing binary.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('Document', 'Generate', 'Compile', 'All')]
        [string]$Stage = 'All'
    )

    $needed = @{
        Document = @{ php = 'dumping the OpenAPI document from a checkout' }
        Generate = @{ npx = 'running AutoRest' ; node = 'running AutoRest' }
        Compile  = @{ dotnet = 'compiling the generated C#' }
    }

    $stages = if ($Stage -eq 'All') { $needed.Keys } else { @($Stage) }
    $missing = @()

    foreach ($s in $stages) {
        foreach ($tool in $needed[$s].Keys) {
            if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
                $missing += "  $tool -- needed for $($needed[$s][$tool])"
            }
        }
    }

    if ($missing.Count -gt 0) {
        throw "Missing prerequisites:`n$($missing -join "`n")"
    }
    Write-Verbose "prerequisites for '$Stage' present"
}

function Get-FogApiDocument {
    <#
    .SYNOPSIS
        Produces the OpenAPI document a build generates from.
    .DESCRIPTION
        AutoRest cannot read OpenAPI 3.1, the version of the v1 pin. So every
        source gives the server's own 3.0 form of the v1 document.

        -Web        dump from a fogproject checkout. No server, no database.
        -Live       fetch from a running server. This is the only way plugin
                    classes appear.
        neither     dump the pinned commit (spec/openapi/PROVENANCE.json) into
                    spec/build/. An earlier dump of the same version is reused,
                    so a machine with no PHP can build from it.
    .PARAMETER Web
        Path to a fogproject checkout's packages/web.
    .PARAMETER Live
        Base URL of a running FOG server, e.g. https://fog.example.com/fog.
        The environment variable FOG_SDK_TOKEN holds the token to send.
    #>
    [CmdletBinding()]
    param(
        [string]$Web,
        [string]$Live
    )

    $p = Get-FogApiBuildPath
    $dump = Join-Path $p.Spec 'tools/dump-openapi.php'

    if ($Web -and $Live) {
        throw 'Pass -Web or -Live, not both.'
    }

    if ($Live) {
        $uri = ($Live.TrimEnd('/')) + '/api/v1/system/openapi/ui'
        $out = Join-Path ([System.IO.Path]::GetTempPath()) "fog-openapi-live-$PID.json"
        Write-Host "  fetching $uri" -ForegroundColor DarkGray
        if (-not $env:FOG_SDK_TOKEN) {
            throw 'Set FOG_SDK_TOKEN: the server gives its document only with a token.'
        }
        $headers = @{ Authorization = "Bearer $env:FOG_SDK_TOKEN" }
        Invoke-WebRequest -Uri $uri -Headers $headers -OutFile $out -UseBasicParsing -ErrorAction Stop
        return $out
    }

    if ($Web) {
        Test-FogApiPrerequisite -Stage Document
        $out = Join-Path ([System.IO.Path]::GetTempPath()) "fog-openapi-$PID.json"
        & php $dump --web $Web --api v1 --oas 3.0 --out $out
        if ($LASTEXITCODE -ne 0) {
            throw "dump-openapi.php failed with exit code $LASTEXITCODE"
        }
        return $out
    }

    $pin = Get-Content -LiteralPath (Join-Path $p.Spec 'openapi/PROVENANCE.json') -Raw |
        ConvertFrom-Json
    if ((Test-Path -LiteralPath $p.Document30) -and
        (Get-Content -LiteralPath $p.Document30 -Raw | ConvertFrom-Json -AsHashtable).info['x-fog-version'] -eq $pin.fogVersion) {
        Write-Host "  using the dump of $($pin.fogVersion)" -ForegroundColor DarkGray
        return $p.Document30
    }

    Test-FogApiPrerequisite -Stage Document
    # FOGPROJECT names a local clone, to save the download.
    $source = if ($env:FOGPROJECT) { (Resolve-Path -LiteralPath $env:FOGPROJECT).Path } else { $pin.repo }
    $checkout = Join-Path $p.Spec 'build/fogproject-pin'
    if (-not (Test-Path -LiteralPath $checkout)) {
        & git init -q $checkout
    }
    & git -C $checkout fetch -q --depth 1 $source $pin.commit
    if ($LASTEXITCODE -ne 0) { throw "Could not fetch $($pin.commit) from $source." }
    & git -C $checkout checkout -q --force $pin.commit
    if ($LASTEXITCODE -ne 0) { throw "Could not check out $($pin.commit)." }
    & php $dump --web (Join-Path $checkout 'packages/web') --api v1 --oas 3.0 `
        --version $pin.fogVersion --out $p.Document30
    if ($LASTEXITCODE -ne 0) {
        throw "dump-openapi.php failed with exit code $LASTEXITCODE"
    }
    return $p.Document30
}

function Invoke-FogApiGeneration {
    <#
    .SYNOPSIS
        Generates the client from a document with AutoRest.
    .DESCRIPTION
        Delegates to spec/generators/Invoke-FogApiGeneration.ps1, which owns
        the pinned generator versions and the two gates (operationIds carry
        the verb underscore; zero inference warnings). The config lives with
        the spec because that is where every client's generator config lives.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Document,
        [string]$OutputFolder
    )
    Test-FogApiPrerequisite -Stage Generate
    $p = Get-FogApiBuildPath
    if (-not $OutputFolder) { $OutputFolder = $p.Scaffold }

    & (Join-Path $p.Generators 'Invoke-FogApiGeneration.ps1') `
        -InputFile $Document -OutputFolder $OutputFolder | Out-Host
}

function Invoke-FogApiCompile {
    <#
    .SYNOPSIS
        Compiles the generated C# and exports the PowerShell proxies.
    .DESCRIPTION
        Runs AutoRest's own build-module.ps1, then checks the artifacts.

        **build-module.ps1 exits 0 when compilation fails** -- it calls
        Write-Error and returns success. The first attempt ever made to build
        this module failed with 333 compile errors and reported success. So
        the gate here is a whole manifest and the log being free of
        `error CS`, never the exit code.
    #>
    [CmdletBinding()]
    param(
        [string]$Scaffold,
        # For a package: a release build with no debug data, so that the
        # assembly does not hold the path of the build machine.
        [switch]$Package
    )
    Test-FogApiPrerequisite -Stage Compile
    $p = Get-FogApiBuildPath
    if (-not $Scaffold) { $Scaffold = $p.Scaffold }

    $buildScript = Join-Path $Scaffold 'build-module.ps1'
    if (-not (Test-Path -LiteralPath $buildScript)) {
        throw "No build-module.ps1 in $Scaffold. AutoRest emits it; run the generate stage first."
    }

    Set-FogApiSafeRetry -Path (Join-Path $Scaffold 'generated/runtime/ISendAsync.cs')
    Set-FogApiErrorRecord -Path (Join-Path $Scaffold 'generated/runtime/AsyncCommandRuntime.cs')
    Set-FogApiUntypedValue -Path (Join-Path $Scaffold 'generated')
    Set-FogApiStrictBody -Path (Join-Path $Scaffold 'generated')
    Set-FogApiEmptyValue -Path (Join-Path $Scaffold 'generated')
    Set-FogApiDictionary -Path (Join-Path $Scaffold 'generated')
    Set-FogApiOtherField -Path (Join-Path $Scaffold 'generated')

    # The build keeps the GUID of a manifest that is there and makes a new one
    # when there is none. A module keeps one GUID in all its versions, so this
    # line is there first. The build then writes the whole manifest.
    $manifest = Join-Path $Scaffold 'FogSdk.psd1'
    Set-Content -LiteralPath $manifest -Value "  GUID = '$script:ModuleGuid'"

    $log = Join-Path ([System.IO.Path]::GetTempPath()) "fogapi-compile-$PID.log"
    $buildArgs = @('-NoProfile', '-NonInteractive', '-File', $buildScript)
    $debugType = $env:DebugType
    if ($Package) {
        $buildArgs += '-Release'
        # MSBuild reads an environment variable as a property.
        $env:DebugType = 'none'
    }
    try {
        & pwsh @buildArgs *>&1 | Tee-Object -FilePath $log | Out-Null
    } finally {
        $env:DebugType = $debugType
    }

    # Strip ANSI before matching. Whether colour escapes reach the log depends
    # on how pwsh was invoked, and a pattern that spans a coloured boundary
    # stops matching silently -- which for a gate reads as a pass. The warning
    # gate in Invoke-FogApiGeneration.ps1 hit exactly that: 145 matches when
    # run directly, 0 through make.ps1.
    $plain = (Get-Content -LiteralPath $log -Raw) -replace '\x1b\[[0-9;]*m', ''
    $errorLines = [regex]::Matches($plain, '(?m)^.*error CS\d+.*$')
    $errors = $errorLines.Count
    $text = Get-Content -LiteralPath $manifest -Raw -ErrorAction Ignore

    if ($errors -gt 0 -or $text -notmatch 'RootModule' -or $text -notmatch $script:ModuleGuid) {
        $errorLines | Select-Object -First 3 |
            ForEach-Object { Write-Host "    $($_.Value.Trim())" -ForegroundColor DarkRed }
        Write-Host ''
        Write-Host '  IError errors on Get-Fog*Id / Get-Fog*Name mean a bare top-level' -ForegroundColor Yellow
        Write-Host '  array response is back in the document. AutoRest cannot model one;' -ForegroundColor Yellow
        Write-Host '  the rows must sit under `data`. See FOGProject/fogproject#1409.' -ForegroundColor Yellow
        throw "Compilation failed: $errors errors. Log: $log"
    }

    Add-FogApiCallerPreference -Path (Join-Path $Scaffold 'exports')
    Add-FogApiBodyTransform -Path (Join-Path $Scaffold 'exports')

    $dll = Join-Path $Scaffold 'bin/FogSdk.private.dll'
    [pscustomobject]@{
        Manifest = $manifest
        Assembly = if (Test-Path -LiteralPath $dll) { $dll } else { $null }
        SizeMB   = if (Test-Path -LiteralPath $dll) {
            [math]::Round((Get-Item $dll).Length / 1MB, 1)
        } else { 0 }
        Proxies  = @(Get-ChildItem (Join-Path $Scaffold 'exports') -Filter *.ps1 -EA SilentlyContinue).Count
        Log      = $log
    }
}

function Set-FogApiSafeRetry {
    <#
    .SYNOPSIS
        Puts the retry step of src/custom/HttpPipelineRetry.cs in the place of
        the two generated ones.
    .DESCRIPTION
        The generated steps send every request again on 408 and on each 5xx, so
        a create or a task start could run twice. The new step has the rules.

        AutoRest has no option for it, and the runtime is written again by every
        generation. So this changes the two lines that add the steps, before the
        compile.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $old = 'next = \(new SendAsyncFactory\(Retry429\)\)\.Create\(next\) \?\? next;\s*' +
        'next = \(new SendAsyncFactory\(RetryError\)\)\.Create\(next\) \?\? next;'
    $new = 'next = (new SendAsyncFactory(RetrySafely)).Create(next) ?? next;'
    $text = [System.IO.File]::ReadAllText($Path)
    # A second compile of the same generation finds the change in place.
    if (-not $text.Contains($new)) {
        if ([regex]::Matches($text, $old).Count -ne 1) {
            throw "$Path does not have the two retry steps that the build changes, so a POST could be sent twice."
        }
        [System.IO.File]::WriteAllText($Path, [regex]::Replace($text, $old, $new))
    }
    Write-Host '  a POST or a PATCH is sent again only on 429 and 503' -ForegroundColor DarkGray
}

function Set-FogApiErrorRecord {
    <#
    .SYNOPSIS
        Gives the error of a server answer the server's code as its id, and a
        category.
    .DESCRIPTION
        Every generated command writes the error itself, with the name of the
        status as the id and the category InvalidOperation. AutoRest has no
        option for it. All of them write through this one method of the runtime,
        so the change is there and not in each command. The code it calls is in
        src/custom/FogApiException.cs.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $old = '(public void WriteError\(ErrorRecord errorRecord\)\s*\{)(\s*)'
    $new = 'errorRecord = FogSdk.FogApiException.Describe(errorRecord);'
    $text = [System.IO.File]::ReadAllText($Path)
    # A second compile of the same generation finds the change in place.
    if (-not $text.Contains($new)) {
        if ([regex]::Matches($text, $old).Count -ne 1) {
            throw "$Path does not have the one WriteError that the build changes, so an error would have no code."
        }
        [System.IO.File]::WriteAllText($Path, [regex]::Replace($text, $old, "`$1`$2$new`$2"))
    }
    Write-Host '  an error of the server has its code as the error id' -ForegroundColor DarkGray
}

function Set-FogApiUntypedValue {
    <#
    .SYNOPSIS
        Makes each value with no type an `object` that holds what the server sent.
    .DESCRIPTION
        FOG states no type for its computed fields, and a guess would lose the
        value when the server sends another type. The generator gives them its
        class Any, which holds nothing. AutoRest has no option for it. So this
        changes the generated code before the compile. The code it calls is in
        src/custom/FogValue.cs.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $tag = Join-Path $Path 'runtime/BuildTime/PsExtensions.cs'
    $tagOld = 'var psObj = new PSObject(obj);'
    # A list from the server can hold null, and an object needs no second wrapper.
    $tagNew = 'if (null == obj || obj is PSObject) { return (PSObject)obj; }'
    $text = [System.IO.File]::ReadAllText($tag)
    # A second compile of the same generation finds the change in place.
    if ($text.Contains($tagNew)) { return }
    if ([regex]::Matches($text, [regex]::Escape($tagOld)).Count -ne 1) {
        throw "$tag does not have the one line that the build changes, so a list with a null would be an error."
    }

    $any = 'FogSdk\.Models\.I?Any(TypeConverter)?\b'
    $read = 'PropertyT<FogSdk\.Runtime\.Json\.JsonObject>(\("[^"]+"\), out var (\w+)\) \? )FogSdk\.Models\.Any\.FromJson\(\2\)'
    $fields = 0
    $reads = 0
    $changed = @{}
    foreach ($file in Get-ChildItem -LiteralPath $Path -Recurse -Filter *.cs -File) {
        if ($file.Name -match '^Any\.') { continue }
        $code = [System.IO.File]::ReadAllText($file.FullName)
        if ($code -notmatch $any) { continue }
        $fields += [regex]::Matches($code, 'private FogSdk\.Models\.IAny \w+;').Count
        $reads += [regex]::Matches($code, $read).Count
        $code = $code -creplace $read, 'PropertyT<FogSdk.Runtime.Json.JsonNode>$1FogSdk.FogValue.Read($2)'
        $code = $code -creplace 'FogSdk\.Models\.Any\.FromJson\(', 'FogSdk.FogValue.Read('
        # A field with no value is null, not an empty object.
        $code = $code -creplace '\((this\.\w+) = \1 \?\? new FogSdk\.Models\.Any\(\)\)', '$1'
        $code = $code -creplace 'FogSdk\.Models\.AnyTypeConverter\.ConvertFrom\b', 'FogSdk.FogValue.Keep'
        $code = $code -creplace 'FogSdk\.Models\.IAny\b', 'object'
        if ($code -match $any) { throw "$($file.FullName) uses the type Any in a way that the build does not know." }
        $changed[$file.FullName] = $code
    }
    if ($fields -eq 0 -or $reads -ne $fields) {
        throw "$fields fields have no type and $reads of them are read as expected, so a value would be lost."
    }
    foreach ($name in $changed.Keys) { [System.IO.File]::WriteAllText($name, $changed[$name]) }
    [System.IO.File]::WriteAllText($tag, $text.Replace($tagOld, "$tagNew`n            $tagOld"))
    Write-Host "  $fields fields with no type hold the value of the server" -ForegroundColor DarkGray
}

# Changes each place in a file, and stops when it finds another number of them.
function Edit-Place([string]$File, [object[]]$Place) {
    $code = [System.IO.File]::ReadAllText($File)
    foreach ($one in $Place) {
        $found = [regex]::Matches($code, $one.Old).Count
        if ($found -ne $one.Count) {
            throw "$File has $found places of the $($one.Count) that the build changes, so a value of a body could be lost."
        }
        $code = [regex]::Replace($code, $one.Old, $one.New)
    }
    $code
}

function Set-FogApiStrictBody {
    <#
    .SYNOPSIS
        Makes a value of a -Body that cannot be sent an error, before the request.
    .DESCRIPTION
        The generated converters drop such a value, and the request goes out
        without it. AutoRest has no option for it. So this makes them call
        src/custom/FogBody.cs, before the compile.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $convert = Join-Path $Path 'runtime/TypeConverterExtensions.cs'
    # A second compile of the same generation finds the change in place.
    if ([System.IO.File]::ReadAllText($convert).Contains('FogSdk.FogBody.')) { return }

    $changed = @{}
    $throw = 'catch (FogSdk.FogBodyException) { throw; }'
    $changed[$convert] = Edit-Place $convert @(
        @{ Old = '\(T\)converter\((dictionary\[key\]|property\.Value)\)'; Count = 3; New = '(T)FogSdk.FogBody.Convert(propertyName, $1, converter)' }
        @{ Old = '\(T\)converter\((source|each)\)'; Count = 4; New = '(T)FogSdk.FogBody.Convert(null, $1, converter)' }
        # The last one is in a method that only looks for a name.
        @{ Old = '(?=#if DEBUG\s*catch )'; Count = 8; New = "$throw`n" }
    )
    # An added field, which the document does not have. The generated code sends an
    # object as the text "@{...}", and a number in the format of the culture.
    $json = Join-Path $Path 'runtime/Customizations/IJsonSerializable.cs'
    $changed[$json] = Edit-Place $json @(
        @{ Old = '(internal static JsonNode ToJsonValue\(object value\)\s*\{)'; Count = 1
            New = "`$1`n            if (!(value is IJsonSerializable)) { return FogSdk.FogValue.ToJson(value, null, SerializationMode.None); }" }
    )

    $converters = @(Get-ChildItem -LiteralPath (Join-Path $Path 'api/Models') -Filter *.TypeConverter.cs -File |
        # The id of an object in the pipeline, not a body.
        Where-Object Name -NE 'FogProjectApiIdentity.TypeConverter.cs')
    if ($converters.Count -eq 0) { throw "$Path has no converter of a body." }
    foreach ($file in $converters) {
        $changed[$file.FullName] = Edit-Place $file.FullName @(
            # For a [pscustomobject] this is a type that no converter takes. As an
            # object, it is a PSObject.
            @{ Old = '(?<=System\.Type type = )sourceValue\.GetType\(\)'; Count = 2; New = '((object)sourceValue).GetType()' }
            @{ Old = 'return (\w+)\.FromJsonString\(typeof\(string\) == sourceValue\.GetType\(\) \? sourceValue : sourceValue\.ToJsonString\(\)\);;'; Count = 1
                New = 'if (sourceValue is string) { return $1.DeserializeFromDictionary(FogSdk.FogBody.Named(typeof($1), (object)sourceValue)); } return $1.FromJsonString(sourceValue.ToJsonString());' }
            @{ Old = '(?=catch\s*\{\s*// Unable to use JSON pattern)'; Count = 1; New = "$throw`n            " }
            @{ Old = 'return (\w+)\.DeserializeFrom(?:PSObject|Dictionary)\(sourceValue\);'; Count = 2
                New = 'return $1.DeserializeFromDictionary(FogSdk.FogBody.Named(typeof($1), (object)sourceValue));' }
        )
    }
    foreach ($name in $changed.Keys) { [System.IO.File]::WriteAllText($name, $changed[$name]) }
    Write-Host "  a value that cannot be sent is an error in $($converters.Count) bodies" -ForegroundColor DarkGray
}

function Set-FogApiEmptyValue {
    <#
    .SYNOPSIS
        Keeps a null in a field that the document does not have, and sends the
        empty text that clears a date.
    .DESCRIPTION
        The generated runtime reads a null in a list as the text "null", and
        leaves out a null of a field. A change then wrote that text back. A date
        field has no value for the empty text. AutoRest has no option for these.
        So this changes the generated code before the compile. The date code is
        in src/custom/FogBody.cs.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $node = Join-Path $Path 'runtime/Customizations/JsonNode.cs'
    $nodeNew = 'return IsNull ? null : this.ToString();'
    # A second compile of the same generation finds the change in place.
    if ([System.IO.File]::ReadAllText($node).Contains($nodeNew)) { return }

    $changed = @{}
    $changed[$node] = Edit-Place $node @{ Old = 'return this\.ToString\(\);'; Count = 1; New = $nodeNew }
    $json = Join-Path $Path 'runtime/Customizations/IJsonSerializable.cs'
    $changed[$json] = Edit-Place $json @(
        @{ Old = '// skip null values\.(\s*)continue;'; Count = 1
            New = '// A type that has no null, such as a number, leaves it out.$1if (null == default(V)) { container.Add(key, default(V)); }$1continue;' }
        @{ Old = '// currently, we don''t serialize null values\.(\s*)(?=if \(null != key\.Value\))'; Count = 1
            New = 'if (null == key.Value) { container.Add(key.Key, XNull.Instance); }$1' }
    )

    $models = Join-Path $Path 'api/Models'
    $others = 0
    $dates = 0
    $text = 'new FogSdk\.Runtime\.Json\.JsonString\('
    foreach ($file in Get-ChildItem -LiteralPath $models -Filter *.cs -File) {
        $code = [System.IO.File]::ReadAllText($file.FullName)
        $places = @(
            if ($file.Name -like '*.dictionary.cs' -and $code.Contains('ConvertTo<global::System.Object>')) {
                $others++
                @{ Old = '(?<=\(null != property\.Key) && null != property\.Value(?=\)\)\s*\{\s*this\.\w+\.Add\([^;]*ConvertTo<global::System\.Object>)'; Count = 2; New = '' }
            }
            $count = [regex]::Matches($code, 'JsonString\([^;]*\?\.ToString\(@"yyyy').Count
            if ($count) {
                $dates += $count
                @{ Old = "$text(this\.\w+)\?\.ToString\((@""yyyy[^""]*""),global::System\.Globalization\.CultureInfo\.InvariantCulture\)\)( : null, (""[^""]+"") ,)"; Count = $count
                    New = 'new FogSdk.Runtime.Json.JsonString(FogSdk.FogBody.Date($4, $1, $2))$3' }
            }
        )
        if ($places.Count) { $changed[$file.FullName] = Edit-Place $file.FullName $places }
    }
    if ($others -eq 0 -or $dates -eq 0) {
        throw "$models has $others models with other fields and $dates dates, so a null or an empty date could be lost."
    }
    foreach ($name in $changed.Keys) { [System.IO.File]::WriteAllText($name, $changed[$name]) }
    Write-Host "  a null stays a null in $others models, and $dates date fields take the empty text" -ForegroundColor DarkGray
}

function Set-FogApiDictionary {
    <#
    .SYNOPSIS
        Makes each object with names that the document does not state a
        dictionary for PowerShell.
    .DESCRIPTION
        The generated class shows no name of its values, so ConvertTo-Json gave
        an empty object. AutoRest has no option for it. So this gives each of
        these classes the base in src/custom/FogDictionary.cs, before the compile.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    # A class that has values of its own, and no field of the document. The names of
    # the classes do not tell: UnisearchResultLang is one.
    $files = @(Get-ChildItem -LiteralPath (Join-Path $Path 'api/Models') -Filter *.dictionary.cs -File | Where-Object {
        [System.IO.File]::ReadAllText($_.FullName).Contains(' __additionalProperties = ') -and
        -not [System.IO.File]::ReadAllText(($_.FullName -replace '\.dictionary\.cs$', '.cs')).Contains('FogSdk.Runtime.Info(')
    })
    if ($files.Count -eq 0) { throw "$Path has no dictionary, so its names could be lost." }
    $changed = @{}
    foreach ($file in $files) {
        # A second compile of the same generation finds the change in place.
        if ([System.IO.File]::ReadAllText($file.FullName).Contains('FogSdk.FogDictionary')) { continue }
        $changed[$file.FullName] = Edit-Place $file.FullName @{
            Old = '(public partial class \w+ :\s*)(FogSdk\.Runtime\.IAssociativeArray<[^\r\n]+>)(\s*\{)'; Count = 1
            New = "`$1FogSdk.FogDictionary, `$2`$3`n        protected override global::System.Collections.IDictionary Pairs => __additionalProperties;`n"
        }
    }
    foreach ($name in $changed.Keys) { [System.IO.File]::WriteAllText($name, $changed[$name]) }
    Write-Host "  $($files.Count) dictionaries show their names" -ForegroundColor DarkGray
}

function Set-FogApiOtherField {
    <#
    .SYNOPSIS
        Keeps each field of an answer that the document does not name, and shows
        it as a member of the object.
    .DESCRIPTION
        The generated runtime lost a list of objects there, such as the matches
        of a search, and showed no such field in Format-List or ConvertTo-Json.
        AutoRest has no option for it. So this makes the runtime and the classes
        call src/custom/FogValue.cs, before the compile.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $json = Join-Path $Path 'runtime/Customizations/IJsonSerializable.cs'
    # A second compile of the same generation finds the change in place.
    if ([System.IO.File]::ReadAllText($json).Contains('FogSdk.FogValue.ReadOther')) { return }

    $changed = @{}
    $changed[$json] = Edit-Place $json @{ Old = '\(V\)value\.ToValue\(\)'; Count = 1; New = 'FogSdk.FogValue.ReadOther<V>(value)' }
    # The generated code reads 1.5 with the culture of the user, so as 15 in German.
    $number = Join-Path $Path 'runtime/Customizations/JsonNumber.cs'
    $changed[$number] = Edit-Place $number @{ Old = 'internal override object ToValue\(\)(?=\s*\{)'; Count = 1
        New = "internal override object ToValue() => FogSdk.FogValue.ReadNumber(this.value);`n        private object ValueOfCulture()" }
    $count = 0
    foreach ($file in Get-ChildItem -LiteralPath (Join-Path $Path 'api/Models') -Filter *.dictionary.cs -File) {
        # Set-FogApiDictionary did the classes that have no field of the document.
        if ([System.IO.File]::ReadAllText($file.FullName).Contains('FogSdk.FogDictionary')) { continue }
        $count++
        $model = $file.FullName -replace '\.dictionary\.cs$', '.json.cs'
        $changed[$model] = Edit-Place $model @{ Old = '(?m)^( *)AfterFromJson\(json\);'; Count = 1; New = '$1FogSdk.FogValue.Show(this);' + "`n" + '$0' }
    }
    if ($count -eq 0) { throw "$Path has no object that takes other fields, so they could be lost." }
    foreach ($name in $changed.Keys) { [System.IO.File]::WriteAllText($name, $changed[$name]) }
    Write-Host "  $count objects show the fields that the document does not name" -ForegroundColor DarkGray
}

function Add-FogApiBodyTransform {
    <#
    .SYNOPSIS
        Keeps the value of a body out of the error of an exported command.
    .DESCRIPTION
        The error of PowerShell for a value that it cannot convert repeats the
        value, which can hold a password. The attribute in src/custom/FogBody.cs
        converts it first, with an error of its own. AutoRest has no option for
        it, and the exports are written again by every compile.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    # Not the id of an object in the pipeline, which is no body.
    $type = '(?m)^([ \t]+)\[(FogSdk\.Models\.(?!IFogProjectApiIdentity\b)\w+(?:\[\])?)\](?=\r?$)'
    $count = 0
    foreach ($file in Get-ChildItem -LiteralPath $Path -Recurse -Filter *.ps1 -File) {
        $text = [System.IO.File]::ReadAllText($file.FullName)
        $found = [regex]::Matches($text, $type).Count
        if ($found -eq 0) { continue }
        $count += $found
        if ($text.Contains('FogBodyTransform')) { continue }
        [System.IO.File]::WriteAllText($file.FullName, [regex]::Replace($text, $type, "`$1[FogSdk.FogBodyTransform([`$2])]`n`$0"))
    }
    if ($count -eq 0) { throw "No command in $Path takes a body." }
    Write-Host "  the error of $count body parameters has no value in it" -ForegroundColor DarkGray
}

function Add-FogApiCallerPreference {
    <#
    .SYNOPSIS
        Makes the exported commands follow the caller's $ErrorActionPreference,
        $WhatIfPreference and $ConfirmPreference.
    .DESCRIPTION
        A function in a module sees only the global preferences, not the ones
        that a script or a function of the caller sets. So a generated DELETE
        was sent although the script said $WhatIfPreference = $true, and a
        script went on after a 404 although it said 'Stop'.

        AutoRest has no option for it, and the exports are written again by
        every compile. So this adds the lines to each proxy, as a part of the
        compile. The last two are only for a proxy that supports ShouldProcess.
        An explicit parameter is bound, goes to the command inside, and wins.

        The commands that we write by hand, such as Connect-FgServer, do not get
        the error preference. They use throw, which ends the command for every
        preference but SilentlyContinue, where PowerShell goes on after it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $line = {
        param($Parameter, $Variable)
        "if (-not `$PSBoundParameters.ContainsKey('$Parameter')) { `$$Variable = `$PSCmdlet.GetVariableValue('$Variable') }"
    }
    $count = 0
    foreach ($file in Get-ChildItem -LiteralPath $Path -Recurse -Filter *.ps1 -File) {
        $text = [System.IO.File]::ReadAllText($file.FullName)
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
        $functions = $tree.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
        # From the end, so that the places before stay right.
        foreach ($function in $functions | Sort-Object { $_.Extent.StartOffset } -Descending) {
            if ($function.Extent.Text.Contains('# Added by the build: ')) { continue }
            $lines = @(
                if ($function.Extent.Text -notmatch "'FogSdk\.custom\\") { & $line ErrorAction ErrorActionPreference }
                if ($function.Body.ParamBlock.Attributes.NamedArguments.ArgumentName -contains 'SupportsShouldProcess') {
                    & $line WhatIf WhatIfPreference
                    & $line Confirm ConfirmPreference
                }
            )
            if ($lines.Count -eq 0) { continue }
            $call = @($function.FindAll({
                $args[0] -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                $args[0].Left.Extent.Text -eq '$scriptCmd'
            }, $true))
            if ($call.Count -ne 1) {
                throw "$($function.Name) in $($file.Name) does not have the shape of a proxy, so the caller's preferences cannot be added."
            }
            $text = $text.Insert($call[0].Extent.StartOffset, ((@('# Added by the build: the preferences of the caller.') + $lines + '') -join "`n        "))
            $count++
        }
        [System.IO.File]::WriteAllText($file.FullName, $text)
    }
    if ($count -eq 0) { throw "No proxy in $Path takes the caller's preferences." }
    Write-Host "  the caller's preferences added to $count proxies" -ForegroundColor DarkGray
}

function Update-FogApiSurface {
    <#
    .SYNOPSIS
        Records or checks the public cmdlet surface.
    .DESCRIPTION
        The generated tree is not committed, so this snapshot is the only place
        a rename or a dropped parameter becomes visible in review. -Check is
        the CI gate.
    #>
    [CmdletBinding()]
    param(
        [switch]$Check
    )
    $p = Get-FogApiBuildPath
    $script = Join-Path $p.Generators 'Update-FogApiSurface.ps1'

    # A child process, so the exit code is real. Update-FogApiSurface.ps1
    # signals drift with `exit 1`, and $LASTEXITCODE after calling a .ps1
    # in-process is unreliable -- PowerShell sets it for native commands, so
    # it is either stale or $null, and `$null -ne 0` is true.
    $childArgs = @('-NoProfile', '-NonInteractive', '-File', $script,
        '-GeneratedRoot', $p.Scaffold)
    if ($Check) { $childArgs += '-Check' }

    & pwsh @childArgs | Out-Host
    if ($Check -and $LASTEXITCODE -ne 0) {
        throw 'The generated surface no longer matches the pinned document. Run the Surface stage without -CheckSurface to accept it, and commit the change alongside whatever caused it.'
    }
}

function Merge-FogApiCustomCode {
    <#
    .SYNOPSIS
        Folds hand-written code into the generated module.
    .DESCRIPTION
        A real stage with nothing to do yet, deliberately.

        src/custom/ is the one scaffold directory AutoRest intends to be
        hand-edited, and it is where Invoke-FogApi.cs and the ~20 workflow
        helpers that survive triage will live. build-module.ps1 already merges
        custom/ into exports/ on its own, so once the port lands this stage may
        need to do nothing more than assert the result.

        What it will NOT do silently is skip. Two things have to be settled
        before hand-written source can live under src/, and both are easy to
        forget:

          - .gitignore excludes all of pwsh/src/, so committed
            hand-written code would be invisible to git
          - the generate stage passes --clear-output-folder, which empties the
            output folder before generating

        So if custom/ has content, this fails until someone has dealt with
        both. Failing loudly beats generating over the top of source that
        exists nowhere else.
    #>
    [CmdletBinding()]
    param()

    $p = Get-FogApiBuildPath
    if (-not (Test-Path -LiteralPath $p.Custom)) {
        Write-Host '  nothing to merge (no src/custom/ yet)' -ForegroundColor DarkGray
        return
    }

    # AutoRest emits a README and an empty .custom.psm1 into custom/ itself;
    # those are not ours and do not count as content.
    $ours = @(Get-ChildItem -LiteralPath $p.Custom -Recurse -File -EA SilentlyContinue |
        Where-Object { $_.Name -notmatch '^(README\.md|FogSdk\.custom\.psm1)$' })

    if ($ours.Count -eq 0) {
        Write-Host '  nothing to merge (src/custom/ holds only AutoRest placeholders)' -ForegroundColor DarkGray
        return
    }

    Write-Host "  $($ours.Count) hand-written file(s) in src/custom/" -ForegroundColor DarkGray

    # The two conditions that used to make this stage throw are both settled,
    # and both were verified rather than assumed:
    #
    #   1. .gitignore is narrowed so custom/ is tracked:
    #        pwsh/src/*
    #        !pwsh/src/custom/
    #      Verified with `git check-ignore`: a file under custom/ is tracked,
    #      one under generated/ is ignored.
    #
    #   2. --clear-output-folder SPARES custom/. Verified empirically with a
    #      minimal probe document against the pinned generator
    #      (autorest core 3.10.9, @autorest/powershell@4.0.758): a sentinel in
    #      custom/ survived a full generation; a sentinel in generated/ was
    #      wiped. That is AutoRest's intent -- custom/ is the one directory it
    #      means to be hand-edited -- but the note this replaces asked for
    #      proof, not intent.
    #
    # So the remaining risk is not the generator, it is someone widening the
    # ignore and silently un-tracking source that exists nowhere else. That is
    # what this stage guards.
    $untracked = @($ours | Where-Object {
        $rel = Resolve-Path -LiteralPath $_.FullName -Relative
        git -C $p.RepoRoot check-ignore -q -- $_.FullName 2>$null
        $LASTEXITCODE -eq 0
    })

    if ($untracked.Count -gt 0) {
        throw @"
$($untracked.Count) hand-written file(s) under src/custom/ are excluded by
.gitignore and would never be committed:

$($untracked.Name -join "`n")

This source exists nowhere else. Narrow the ignore so custom/ is tracked:

  pwsh/src/*
  !pwsh/src/custom/
"@
    }

    Write-Host '  all hand-written files are tracked' -ForegroundColor DarkGray
}

function Build-FogApiHelp {
    <#
    .SYNOPSIS
        Generates help for the built module.
    .DESCRIPTION
        Uses AutoRest's own generate-help.ps1, which reads the compiled
        cmdlets. The hand-written module's PlatyPS path is a different thing
        for a different module and is not called from here -- see
        invoke-modulebuild.ps1, which stays callable on its own.
    #>
    [CmdletBinding()]
    param()

    $p = Get-FogApiBuildPath
    $script = Join-Path $p.Scaffold 'generate-help.ps1'
    if (-not (Test-Path -LiteralPath $script)) {
        Write-Warning "No generate-help.ps1 in $($p.Scaffold); skipping help."
        return
    }
    & pwsh -NoProfile -NonInteractive -File $script *>&1 | Out-Host
}

function Test-FogApiModule {
    <#
    .SYNOPSIS
        Imports the built module and reports its surface.
    .DESCRIPTION
        In a separate process, so a failed import cannot poison the calling
        session and so an already-loaded FogApi from the gallery cannot shadow
        the build.
    #>
    [CmdletBinding()]
    param()

    $p = Get-FogApiBuildPath
    if (-not (Test-Path -LiteralPath $p.Manifest)) {
        throw "No built module at $($p.Manifest). Run the compile stage first."
    }

    & pwsh -NoProfile -NonInteractive -Command @"
Import-Module '$($p.Manifest)' -ErrorAction Stop
`$c = Get-Command -Module FogSdk
Write-Host ("  imported: " + `$c.Count + " commands") -ForegroundColor Green
# Every exported command must be Verb-Fg*, generated and hand-written alike.
# This is the whole point of the prefix: the SDK has to be importable beside
# FogApi (which exports Get-FogHost) and beside a user's own integration.
# Note '-Fg' must not also accept '-Fog' -- a stray Verb-FogNoun here is
# exactly the collision this gate exists to catch.
# -cnotmatch, NOT -notmatch: PowerShell's -match is case-insensitive by
# default, which would let Get-Fghost through the [A-Z0-9] guard.
`$bad = `$c.Name | Where-Object { `$_ -cnotmatch '^[A-Za-z]+-Fg[A-Z0-9]' }
if (`$bad) {
    Write-Host ("  NOT Verb-Fg*: " + (`$bad -join ', ')) -ForegroundColor Red
    exit 1
}
Write-Host '  every command is Verb-Fg*' -ForegroundColor Green
"@
    if ($LASTEXITCODE -ne 0) { throw 'Imported module failed its surface check.' }
}

function New-FogSdkModulePackage {
    <#
    .SYNOPSIS
        Writes the built module into dist/ as a .nupkg. It does not publish.
    .DESCRIPTION
        Takes only the files the module loads, by name, from the build folder.
        THIRD-PARTY-NOTICES.txt holds the licenses of the generator's runtime
        code. The list of files it covers comes from the header of each file.
        The license.txt of the generator is not shipped: its terms are not
        the license of that code.
    #>
    [CmdletBinding()]
    param()

    $p = Get-FogApiBuildPath
    Import-Module (Join-Path $p.RepoRoot 'ci/Package.psm1') -Force
    $stage = New-Stage
    try {
        $module = Join-Path $stage 'FogSdk'
        Copy-Into $p.Scaffold $module FogSdk.psd1, FogSdk.psm1, FogSdk.format.ps1xml,
            bin/FogSdk.private.dll, exports, internal/FogSdk.internal.psm1, custom
        $notices = Join-Path $module 'THIRD-PARTY-NOTICES.txt'
        Copy-Item -LiteralPath (Join-Path $p.ClientRoot 'THIRD-PARTY-NOTICES.txt') -Destination $notices
        $source = Get-ChildItem -LiteralPath (Join-Path $p.Scaffold 'generated') -Recurse -File -Filter *.cs
        foreach ($license in 'MIT', 'Apache') {
            $files = @($source |
                Where-Object { (Get-Content -LiteralPath $_.FullName -TotalCount 15) -match "Licensed under the $license" } |
                ForEach-Object { [System.IO.Path]::GetRelativePath($p.Scaffold, $_.FullName).Replace('\', '/') } |
                Sort-Object)
            if (-not $files) { throw "No generated source file says it is under the $license license." }
            Add-Content -LiteralPath $notices -Value (@('', "Files under the $license license ($($files.Count)):") + $files)
        }
        # The C# source is compiled into the assembly.
        Get-ChildItem -LiteralPath (Join-Path $module 'custom') -Recurse -File |
            Where-Object { $_.Extension -eq '.cs' -or $_.Name -eq 'README.md' } | Remove-Item -Force
        Get-ChildItem -LiteralPath (Join-Path $module 'exports') -Recurse -File -Filter README.md | Remove-Item -Force
        Copy-Item -LiteralPath (Join-Path $p.ClientRoot 'PACKAGE.md') -Destination (Join-Path $module 'README.md')
        Copy-Item -LiteralPath (Join-Path $p.ClientRoot 'CHANGELOG.md') -Destination $module
        New-Nupkg $module
    } finally {
        Remove-Item -LiteralPath $stage -Recurse -Force
    }
}

Export-ModuleMember -Function @(
    'New-FogSdkModulePackage'
    'Get-FogApiBuildPath'
    'Test-FogApiPrerequisite'
    'Get-FogApiDocument'
    'Invoke-FogApiGeneration'
    'Invoke-FogApiCompile'
    'Update-FogApiSurface'
    'Merge-FogApiCustomCode'
    'Build-FogApiHelp'
    'Test-FogApiModule'
)
