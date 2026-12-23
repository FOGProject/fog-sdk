# MIT License
# Copyright (c) 2026 FOG Project
#
# Tokens. Several runspaces can use one connection, so what a credential holds
# is read and changed under a lock on it.
#
# A token request belongs to nobody. Whoever waits for it moves it on, so a
# caller that stops does not stop it for the others.
#
# A module log keeps every argument and all that goes through a pipeline. So a
# secret is an argument only inside a hashtable, and nothing here is piped.

# How many tokens a credential remembers, for the errors to hide.
$script:KeptTokens = 8

function Get-FgNewCredential {
    param([string] $Kind)
    @{
        # Token, Client or Provider.
        Kind       = $Kind
        Token      = $null
        ClientId   = $null
        Secret     = $null
        Scope      = $null
        # The Basic value that is made from the id and the secret.
        Basic      = $null
        Provider   = $null
        Runspace   = $null
        # What the last token request sent that no answer must show.
        Posted     = @()
        # The last tokens it gave.
        Given      = @()
        # The token to use: Token, RefreshAt and ExpiresAt.
        Issued     = $null
        # The token request that runs, and whether it is an early refresh.
        Pending    = $null
        # The refusal of this client, and when it can ask again.
        Refusal    = $null
        AskAgainAt = 0
    }
}

function Get-FgHeldSecret {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Holder)
    $Holder.Token
    $Holder.Secret
    $Holder.Basic
    $Holder.Posted
    $Holder.Given
}

# Keeps $Source.Token among the last ones that the credential gave.
function Save-FgGivenToken {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Holder, [hashtable] $Source)
    $all = @($Holder.Given; $Source.Token)
    $Holder.Given = @($all[[Math]::Max(0, $all.Count - $script:KeptTokens)..($all.Count - 1)])
}

# Gives @{ Token } for one attempt, or @{ Failure }. $Call.Rejected is the token
# this call saw refused.
function Get-FgToken {
    [System.Diagnostics.DebuggerHidden()]
    param($State, [hashtable] $Call)
    $remembered = $State.Refused
    $given = switch ($State.Credential.Kind) {
        'Token' { @{ Token = $State.Credential.Token } }
        'Client' { Get-FgClientToken $State $Call }
        'Provider' { Get-FgProvidedToken $State $Call }
    }
    if ($given['Failure']) {
        # Many calls can share this error, and each has its own key.
        return @{ Failure = Copy-FgError $given.Failure }
    }
    if ($given.Token -isnot [string] -or $given.Token -cnotmatch '^[\x21-\x7e]+\z') {
        return @{ Failure = Get-FgError 'The credential gave a token that cannot go in a header.' }
    }
    $State.Given = $given.Token
    # Another call can have remembered a newer refusal by now. That one stays.
    if ($given.Token -cne $remembered -and $State.Refused -ceq $remembered) { $State.Refused = $null }
    $given
}

function Get-FgClientToken {
    [System.Diagnostics.DebuggerHidden()]
    param($State, [hashtable] $Call)
    $own = $State.Credential
    while ($true) {
        $mine = $false
        [System.Threading.Monitor]::Enter($own)
        try {
            # A late refusal of an older token does not throw the new one away.
            $refused = if ($null -ne $State.Refused) { $State.Refused } else { $Call.Rejected }
            if ($own.Issued -and $own.Issued.Token -ceq $refused) { $own.Issued = $null }
            $now = & $script:Clock.Now
            $held = $own.Issued
            if ($held -and $now -ge $held.ExpiresAt) { $held = $null }
            if ($held -and $now -lt $held.RefreshAt) { return @{ Token = $held.Token } }
            if ($own.Refusal -and $now -lt $own.AskAgainAt) { return @{ Failure = $own.Refusal } }
            if (-not $own.Pending) {
                $form = 'grant_type=client_credentials'
                if ($null -ne $own.Scope) { $form += "&scope=$([System.Net.WebUtility]::UrlEncode($own.Scope))" }
                # An early refresh is one quick attempt.
                $own.Pending = Get-FgTokenRequest $State $(if ($held) { 0 } else { $State.MaxRetries }) @{
                    Url     = $State.TokenUrl
                    Headers = @{
                        'Authorization' = "Basic $($own.Basic)"
                        'Content-Type'  = 'application/x-www-form-urlencoded'
                        'Accept'        = 'application/json'
                    }
                    Body    = $form
                }
                $own.Pending.Early = [bool]$held
                $own.Pending.AskedAt = $now
                $mine = $true
            }
            $request = $own.Pending
            # Its caller can have stopped, and nobody read how it ended.
            # Under its lock: another caller can be reading the end just now.
            [System.Threading.Monitor]::Enter($request)
            try {
                $ended = -not $mine -and (Test-FgTokenRequestEnded $State $request)
                $attempt = $request.Attempt
            } finally { [System.Threading.Monitor]::Exit($request) }
        } finally { [System.Threading.Monitor]::Exit($own) }
        # Another caller is refreshing early, and only that one waits.
        if ($held -and -not $mine -and -not $ended) { return @{ Token = $held.Token } }
        Wait-FgTokenRequest $State $request
        Complete-FgClientToken $State $request
        if ($request.Token) {
            # The caller that asked can have stopped long ago, and the token has
            # expired since. A token this call asked for is used in any case.
            if ($mine -or (& $script:Clock.Now) -lt $request.ExpiresAt) { return @{ Token = $request.Token } }
            continue
        }
        # The end of an old request is not the answer to this call.
        if ($ended -and $request.Attempt -eq $attempt -and -not $State.Closed) { continue }
        # After an early refresh the held token is used if it is still valid. If
        # not, this caller asks under the full retry rules.
        if (-not $request.Early -or $State.Closed) { return @{ Failure = $request.Failure } }
    }
}

