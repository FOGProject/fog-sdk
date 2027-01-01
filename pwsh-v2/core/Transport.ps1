# MIT License
# Copyright (c) 2026 FOG Project
#
# One request: attempts, timeouts, retries and errors. The waits are short
# steps, so Ctrl+C stops them.

# The time, the waits and the random part of a wait. Tests replace them.
$script:Clock = @{
    Now    = { [System.DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0 }
    # Ends early when the connection closes.
    Sleep  = {
        param($Seconds, $State)
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        while (-not $State.Closed) {
            $left = $Seconds * 1000 - $watch.Elapsed.TotalMilliseconds
            if ($left -le 0) { return }
            [System.Threading.Thread]::Sleep([int][Math]::Ceiling([Math]::Min($left, 50)))
        }
    }
    Random = { $script:Dice.NextDouble() }
}
$script:Dice = [System.Random]::new()

# The URL a path gives, only if it stays under /api/v2/.
function Resolve-FgTarget {
    param($State, $Path)
    # A server may decode %2f, %5c and %00 into a separator or an end.
    if ($Path -isnot [string] -or $Path -cnotmatch '^/(?!/)' -or
        $Path -cmatch '[\x00-\x1f\x7f-\x9f\\?#]|%(2[fF]|5[cC]|00)') {
        throw (Get-FgError ('A path starts with one "/" and holds no control character, backslash, query, fragment, ' +
                '%2f, %5c or %00.'))
    }
    # .NET resolves "." and "..", and a server also reads %2e as a dot.
    $target = $null
    if (-not [uri]::TryCreate("$($State.Root)/api/v2$($Path -creplace '%2[eE]', '.')", 'Absolute', [ref]$target)) {
        throw (Get-FgError 'The path cannot be part of a URL.')
    }
    if (-not $target.AbsoluteUri.StartsWith("$($State.Root)/api/v2/", 'Ordinal')) {
        throw (Get-FgError 'The path leaves /api/v2/.')
    }
    $target.AbsoluteUri
}

# Why a request got no answer, as one word. The text of .NET is not kept, nor
# the exception that holds it: it can repeat a line of the answer, and a broken
# server can echo the token there. In a hashtable, as an argument shows its text.
function Get-FgReason {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Source)
    $reason = 'no reason was given'
    for ($one = $Source.Cause; $one; $one = $one.InnerException) {
        if ($one -is [System.Net.Sockets.SocketException]) { return "$($one.SocketErrorCode)" }
        if ($one -is [System.AggregateException]) { continue }
        $reason = if ($one -is [System.Net.WebException]) { "$($one.Status)" } else { $one.GetType().Name }
    }
    $reason
}

# Starts one attempt. $Message holds Method, Url, Headers and Content.
function Start-FgAttempt {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param($State, [hashtable] $Message, $Timeout)
    $attempt = @{
        Message = $Message
        Timeout = $Timeout
        Task    = $null
        Failure = $null
        # The answer: its head, the stream of its body and what was read of it.
        Response = $null
        Stream  = $null
        Buffer  = $null
        Body    = $null
        Whole   = $false
        Cut     = $null
        # The connection of its own that Windows PowerShell tries first.
        Probe   = $null
        Watch   = [System.Diagnostics.Stopwatch]::StartNew()
        # Ends the attempt, its answer included, when nobody waits any more too.
        Cancel  = [System.Threading.CancellationTokenSource]::new([timespan]::FromSeconds($Timeout))
    }
    if ($script:OwnConnectTimeout) { Connect-FgProbe $State $attempt }
    if (-not $attempt.Probe) { Send-FgAttempt $State $attempt }
    $attempt
}

# HttpClient has no connect timeout in Windows PowerShell. So a connection is
# tried first.
function Connect-FgProbe {
    param($State, [hashtable] $Attempt)
    $url = [uri]$Attempt.Message.Url
    $through = $url
    $proxy = if ($State.UseProxy) { [System.Net.WebRequest]::DefaultWebProxy } else { $null }
    if ($proxy -and -not $proxy.IsBypassed($url)) { $through = $proxy.GetProxy($url) }
    if ([System.Net.Sockets.Socket]::OSSupportsIPv6) {
        # Reaches IPv4 too. With no family, the .NET Framework takes only IPv4.
        $Attempt.Probe = [System.Net.Sockets.TcpClient]::new([System.Net.Sockets.AddressFamily]::InterNetworkV6)
        $Attempt.Probe.Client.DualMode = $true
    } else { $Attempt.Probe = [System.Net.Sockets.TcpClient]::new() }
    $Attempt.Task = $Attempt.Probe.ConnectAsync($through.DnsSafeHost, $through.Port)
}

