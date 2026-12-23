# MIT License
# Copyright (c) 2026 FOG Project
#
# The connection. The object of the user shows only its settings. What it holds,
# the secrets included, is in a table of the process beside it, so no output
# format can show it, and every runspace finds it.

$script:Connection = $null

# What belongs to an object of this module, or $null.
function Get-FgHidden {
    param($Object)
    $held = $null
    if ($null -ne $Object -and $script:Store.Hidden.TryGetValue($Object, [ref]$held)) { $held }
}

function Resolve-FgConnection {
    param([System.Collections.IDictionary] $Bound)
    $given = if ($Bound.ContainsKey('Connection')) { $Bound['Connection'] } else { $script:Connection }
    if ($null -eq $given) {
        throw (Get-FgError 'There is no connection. Connect with Connect-FgV2Server first.')
    }
    $state = Get-FgHidden $given
    if ($null -eq $state) {
        throw (Get-FgError 'It is not a connection of this process. Connect with Connect-FgV2Server.')
    }
    $state
}

# The certificates in PEM text or X509Certificate2 objects.
function Get-FgCertificate {
    param([object[]] $Given)
    $wrong = '-CaCertificate must be the text of one or more PEM certificates, or X509Certificate2 objects.'
    $text = ''
    $found = [System.Collections.Generic.List[object]]::new()
    foreach ($one in $Given) {
        if ($one -is [System.Security.Cryptography.X509Certificates.X509Certificate2]) { $found.Add($one) }
        elseif ($one -is [string]) { $text += "$one`n" }
        else { throw (Get-FgError $wrong) }
    }
    $blocks = [regex]::Matches($text, '-----BEGIN CERTIFICATE-----([^-]*)-----END CERTIFICATE-----')
    if ($text -and -not $blocks.Count) { throw (Get-FgError $wrong) }
    try {
        foreach ($block in $blocks) {
            $bytes = [Convert]::FromBase64String($block.Groups[1].Value)
            $found.Add([System.Security.Cryptography.X509Certificates.X509Certificate2]::new($bytes))
        }
    } catch { throw (Get-FgError $wrong FogError $_.Exception) }
    if (-not $found.Count) { throw (Get-FgError $wrong) }
    , $found.ToArray()
}

# The callback that also trusts $Certificates. .NET calls it on a thread with no
# runspace, where a script block cannot run, so it is an expression tree. It is:
#
#   errors == None || (errors == RemoteCertificateChainErrors && chain != null && again)
#
# where "again" builds the chain once more with the certificates added, lets only
# an unknown authority pass, and requires that the chain ends in one of them. A
# wrong name, an expired certificate or a bad signature still fails.
function Get-FgTrust {
    param([object[]] $Certificates, [type] $Delegate)
    $x = [System.Linq.Expressions.Expression]
    $types = $Delegate.GetMethod('Invoke').GetParameters()
    [System.Linq.Expressions.ParameterExpression[]]$in = foreach ($one in $types) { $x::Parameter($one.ParameterType, $one.Name) }
    $leaf = $x::Convert($in[1], [System.Security.Cryptography.X509Certificates.X509Certificate2])
    $chain = $in[2]
    $policy = $x::Property($chain, 'ChainPolicy')
    $added = [System.Security.Cryptography.X509Certificates.X509Certificate2Collection]::new()
    foreach ($one in $Certificates) { [void]$added.Add($one) }
    [string[]]$known = foreach ($one in $Certificates) { [Convert]::ToBase64String($one.RawData) }
    $elements = $x::Property($chain, 'ChainElements')
    $last = $x::Property($elements, 'Item', [System.Linq.Expressions.Expression[]]@(
            $x::Subtract($x::Property($elements, 'Count'), $x::Constant(1))))
    $raw = $x::Call([Convert].GetMethod('ToBase64String', [type[]]@([byte[]])),
        $x::Property($x::Property($last, 'Certificate'), 'RawData'))
    $isKnown = $x::GreaterThanOrEqual(
        $x::Call([array].GetMethod('IndexOf', [type[]]@([array], [object])), $x::Constant($known, [array]), $raw),
        $x::Constant(0))
    $flags = [System.Security.Cryptography.X509Certificates.X509VerificationFlags]
    $again = $x::Block([bool], [System.Linq.Expressions.Expression[]]@(
            $x::Call($x::Property($policy, 'ExtraStore'),
                $added.GetType().GetMethod('AddRange', [type[]]@($added.GetType())), $x::Constant($added))
            $x::Assign($x::Property($policy, 'VerificationFlags'), $x::Constant($flags::AllowUnknownCertificateAuthority))
            $x::AndAlso($x::Call($chain, $chain.Type.GetMethod('Build'), $leaf), $isKnown)))
    $ssl = [System.Net.Security.SslPolicyErrors]
    $body = $x::OrElse($x::Equal($in[3], $x::Constant($ssl::None)),
        $x::AndAlso($x::Equal($in[3], $x::Constant($ssl::RemoteCertificateChainErrors)),
            $x::AndAlso($x::NotEqual($chain, $x::Constant($null, $chain.Type)), $again)))
    $x::Lambda($Delegate, $body, $in).Compile()
}

