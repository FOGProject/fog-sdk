# MIT License
# Copyright (c) 2026 FOG Project
#
# Runs the module against the scratch FOG of ci/scratch-fog. It creates and
# deletes hosts, so it refuses a server that is not on loopback.
#
# FOG_SCRATCH_ENV names the scratch.env file. Default: ci/scratch-fog/.work.

Describe 'a scratch FOG' -Tag Live {
    BeforeAll {
        . $PSScriptRoot/Common.ps1
        Import-Module $ModulePath -Force
        $file = if ($env:FOG_SCRATCH_ENV) { $env:FOG_SCRATCH_ENV } else { "$PSScriptRoot/../../ci/scratch-fog/.work/scratch.env" }
        $script:Env = @{}
        foreach ($line in Get-Content $file) {
            $name, $value = $line -split '=', 2
            if ($value) { $Env[$name] = $value }
        }
        ([uri]$Env.FOG_URL).Host | Should -BeIn '127.0.0.1', '[::1]', 'localhost'
        $script:Common = @{ BaseUrl = $Env.FOG_URL; CaCertificate = (Get-Content $Env.FOG_CA -Raw) }
        $script:ByToken = Connect-FgV2Server @Common -Token (ConvertTo-Secret $Env.FOG_TOKEN)
        $script:ByClient = Connect-FgV2Server @Common -ClientId $Env.FOG_OAUTH_CLIENT_ID `
            -ClientSecret (ConvertTo-Secret $Env.FOG_OAUTH_CLIENT_SECRET)
        function Get-Name { param($Prefix) "$Prefix$([guid]::NewGuid().ToString('N').Substring(0, 8))" }
    }

    AfterAll { Import-Module $ModulePath -Force }

    It 'creates, reads, changes and deletes a host with <_>' -ForEach 'a token', 'client credentials' {
        $connection = if ($_ -eq 'a token') { $ByToken } else { $ByClient }
        $made = New-FgV2Host -Name (Get-Name 'ps') -Connection $connection
        $id = $made.id
        try {
            $read = Get-FgV2Host -Id $id -Connection $connection
            $read.ETag | Should -Not -BeNullOrEmpty
            $null = Update-FgV2Host -Id $id -Description one -IfMatch $read.ETag -Connection $connection
            $stale = Get-Raised { Update-FgV2Host -Id $id -Description two -IfMatch $read.ETag -Connection $connection }
            $stale.Exception.GetType().Name | Should -Be 'FogPreconditionFailedError'
            $saved = Edit-FgV2Host -Id $id -Change { param($current) @{ description = "$($current.description)!" } } `
                -Connection $connection
            $saved.description | Should -Be 'one!'
            Remove-FgV2Host -Id $id -Connection $connection -Confirm:$false
            $gone = Get-Raised { Get-FgV2Host -Id $id -Connection $connection }
            $gone.Exception.GetType().Name | Should -Be 'FogNotFoundError'
            $gone.Exception.RequestId | Should -Not -BeNullOrEmpty
        } finally {
            try { Remove-FgV2Host -Id $id -Connection $ByToken -Confirm:$false } catch { Write-Verbose "$_" }
        }
    }

    It 'reads every cursor page of a list' {
        $prefix = Get-Name 'pl'
        $ids = @()
        try {
            foreach ($n in 0..4) { $ids += (New-FgV2Host -Name "$prefix-$n" -Connection $ByToken).id }
            $seen = @(Get-FgV2Host -Filter @{ name = @{ like = "$prefix*" } } -Sort name -Limit 2 -Connection $ByToken)
            $seen.id -join ',' | Should -Be ($ids -join ',')
        } finally {
            foreach ($id in $ids) { Remove-FgV2Host -Id $id -Connection $ByToken -Confirm:$false }
        }
    }

    It 'makes one host for two POSTs with one key' {
        $name = Get-Name 'pk'
        $key = [guid]::NewGuid().ToString()
        $first = New-FgV2Host -Name $name -IdempotencyKey $key -Connection $ByToken
        try {
            (New-FgV2Host -Name $name -IdempotencyKey $key -Connection $ByToken).id | Should -Be $first.id
        } finally { Remove-FgV2Host -Id $first.id -Connection $ByToken -Confirm:$false }
    }

    It 'gives each refusal of FOG its class' {
        $wrong = Connect-FgV2Server @Common -Token (ConvertTo-Secret "fog_$('0' * 40)")
        (Get-Raised { Get-FgV2Host -Id 1 -Connection $wrong }).Exception.GetType().Name | Should -Be 'FogAuthenticationError'
        $invalid = (Get-Raised { New-FgV2Host -Name '' -Connection $ByToken }).Exception
        $invalid.GetType().Name | Should -Be 'FogValidationError'
        $invalid.Errors | Should -Not -BeNullOrEmpty
    }

    It 'refuses the certificate without the CA' {
        $bare = Connect-FgV2Server $Env.FOG_URL -Token (ConvertTo-Secret $Env.FOG_TOKEN) -MaxRetries 0
        (Get-Raised { Get-FgV2Host -Id 1 -Connection $bare }).Exception.GetType().Name | Should -Be 'FogConnectionError'
    }

    It 'makes a webhook, rotates its secret and deletes it' {
        $made = New-FgV2Webhook -Name (Get-Name 'pw') -Url 'https://example.com/in' -Connection $ByToken
        try {
            $made.apiVersion | Should -Be 'v2'
            $made.secret | Should -Not -BeNullOrEmpty
            $rotated = Invoke-FgV2WebhookRotateSecret -Id $made.id -Connection $ByToken -Confirm:$false
            $rotated.secret | Should -Not -BeNullOrEmpty
            $rotated.secret | Should -Not -Be $made.secret
        } finally { Remove-FgV2Webhook -Id $made.id -Connection $ByToken -Confirm:$false }
        (Get-Raised { Get-FgV2Webhook -Id $made.id -Connection $ByToken }).Exception.GetType().Name | Should -Be 'FogNotFoundError'
    }

    It 'makes and deletes an agent token' {
        $made = New-FgV2AgentToken -Name (Get-Name 'pa') -ExpiresTime ([datetime]::UtcNow.AddHours(1).ToString('o')) `
            -Connection $ByToken
        try {
            $made.token | Should -Not -BeNullOrEmpty
        } finally { Remove-FgV2AgentToken -Id $made.id -Connection $ByToken -Confirm:$false }
        @(Get-FgV2AgentToken -Connection $ByToken).id | Should -Not -Contain $made.id
    }
}