function Send-FgAttempt {
    [System.Diagnostics.DebuggerHidden()]
    param($State, [hashtable] $Attempt)
    $message = $Attempt.Message
    try {
        $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($message.Method), $message.Url)
        if ($null -ne $message.Content) {
            # In pieces of 64 KiB. Windows takes one large buffer whole, and sends all
            # of it even after the attempt is dropped. The wrapper is what makes the
            # pieces: a MemoryStream copies itself in one write.
            $request.Content = [System.Net.Http.StreamContent]::new(
                [System.IO.Stream]::Synchronized([System.IO.MemoryStream]::new([byte[]]$message.Content)), 65536)
        }
        foreach ($name in @($message.Headers.Keys)) {
            $value = [string]$message.Headers[$name]
            if (-not $request.Headers.TryAddWithoutValidation($name, $value) -and $request.Content) {
                [void]$request.Content.Headers.Remove($name)
                [void]$request.Content.Headers.TryAddWithoutValidation($name, $value)
            }
        }
        # The status comes first: the body is read after it, so a cut one keeps it (ER-7).
        $Attempt.Task = $State.Http.SendAsync($request, 'ResponseHeadersRead', $Attempt.Cancel.Token)
    } catch {
        $Attempt.Failure = if ($State.Closed) { Get-FgClosedError }
        else { Get-FgError "The request cannot be sent ($(Get-FgReason @{ Cause = $_.Exception }))." }
    }
}

# A redirect is never followed: the token would go with it.
function Test-FgRedirect {
    param([int] $Status)
    $Status -ge 300 -and $Status -lt 400 -and $Status -ne 304
}

# Takes what arrived of the body, without waiting. Whether there is no more to
# read. Task is the read that is running. Whole says that the body is complete.
function Step-FgBody {
    param([hashtable] $Attempt)
    try {
        while ($Attempt.Task.IsCompleted) {
            if ($Attempt.Cancel.IsCancellationRequested) { return $true }
            if ($Attempt.Task.Status -ne 'RanToCompletion') {
                $Attempt.Cut = $Attempt.Task.Exception
                return $true
            }
            if (-not $Attempt.Stream) { $Attempt.Stream = $Attempt.Task.Result }
            else {
                $read = $Attempt.Task.Result
                if (-not $read) {
                    # The .NET Framework can end a short body without an error.
                    $length = $Attempt.Response.Content.Headers.ContentLength
                    $none = $Attempt.Message.Method -ceq 'HEAD' -or [int]$Attempt.Response.StatusCode -eq 304
                    $Attempt.Whole = $none -or $null -eq $length -or $Attempt.Body.Length -ge $length
                    return $true
                }
                $Attempt.Body.Write($Attempt.Buffer, 0, $read)
            }
            $Attempt.Task = $Attempt.Stream.ReadAsync($Attempt.Buffer, 0, $Attempt.Buffer.Length)
        }
    } catch {
        $Attempt.Cut = $_.Exception
        return $true
    }
    $false
}

