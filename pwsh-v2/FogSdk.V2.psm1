# MIT License
# Copyright (c) 2026 FOG Project
#
# Preview PowerShell client for the FOG Project API v2. Everything that sends is
# in core/. The functions of the resources are in generated/.

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'

# Windows PowerShell, on the .NET Framework.
$script:Desktop = $PSVersionTable.PSEdition -ne 'Core'
$script:OwnConnectTimeout = $script:Desktop
if ($script:Desktop) {
    # It is in the framework, but not loaded.
    [void][System.Reflection.Assembly]::Load(
        'System.Net.Http, Version=4.0.0.0, Culture=neutral, PublicKeyToken=b03f5f7f11d50a3a')
}

. $PSScriptRoot/generated/Rules.ps1
$script:Version = $script:Rules.version
. $PSScriptRoot/core/Json.ps1
. $PSScriptRoot/core/Check.ps1
. $PSScriptRoot/core/Redact.ps1
. $PSScriptRoot/core/Body.ps1
. $PSScriptRoot/core/Transport.ps1
. $PSScriptRoot/core/Credentials.ps1
. $PSScriptRoot/core/Connection.ps1
. $PSScriptRoot/core/Operations.ps1
. $PSScriptRoot/core/Webhooks.ps1
. $PSScriptRoot/generated/Cmdlets.ps1

# What the runspaces of this process share, for this version of the module. The
# error classes are among it: a class of another import would not be caught.
$domain = [System.AppDomain]::CurrentDomain
[System.Threading.Monitor]::Enter($domain)
try {
    $script:Store = $domain.GetData("FogSdk.V2 $script:Version")
    if (-not $script:Store) {
        $script:Store = @{
            Types  = @{}
            # What belongs to an object, such as a connection, until it is gone.
            Hidden = [System.Runtime.CompilerServices.ConditionalWeakTable[object, object]]::new()
        }
        foreach ($type in . $PSScriptRoot/core/Errors.ps1) { $script:Store.Types[$type.Name] = $type }
        $domain.SetData("FogSdk.V2 $script:Version", $script:Store)
        if ($script:Rules.preview -and -not $env:FOG_SDK_SILENCE_PREVIEW) {
            Write-Warning ('FogSdk.V2 is a preview. FOG API v2 can change. ' +
                'Set FOG_SDK_SILENCE_PREVIEW=1 to silence this.')
        }
    }
    # Import-Module does not export classes. A type accelerator makes their names
    # known in every script of the process.
    $accelerators = [psobject].Assembly.GetType('System.Management.Automation.TypeAccelerators')
    foreach ($type in $script:Store.Types.Values) {
        [void]$accelerators::Remove($type.Name)
        $accelerators::Add($type.Name, $type)
    }
} finally { [System.Threading.Monitor]::Exit($domain) }
$script:ErrorTypes = $script:Store.Types

# Completes the values the document names. The lists are open: any value can be
# given.
$script:Enums = $null
foreach ($parameter in $script:Completed.Keys) {
    Register-ArgumentCompleter -CommandName $script:Completed[$parameter] -ParameterName $parameter -ScriptBlock {
        param($CommandName, $ParameterName, $WordToComplete)
        if (-not $script:Enums) { . $PSScriptRoot/generated/Completions.ps1 }
        $word = $WordToComplete.Trim('''"'.ToCharArray())
        foreach ($value in $script:Enums[$script:CompletedBy[$CommandName][$ParameterName]]) {
            if ($value -and $value.StartsWith($word, 'OrdinalIgnoreCase')) {
                $text = if ($value -cmatch '^[A-Za-z_][\w-]*\z') { $value } else { "'$($value.Replace("'", "''"))'" }
                [System.Management.Automation.CompletionResult]::new($text, $value, 'ParameterValue', $value)
            }
        }
    }
}
