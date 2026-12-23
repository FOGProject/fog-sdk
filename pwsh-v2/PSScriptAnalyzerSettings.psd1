# MIT License
# Copyright (c) 2026 FOG Project

@{
    ExcludeRules = @(
        # Only private helpers are called by position.
        'PSAvoidUsingPositionalParameters'
        # The API document names the actions, such as CancelTasks.
        'PSUseSingularNouns'
        # A secret field takes a SecureString, and also text or $null: the API has both.
        'PSAvoidUsingPlainTextForPassword'
        # Confirm-FgWrite calls ShouldProcess for every function, and the rule does not
        # see it. A test checks that each function that changes something calls it.
        'PSShouldProcess'
    )
    Rules        = @{
        PSUseCompatibleSyntax   = @{
            Enable         = $true
            TargetVersions = @('5.1', '7.0')
        }
        PSUseCompatibleCommands = @{
            Enable         = $true
            TargetProfiles = @(
                # Windows PowerShell 5.1 on Windows Server 2019, and PowerShell 7 on Windows and Linux.
                'win-8_x64_10.0.17763.0_5.1.17763.316_x64_4.0.30319.42000_framework'
                'win-8_x64_10.0.17763.0_7.0.0_x64_3.1.2_core'
                'ubuntu_x64_18.04_7.0.0_x64_3.1.2_core'
            )
            # Pester gives most of these. The lists of the profiles miss TabExpansion2 and
            # Get-Verb, which Windows PowerShell has as functions.
            IgnoreCommands = @(
                'TabExpansion2', 'Get-Verb',
                'Describe', 'Context', 'It', 'Should', 'Mock', 'BeforeAll', 'BeforeEach', 'BeforeDiscovery', 'AfterAll',
                'AfterEach', 'Set-ItResult', 'Invoke-ScriptAnalyzer'
            )
        }
    }
}