# Whether the attempt ended. Moves from the first connection to the request, and
# from the headers of the answer to its body.
function Test-FgAttempt {
    param($State, [hashtable] $Attempt)
    if ($Attempt.Failure -or $State.Closed -or $Attempt.Cancel.IsCancellationRequested) { return $true }
    if (-not $Attempt.Probe) {
        if ($Attempt.Response) { return Step-FgBody $Attempt }
        if (-not $Attempt.Task.IsCompleted) { return $false }
        if ($Attempt.Task.Status -ne 'RanToCompletion') { return $true }
        $Attempt.Response = $Attempt.Task.Result
        # The body of a redirect is not waited for.
        if (Test-FgRedirect ([int]$Attempt.Response.StatusCode)) { return $true }
        $Attempt.Body = [System.IO.MemoryStream]::new()
        $Attempt.Buffer = [byte[]]::new(65536)
        try { $Attempt.Task = $Attempt.Response.Content.ReadAsStreamAsync() } catch {
            $Attempt.Cut = $_.Exception
            return $true
        }
        return Step-FgBody $Attempt
    }
    $late = $Attempt.Watch.Elapsed.TotalSeconds -ge $State.ConnectTimeout
    if (-not $Attempt.Task.IsCompleted -and -not $late) { return $false }
    $cause = $Attempt.Task.Exception
    $open = $Attempt.Task.Status -eq 'RanToCompletion'
    $Attempt.Probe.Close()
    $Attempt.Probe = $null
    if ($open) {
        Send-FgAttempt $State $Attempt
        return $false
    }
    $Attempt.Failure = if ($cause) {
        Get-FgError "The request did not get an answer ($(Get-FgReason @{ Cause = $cause }))." FogConnectionError
    } else { Get-FgError "No connection in $($State.ConnectTimeout) s." FogTimeoutError }
    $true
}

# Waits a short time, less when the attempt ends.
function Wait-FgAttempt {
    param([hashtable] $Attempt)
    [void][System.Threading.WaitHandle]::WaitAny(
        @(([System.IAsyncResult]$Attempt.Task).AsyncWaitHandle, $Attempt.Cancel.Token.WaitHandle), 50)
}

# Gives up an attempt. A large upload stops on its way. A small body can have
# left already, so a change can still arrive late.
function Clear-FgAttempt {
    param([hashtable] $Attempt)
    # An answer that was received has disposed it already.
    if ($Attempt.Cancel) { $Attempt.Cancel.Cancel() }
    if ($Attempt.Probe) { $Attempt.Probe.Close() }
    # Ends a read of the body too: not every stream looks at the token.
    if ($Attempt.Response) { $Attempt.Response.Dispose() }
}

# The headers of an answer as they arrived. .NET writes a date it can read in a
# form of its own, and then an old form looks like the one Retry-After allows.
function Get-FgAnswerHeader {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Source)
    $headers = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($part in $Source.Response.Headers, $Source.Response.Content.Headers) {
        if ($part.PSObject.Properties['NonValidated']) {
            foreach ($header in $part.NonValidated) { $headers[$header.Key] = $header.Value.ToString() }
            continue
        }
        # The .NET Framework keeps the text only in private fields, until the
        # header is read. Without them, the date is the one .NET writes.
        $raw = $null
        $flags = [System.Reflection.BindingFlags]'NonPublic, Instance'
        $field = [System.Net.Http.Headers.HttpHeaders].GetField('headerStore', $flags)
        $store = if ($field) { $field.GetValue($part) } else { $null }
        if ($store -is [System.Collections.IDictionary] -and $store.Keys -contains 'Retry-After') {
            $kept = $store['Retry-After']
            $property = $kept.GetType().GetProperty('RawValue', $flags)
            if ($property) { $raw = $property.GetValue($kept, $null) }
        }
        foreach ($header in $part) { $headers[$header.Key] = $header.Value -join ', ' }
        if ($raw -is [string]) { $headers['Retry-After'] = $raw }
    }
    $headers
}