# Whether the attempt of a token request is over, read by a caller or not.
function Test-FgTokenRequestEnded {
    [System.Diagnostics.DebuggerHidden()]
    param($State, [hashtable] $Request)
    $running = $Request.Running
    if ($Request.Done -or -not $running) { return $Request.Done }
    if ($running.Failure -or $running.Cancel.IsCancellationRequested) { return $true }
    if (-not $running.Probe) { return Test-FgAttempt $State $running }
    # A connection that is open goes on to send the request.
    if ($running.Task.IsCompleted) { return $running.Task.Status -ne 'RanToCompletion' }
    $running.Watch.Elapsed.TotalSeconds -ge $State.ConnectTimeout
}

# Keeps what a token request of ClientCredentials gave. The first caller that
# sees the end does it.
function Complete-FgClientToken {
    [System.Diagnostics.DebuggerHidden()]
    param($State, [hashtable] $Request)
    $own = $State.Credential
    [System.Threading.Monitor]::Enter($own)
    try {
        if (-not [object]::ReferenceEquals($own.Pending, $Request)) { return }
        $own.Pending = $null
        $rules = $script:Rules.auth
        $now = & $script:Clock.Now
        $again = $now + $rules.refreshFailureSeconds
        if (-not $Request.Failure) {
            $data = $null
            $token = $null
            $given = $null
            if (Read-FgJson $Request.Answer ([ref]$data)) {
                $members = Get-FgMember @{ Value = $data }
                [void]$members.TryGetValue('access_token', [ref]$token)
                [void]$members.TryGetValue('expires_in', [ref]$given)
            }
            if ($token -is [string] -and $token) {
                $lifetime = [double]::PositiveInfinity
                # Some servers write the number as a string.
                if (Test-FgNumber $given) { $lifetime = [double]$given }
                elseif ($given -is [string] -and $given -cmatch '^[0-9]+(\.[0-9]+)?\z') {
                    $lifetime = ConvertTo-FgDouble $given
                }
                # Without the cast, PowerShell takes the Min() of whole numbers.
                $margin = [Math]::Min([double]$rules.refreshEarlySeconds, $lifetime * $rules.refreshEarlyFraction)
                if ([double]::IsInfinity($lifetime)) { $margin = 0 }
                $own.Issued = @{
                    Token     = $token
                    RefreshAt = $Request.AskedAt + $lifetime - $margin
                    ExpiresAt = $Request.AskedAt + $lifetime
                }
                Save-FgGivenToken $own $own.Issued
                $Request.Token = $token
                $Request.ExpiresAt = $own.Issued.ExpiresAt
                return
            }
            # The body is not kept: it may hold a token under another name.
            $title = 'The token answer has no access_token.'
            $Request.Failure = Get-FgError "$($Request.Answer.Status): $title" FogApiError $null @{
                Status = $Request.Answer.Status
                Code = ''
                Title = $title
                Detail = ''
                Errors = @()
                RequestId = $Request.Answer.Headers['FOG-Request-Id']
                Headers = @{}
                Body = ''
            }
        }
        if ($own.Issued) { $own.Issued.RefreshAt = $again }
        if ($Request.Failure -is $script:ErrorTypes.FogApiError -and
            $rules.rejectedClientErrors -ccontains $Request.Failure.Code) {
            # Asking again counts toward the server's lockout.
            $own.Refusal = $Request.Failure
            $own.AskAgainAt = $again
        }
    } finally { [System.Threading.Monitor]::Exit($own) }
}

