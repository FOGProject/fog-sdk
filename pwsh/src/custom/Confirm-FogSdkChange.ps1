# ShouldProcess with the $WhatIfPreference and $ConfirmPreference of the caller.
#
# A function in a module sees only the global preferences, not the ones that a
# script or a function of the caller sets. ShouldProcess reads them from the
# scope that calls it, so they are set here. An explicit -WhatIf or -Confirm wins.

function Confirm-FogSdkChange {
    [FogSdk.DoNotExport()]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Management.Automation.PSCmdlet]$Cmdlet,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Bound,
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][string]$Action
    )
    process {
        # In the built module the caller is the generated proxy of the same name.
        # Its own caller is the user.
        $user = $Cmdlet
        $outer = $Cmdlet.GetVariableValue('PSCmdlet')
        if ($outer -is [System.Management.Automation.PSCmdlet] -and
            $outer.MyInvocation.MyCommand.Name -eq $Cmdlet.MyInvocation.MyCommand.Name) { $user = $outer }

        if (-not $Bound.ContainsKey('WhatIf')) { $WhatIfPreference = $user.GetVariableValue('WhatIfPreference') }
        if (-not $Bound.ContainsKey('Confirm')) { $ConfirmPreference = $user.GetVariableValue('ConfirmPreference') }
        $Cmdlet.ShouldProcess($Target, $Action)
    }
}
