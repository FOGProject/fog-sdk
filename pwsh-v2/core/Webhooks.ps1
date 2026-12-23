# MIT License
# Copyright (c) 2026 FOG Project

function Get-FgHookError {
    param([string] $Message, [string] $Reason)
    Get-FgError $Message FogWebhookSignatureError $null @{ Reason = $Reason }
}

# Whether two byte lists are equal, in a time that does not tell where they
# differ. Windows PowerShell has no FixedTimeEquals.
function Test-FgSameByte {
    param([byte[]] $A, [byte[]] $B)
    $difference = $A.Length -bxor $B.Length
    for ($i = 0; $i -lt $A.Length; $i += 1) { $difference = $difference -bor ($A[$i] -bxor $B[$i % $B.Length]) }
    $difference -eq 0
}

function Test-FgV2Webhook {
    <#
    .SYNOPSIS
    Checks the signature of a webhook delivery, and returns the event.
    .DESCRIPTION
    A delivery that does not pass raises a FogWebhookSignatureError. Its Reason names the first check that failed:
    headers, secret, timestamp, signature or body.
    .PARAMETER RawBody
    The body as the bytes that arrived. A text is read as UTF-8. Never pass a parsed and printed copy.
    .PARAMETER Header
    The headers of the request.
    .PARAMETER Secret
    The secret of the webhook, as a SecureString or as text. Give two while you change it.
    .PARAMETER Tolerance
    How many seconds the timestamp can differ from now, in the past and in the future.
    .PARAMETER Now
    Seconds since the epoch, to check a stored delivery.
    .EXAMPLE
    Test-FgV2Webhook -RawBody $bytes -Header $request.Headers -Secret $secret
    #>
    [System.Diagnostics.DebuggerHidden()]
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [Parameter(Mandatory)] [AllowEmptyString()] [AllowEmptyCollection()] $RawBody,
        [Parameter(Mandatory)] $Header,
        [object[]] $Secret,
        $Tolerance,
        $Now
    )
    try {
        if (-not $PSBoundParameters.ContainsKey('Tolerance')) { $Tolerance = $script:Rules.webhook.toleranceSeconds }
        if (-not $PSBoundParameters.ContainsKey('Now')) { $Now = [Math]::Floor((& $script:Clock.Now)) }
        # NaN would let any timestamp through.
        if (-not (Test-FgNumber $Tolerance) -or $Tolerance -lt 0) {
            throw (Get-FgError '-Tolerance must be a number that is 0 or more.')
        }
        if (-not (Test-FgNumber $Now) -or $Now -lt 0) { throw (Get-FgError '-Now must be a number that is 0 or more.') }
        if ($RawBody -is [string]) { $body = [System.Text.Encoding]::UTF8.GetBytes($RawBody) }
        else {
            try { $body = [byte[]]$RawBody } catch { $body = $null }
            if ($null -eq $body) { throw (Get-FgError '-RawBody must be the bytes that arrived, or text.') }
        }

        $found = @{}
        foreach ($name in 'Timestamp', 'Delivery', 'Signature') {
            $value = $null
            foreach ($key in $Header.Keys) { if ($key -eq "X-FOG-$name") { $value = $Header[$key] } }
            if ($value -isnot [string] -or -not $value) {
                throw (Get-FgHookError "The X-FOG-$name header is missing." headers)
            }
            $found[$name] = $value
        }

        $keys = [System.Collections.Generic.List[string]]::new()
        foreach ($one in $Secret) {
            $text = if ($one -is [securestring]) { ConvertFrom-FgSecure $one } else { $one }
            # An empty secret is not a key.
            if ($null -eq $text -or ($text -is [string] -and -not $text)) { continue }
            if ($text -isnot [string]) { throw (Get-FgHookError 'A secret is not text.' secret) }
            $keys.Add($text)
        }
        if (-not $keys.Count) { throw (Get-FgHookError 'No secret was given.' secret) }

        if ($found.Timestamp -cnotmatch '^[0-9]+\z' -or
            [Math]::Abs([double]$Now - (ConvertTo-FgDouble $found.Timestamp)) -gt $Tolerance) {
            throw (Get-FgHookError 'The timestamp is outside the tolerance.' timestamp)
        }

        $signed = [byte[]]([System.Text.Encoding]::UTF8.GetBytes("$($found.Timestamp).$($found.Delivery).") + $body)
        $passed = $false
        foreach ($key in $keys) {
            $hash = [System.Security.Cryptography.HMACSHA256]::new([System.Text.Encoding]::UTF8.GetBytes($key))
            try { $expected = $hash.ComputeHash($signed) } finally { $hash.Dispose() }
            # Every pair is compared, so the time does not tell which one matched.
            foreach ($part in $found.Signature -split ',') {
                if ($part.Trim() -cnotmatch '^v1=([0-9a-fA-F]{64})\z') { continue }
                $hex = $Matches[1]
                $given = [byte[]]@(for ($i = 0; $i -lt 64; $i += 2) { [Convert]::ToByte($hex.Substring($i, 2), 16) })
                if (Test-FgSameByte $given $expected) { $passed = $true }
            }
        }
        if (-not $passed) { throw (Get-FgHookError 'No signature matches.' signature) }
        $delivery = $null
        if (-not (Read-FgJson @{ Text = [System.Text.Encoding]::UTF8.GetString($body) } ([ref]$delivery))) {
            throw (Get-FgHookError 'The signed body is not JSON.' body)
        }
    } catch {
        $failure = $_.Exception
        [void]$PSBoundParameters.Remove('Secret')
        Write-FgFailure $PSCmdlet $failure
    }
    $delivery
}

function Test-FgV2KnownEvent {
    <#
    .SYNOPSIS
    Whether the API document names the type of a webhook event.
    .DESCRIPTION
    A server that is newer than this module can send other types.
    .PARAMETER InputObject
    The event that Test-FgV2Webhook gave.
    .EXAMPLE
    Test-FgV2KnownEvent $delivery
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([bool])]
    param([Parameter(Mandatory, Position = 0, ValueFromPipeline)] [AllowNull()] $InputObject)
    process {
        $type = $null
        [void](Get-FgMember @{ Value = $InputObject }).TryGetValue('type', [ref]$type)
        $type -is [string] -and $script:Rules.eventTypes -ccontains $type
    }
}
