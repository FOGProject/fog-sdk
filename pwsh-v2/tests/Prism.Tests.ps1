# MIT License
# Copyright (c) 2026 FOG Project
#
# Calls every generated operation once against a mock made from the pinned
# document. Prism lists what does not match in the sl-violations header. A
# request violation fails the test. A response violation is Prism's own example
# value, so it is only counted.

BeforeAll {
    . $PSScriptRoot/Common.ps1
    $script:Repo = [System.IO.Path]::GetFullPath("$PSScriptRoot/../..")
    # FOG_SDK_PRISM names another copy of Prism, such as the one of another checkout.
    $script:Prism = if ($env:FOG_SDK_PRISM) { $env:FOG_SDK_PRISM }
    else { "$Repo/spec/tools/prism/node_modules/@stoplight/prism-cli/dist/index.js" }
    $script:Read = {
        param($Path)
        # Read the local contract independently. The SDK still parses every HTTP answer.
        ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($Path)) -ErrorAction Stop
    }

    # The value of a name, for an object and for a dictionary.
    function Get-Part {
        param($From, [string] $Name)
        $found = $null
        [void](& $Module { param($Value) , (Get-FgMember @{ Value = $Value }) } $From).TryGetValue($Name, [ref]$found)
        , $found
    }

    # The query names and headers that the operation does not declare. The mock
    # ignores them, so a misspelled sort or If-Match would pass it.
    function Get-Undeclared {
        param($Operation, $Message)
        $headers = @()
        $query = @()
        $deep = @()
        # Not @(): Get-Part writes the array as one object, and @() would keep it so.
        $given = Get-Part $Operation 'parameters'
        foreach ($parameter in $given) {
            if ($null -eq $parameter) { continue }
            $ref = Get-Part $parameter '$ref'
            if ($ref) { $parameter = Get-Part $Document.components.parameters ($ref -split '/')[-1] }
            if ($parameter.in -eq 'header') { $headers += $parameter.name }
            if ($parameter.in -eq 'query') {
                $query += $parameter.name
                if ((Get-Part $parameter 'style') -eq 'deepObject') { $deep += "$($parameter.name)[" }
            }
        }
        foreach ($pair in ([uri]$Message.Url).Query.TrimStart('?') -split '&' | Where-Object { $_ }) {
            $name = [uri]::UnescapeDataString(($pair -split '=')[0])
            if ($query -cnotcontains $name -and -not @($deep | Where-Object { $name.StartsWith($_) })) { "query $name" }
        }
        # What HTTP and the module send by themselves.
        $transport = 'Accept', 'Authorization', 'Content-Type', 'User-Agent'
        foreach ($name in $Message.Headers.Keys) {
            if ($transport -notcontains $name -and $headers -notcontains $name) { "header $name" }
        }
    }

    # The smallest value the schema accepts, from its required fields.
    function Get-Sample {
        param($Schema)
        $ref = Get-Part $Schema '$ref'
        if ($ref) { return , (Get-Sample (Get-Part $Document.components.schemas ($ref -split '/')[-1])) }
        $any = Get-Part $Schema 'anyOf'
        if ($any) { return , (Get-Sample $any[0]) }
        $enum = Get-Part $Schema 'enum'
        if ($enum) { return @($enum | Where-Object { $_ })[0] }
        # A type can be a list, such as integer and null.
        $kind = Get-Part $Schema 'type'
        if ($kind -is [array]) { $kind = $kind[0] }
        if ($kind -eq 'object') {
            $properties = & $Module { param($Value) , (Get-FgMember @{ Value = $Value }) } (Get-Part $Schema 'properties')
            $names = Get-Part $Schema 'required'
            # "One of these" has no required list: minProperties says how many.
            if (-not $names) { $names = @($properties.Keys | Select-Object -First ([int](Get-Part $Schema 'minProperties'))) }
            $made = [ordered]@{}
            foreach ($name in $names) { $made[$name] = Get-Sample $properties[$name] }
            return $made
        }
        if ($kind -eq 'array') { return , @(Get-Sample (Get-Part $Schema 'items')) }
        if ($kind -in 'integer', 'number') {
            $least = Get-Part $Schema 'minimum'
            if ($null -ne $least) { return $least }
            return 1
        }
        if ($kind -eq 'boolean') { return $true }
        switch (Get-Part $Schema 'format') {
            'binary' { return @{ name = 'a.sh'; data = 'echo a' } }
            'date-time' { return '2027-01-01T00:00:00Z' }
            'date' { return '2027-01-01' }
            'uuid' { return '00000000-0000-4000-8000-000000000000' }
        }
        # The MAC pattern, the one pattern a required list of strings has.
        if ([string](Get-Part $Schema 'pattern') -like '*(:[[]0-9A-Fa-f]{2}){5}*') { return '00:11:22:33:44:55' }
        'a' * [Math]::Max(1, [int](Get-Part $Schema 'minLength'))
    }
}

