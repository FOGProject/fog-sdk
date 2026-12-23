# MIT License
# Copyright (c) 2026 FOG Project
#
# JSON in and out. ConvertFrom-Json turns dates into DateTime in PowerShell 7,
# reads what is not JSON, and differs in 5.1. ConvertTo-Json cuts at a depth.

$script:JsonText = '"(?<{0}>[^"\\\x00-\x1f]*(?:\\(?:["\\/bfnrt]|u[0-9a-fA-F]{{4}})[^"\\\x00-\x1f]*)*)"'
# One value, the name before it, and what ends it: one match for each field.
$script:JsonValue = [regex]::new(
    '\G[ \t\r\n]*(?:' + ($script:JsonText -f 'name') + '[ \t\r\n]*:[ \t\r\n]*)?(?:' +
    ($script:JsonText -f 'text') +
    '|(?<number>-?(?:0|[1-9][0-9]*)(?<real>(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?))' +
    '|(?<word>true|false|null)|(?<open>[{\[]))[ \t\r\n]*(?<end>[,}\]])?', 'CultureInvariant')
$script:JsonEnd = [regex]::new('\G[ \t\r\n]*(?<end>[,}\]])', 'CultureInvariant')
$script:JsonEscape = [regex]::new('\\(u[0-9a-fA-F]{4}|.)', 'CultureInvariant')
$script:JsonUnescape = {
    [System.Diagnostics.DebuggerHidden()]
    param($Match)
    $code = $Match.Groups[1].Value
    switch -CaseSensitive ($code[0]) {
        'u' { return [string][char][Convert]::ToInt32($code.Substring(1), 16) }
        'b' { return "`b" }
        'f' { return "`f" }
        'n' { return "`n" }
        'r' { return "`r" }
        't' { return "`t" }
    }
    $code
}
$script:JsonDepth = 200
$script:JsonReserved = '', 'PSObject', 'PSBase', 'PSAdapted', 'PSExtended', 'PSTypeNames'