# What an ended attempt gave: Status, Headers and Text, or Failure.
function Receive-FgAnswer {
    [System.Diagnostics.DebuggerHidden()]
    param($State, [hashtable] $Attempt)
    $task = $Attempt.Task
    if ($State.Closed) {
        Clear-FgAttempt $Attempt
        return @{ Failure = Get-FgClosedError }
    }
    if ($Attempt.Failure) { return @{ Failure = $Attempt.Failure } }
    # The headers can have arrived just as the time ran out.
    if (-not $Attempt.Response -and -not $Attempt.Probe -and $task.Status -eq 'RanToCompletion') {
        $Attempt.Response = $task.Result
    }
    if (-not $Attempt.Response) {
        # Its own timer, or the connect timeout of the handler, which cancels too.
        $late = $Attempt.Cancel.IsCancellationRequested
        Clear-FgAttempt $Attempt
        if ($late) { return @{ Failure = Get-FgError "No answer in $($Attempt.Timeout) s." FogTimeoutError } }
        if ($task.IsCanceled) {
            return @{ Failure = Get-FgError "No connection in $($State.ConnectTimeout) s." FogTimeoutError }
        }
        $why = Get-FgReason @{ Cause = $task.Exception }
        return @{ Failure = Get-FgError "The request did not get an answer ($why)." FogConnectionError }
    }
    $response = $Attempt.Response
    $headers = Get-FgAnswerHeader @{ Response = $response }
    # Not one if expression: PowerShell would make an empty array $null.
    $bytes = [byte[]]@()
    if ($Attempt.Body) { $bytes = $Attempt.Body.ToArray() }
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    if ($text.Length -and $text[0] -eq [char]0xfeff) { $text = $text.Substring(1) }
    $answer = @{ Failure = $null; Status = [int]$response.StatusCode; Headers = $headers; Text = $text }
    $late = $Attempt.Cancel.IsCancellationRequested
    Clear-FgAttempt $Attempt
    $Attempt.Cancel.Dispose()
    $Attempt.Cancel = $null
    if (Test-FgRedirect $answer.Status) {
        $answer.Redirect = $true
        $answer.Failure = Get-FgError ("The server answered $($answer.Status), a redirect. It is not followed: the " +
            'token would go with it.') FogConnectionError
    } elseif (-not $Attempt.Whole) {
        # A body that is cut off, or too slow, does not undo the status of an error.
        if ($answer.Status -ge 400) { $answer.Cut = $true }
        elseif ($late) { $answer.Failure = Get-FgError "No answer in $($Attempt.Timeout) s." FogTimeoutError }
        else {
            $why = if ($Attempt.Cut) { Get-FgReason @{ Cause = $Attempt.Cut } } else { 'ResponseEnded' }
            $answer.Failure = Get-FgError "The request did not get an answer ($why)." FogConnectionError
        }
    }
    $answer
}

# One attempt, from the start to its answer.
function Invoke-FgAttempt {
    param($State, [hashtable] $Message, $Timeout)
    $attempt = Start-FgAttempt $State $Message $Timeout
    try {
        while (-not (Test-FgAttempt $State $attempt)) { Wait-FgAttempt $attempt }
        Receive-FgAnswer $State $attempt
    } finally {
        # Ctrl+C runs this too.
        if (-not $attempt.Task -or -not $attempt.Task.IsCompleted) { Clear-FgAttempt $attempt }
    }
}

# Seconds from Retry-After, or $null when it says nothing the client can use.
function Get-FgRetryAfter {
    param($Value)
    if ($null -eq $Value) { return }
    if ($Value -cmatch '^[0-9]+\z') { return ConvertTo-FgDouble $Value }
    $date = [System.DateTimeOffset]::MinValue
    if ([System.DateTimeOffset]::TryParseExact($Value, 'r', [cultureinfo]::InvariantCulture, 'AssumeUniversal', [ref]$date)) {
        $wait = $date.ToUnixTimeSeconds() - (& $script:Clock.Now)
        if ($wait -gt 0) { return $wait }
    }
}

# The seconds to wait before the next attempt, or $null when there is none.
function Get-FgRetryWait {
    param($Failure, [int] $Attempt, $Retries)
    $rules = $script:Rules.retry
    if ($Attempt -ge $Retries) { return }
    if ($Failure -is $script:ErrorTypes.FogApiError) {
        if ($rules.neverRetryCodes -ccontains $Failure.Code) { return }
        $known = $rules.statuses -contains $Failure.Status
        foreach ($rule in $rules.retryCodes) {
            if ($rule.status -eq $Failure.Status -and $rule.code -ceq $Failure.Code) { $known = $true }
        }
        if (-not $known) { return }
        if ($null -ne $Failure.RetryAfter) {
            if ($Failure.RetryAfter -gt $rules.maxRetryAfterSeconds) { return }
            return $Failure.RetryAfter
        }
    } elseif ($Failure -isnot $script:ErrorTypes.FogConnectionError) { return }
    # Past 32 the wait is at its limit, and the power would grow without use.
    $wait = [Math]::Min([double]$rules.baseDelaySeconds * [Math]::Pow(2, [Math]::Min($Attempt, 32)), [double]$rules.maxDelaySeconds)
    $wait * (1 - $rules.jitter * (& $script:Clock.Random))
}

