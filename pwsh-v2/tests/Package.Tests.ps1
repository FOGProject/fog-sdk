# MIT License
# Copyright (c) 2026 FOG Project

BeforeAll {
    . $PSScriptRoot/Common.ps1
    $script:Root = [System.IO.Path]::GetFullPath("$PSScriptRoot/..")
    $script:Manifest = Import-PowerShellDataFile $ModulePath
    $script:Functions = @(Get-Command -Module FogSdk.V2)
    $script:Files = @(Get-ChildItem $Root -Recurse -Include *.ps1, *.psm1, *.psd1)
    # What a function sends without a yes of Confirm-FgWrite: each send must be in
    # the body of an "if" that asks nothing else.
    $script:FindUnasked = {
        param($Tree)
        $asks = '^Confirm-FgWrite \$PSCmdlet \$PSBoundParameters '
        # The one function that reads too. It leaves first, when the answer is no.
        $guard = 'if ($Method -notin ''GET'', ''HEAD'', ''OPTIONS'' -and ' +
        '-not (Confirm-FgWrite $PSCmdlet $PSBoundParameters $Path $Method)) { return }'
        if ($Tree.Name -eq 'Invoke-FgV2Request' -and
            ($Tree.Body.EndBlock.Statements[0].Extent.Text -replace '\s+', ' ') -ceq $guard) { return }
        $sends = @($Tree.FindAll({
                    $args[0] -is [System.Management.Automation.Language.CommandAst] -and
                    $args[0].GetCommandName() -in 'Write-FgResource', 'Edit-FgResource', 'Send-FgCall', 'Invoke-FgCall'
                }, $true))
        if (-not $sends) { 'it sends nothing that is known' }
        foreach ($send in $sends) {
            $asked = $false
            for ($at = $send; $at.Parent; $at = $at.Parent) {
                if ($at.Parent -isnot [System.Management.Automation.Language.IfStatementAst]) { continue }
                foreach ($clause in $at.Parent.Clauses) {
                    if ([object]::ReferenceEquals($clause.Item2, $at) -and $clause.Item1.PipelineElements.Count -eq 1 -and
                        $clause.Item1.PipelineElements[0] -is [System.Management.Automation.Language.CommandAst] -and
                        $clause.Item1.Extent.Text -cmatch $asks) { $asked = $true }
                }
            }
            if (-not $asked) { $send.Extent.Text }
        }
    }
}