# A token request that has not started. It is safe to repeat, so it is retried
# without a key. $Post holds Url, Headers and Body.
function Get-FgTokenRequest {
    [System.Diagnostics.DebuggerHidden()]
    param($State, $Retries, [hashtable] $Post)
    $headers = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)
    $headers['User-Agent'] = $State.UserAgent
    foreach ($entry in $Post.Headers.GetEnumerator()) { Add-FgHeader $headers $entry.Key @{ Value = $entry.Value } }
    $State.Credential.Posted = @(Get-FgSentSecret @{ Authorization = $headers['Authorization']; Body = $Post.Body })
    @{
        Message = @{
            Method  = 'POST'
            Url     = $Post.Url
            Headers = $headers
            Content = [System.Text.Encoding]::UTF8.GetBytes($Post.Body)
        }
        Retries = $Retries
        Attempt = 0
        Running = $null
        # The seconds to wait before the next attempt starts.
        Wait    = 0
        Done    = $false
        Answer  = $null
        Failure = $null
        Early   = $false
        AskedAt = 0
        Token   = $null
        ExpiresAt = 0
    }
}

# What a token request sent that its answer must not show.
function Get-FgSentSecret {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Sent)
    if ($Sent.Authorization) {
        $scheme, $value = $Sent.Authorization -split ' ', 2
        $Sent.Authorization
        $value
        if ($scheme -eq 'Basic') {
            $pair = try { [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($value)) } catch { '' }
            $password = $pair.Substring($pair.IndexOf(':') + 1)
            $password
            [System.Net.WebUtility]::UrlDecode($password)
        }
    }
    foreach ($field in $Sent.Body -split '&') {
        $name, $value = $field -split '=', 2
        if ([System.Net.WebUtility]::UrlDecode($name) -cin 'client_secret', 'refresh_token', 'assertion') {
            [System.Net.WebUtility]::UrlDecode($value)
        }
    }
}

# Moves a token request on until it ends. Several callers can do it at once.
function Wait-FgTokenRequest {
    [System.Diagnostics.DebuggerHidden()]
    param($State, [hashtable] $Request)
    while ($true) {
        [System.Threading.Monitor]::Enter($Request)
        try {
            if ($Request.Done) { return }
            if (-not $Request.Running -and -not $Request.Wait) {
                $Request.Running = Start-FgAttempt $State $Request.Message $State.Timeout
            }
            if ($Request.Running -and (Test-FgAttempt $State $Request.Running)) {
                Step-FgTokenRequest $State $Request
                continue
            }
            $running = $Request.Running
            $number = $Request.Attempt
            $wait = $Request.Wait
        } finally { [System.Threading.Monitor]::Exit($Request) }
        if ($running) {
            Wait-FgAttempt $running
            continue
        }
        & $script:Clock.Sleep $wait $State
        [System.Threading.Monitor]::Enter($Request)
        # Another caller can have waited, and started the attempt already.
        try { if ($Request.Attempt -eq $number) { $Request.Wait = 0 } }
        finally { [System.Threading.Monitor]::Exit($Request) }
    }
}

# Reads the answer of an attempt that ended: the end, or a wait for the next one.
function Step-FgTokenRequest {
    [System.Diagnostics.DebuggerHidden()]
    param($State, [hashtable] $Request)
    $answer = Receive-FgAnswer $State $Request.Running
    $Request.Running = $null
    $failure = $answer.Failure
    $final = $false
    if ($failure) {
        $final = [bool]$answer['Redirect']
    } elseif ($answer.Status -eq 200) {
        # RFC 6749 section 5.1: a success is a 200.
        $Request.Answer = $answer
        $Request.Done = $true
        return
    } else {
        # The body of another success is not kept: it may hold a token.
        if ($answer.Status -lt 300) { $answer.Text = '' }
        $vault = @{ Secrets = @(Get-FgHeldSecret $State.Credential) }
        $failure = Get-FgApiError $answer $vault -TokenEndpoint
        $final = $script:Rules.auth.rejectedClientErrors -ccontains $failure.Code
    }
    $wait = if ($final) { $null } else { Get-FgRetryWait $failure $Request.Attempt $Request.Retries }
    if ($null -eq $wait) {
        $Request.Failure = $failure
        $Request.Done = $true
        return
    }
    $Request.Attempt += 1
    $Request.Wait = $wait
}

