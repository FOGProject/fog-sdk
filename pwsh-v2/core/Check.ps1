# MIT License
# Copyright (c) 2026 FOG Project
#
# Errors, and checks on what a caller gives. The patterns use -cmatch: -match
# ignores letter case, and then [a-z] matches more than ASCII.

# Makes an error. Its class is one name of ER-4.
function Get-FgError {
    param([string] $Message, [string] $Class = 'FogError', $Cause = $null, [hashtable] $Member = @{})
    $made = $script:ErrorTypes[$Class]::new($Message, $Cause)
    foreach ($name in $Member.Keys) { $made.$name = $Member[$name] }
    $made
}

# A copy, for an error that several calls share: each has its own key.
function Copy-FgError {
    param($Failure, [string] $More = '')
    $class = $Failure.GetType().Name
    if (-not $script:ErrorTypes.ContainsKey($class)) { return $Failure }
    $member = @{}
    if ($Failure -is $script:ErrorTypes.FogApiError) {
        foreach ($name in 'Status', 'Code', 'Title', 'Detail', 'Errors', 'RequestId', 'RetryAfter', 'Headers', 'Body') {
            $member[$name] = $Failure.$name
        }
    }
    Get-FgError ($Failure.Message + $More) $class $Failure.InnerException $member
}

function Get-FgClosedError {
    Get-FgError 'The connection is closed. Connect again with Connect-FgV2Server.'
}

# Ends the function of the user with the error. A failure that is not ours
# becomes the cause of a FogError.
function Write-FgFailure {
    param($Cmdlet, $Failure)
    if ($Failure -isnot $script:ErrorTypes.FogError) {
        $Failure = Get-FgError 'The call failed.' FogError $Failure
    }
    $class = $Failure.GetType().Name
    $id = $class
    if ($Failure -is $script:ErrorTypes.FogApiError -and $Failure.Code) { $id = "${class}:$($Failure.Code)" }
    $category = switch ($class) {
        'FogAuthenticationError' { 'AuthenticationError' }
        'FogConnectionError' { 'ConnectionError' }
        'FogNotFoundError' { 'ObjectNotFound' }
        'FogPermissionError' { 'PermissionDenied' }
        'FogTimeoutError' { 'OperationTimeout' }
        'FogValidationError' { 'InvalidData' }
        'FogError' { 'InvalidArgument' }
        default { 'InvalidResult' }
    }
    $Cmdlet.ThrowTerminatingError([System.Management.Automation.ErrorRecord]::new($Failure, $id, $category, $null))
}

# ShouldProcess of the function of the user, with the preferences of its caller. A
# function of a module sees only the global ones. ShouldProcess reads them from
# the scope that calls it, which is this one. A switch that was given wins.
function Confirm-FgWrite {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', '')]
    param($Cmdlet, [System.Collections.IDictionary] $Bound, [string] $Target, [string] $Action)
    if (-not $Bound.ContainsKey('WhatIf')) { $WhatIfPreference = $Cmdlet.GetVariableValue('WhatIfPreference') }
    if (-not $Bound.ContainsKey('Confirm')) { $ConfirmPreference = $Cmdlet.GetVariableValue('ConfirmPreference') }
    $Cmdlet.ShouldProcess($Target, $Action)
}

function Test-FgWhole {
    # Whether it is a whole number of an integer type. 5.0 and '5' are not.
    param($Value)
    (Test-FgNumber $Value) -and $Value -isnot [double] -and $Value -isnot [single] -and $Value -isnot [decimal]
}

function Assert-FgTimeout {
    param([string] $Name, $Value)
    $longest = $script:Rules.maxTimeoutSeconds
    if (-not (Test-FgNumber $Value) -or $Value -le 0 -or $Value -gt $longest) {
        throw (Get-FgError "-$Name must be a number above 0 and at most $longest seconds.")
    }
}

function Assert-FgCount {
    param([string] $Name, $Value)
    if (-not (Test-FgWhole $Value) -or $Value -lt 0 -or $Value -gt [int]::MaxValue) {
        throw (Get-FgError "-$Name must be a whole number that is 0 or more.")
    }
}

function Assert-FgKey {
    # The server reads an empty key as none, so a retry would repeat the work.
    param($Value)
    $longest = $script:Rules.maxIdempotencyKeyLength
    if ($Value -isnot [string] -or $Value.Length -gt $longest -or
        $Value -cnotmatch '^[\x21-\x7e]([\x20-\x7e]*[\x21-\x7e])?\z') {
        throw (Get-FgError ("The idempotency key must be 1 to $longest printable ASCII characters, with no space at " +
                'either end. -NoIdempotencyKey sends none.'))
    }
}

# Sets a header to $Source.Value. No message ever repeats the value.
function Add-FgHeader {
    [System.Diagnostics.DebuggerHidden()]
    param($Headers, $Name, [hashtable] $Source)
    $value = $Source.Value
    if ($Name -is [string] -and $Name -cmatch '^[!#$%&''*+.^_`|~0-9A-Za-z-]+\z' -and $Value -is [string]) {
        $trimmed = $Value.Trim(" `t".ToCharArray())
        if ($trimmed -cmatch '^[\t\x20-\x7e]*\z') {
            $Headers[$Name] = $trimmed
            return
        }
    }
    $shown = [string]$Name -creplace '[^0-9A-Za-z_-]', '?'
    throw (Get-FgError "The value or the name of the header '$shown' is not valid.")
}

# The text of a SecureString.
function ConvertFrom-FgSecure {
    [System.Diagnostics.DebuggerHidden()]
    param([securestring] $Value)
    [System.Net.NetworkCredential]::new('', $Value).Password
}