function Get-FgErrorClass {
    param([int] $Status, [string] $Code)
    foreach ($family in $script:Rules.errorFamilies) {
        $match = $family.match
        $fits = if ($match.StartsWith('*', 'Ordinal')) { $Code.EndsWith($match.Substring(1), 'Ordinal') }
        elseif ($match.EndsWith('*', 'Ordinal')) { $Code.StartsWith($match.TrimEnd('*'), 'Ordinal') }
        else { $Code -ceq $match }
        if ($fits -and (-not $family.ContainsKey('status') -or $family.status -eq $Status)) { return $family.class }
    }
    foreach ($key in "$Status", "$([Math]::Floor($Status / 100))xx") {
        if ($script:Rules.errorStatuses.ContainsKey($key)) { return $script:Rules.errorStatuses[$key] }
    }
    'FogApiError'
}

# The error of an answer. Never fails on a body it cannot read. -TokenEndpoint
# also reads an RFC 6749 body. $Unusable says why a success cannot be used.
function Get-FgApiError {
    [System.Diagnostics.DebuggerHidden()]
    param([hashtable] $Answer, [hashtable] $Vault, [switch] $TokenEndpoint, [string] $Unusable)
    $shield = Get-FgShield $Vault
    $headers = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in $Answer.Headers.Keys) {
        $headers[$name] = Protect-FgText $shield @{ Text = [string]$Answer.Headers[$name] }
    }
    $body = @{ Text = Protect-FgText $shield $Answer }
    if ($Answer['Cut']) { $body.Text = Protect-FgCutEnd $Vault $body }
    $parsed = $null
    # A body that was cut off is not parsed: it stays raw text, with no code.
    if (-not $Answer['Cut'] -and (Read-FgJson $body ([ref]$parsed))) {
        # A body can spell a secret so that only parsing shows it.
        $safe = Protect-FgValue $shield @{ Value = $parsed }
        if ($shield.Found) {
            $body.Text = ConvertTo-FgJson @{ Value = $safe }
            [void](Read-FgJson $body ([ref]$parsed))
        }
    }
    $problem = Get-FgMember @{ Value = $parsed }
    $text = @{}
    foreach ($name in 'code', 'title', 'detail', 'instance', 'error', 'error_description') {
        $value = $null
        [void]$problem.TryGetValue($name, [ref]$value)
        $text[$name] = if ($value -is [string]) { $value } else { '' }
    }
    $errors = $null
    [void]$problem.TryGetValue('errors', [ref]$errors)
    $class = Get-FgErrorClass $Answer.Status $text.code
    if ($Unusable) {
        $class = 'FogApiError'
        $text.code = $text.detail = ''
        $text.title = $Unusable
    } elseif ($TokenEndpoint -and $problem.ContainsKey('error') -and $problem['error'] -is [string]) {
        $class = 'FogAuthenticationError'
        $text.code = $text.title = $text.error
        $text.detail = $text.error_description
        $errors = $null
    }
    $requestId = $headers['FOG-Request-Id']
    if (-not $requestId -and $text.instance -cmatch '^urn:fog:request:(.+)\z') { $requestId = $Matches[1] }
    $what = "$($Answer.Status) $($text.code)".TrimEnd()
    $said = if ($text.detail) { $text.detail } else { $text.title }
    Get-FgError $(if ($said) { "${what}: $said" } else { $what }) $class $null @{
        Status     = $Answer.Status
        Code       = $text.code
        Title      = $text.title
        Detail     = $text.detail
        Errors     = if ($errors -is [array]) { $errors } else { @() }
        RequestId  = $requestId
        RetryAfter = Get-FgRetryAfter $headers['Retry-After']
        Headers    = $headers
        Body       = $body.Text
    }
}

# What an answer to this call must not show. Kept in a hashtable, as an
# argument that a call stack shows as text.
function Get-FgVault {
    [System.Diagnostics.DebuggerHidden()]
    param($State, [hashtable] $Call)
    @{ Secrets = @($Call.Token; $Call.Rejected; Get-FgHeldSecret $State.Credential) }
}

