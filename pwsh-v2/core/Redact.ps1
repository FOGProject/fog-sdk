# MIT License
# Copyright (c) 2026 FOG Project
#
# Keeps secrets out of errors. The pattern spells the secrets, so it travels in
# a hashtable: a call stack shows an argument as text, but not what a hashtable
# holds. DebuggerHidden keeps the variables of a function out of the output of
# Set-PSDebug -Trace 2. Each function that holds a secret as text has it.

# Every way a body can write one character: as it is, in JSON, in a form.
function Get-FgSpelling {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Source)
    $char = $Source.Char
    $escaped = -join $(foreach ($unit in $char.ToCharArray()) { '\\u{0:x4}' -f [int]$unit })
    $percent = -join $(foreach ($byte in [System.Text.Encoding]::UTF8.GetBytes($char)) { '%{0:x2}' -f $byte })
    $forms = [System.Collections.Generic.List[string]]::new()
    # The escaped forms come first, so "\\" is read as one character, not two.
    $forms.Add("(?i:$escaped|$percent)")
    $short = switch -CaseSensitive ($Char) {
        '"' { '\"' }
        '\' { '\\' }
        '/' { '\/' }
        "`b" { '\b' }
        "`f" { '\f' }
        "`n" { '\n' }
        "`r" { '\r' }
        "`t" { '\t' }
    }
    if ($short) { $forms.Add([regex]::Escape($short)) }
    $forms.Add(-join $(foreach ($unit in $char.ToCharArray()) { '\u{0:x4}' -f [int]$unit }))
    if ($Char -ceq ' ') { $forms.Add('\+') }
    if ($Char -ceq "'") { $forms.Add("\\'") }
    "(?:$($forms -join '|'))"
}

# Gives @{ Pattern; Found } for the secrets in $Source.Secrets.
function Get-FgShield {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Source)
    # The longest first, as one secret can hold another. In one pass, so nothing
    # is replaced inside a replacement. It never throws: with no pattern to check
    # with, no text is kept.
    try {
        $found = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($secret in $Source.Secrets) { if ($secret) { [void]$found.Add($secret) } }
        if (-not $found.Count) { return @{ Pattern = $null; Found = $false } }
        $secrets = [string[]]@($found)
        [array]::Sort([int[]]@(foreach ($secret in $secrets) { - $secret.Length }), $secrets)
        $known = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
        $spelled = foreach ($secret in $secrets) {
            -join $(for ($i = 0; $i -lt $secret.Length; $i += 1) {
                    $char = [string]$secret[$i]
                    if ([char]::IsHighSurrogate($secret, $i) -and $i + 1 -lt $secret.Length) {
                        $i += 1
                        $char += $secret[$i]
                    }
                    if (-not $known.ContainsKey($char)) { $known[$char] = Get-FgSpelling @{ Char = $char } }
                    $known[$char]
                })
        }
        @{ Pattern = [regex]::new($spelled -join '|', 'CultureInvariant'); Found = $false }
    } catch {
        @{ Pattern = $null; Found = $false; Failed = $true }
    }
}

function Protect-FgText {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Shield, [hashtable] $Source)
    if ($Shield['Failed']) { return '[redacted]' }
    if ($null -eq $Shield.Pattern) { return $Source.Text }
    try { $Shield.Pattern.Replace($Source.Text, '[redacted]') } catch { '[redacted]' }
}

# A cut body can end inside a secret, and then no spelling of it is whole. So an
# end that is the start of one goes too. $Vault.Secrets holds the secrets.
function Protect-FgCutEnd {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Vault, [hashtable] $Source)
    try {
        $text = [string]$Source.Text
        # Shorter than this, the start of a secret says nothing.
        $shortest = 4
        # A cut inside a character of several bytes leaves U+FFFD after the start of the secret.
        $whole = $text.TrimEnd([char]0xFFFD)
        $start = $whole.Length
        foreach ($secret in $Vault.Secrets) {
            if (-not $secret -or $secret.Length -lt $shortest) { continue }
            $json = ConvertTo-FgJson @{ Value = [string]$secret }
            $json = $json.Substring(1, $json.Length - 2)
            $percent = -join $(foreach ($byte in [System.Text.Encoding]::UTF8.GetBytes([string]$secret)) { '%{0:x2}' -f $byte })
            foreach ($form in [string]$secret, $json, $json.Replace('/', '\/'), [uri]::EscapeDataString($secret), $percent) {
                $from = [Math]::Max(0, $whole.Length - $form.Length)
                $head = $form.Substring(0, $shortest)
                $at = $whole.IndexOf($head, $from, [StringComparison]::OrdinalIgnoreCase)
                while ($at -ge 0 -and -not $form.StartsWith($whole.Substring($at), [StringComparison]::OrdinalIgnoreCase)) {
                    $at = $whole.IndexOf($head, $at + 1, [StringComparison]::OrdinalIgnoreCase)
                }
                if ($at -ge 0) { $start = [Math]::Min($start, $at) }
            }
        }
        if ($start -lt $whole.Length) { $whole.Substring(0, $start) + '[redacted]' } else { $text }
    } catch { '[redacted]' }
}

# The same for every string of a parsed value, names included. Sets
# $Shield.Found when it changed something.
function Protect-FgValue {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Shield, [hashtable] $Source)
    $value = $Source.Value
    if ($value -is [string]) {
        $safe = Protect-FgText $Shield @{ Text = $value }
        if (-not [string]::Equals($safe, $value, 'Ordinal')) { $Shield.Found = $true }
        return $safe
    }
    if ($value -is [array]) {
        $list = @(foreach ($entry in $value) { , (Protect-FgValue $Shield @{ Value = $entry }) })
        return , $list
    }
    if ($value -is [System.Collections.IDictionary] -or $value -is [System.Management.Automation.PSCustomObject]) {
        $members = Get-FgMember @{ Value = $value }
        $safe = [System.Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
        foreach ($name in $members.Keys) {
            $safe[(Protect-FgValue $Shield @{ Value = $name })] = Protect-FgValue $Shield @{ Value = $members[$name] }
        }
        return , $safe
    }
    $value
}