# The HttpClient. It follows no redirect, keeps no cookie and has no timeout of
# its own: each attempt has one.
function Get-FgHttp {
    param($State, [object[]] $Certificates)
    if ($script:Desktop) {
        $handler = [System.Net.Http.HttpClientHandler]::new()
        # Windows PowerShell starts with TLS 1.0. This changes only this client.
        $handler.SslProtocols = [System.Security.Authentication.SslProtocols]::Tls12
        # It allows two connections to a server. A third call would wait, and time out.
        $handler.MaxConnectionsPerServer = [int]::MaxValue
        if ($Certificates) {
            $handler.ServerCertificateCustomValidationCallback = Get-FgTrust $Certificates (
                $handler.GetType().GetProperty('ServerCertificateCustomValidationCallback').PropertyType)
        }
    } else {
        $handler = [System.Net.Http.SocketsHttpHandler]::new()
        $handler.ConnectTimeout = [timespan]::FromSeconds($State.ConnectTimeout)
        if ($Certificates) {
            $handler.SslOptions.RemoteCertificateValidationCallback = Get-FgTrust $Certificates (
                [System.Net.Security.RemoteCertificateValidationCallback])
        }
    }
    $handler.AllowAutoRedirect = $false
    $handler.UseCookies = $false
    # A proxy tunnels https and never sees the token. It would read a plain http
    # request, so no proxy is used for one.
    $handler.UseProxy = $State.UseProxy
    $http = [System.Net.Http.HttpClient]::new($handler)
    $http.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
    $http.DefaultRequestHeaders.ExpectContinue = $false
    # Each request gets a connection of its own. When a server closes a kept one,
    # .NET sends a request with no body again by itself, up to four times, a POST
    # too. A task could start twice, and no rule about retries would hold.
    $http.DefaultRequestHeaders.ConnectionClose = $true
    $http
}

# The root of a base URL that follows CL-2 and CL-3.
function Get-FgRoot {
    param([string] $BaseUrl, [switch] $AllowHttp)
    $url = $null
    # The text is checked: a lone "?" or "#" parses to an empty query.
    if ($BaseUrl -cmatch '[?#]' -or $BaseUrl -cmatch '^[^/\\]*[/\\]{2}[^/\\]*@') {
        throw (Get-FgError '-BaseUrl must not hold a user, a password, a query or a fragment.')
    }
    if (-not [uri]::TryCreate($BaseUrl, 'Absolute', [ref]$url)) { throw (Get-FgError '-BaseUrl is not a URL.') }
    if ($url.Scheme -cne 'https' -and -not ($url.Scheme -ceq 'http' -and $AllowHttp)) {
        throw (Get-FgError '-BaseUrl must be https. Set -AllowHttp to use plain HTTP.')
    }
    if (-not $url.Host) { throw (Get-FgError '-BaseUrl has no host.') }
    $url.AbsoluteUri.TrimEnd('/')
}

function Get-FgUserAgent {
    param($AppId)
    $system = if ($script:Desktop -or $IsWindows) { 'windows' } elseif ($IsMacOS) { 'macos' } else { 'linux' }
    $own = "fog-sdk-powershell/$script:Version PowerShell/$($PSVersionTable.PSVersion) ($system)"
    $headers = @{}
    Add-FgHeader $headers 'User-Agent' @{ Value = if ($AppId) { "$AppId $own" } else { $own } }
    $headers['User-Agent']
}