Describe 'the mock' -Tag Prism {
    BeforeAll {
        $script:Document = & $Read "$Repo/spec/openapi/fog-v2.json"
        # A caller can supervise the loopback mock separately from Pester.
        $script:Url = $env:FOG_SDK_PRISM_URL
        if ($Url) {
            if ($Url -cnotmatch '^http://127\.0\.0\.1:[1-9][0-9]{0,4}$') {
                throw 'FOG_SDK_PRISM_URL must be an HTTP loopback address with a port'
            }
        } else {
            Test-Path $Prism | Should -BeTrue -Because 'Prism is needed: run "npm ci" in spec/tools/prism'
            $node = @(Get-Command node -CommandType Application -ErrorAction Stop)[0].Source
            $start = [System.Diagnostics.ProcessStartInfo]::new($node,
                "`"$Prism`" mock -p 0 -h 127.0.0.1 `"$Repo/spec/openapi/fog-v2.json`"")
            $start.UseShellExecute = $false
            $start.RedirectStandardOutput = $true
            $start.RedirectStandardError = $true
            $start.EnvironmentVariables['SCARF_ANALYTICS'] = 'false'
            $start.EnvironmentVariables['NO_COLOR'] = '1'
            $script:Child = [System.Diagnostics.Process]::Start($start)
            $script:PrismErrors = $Child.StandardError.ReadToEndAsync()
            while (!$Url) {
                $next = $Child.StandardOutput.ReadLineAsync()
                if (-not $next.Wait(60000)) { throw 'Prism said nothing for 60 s' }
                $line = $next.Result
                if ($null -eq $line) {
                    $errorText = if ($PrismErrors.Wait(3000)) { $PrismErrors.Result }
                    throw "Prism stopped before opening its listener. $errorText"
                }
                if ($line -match 'listening on (http://127\.0\.0\.1:\d+)') {
                    $script:Url = $Matches[1]
                }
            }
            # The log of Prism is read, or its pipe would fill and stop it.
            $script:Rest = $Child.StandardOutput.ReadToEndAsync()
        }
        $null = Connect-FgV2Server $Url -AllowHttp -Token (ConvertTo-Secret 'fog_mock') -MaxRetries 0 -TimeoutSeconds 120
        # Prism serves the paths at its root.
        & $Module {
            $script:RealTarget = ${function:Resolve-FgTarget}
            function script:Resolve-FgTarget { param($State, $Path) (& $script:RealTarget $State $Path) -replace '/api/v2/', '/' }
            # The headers of the last answer. A function writes only the object.
            $script:RealResult = ${function:ConvertTo-FgResult}
            function script:ConvertTo-FgResult {
                param($State, $Call, $Answer)
                $script:Last = $Answer
                $script:Sent = $Call.Message
                & $script:RealResult $State $Call $Answer
            }
        }
    }

    AfterAll {
        if ($Child -and -not $Child.HasExited) { $Child.Kill() }
        Import-Module $ModulePath -Force
    }

    It 'CL-8 every generated operation is accepted' {
        $gaps = & $Read "$Repo/spec/fixtures/prism-gaps.json"
        # The help of a function names its operations: "GET /hosts/{id}. ..."
        $byOperation = @{}
        foreach ($function in Get-Command -Module FogSdk.V2) {
            foreach ($match in [regex]::Matches($function.Definition, '(?m)^\s+(GET|POST|PUT|PATCH|DELETE) (/\S+?)\. ')) {
                if ($function.Verb -eq 'Edit') { continue }
                $byOperation["$($match.Groups[1].Value) $($match.Groups[2].Value)"] = $function
            }
        }
        $called = 0
        $failures = @{}
        $responseOnly = 0
        foreach ($path in $Document.paths.PSObject.Properties) {
            foreach ($verb in $path.Value.PSObject.Properties) {
                $called += 1
                $operation = $verb.Value.operationId
                $key = "$($verb.Name.ToUpperInvariant()) $($path.Name)"
                $function = $byOperation[$key]
                if (-not $function) {
                    $failures[$operation] = "no function for $key"
                    continue
                }
                $option = @{}
                foreach ($parameter in [regex]::Matches($path.Name, '\{([a-zA-Z][a-zA-Z0-9]*)\}')) {
                    $option[$parameter.Groups[1].Value] = 1
                }
                $body = Get-Part $verb.Value 'requestBody'
                if ($body) {
                    $schema = @($body.content.PSObject.Properties)[0].Value.schema
                    $sample = Get-Sample $schema
                    foreach ($name in $sample.Keys) {
                        $parameter = if ($name.EndsWith('[]')) { $name.TrimEnd('[]'.ToCharArray()) + 'List' } else { $name }
                        if ($function.Parameters.ContainsKey("${parameter}Field")) { $parameter = "${parameter}Field" }
                        $option[$parameter] = $sample[$name]
                    }
                }
                # A list of what belongs to one object has an id in its path, and not at its end.
                $isList = $verb.Name -eq 'get' -and $function.Parameters.ContainsKey('First') -and -not $path.Name.EndsWith('{id}')
                if ($isList) {
                    $option += @{ Limit = 2; First = 1; ByPage = $true }
                    # Rows with no id are asked about by the first field the document names.
                    $key = 'id'
                    foreach ($parameter in (Get-Part $verb.Value 'parameters')) {
                        if ((Get-Part $parameter 'name') -ne 'fields') { continue }
                        $named = (Get-Part $Document.components.schemas ((Get-Part (Get-Part (Get-Part $parameter 'schema') 'items') '$ref') -split '/')[-1]).enum
                        if ($named -cnotcontains 'id') { $key = $named[0] }
                    }
                    # Not every list takes these.
                    $query = @{ Sort = $key; Fields = $key; Filter = @{ $key = 1 } }
                    foreach ($name in $query.Keys) { if ($function.Parameters.ContainsKey($name)) { $option[$name] = $query[$name] } }
                }
                if ($function.Parameters.ContainsKey('Confirm')) { $option.Confirm = $false }
                # Where the operation takes one, so a misspelled header shows. A list of
                # the same function takes none: they belong to the set of one object.
                foreach ($match in 'IfMatch', 'IfNoneMatch') {
                    if (-not $isList -and $function.Parameters.ContainsKey($match)) { $option[$match] = '"1"' }
                }
                try {
                    & $Module { $script:Last = $null; $script:Sent = $null }
                    $answer = & $function @option
                    if ($isList -and $answer.Data -isnot [array]) { throw 'the answer is no page' }
                    $last = & $Module { $script:Last }
                    $wrong = @(Get-Undeclared $verb.Value (& $Module { $script:Sent }))
                    if ($wrong) { throw "sent, and not declared by the operation: $($wrong -join ', ')" }
                    $said = [string]$last.Headers['sl-violations']
                    if ($said) {
                        $violations = $said | ConvertFrom-Json | ForEach-Object { $_ }
                        $asked = @($violations | Where-Object { @($_.location)[0] -ne 'response' })
                        if ($asked.Count) { throw "the request does not match the document: $said" }
                        $responseOnly += 1
                    }
                } catch {
                    $more = if ($_.Exception -is [FogApiError]) { $_.Exception.Headers['sl-violations'] }
                    $failures[$operation] = "$_ $more"
                }
            }
        }
        Write-Information "operations: $called; answers with a response violation: $responseOnly" -InformationAction Continue
        $called | Should -BeGreaterThan 300
        $known = @($gaps.PSObject.Properties.Name)
        @($failures.Keys | Where-Object { $known -cnotcontains $_ } | ForEach-Object { "$_ $($failures[$_])" }) | Should -BeNullOrEmpty
        @($known | Where-Object { -not $failures.ContainsKey($_) }) | Should -BeNullOrEmpty -Because 'a listed gap now passes'
    }
}