# Whether the data is a page of a list. One that does not say whether there is
# another page would end the list early.
function Test-FgPage {
    param($Data)
    $rules = $script:Rules.paging
    if ($Data -isnot [System.Management.Automation.PSCustomObject]) { return $false }
    $items = $Data.PSObject.Properties[$rules.items]
    $page = $Data.PSObject.Properties[$rules.page]
    if (-not $items -or $items.Value -isnot [array] -or -not $page -or
        $page.Value -isnot [System.Management.Automation.PSCustomObject]) { return $false }
    $next = $page.Value.PSObject.Properties[$rules.nextCursor]
    $null -ne $next -and ($null -eq $next.Value -or $next.Value -is [string])
}

# Whether a POST that takes no key can be sent again: the answer says that the server did nothing.
function Test-FgNoWork {
    param($Failure)
    if ($Failure -isnot $script:ErrorTypes.FogApiError) { return $false }
    $rules = $script:Rules.retry.keyless
    $rules.statuses -contains $Failure.Status -or
    ($rules.statusesWithRetryAfter -contains $Failure.Status -and $null -ne $Failure.RetryAfter)
}

# The path of the document that a sent path is, `{id}` and all, or nothing.
function Find-FgPost {
    param($Templates, [string] $Path)
    foreach ($template in $Templates) {
        if ($Path -cmatch "^$($template.Replace('{id}', '[0-9]+'))/?\z") { return $template }
    }
}

# The object shows the secret when the caller asks for the property, and not in
# its default view or as text.
function Hide-FgSecret {
    param([hashtable] $Source, [string[]] $Field)
    $data = $Source.Object
    $shown = [string[]]@(foreach ($property in $data.PSObject.Properties) {
            if ($Field -cnotcontains $property.Name) { $property.Name }
        })
    $view = [System.Management.Automation.PSPropertySet]::new('DefaultDisplayPropertySet', $shown)
    $data.PSObject.Members.Add([System.Management.Automation.PSMemberSet]::new('PSStandardMembers',
            [System.Management.Automation.PSMemberInfo[]]@($view)))
    $text = { '@{' + (@(foreach ($name in $shown) { "$name=$($this.$name)" }) -join '; ') + '}' }.GetNewClosure()
    $data.PSObject.Methods.Add([psscriptmethod]::new('ToString', $text))
}

# The tag of the body, or the header as it is, W/ and all (DT-2). A web server
# that compresses the answer changes the header.
function Get-FgTag {
    param([hashtable] $Source)
    $tag = $null
    if ((Get-FgMember $Source).TryGetValue('etag', [ref]$tag) -and $tag -is [string] -and $tag) { return $tag }
    $Source.Headers['ETag']
}

function ConvertTo-FgResult {
    param($State, [hashtable] $Call, [hashtable] $Answer)
    $data = $null
    $unusable = ''
    if ($Answer.Text -and -not (Read-FgJson $Answer ([ref]$data))) { $unusable = 'The answer is not JSON.' }
    if ($Call['Paged'] -and -not $unusable -and -not (Test-FgPage $data)) {
        $unusable = 'The answer is not a page of a list.'
    }
    if ($unusable) {
        # The broken text may hold the secret.
        if ($Call['Secret']) { $Answer.Text = '' }
        throw (Get-FgApiError $Answer (Get-FgVault $State $Call) -Unusable $unusable)
    }
    $text = $Answer.Text
    if ($Call['Secret'] -and $data -is [System.Management.Automation.PSCustomObject]) {
        Hide-FgSecret @{ Object = $data } $Call.Secret
        $text = ''
    }
    @{
        Data      = $data
        Text      = $text
        ETag      = Get-FgTag @{ Value = $data; Headers = $Answer.Headers }
        RequestId = $Answer.Headers['FOG-Request-Id']
        Status    = $Answer.Status
        Headers   = $Answer.Headers
    }
}