# Calls the script block of -CredentialProvider.
function Get-FgProvidedToken {
    [System.Diagnostics.DebuggerHidden()]
    param($State, [hashtable] $Call)
    $own = $State.Credential
    if ($own.Runspace -ne [runspace]::DefaultRunspace.InstanceId) {
        # A script block runs in the runspace that made it, which waits for this one.
        return @{ Failure = Get-FgError ('A connection with -CredentialProvider works only in the runspace that made it. ' +
                'Connect again in this one.') }
    }
    $context = Get-FgTokenContext $State $Call
    $given = $null
    try {
        $given = @(& $own.Provider $context)
    } catch {
        # An exception that crosses a method of the context comes wrapped.
        for ($cause = $_.Exception; $cause; $cause = $cause.InnerException) {
            if ($cause -is $script:ErrorTypes.FogError) { return @{ Failure = $cause } }
        }
        return @{ Failure = Get-FgError 'The credential failed.' FogError $_.Exception }
    }
    if ($given.Count -ne 1) { return @{ Failure = Get-FgError 'The credential must give one token.' } }
    $token = $given[0]
    if ($token -is [securestring]) { $token = ConvertFrom-FgSecure $token }
    if ($token -is [string]) {
        # A string that a cmdlet wrote can carry more than its text.
        $token = [string]$token
        if ($own.Given -cnotcontains $token) { Save-FgGivenToken $own @{ Token = $token } }
    }
    @{ Token = $token }
}

# What the script block gets. The tokens are behind methods, so the object can
# be shown.
function Get-FgTokenContext {
    param($State, [hashtable] $Call)
    $context = [pscustomobject]@{ PSTypeName = 'FogSdk.V2.TokenContext'; TokenUrl = $State.TokenUrl }
    $script:Store.Hidden.Add($context, @{ State = $State; Call = $Call })
    # The token the server refused last, or $null. Read it when it is used: the
    # server can refuse a token while the script block waits.
    $context.PSObject.Methods.Add([psscriptmethod]::new('GetRejectedToken', {
                $own = Get-FgHidden $this
                if ($null -ne $own.State.Refused) { $own.State.Refused } else { $own.Call.Rejected }
            }))
    # Post(url, headers, body) is one POST with the trust, the timeout, the user
    # agent and the retry rules of the connection.
    $context.PSObject.Methods.Add([psscriptmethod]::new('Post', {
                # No type on $Headers: the error of PowerShell would show the value.
                param([string] $Url, $Headers, [string] $Body)
                if ($Headers -isnot [System.Collections.IDictionary]) {
                    throw (Get-FgError 'The headers of Post() must be a hashtable.')
                }
                $own = Get-FgHidden $this
                Invoke-FgTokenPost $own.State @{ Url = $Url; Headers = $Headers; Body = $Body }
            }))
    $context
}

function Invoke-FgTokenPost {
    [System.Diagnostics.DebuggerHidden()]
    param($State, [hashtable] $Post)
    $request = Get-FgTokenRequest $State $State.MaxRetries $Post
    try { Wait-FgTokenRequest $State $request }
    finally { if ($request.Running) { Clear-FgAttempt $request.Running } }
    $failure = $request.Failure
    if ($failure -and $failure -isnot $script:ErrorTypes.FogApiError) { throw $failure }
    $answer = if ($failure) { @{ Status = $failure.Status; Headers = $failure.Headers; Text = $failure.Body } }
    else { $request.Answer }
    $shown = [pscustomobject]@{
        PSTypeName = 'FogSdk.V2.TokenAnswer'
        Status     = $answer.Status
        Headers    = $answer.Headers
        # The error of an answer that is no success, with the secrets removed.
        Error      = $failure
    }
    $script:Store.Hidden.Add($shown, @{ Text = $answer.Text })
    $shown.PSObject.Methods.Add([psscriptmethod]::new('GetText', { (Get-FgHidden $this).Text }))
    $shown
}