# Reads $Source.Text. Puts the value in $Value and gives $true, or gives $false
# for what is not JSON. An object is a PSCustomObject, a list an array, a number
# a long, a bigint or a double. The text can hold a token, so it is no argument
# of its own: a call stack and a module log show arguments.
function Read-FgJson {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Source, [ref] $Value)
    $text = [string]$Source.Text
    $invariant = [cultureinfo]::InvariantCulture
    $stack = [System.Collections.Generic.Stack[object]]::new()
    $at = 0
    while ($true) {
        $match = $script:JsonValue.Match($text, $at)
        if (-not $match.Success) { return $false }
        $groups = $match.Groups
        $at = $match.Index + $match.Length
        $name = $null
        if ($groups['name'].Success) {
            $name = $groups['name'].Value
            if ($name.IndexOf([char]'\') -ge 0) { $name = $script:JsonEscape.Replace($name, $script:JsonUnescape) }
        }
        # A name belongs in an object, and only there.
        if (($null -ne $name) -ne ($stack.Count -gt 0 -and $stack.Peek().IsObject)) { return $false }

        $end = $groups['end'].Value
        $read = $null
        if ($groups['text'].Success) {
            $read = $groups['text'].Value
            if ($read.IndexOf([char]'\') -ge 0) { $read = $script:JsonEscape.Replace($read, $script:JsonUnescape) }
        } elseif ($groups['number'].Success) {
            $digits = $groups['number'].Value
            $number = 0L
            $real = 0.0
            if ($groups['real'].Length -eq 0) {
                if ([long]::TryParse($digits, 'AllowLeadingSign', $invariant, [ref]$number)) { $read = $number }
                else { $read = [bigint]::Parse($digits, $invariant) }
            } elseif ([double]::TryParse($digits, 'Float', $invariant, [ref]$real) -and
                -not [double]::IsInfinity($real)) {
                $read = $real
            } else { return $false }
        } elseif ($groups['word'].Success) {
            $word = $groups['word'].Value
            if ($word -ne 'null') { $read = $word -eq 'true' }
        } else {
            $isObject = $groups['open'].Value -eq '{'
            if ($stack.Count -ge $script:JsonDepth) { return $false }
            $container = @{ IsObject = $isObject; Name = $name; Items = $null }
            if ($isObject) { $container.Items = [ordered]@{} }
            else { $container.Items = [System.Collections.Generic.List[object]]::new() }
            $stack.Push($container)
            if (-not $end) { continue }
            # Only an empty object or list ends here.
            if ($end -ne $(if ($isObject) { '}' } else { ']' })) { return $false }
            $closed = $stack.Pop()
            if ($isObject) { $read = [pscustomobject]$closed.Items } else { $read = @() }
            $end = ''
        }

        # Puts the value in its place, and ends each object and list that ends here.
        while ($true) {
            if ($stack.Count -eq 0) {
                if ($end -or $text.Substring($at).Trim(" `t`r`n".ToCharArray())) { return $false }
                $Value.Value = $read
                return $true
            }
            $top = $stack.Peek()
            if (-not $top.IsObject) {
                $top.Items.Add($read)
            } else {
                $items = $top.Items
                if ($items -is [System.Collections.Specialized.OrderedDictionary] -and
                    ($script:JsonReserved -contains $name -or
                    ($items.Contains($name) -and @($items.Keys) -cnotcontains $name))) {
                    # Two names that differ only in letter case, or a name that a
                    # PSCustomObject cannot hold. A dictionary keeps them.
                    $exact = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
                    foreach ($entry in $items.GetEnumerator()) { $exact[$entry.Key] = $entry.Value }
                    $top.Items = $items = $exact
                }
                $items[$name] = $read
            }
            if (-not $end) {
                $match = $script:JsonEnd.Match($text, $at)
                if (-not $match.Success) { return $false }
                $at = $match.Index + $match.Length
                $end = $match.Groups['end'].Value
            }
            if ($end -eq ',') { break }
            if (($end -eq '}') -ne $top.IsObject) { return $false }
            $closed = $stack.Pop()
            $name = $closed.Name
            if (-not $closed.IsObject) { $read = $closed.Items.ToArray() }
            elseif ($closed.Items -is [System.Collections.Specialized.OrderedDictionary]) {
                $read = [pscustomobject]$closed.Items
            } else { $read = $closed.Items }
            $end = ''
        }
    }
}

$script:JsonUnsafe = [regex]::new('["\\\x00-\x1f\ud800-\udfff\u2028\u2029]', 'CultureInvariant')
$script:JsonMakeSafe = {
    param($Match)
    $char = $Match.Value
    if ($char -ceq '"' -or $char -ceq '\') { return "\$char" }
    '\u{0:x4}' -f [int][char]$char
}

function Test-FgNumber {
    # Whether it is a finite number. A bool is not a number.
    param($Value)
    if ($Value -is [double] -or $Value -is [single]) {
        return -not ([double]::IsNaN($Value) -or [double]::IsInfinity($Value))
    }
    $Value -is [int] -or $Value -is [long] -or $Value -is [decimal] -or $Value -is [bigint] -or
    $Value -is [uint32] -or $Value -is [uint64] -or $Value -is [int16] -or $Value -is [uint16] -or
    $Value -is [byte] -or $Value -is [sbyte]
}

# The number that a text of digits gives. More than 308 digits are infinity: the
# .NET Framework raises there.
function ConvertTo-FgDouble {
    param([string] $Digits)
    $number = 0.0
    if ([double]::TryParse($Digits, 'Float', [cultureinfo]::InvariantCulture, [ref]$number)) { return $number }
    [double]::PositiveInfinity
}

# A text, a number or a bool the way JSON writes it, without the quotes.
# Gives $null for any other value. $Source.Value can be the secret of a field,
# so it is no argument of its own.
function ConvertTo-FgScalar {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Source)
    $value = $Source.Value
    if ($Value -is [string]) { return [string]$Value }
    if ($Value -is [bool] -or $Value -is [switch]) { return $(if ($Value) { 'true' } else { 'false' }) }
    if ($Value -is [valuetype] -and (Test-FgNumber $Value)) {
        $format = if ($Value -is [double] -or $Value -is [single]) { 'R' } else { $null }
        return $Value.ToString($format, [cultureinfo]::InvariantCulture)
    }
}

# Gives the JSON of $Source.Value. What JSON cannot hold raises: nothing is
# dropped, cut or changed.
function ConvertTo-FgJson {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Source)
    $out = [System.Text.StringBuilder]::new()
    Join-FgJson $out $Source 0
    $out.ToString()
}

# $Source.Value can be the secret of a field, so it is no argument of its own.
function Join-FgJson {
    [System.Diagnostics.DebuggerHidden()]
    param([System.Text.StringBuilder] $Out, [hashtable] $Source, [int] $Depth)
    $value = $Source.Value
    if ($Depth -gt $script:JsonDepth) {
        throw (Get-FgError 'The body cannot be sent as JSON: it is too deep, or it holds itself.')
    }
    if ($null -eq $Value) {
        [void]$Out.Append('null')
        return
    }
    if ($Value -is [string]) {
        [void]$Out.Append('"').Append($script:JsonUnsafe.Replace([string]$Value, $script:JsonMakeSafe)).Append('"')
        return
    }
    $scalar = ConvertTo-FgScalar $Source
    if ($null -ne $scalar) {
        [void]$Out.Append($scalar)
        return
    }
    $comma = ''
    # A Generic.Dictionary[string, object] of a caller is a map too.
    $isMap = $Value -is [System.Collections.IDictionary]
    if ($isMap -or $Value -is [System.Management.Automation.PSCustomObject]) {
        [void]$Out.Append('{')
        $entries = if ($isMap) { $Value.GetEnumerator() } else { $Value.PSObject.Properties }
        foreach ($entry in $entries) {
            $name = if ($isMap) { $entry.Key } else { $entry.Name }
            if ($name -isnot [string]) { throw (Get-FgError 'The name of a field must be text.') }
            [void]$Out.Append($comma)
            Join-FgJson $Out @{ Value = $name } ($Depth + 1)
            [void]$Out.Append(':')
            Join-FgJson $Out @{ Value = $entry.Value } ($Depth + 1)
            $comma = ','
        }
        [void]$Out.Append('}')
        return
    }
    if ($Value -is [System.Collections.IList] -and $Value -isnot [byte[]] -and $Value -isnot [char[]]) {
        [void]$Out.Append('[')
        foreach ($entry in $Value) {
            [void]$Out.Append($comma)
            Join-FgJson $Out @{ Value = $entry } ($Depth + 1)
            $comma = ','
        }
        [void]$Out.Append(']')
        return
    }
    throw (Get-FgError ("The body cannot be sent as JSON: it holds a value of the type $($Value.GetType().Name). " +
            'Give text, a number, a bool, $null, a list or a hashtable.'))
}

# Whether two parsed JSON values are equal: true is not 1, and 1 is 1.0.
function Compare-FgJson {
    param($A, $B)
    if ($null -eq $A -or $null -eq $B) { return $null -eq $A -and $null -eq $B }
    if ($A -is [string] -or $B -is [string]) {
        return $A -is [string] -and $B -is [string] -and [string]::Equals($A, $B, 'Ordinal')
    }
    if ($A -is [bool] -or $B -is [bool]) { return $A -is [bool] -and $B -is [bool] -and $A -eq $B }
    $isNumber = Test-FgNumber $A
    if ($isNumber -or (Test-FgNumber $B)) { return $isNumber -and (Test-FgNumber $B) -and $A -eq $B }
    if ($A -is [array] -or $B -is [array]) {
        if ($A -isnot [array] -or $B -isnot [array] -or $A.Count -ne $B.Count) { return $false }
        for ($i = 0; $i -lt $A.Count; $i += 1) {
            if (-not (Compare-FgJson $A[$i] $B[$i])) { return $false }
        }
        return $true
    }
    $left = Get-FgMember @{ Value = $A }
    $right = Get-FgMember @{ Value = $B }
    if ($left.Count -ne $right.Count) { return $false }
    foreach ($name in $left.Keys) {
        if (-not $right.ContainsKey($name) -or -not (Compare-FgJson $left[$name] $right[$name])) { return $false }
    }
    $true
}

# The members of the parsed object $Source.Value by their exact names. Anything
# else has none. It can be a token answer, so it is no argument of its own.
function Get-FgMember {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Source)
    $value = $Source.Value
    $members = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($entry in $Value.GetEnumerator()) { $members[$entry.Key] = $entry.Value }
    } elseif ($Value -is [System.Management.Automation.PSCustomObject]) {
        foreach ($property in $Value.PSObject.Properties) { $members[$property.Name] = $property.Value }
    }
    $members
}