# The plain text of a secret the user gave. The message never repeats it.
function Get-FgGivenSecret {
    [System.Diagnostics.DebuggerHidden()]
    param([string] $Name, $Value)
    if ($Value -isnot [securestring]) {
        throw (Get-FgError "-$Name must be a SecureString. Read-Host -AsSecureString gives one.")
    }
    if (-not $Value.Length) { throw (Get-FgError "-$Name must not be empty.") }
    ConvertFrom-FgSecure $Value
}

function Get-FgCredential {
    [System.Diagnostics.DebuggerHidden()]
    param([System.Collections.IDictionary] $Bound)
    if ($Bound.ContainsKey('CredentialProvider')) {
        # Two connections with one script block share what must not be shown.
        $own = Get-FgHidden $Bound['CredentialProvider']
        if (-not $own) {
            $own = Get-FgNewCredential Provider
            $own.Provider = $Bound['CredentialProvider']
            $own.Runspace = [runspace]::DefaultRunspace.InstanceId
            $script:Store.Hidden.Add($own.Provider, $own)
        }
        return $own
    }
    if ($Bound.ContainsKey('ClientId')) {
        $own = Get-FgNewCredential Client
        if ($Bound['ClientId'] -isnot [string] -or -not $Bound['ClientId']) {
            throw (Get-FgError '-ClientId must be text that is not empty.')
        }
        $own.ClientId = $Bound['ClientId']
        $own.Secret = Get-FgGivenSecret ClientSecret $Bound['ClientSecret']
        if ($Bound.ContainsKey('Scope')) { $own.Scope = [string]$Bound['Scope'] }
        # RFC 6749 section 2.3.1 form-encodes the two before Base64.
        $pair = [System.Net.WebUtility]::UrlEncode($own.ClientId) + ':' + [System.Net.WebUtility]::UrlEncode($own.Secret)
        $own.Basic = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($pair))
        return $own
    }
    $own = Get-FgNewCredential Token
    if ($Bound.ContainsKey('Token')) { $own.Token = Get-FgGivenSecret Token $Bound['Token'] }
    else { $own.Token = [System.Environment]::GetEnvironmentVariable('FOG_SDK_TOKEN') }
    if (-not $own.Token) { throw (Get-FgError 'There is no credential: give one, or set FOG_SDK_TOKEN.') }
    $own
}