# Sends one call. $Call holds Method, Path and Query, Body or Upload when there
# is one, Paged for a list, and the options of the user in Option. Gives the
# result, or raises a FogError. $Call.Lost says whether an attempt got no answer.
function Send-FgCall {
    [System.Diagnostics.DebuggerHidden()]
    param($State, [hashtable] $Call)
    $option = $Call.Option
    if ($State.Closed) { throw (Get-FgClosedError) }
    $timeout = $State.Timeout
    if ($null -ne $option['TimeoutSeconds']) {
        $timeout = $option['TimeoutSeconds']
        Assert-FgTimeout TimeoutSeconds $timeout
    }
    $retries = $State.MaxRetries
    if ($null -ne $option['MaxRetries']) {
        $retries = $option['MaxRetries']
        Assert-FgCount MaxRetries $retries
    }
    $url = Resolve-FgTarget $State $Call.Path
    if ($Call.Method -isnot [string] -or $Call.Method -cnotmatch '^[!#$%&''*+.^_`|~0-9A-Za-z-]+\z') {
        throw (Get-FgError 'The method is not valid.')
    }
    $method = $Call.Method.ToUpperInvariant()
    if ($method -cin 'GET', 'HEAD' -and ($Call.ContainsKey('Body') -or $Call.ContainsKey('Upload'))) {
        throw (Get-FgError "A $method cannot have a body.")
    }
    if ($Call['Query']) { $url += "?$($Call.Query)" }

    $headers = [hashtable]::new([StringComparer]::OrdinalIgnoreCase)
    $headers['Accept'] = 'application/json'
    $headers['User-Agent'] = $State.UserAgent
    $message = @{ Method = $method; Url = $url; Headers = $headers; Content = $null }
    if ($Call.ContainsKey('Upload')) {
        $upload = ConvertTo-FgUpload $Call.Upload
        $message.Content = $upload.Bytes
        $headers['Content-Type'] = $upload.Type
    } elseif ($Call.ContainsKey('Body')) {
        $message.Content = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-FgJson @{ Value = $Call.Body }))
        $headers['Content-Type'] = 'application/json'
    }
    $key = $option['IdempotencyKey']
    if ($option['Header']) {
        foreach ($entry in $option['Header'].GetEnumerator()) {
            if ($method -ceq 'POST' -and $entry.Key -eq 'Idempotency-Key') {
                # As the caller wrote it: Add-FgHeader trims it.
                if (-not $option.ContainsKey('IdempotencyKey')) { $key = $entry.Value; $option['IdempotencyKey'] = $key }
                continue
            }
            Add-FgHeader $headers $entry.Key @{ Value = $entry.Value }
        }
    }
    # A $null that was given raises here: the write would lose its guard.
    if ($option.ContainsKey('IfMatch')) { Add-FgHeader $headers 'If-Match' @{ Value = $option['IfMatch'] } }
    if ($option.ContainsKey('IfNoneMatch')) { Add-FgHeader $headers 'If-None-Match' @{ Value = $option['IfNoneMatch'] } }
    if ($option.ContainsKey('TaskConfirmation')) {
        Add-FgHeader $headers 'FOG-Task-Confirmation' @{ Value = $option['TaskConfirmation'] }
    }
    # The server reads a blank If-Match or If-None-Match as none, so the write would have no
    # guard. It answers a blank FOG-Task-Confirmation with 409 task.confirmation_changed.
    foreach ($name in 'If-Match', 'If-None-Match', 'FOG-Task-Confirmation') {
        if ($headers.ContainsKey($name) -and $headers[$name] -ceq '') {
            $give = if ($name -like 'If-*') { 'an ETag' } else { 'its value' }
            throw (Get-FgError "$name is empty. Give $give, or leave it out.")
        }
    }

    $keyed = $false
    $Call.Keyless = $false
    $Call.Secret = $null
    if ($method -ceq 'POST') {
        # The path under /api/v2 that is sent, with its dots resolved and its
        # escapes decoded, as the server reads it.
        $under = [uri]::UnescapeDataString(($url.Split('?')[0].Substring($State.Root.Length) -creplace '^/api/v2(?=/)', ''))
        $posts = $script:Rules.posts
        $Call.Keyless = $null -ne (Find-FgPost $posts.keyless $under)
        $secret = Find-FgPost $posts.secrets.Keys $under
        if ($secret) { $Call.Secret = $posts.secrets[$secret] }
        if ($Call.Keyless) {
            if ($option.ContainsKey('IdempotencyKey')) {
                throw (Get-FgError "POST $under takes no Idempotency-Key, and the server refuses one. Give none.")
            }
            # The key of an earlier call is not one to resume this call with.
            $State.Owner.LastIdempotencyKey = $null
        } elseif ($option['NoIdempotencyKey']) {
            if ($option.ContainsKey('IdempotencyKey')) {
                throw (Get-FgError 'Give an idempotency key or -NoIdempotencyKey, not both.')
            }
            # The key of an earlier call is not one to resume this call with.
            $State.Owner.LastIdempotencyKey = $null
        } else {
            if (-not $option.ContainsKey('IdempotencyKey')) { $key = [guid]::NewGuid().ToString() }
            Assert-FgKey $key
            $headers['Idempotency-Key'] = $key
            $keyed = $true
            # Ctrl+C raises nothing a script can catch, so the key is read here after it.
            $State.Owner.LastIdempotencyKey = $key
        }
    }
    $Call.Message = $message
    $Call.Lost = $false
    try {
        Invoke-FgCall $State $Call $timeout $retries ($method -cne 'POST' -or $keyed)
    } catch {
        if ($keyed -and $_.Exception -is $script:ErrorTypes.FogError) { $_.Exception.IdempotencyKey = $key }
        elseif ($keyed) {
            throw (Get-FgError 'The call failed.' FogError $_.Exception @{ IdempotencyKey = $key })
        }
        throw
    }
}