Describe 'the package' {
    It 'every rule of the contract has a test that names it' {
        $contract = [System.IO.File]::ReadAllText([System.IO.Path]::GetFullPath("$Root/../docs/v2-client-contract.md"))
        $rules = @([regex]::Matches($contract, '(?m)^- \*\*([A-Z]{2}-\d+)\*\*') | ForEach-Object { $_.Groups[1].Value })
        $rules.Count | Should -BeGreaterThan 40
        $tests = (Get-ChildItem "$PSScriptRoot/*.Tests.ps1" | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join "`n"
        $named = @([regex]::Matches($tests, "(?m)^\s*(?:It|Describe) '([A-Z]{2}-\d+)\b") | ForEach-Object { $_.Groups[1].Value })
        @($rules | Where-Object { $named -cnotcontains $_ }) | Should -BeNullOrEmpty
    }

    It 'PK-1 the version is its own, and is stable when the API is' {
        $preview = [bool](& $Module { $script:Rules.preview })
        $label = $Manifest.PrivateData.PSData['Prerelease']
        $Manifest.ModuleVersion | Should -Match '^\d+\.\d+\.\d+$'
        [bool]$label | Should -Be $preview
        $version = if ($label) { "$($Manifest.ModuleVersion)-$label" } else { $Manifest.ModuleVersion }
        & $Module { $script:Version } | Should -Be $version
    }

    It 'PK-2 the package text says preview while the API is one' {
        $preview = [bool](& $Module { $script:Rules.preview })
        $readme = [System.IO.File]::ReadAllText("$Root/README.md").Substring(0, 300)
        foreach ($text in $Manifest.Description, ($Manifest.PrivateData.PSData.Tags -join ' '), $readme) {
            $text -match 'preview' | Should -Be $preview
        }
    }

    It 'PK-2 the import says preview once while the API is one, and the variable silences it' {
        $once = if (& $Module { $script:Rules.preview }) { 1 } else { 0 }
        $shell = (Get-Process -Id $PID).Path
        $file = "$TestDrive/import.ps1"
        Set-Content $file "Import-Module '$ModulePath'; Import-Module '$ModulePath' -Force"
        try {
            foreach ($case in @{ Value = $null; Count = $once }, @{ Value = '0'; Count = 0 }) {
                $env:FOG_SDK_SILENCE_PREVIEW = $case.Value
                $said = & $shell -NoProfile -NonInteractive -File $file *>&1 | Out-String -Width 400
                [regex]::Matches($said, 'is a preview').Count | Should -Be $case.Count
            }
        } finally { $env:FOG_SDK_SILENCE_PREVIEW = '1' }
    }

    It 'PK-3 the types of the values are in the completion, and any other value can be given' {
        $complete = { param($Text) (TabExpansion2 $Text $Text.Length).CompletionMatches.CompletionText }
        & $complete 'New-FgV2Host -Name x -BiosExit gru' | Should -Contain 'grub'
        & $complete 'Get-FgV2Host -Fields na' | Should -Contain 'name'
        & $complete 'Get-FgV2Host -Sort ''-na' | Should -Contain "'-name'"
        foreach ($parameter in $Functions.Parameters.Values) {
            $parameter.Attributes | ForEach-Object { $_ | Should -Not -BeOfType ([System.Management.Automation.ValidateSetAttribute]) }
        }
    }

    It 'the manifest is valid, names every function, and names no other' {
        $null = Test-ModuleManifest $ModulePath
        $Manifest.CompatiblePSEditions -join ',' | Should -Be 'Desktop,Core'
        $Manifest.PowerShellVersion | Should -Be '5.1'
        Compare-Object $Manifest.FunctionsToExport $Functions.Name | Should -BeNullOrEmpty
        $Functions.Count | Should -BeGreaterThan 400
        ($Functions | Where-Object { $_.Name -cnotmatch '^[A-Z][a-z]+-FgV2[A-Z][A-Za-z0-9]*$' }) | Should -BeNullOrEmpty
    }

    It 'every name of the contract is there' {
        foreach ($name in 'Connect-FgV2Server', 'Invoke-FgV2Request', 'Test-FgV2Webhook', 'Test-FgV2KnownEvent', 'Get-FgV2Host',
            'New-FgV2Host', 'Set-FgV2Host', 'Update-FgV2Host', 'Edit-FgV2Host', 'Remove-FgV2Host', 'Invoke-FgV2HostStartTask') {
            $Functions.Name | Should -Contain $name
        }
        $known = { param($Name) (Get-Command $Name).Parameters.Keys }
        foreach ($name in 'BaseUrl', 'Token', 'ClientId', 'ClientSecret', 'Scope', 'CredentialProvider', 'TimeoutSeconds',
            'ConnectTimeoutSeconds', 'MaxRetries', 'CaCertificate', 'AppId', 'AllowHttp') {
            & $known Connect-FgV2Server | Should -Contain $name
        }
        foreach ($name in 'First', 'Filter', 'Fields', 'Sort', 'Limit', 'Cursor', 'ByPage', 'IfNoneMatch') {
            & $known Get-FgV2Host | Should -Contain $name
        }
        & $known Edit-FgV2Host | Should -Contain 'PreconditionRetries'
        & $known New-FgV2Host | Should -Contain 'NoIdempotencyKey'
        & $known Update-FgV2Host | Should -Contain 'IfMatch'
    }

    It 'every function has an approved verb, help with an example, and -Connection' {
        $approved = (Get-Verb).Verb
        foreach ($function in $Functions) {
            $approved | Should -Contain $function.Verb
            $text = $function.Definition
            foreach ($part in '.SYNOPSIS', '.DESCRIPTION', '.EXAMPLE') { $text.Contains($part) | Should -BeTrue -Because "$function $part" }
            if ($function.Name -notin 'Connect-FgV2Server', 'Get-FgV2Connection', 'Test-FgV2Webhook', 'Test-FgV2KnownEvent') {
                $function.Parameters.Keys | Should -Contain 'Connection' -Because $function.Name
            }
        }
        (Get-Help New-FgV2Host).Synopsis | Should -Not -BeNullOrEmpty
        (Get-Help New-FgV2Host).examples.example.code | Should -Match '^New-FgV2Host '
    }

    It 'every parameter of every function has help' {
        $common = [System.Management.Automation.Cmdlet]::CommonParameters + [System.Management.Automation.Cmdlet]::OptionalCommonParameters
        $missing = foreach ($function in $Functions) {
            $help = $function.ScriptBlock.Ast.GetHelpContent().Parameters
            foreach ($name in $function.Parameters.Keys) {
                if ($name -in $common) { continue }
                if (-not $help.ContainsKey($name.ToUpperInvariant()) -or -not $help[$name.ToUpperInvariant()].Trim()) { "$function -$name" }
            }
            # Help of a parameter that does not exist shows nowhere.
            foreach ($name in $help.Keys) { if (-not $function.Parameters.ContainsKey($name)) { "$function has no -$name" } }
        }
        $missing | Should -BeNullOrEmpty
        (Get-Help Remove-FgV2Host -Parameter IfMatch).description.Text | Should -Match 'ETag'
        (Get-Help Remove-FgV2Host -Parameter Id).pipelineInput | Should -Match 'ByPropertyName'
    }

    It 'every function that changes something on the server has -WhatIf, and Remove asks' {
        foreach ($function in $Functions) {
            $changes = $function.Verb -notin 'Get', 'Test', 'Connect', 'Disconnect'
            if ($changes) {
                $function.Parameters.ContainsKey('WhatIf') | Should -BeTrue -Because $function.Name
                # Not ShouldProcess itself, which does not see the preferences of the caller.
                $function.Definition | Should -Not -Match '\.ShouldProcess\(' -Because $function.Name
                & $FindUnasked $function.ScriptBlock.Ast | Should -BeNullOrEmpty -Because $function.Name
            }
            if ($function.Verb -eq 'Remove') { $function.Definition | Should -Match "ConfirmImpact = 'High'" -Because $function.Name }
        }
    }

    It 'the check of the writes finds one that <Name>' -ForEach @(
        @{ Name = 'ignores the answer'; Bad = $true; Body = '$null = Confirm-FgWrite $PSCmdlet $PSBoundParameters 1 2; Write-FgResource 1' }
        @{ Name = 'sends after the if'; Bad = $true; Body = 'if (Confirm-FgWrite $PSCmdlet $PSBoundParameters 1 2) { 1 }; Write-FgResource 1' }
        @{ Name = 'sends in the else'; Bad = $true; Body = 'if (Confirm-FgWrite $PSCmdlet $PSBoundParameters 1 2) { 1 } else { Write-FgResource 1 }' }
        @{ Name = 'turns the answer around'; Bad = $true; Body = 'if (-not (Confirm-FgWrite $PSCmdlet $PSBoundParameters 1 2)) { Write-FgResource 1 }' }
        @{ Name = 'adds another way in'; Bad = $true; Body = 'if ($x -or (Confirm-FgWrite $PSCmdlet $PSBoundParameters 1 2)) { Write-FgResource 1 }' }
        @{ Name = 'sends nothing the check knows'; Bad = $true; Body = 'if (Confirm-FgWrite $PSCmdlet $PSBoundParameters 1 2) { Write-New 1 }' }
        @{ Name = 'is right, and lets it pass'; Bad = $false; Body = 'if (Confirm-FgWrite $PSCmdlet $PSBoundParameters 1 2) { Write-FgResource 1 }' }
    ) {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput("function Test-One { $Body }", [ref]$null, [ref]$null)
        [bool](& $FindUnasked $tree.EndBlock.Statements[0]) | Should -Be $Bad
    }

    It 'every example can be parsed, and names parameters that exist' {
        foreach ($function in $Functions) {
            $example = [regex]::Match($function.Definition, '(?s)\.EXAMPLE\s+(.*?)\s*#>').Groups[1].Value
            $problems = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($example, [ref]$null, [ref]$problems)
            $problems | Should -BeNullOrEmpty -Because $example
            foreach ($call in $tree.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                $name = $call.GetCommandName()
                if ($name -notlike '*-FgV2*') { continue }
                foreach ($part in $call.CommandElements) {
                    if ($part -is [System.Management.Automation.Language.CommandParameterAst]) {
                        (Get-Command $name).Parameters.Keys | Should -Contain $part.ParameterName -Because $example
                    }
                }
            }
        }
    }

    It 'the examples of the README can be parsed, and name what exists' {
        $text = [System.IO.File]::ReadAllText("$Root/README.md")
        $blocks = [regex]::Matches($text, '(?s)```powershell\r?\n(.*?)```')
        $blocks.Count | Should -BeGreaterThan 5
        foreach ($block in $blocks) {
            $problems = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($block.Groups[1].Value, [ref]$null, [ref]$problems)
            $problems | Should -BeNullOrEmpty
            foreach ($call in $tree.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                $name = $call.GetCommandName()
                if ($name -notlike '*-FgV2*') { continue }
                $command = Get-Command $name -Module FogSdk.V2
                foreach ($part in $call.CommandElements) {
                    if ($part -is [System.Management.Automation.Language.CommandParameterAst]) {
                        $command.Parameters.Keys | Should -Contain $part.ParameterName
                    }
                }
            }
        }
    }

    It 'every source file has the license header, and only ASCII' {
        $Files.Count | Should -BeGreaterThan 20
        foreach ($file in $Files) {
            $text = [System.IO.File]::ReadAllText($file.FullName)
            $text | Should -Match '(?s)^.{0,120}# MIT License\r?\n# Copyright \(c\) 2026 FOG Project' -Because $file.Name
            # Windows PowerShell reads a file with no BOM in the ANSI code page.
            $text -cmatch '[^\x00-\x7f]' | Should -BeFalse -Because $file.Name
        }
    }

    It 'the module compiles nothing and loads nothing' {
        foreach ($file in $Files | Where-Object { $_.FullName -notmatch '[\\/]tests[\\/]' }) {
            $text = [System.IO.File]::ReadAllText($file.FullName)
            $text | Should -Not -Match 'Add-Type|LoadFrom|LoadFile|Reflection\.Emit|Invoke-Expression|Invoke-WebRequest|Invoke-RestMethod'
        }
        $Manifest.Keys | Should -Not -Contain 'RequiredModules'
        $Manifest.Keys | Should -Not -Contain 'RequiredAssemblies'
        Get-ChildItem $Root -Recurse -Include *.dll, *.exe, *.cs | Should -BeNullOrEmpty
    }

    It 'the core pipes nothing, as a module log keeps what goes through a pipeline' {
        foreach ($file in $Files | Where-Object { $_.FullName -match '[\\/]core[\\/]' }) {
            $problems = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$problems)
            $piped = $tree.FindAll({
                    $args[0] -is [System.Management.Automation.Language.PipelineAst] -and $args[0].PipelineElements.Count -gt 1
                }, $true)
            @($piped | ForEach-Object { "$($file.Name):$($_.Extent.StartLineNumber)" }) | Should -BeNullOrEmpty
        }
    }

    It 'the module passes the analyzer, with the rules for 5.1 and 7' {
        if (-not (Get-Module PSScriptAnalyzer -ListAvailable)) {
            Set-ItResult -Skipped -Because 'PSScriptAnalyzer is not installed'
            return
        }
        $found = Invoke-ScriptAnalyzer $Root -Recurse -Settings "$Root/PSScriptAnalyzerSettings.psd1"
        $found | ForEach-Object { "$($_.RuleName) $($_.ScriptName):$($_.Line) $($_.Message)" } | Should -BeNullOrEmpty
    }
}