function Connect-FgV2Server {
    <#
    .SYNOPSIS
    Connects to the API v2 of a FOG server.
    .DESCRIPTION
    Makes the connection that every other function uses, and returns it. It sends nothing. Give the connection to
    -Connection of a function to use several servers, or to use it in another runspace. FOG_SDK_SERVER and
    FOG_SDK_TOKEN fill a server and a credential that are not given. Every time is in seconds.
    .PARAMETER BaseUrl
    The FOG web root, such as https://fog.example.com/fog.
    .PARAMETER Token
    A fog_ API token, as a SecureString.
    .PARAMETER ClientId
    The id of an OAuth client. The tokens are fetched, and refreshed before they expire.
    .PARAMETER ClientSecret
    The secret of the OAuth client, as a SecureString.
    .PARAMETER Scope
    The scopes to ask for, with a space between two.
    .PARAMETER CredentialProvider
    A script block that returns the token for a request, as text or as a SecureString. It gets an object with TokenUrl,
    GetRejectedToken() and Post(url, headers, body).
    .PARAMETER TimeoutSeconds
    The time for one attempt, its answer included.
    .PARAMETER ConnectTimeoutSeconds
    The time to connect.
    .PARAMETER MaxRetries
    How often a request is sent again.
    .PARAMETER CaCertificate
    Certificates to trust as well as the usual ones: PEM text or X509Certificate2 objects.
    .PARAMETER AppId
    The name of your program, which starts the User-Agent.
    .PARAMETER AllowHttp
    Allows a server with no TLS. Anyone on the network can then read the token.
    .EXAMPLE
    Connect-FgV2Server -BaseUrl https://fog.example.com/fog -Token (Read-Host 'Token' -AsSecureString)
    #>
    [CmdletBinding(PositionalBinding = $false, DefaultParameterSetName = 'Token')]
    param(
        [Parameter(Position = 0)] $BaseUrl,
        [Parameter(ParameterSetName = 'Token')] $Token,
        [Parameter(Mandatory, ParameterSetName = 'Client')] [AllowEmptyString()] $ClientId,
        [Parameter(Mandatory, ParameterSetName = 'Client')] [AllowNull()] $ClientSecret,
        [Parameter(ParameterSetName = 'Client')] [string] $Scope,
        [Parameter(Mandatory, ParameterSetName = 'Provider')] [scriptblock] $CredentialProvider,
        $TimeoutSeconds,
        $ConnectTimeoutSeconds,
        $MaxRetries,
        [object[]] $CaCertificate,
        [string] $AppId,
        [switch] $AllowHttp
    )
    try {
        $server = if ($PSBoundParameters.ContainsKey('BaseUrl')) { [string]$BaseUrl }
        else { [System.Environment]::GetEnvironmentVariable('FOG_SDK_SERVER') }
        if (-not $server) { throw (Get-FgError 'There is no server: give -BaseUrl, or set FOG_SDK_SERVER.') }
        $defaults = $script:Rules.defaults
        $state = @{
            Root           = Get-FgRoot $server -AllowHttp:$AllowHttp
            TokenUrl       = $null
            Timeout        = if ($null -eq $TimeoutSeconds) { $defaults.timeoutSeconds } else { $TimeoutSeconds }
            ConnectTimeout = if ($null -eq $ConnectTimeoutSeconds) { $defaults.connectTimeoutSeconds } else { $ConnectTimeoutSeconds }
            MaxRetries     = if ($null -eq $MaxRetries) { $script:Rules.retry.maxRetries } else { $MaxRetries }
            UserAgent      = Get-FgUserAgent $AppId
            UseProxy       = $false
            Http           = $null
            Credential     = Get-FgCredential $PSBoundParameters
            # The last token the credential gave, and the one the server refused
            # until the credential gives another one.
            Given          = $null
            Refused        = $null
            Closed         = $false
            Owner          = $null
        }
        Assert-FgTimeout TimeoutSeconds $state.Timeout
        Assert-FgTimeout ConnectTimeoutSeconds $state.ConnectTimeout
        Assert-FgCount MaxRetries $state.MaxRetries
        $state.TokenUrl = "$($state.Root)/api/v1/oauth/token"
        $state.UseProxy = $state.Root.StartsWith('https:', 'Ordinal')
        $certificates = if ($PSBoundParameters.ContainsKey('CaCertificate')) { Get-FgCertificate $CaCertificate } else { $null }
        $state.Http = Get-FgHttp $state $certificates
        $connection = [pscustomobject]@{
            PSTypeName            = 'FogSdk.V2.Connection'
            BaseUrl               = $state.Root
            TimeoutSeconds        = $state.Timeout
            ConnectTimeoutSeconds = $state.ConnectTimeout
            MaxRetries            = $state.MaxRetries
            # The key of the last POST. After Ctrl+C, send the same call with it.
            LastIdempotencyKey    = $null
        }
        $state.Owner = $connection
        $script:Store.Hidden.Add($connection, $state)
        $script:Connection = $connection
        $connection
    } catch {
        # These can hold a secret as text. PowerShell 7 keeps no parameters in an
        # error record. This does not trust that every version does the same.
        $failure = $_.Exception
        foreach ($name in 'Token', 'ClientSecret') { [void]$PSBoundParameters.Remove($name) }
        Write-FgFailure $PSCmdlet $failure
    }
}

function Disconnect-FgV2Server {
    <#
    .SYNOPSIS
    Closes a connection.
    .DESCRIPTION
    A call that still runs in another runspace ends with a FogError. It does not revoke a token.
    .PARAMETER Connection
    The connection. By default the one Connect-FgV2Server made last.
    .EXAMPLE
    Disconnect-FgV2Server
    #>
    [CmdletBinding(PositionalBinding = $false)]
    param([Parameter(Position = 0)] $Connection)
    try {
        $state = Resolve-FgConnection $PSBoundParameters
        $state.Closed = $true
        $state.Http.Dispose()
        if ([object]::ReferenceEquals($state.Owner, $script:Connection)) { $script:Connection = $null }
    } catch { Write-FgFailure $PSCmdlet $_.Exception }
}

function Get-FgV2Connection {
    <#
    .SYNOPSIS
    Gives the connection that the functions use, or nothing.
    .DESCRIPTION
    Its LastIdempotencyKey is the key of the last POST. After Ctrl+C in a POST, make the same call with
    -IdempotencyKey and that key: the server does the work once.
    .EXAMPLE
    (Get-FgV2Connection).LastIdempotencyKey
    #>
    [CmdletBinding()]
    param()
    $script:Connection
}