# The attempts of one call.
function Invoke-FgCall {
    [System.Diagnostics.DebuggerHidden()]
    param($State, [hashtable] $Call, $Timeout, $Retries, [bool] $Repeatable)
    $message = $Call.Message
    $attempt = 0
    # The token a 401 refused, and that 401 until a new token replaces it.
    $Call.Rejected = $null
    $refusal = $null
    while ($true) {
        # A failure here is the credential's own and is not retried here.
        $given = Get-FgToken $State $Call
        if ($given['Failure']) { throw $given.Failure }
        $Call.Token = $given.Token
        if ($refusal -and $given.Token -ceq $Call.Rejected) { throw $refusal }
        $refusal = $null
        $message.Headers['Authorization'] = "Bearer $($given.Token)"
        $answer = Invoke-FgAttempt $State $message $Timeout
        $failure = $answer.Failure
        if ($failure) {
            Write-Verbose "$($message.Method) $($Call.Path): $($failure.Message)"
            if ($answer['Redirect']) { throw $failure }
            $Call.Lost = $true
        } else {
            $status = $answer.Status
            # Only when it shows: the pattern that hides the secrets takes work.
            if ($VerbosePreference -notin 'SilentlyContinue', 'Ignore') {
                $shown = Protect-FgText (Get-FgShield (Get-FgVault $State $Call)) @{ Text = [string]$answer.Headers['FOG-Request-Id'] }
                Write-Verbose "$($message.Method) $($Call.Path): $status, request id $shown"
            }
            if ($status -lt 300 -or $status -eq 304) { return ConvertTo-FgResult $State $Call $answer }
            $failure = Get-FgApiError $answer (Get-FgVault $State $Call)
            $gone = $script:Rules.delete
            if ($message.Method -ceq 'DELETE' -and $Call.Lost -and $status -eq 404 -and
                $failure.Code.EndsWith($gone.goneCodeSuffix, 'Ordinal') -and $gone.notGoneCodes -cnotcontains $failure.Code) {
                # An earlier attempt deleted it, and its answer was lost.
                $answer.Text = ''
                return ConvertTo-FgResult $State $Call $answer
            }
            if ($status -eq 401 -and $script:Rules.auth.refreshCodes -ccontains $failure.Code) {
                # A late answer about an older token says nothing about the last one.
                if ($given.Token -ceq $State.Given) { $State.Refused = $given.Token }
                if ($null -eq $Call.Rejected -and $Repeatable) {
                    $Call.Rejected = $given.Token
                    $refusal = $failure
                    continue
                }
            }
        }
        $again = $Repeatable -or ($Call.Keyless -and (Test-FgNoWork $failure))
        $wait = if ($again) { Get-FgRetryWait $failure $attempt $Retries } else { $null }
        if ($null -eq $wait) { throw $failure }
        Write-Verbose "Trying again in $wait s."
        # When the connection closes, this ends and the next attempt fails.
        & $script:Clock.Sleep $wait $State
        $attempt += 1
    }
}
