# MIT License
# Copyright (c) 2026 FOG Project
#
# What every function of a resource does. The generated functions call these.
# They get the $PSCmdlet of the user's function, so an error points at the line
# of the user.

$script:MaxId = 9007199254740991

# The path of a call, with its id.
function Resolve-FgPath {
    param([string] $Path, [System.Collections.IDictionary] $Bound)
    foreach ($match in [regex]::Matches($Path, '\{(id|profileId|revisionId)\}')) {
        $id = $Bound[$match.Groups[1].Value]
        if (-not (Test-FgWhole $id) -or $id -lt 1 -or $id -gt $script:MaxId) {
            throw (Get-FgError "An id is a whole number from 1 to $script:MaxId.")
        }
        $Path = $Path.Replace($match.Value, $id.ToString([cultureinfo]::InvariantCulture))
    }
    $Path
}

# The kind of the objects of a path: the name the document has for it, or the
# path itself for a resource that is not in it.
function Get-FgKind {
    param([string] $Path)
    $own = '/' + ($Path -creplace '/\{id\}\z').Trim('/')
    if ($script:Rules.kinds.ContainsKey($own)) { $script:Rules.kinds[$own] } else { $own }
}

# Marks $Source.Object, an object of an answer, with its kind and its server. The
# address is among the type names, as those also survive Export-Clixml and a job.
# The connection is beside the object, so nothing shows it or writes it to a file.
function Add-FgOrigin {
    param([hashtable] $Source, $State, [string] $Kind)
    $names = $Source.Object.PSObject.TypeNames
    $names.Insert(0, "FogSdk.V2.Server:$($State.Root)")
    $names.Insert(0, "FogSdk.V2.$Kind")
    $script:Store.Hidden.Add($Source.Object, $State)
}

# The connection for a piped object: the one it came from. An id is good for one
# server only, so the last connection is never used in its place.
function Resolve-FgOrigin {
    param([hashtable] $Source, [System.Collections.IDictionary] $Bound, [hashtable] $Pipe)
    $own = $null
    [void]$script:Store.Hidden.TryGetValue($Source.Object, [ref]$own)
    if (-not $Pipe.HasConnection) {
        if (-not $own -or $own.Closed) {
            throw (Get-FgError ('The connection of the piped object is gone, and its id is good for its own server only. ' +
                    'Give the connection to that server to -Connection.'))
        }
        return $own.Owner
    }
    $given = Resolve-FgConnection $Bound
    $server = if ($own) { $own.Root } else {
        foreach ($name in $Source.Object.PSObject.TypeNames) {
            if ($name -cmatch '^(?:Deserialized\.)?FogSdk\.V2\.Server:(.+)\z') { $Matches[1] }
        }
    }
    if ($server -and $server -cne $given.Root) {
        throw (Get-FgError "The piped object is of $server, and -Connection is to $($given.Root).")
    }
    $given.Owner
}

# What a function keeps between two piped objects. Called in "begin", where only
# the parameters of the command line are bound.
function New-FgPipe {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param($Cmdlet, [System.Collections.IDictionary] $Bound)
    @{
        Count         = 0
        HasIfMatch    = $Bound.ContainsKey('IfMatch')
        HasConnection = $Bound.ContainsKey('Connection')
        # PowerShell itself writes the error of an object with no id. It takes the
        # preference of the function, and the one of this module is Stop. $null
        # when -ErrorAction was given.
        Preference    = if (-not $Bound.ContainsKey('ErrorAction')) { $Cmdlet.GetVariableValue('ErrorActionPreference') }
    }
}

# Checks a piped object before its id is used, and binds what is its own. Every
# kind of object has an id, so an image could delete the host that has its number.
function Assert-FgPiped {
    param($Cmdlet, [System.Collections.IDictionary] $Bound, [hashtable] $Pipe, [hashtable] $Source, [string] $Path)
    $ErrorActionPreference = 'Stop'
    if (-not $Cmdlet.MyInvocation.ExpectingInput) { return }
    try {
        $kind = Get-FgKind $Path
        $names = $Source.Object.PSObject.TypeNames
        # An object of a job, a remote session or Import-Clixml has the second name.
        if ($names -notcontains "FogSdk.V2.$kind" -and $names -notcontains "Deserialized.FogSdk.V2.$kind") {
            throw (Get-FgError ("The piped object did not come from this module as a $kind, so its id can be the one of " +
                    'something else. If it is right, give it to -Id.'))
        }
        $Pipe.Count += 1
        if ($Pipe.Count -gt 1 -and $Cmdlet.MyInvocation.MyCommand.Parameters.ContainsKey('IdempotencyKey')) {
            $keyed = $Bound.ContainsKey('IdempotencyKey')
            if ($Bound['Header']) {
                foreach ($name in $Bound['Header'].Keys) { if ($name -eq 'Idempotency-Key') { $keyed = $true } }
            }
            if ($keyed) {
                throw (Get-FgError ('An idempotency key is for one request, and more than one object was piped. Leave it ' +
                        'out, and each object gets its own key.'))
            }
        }
        $Bound['Connection'] = Resolve-FgOrigin $Source $Bound $Pipe
        # Read from the object: after one with an ETag, PowerShell keeps the
        # parameter for the next one that has none.
        # Only an IfMatch with the alias ETag is about the piped object itself.
        if (-not $Pipe.HasIfMatch -and $Cmdlet.MyInvocation.MyCommand.Parameters.ContainsKey('IfMatch') -and
            $Cmdlet.MyInvocation.MyCommand.Parameters['IfMatch'].Aliases -contains 'ETag') {
            $tag = $Source.Object.PSObject.Properties['ETag']
            if ($tag -and $null -ne $tag.Value) { $Bound['IfMatch'] = $tag.Value } else { [void]$Bound.Remove('IfMatch') }
        }
    } catch { Write-FgFailure $Cmdlet $_.Exception }
}

# The options of a call, from the parameters of the user.
function Get-FgOption {
    param([System.Collections.IDictionary] $Bound)
    $option = @{}
    foreach ($name in 'IfMatch', 'IfNoneMatch', 'TaskConfirmation', 'IdempotencyKey', 'NoIdempotencyKey', 'Header',
        'TimeoutSeconds', 'MaxRetries') {
        if ($Bound.ContainsKey($name)) { $option[$name] = $Bound[$name] }
    }
    $option
}

# A field the way JSON takes it. A number that was typed for a text field stays
# the text that was typed: 00123 is not 123.
function ConvertTo-FgField {
    [System.Diagnostics.DebuggerHidden()]
    param($Value, [string] $Kind)
    if ($Value -is [securestring]) { return ConvertFrom-FgSecure $Value }
    if ($Kind -and $Value -is [System.Collections.IList] -and $Value -isnot [byte[]] -and $Value -isnot [char[]]) {
        return , @(foreach ($one in $Value) { ConvertTo-FgField $one $Kind })
    }
    if ($Kind -eq 'string' -and (Test-FgNumber $Value)) { return [string]$Value }
    if ($Kind -eq 'integer' -and $Value -is [string] -and $Value -cmatch '^-?[0-9]{1,18}\z') { return [long]$Value }
    # As one value: PowerShell takes a list or a set apart when a function writes it.
    , $Value
}

# The body: only the fields that were given, under their names on the wire. A
# field is "name", "name:kind", or "name=Parameter" when the two names differ.
function Get-FgBody {
    [System.Diagnostics.DebuggerHidden()]
    param([System.Collections.IDictionary] $Bound, [string[]] $Field)
    $body = [System.Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    foreach ($spec in $Field -split ' ') {
        $left, $parameter = $spec -split '=', 2
        $name, $kind = $left -split ':', 2
        if (-not $parameter) { $parameter = $name }
        if ($Bound.ContainsKey($parameter)) { $body[$name] = ConvertTo-FgField $Bound[$parameter] $kind }
    }
    , $body
}

# Writes the object of an answer, with its origin, ETag and RequestId.
function Write-FgObject {
    param([hashtable] $Result, $State, [string] $Path)
    if ($Result.Status -eq 304) {
        return [pscustomobject]@{ NotModified = $true; ETag = $Result.ETag; RequestId = $Result.RequestId }
    }
    $data = $Result.Data
    if ($null -eq $data) { return }
    if ($data -is [System.Management.Automation.PSCustomObject]) {
        foreach ($name in 'ETag', 'RequestId') {
            # A field of the server is never replaced.
            if (-not $data.PSObject.Properties[$name]) {
                $data.PSObject.Properties.Add([psnoteproperty]::new($name, $Result[$name]))
            }
        }
        # Except an etag that is no tag: the pipe would send it, or no If-Match (DT-2).
        if ($data.ETag -cne $Result.ETag) { $data.ETag = $Result.ETag }
        Add-FgOrigin @{ Object = $data } $State (Get-FgKind $Path)
    }
    $data
}

# One call that is no list. -Field makes the body from the parameters.
function Write-FgResource {
    param($Cmdlet, $Bound, [string] $Method, [string] $Path, [string[]] $Field, [switch] $Multipart)
    # The function of the user can have another preference: see New-FgPipe.
    $ErrorActionPreference = 'Stop'
    try {
        $state = Resolve-FgConnection $Bound
        $call = @{ Method = $Method; Path = Resolve-FgPath $Path $Bound; Option = Get-FgOption $Bound }
        if ($Field) { $call[$(if ($Multipart) { 'Upload' } else { 'Body' })] = Get-FgBody $Bound $Field }
        elseif ($Bound.ContainsKey('Body')) {
            if ($null -eq $Bound['Body']) { throw (Get-FgError 'The call needs a body.') }
            $call.Body = $Bound['Body']
        }
        $result = Send-FgCall $state $call
    } catch { Write-FgFailure $Cmdlet $_.Exception }
    Write-FgObject $result $state $Path
}

# A get when there is an id, else a list. A path with {id} is the list of what
# belongs to one object: the id is the one of that object.
function Read-FgResource {
    param($Cmdlet, $Bound, [string] $Path)
    $ErrorActionPreference = 'Stop'
    if ($Bound.ContainsKey('Id') -and -not $Path.Contains('{id}')) {
        try {
            $state = Resolve-FgConnection $Bound
            $query = [ordered]@{ fields = $Bound['Fields'] }
            $result = Send-FgCall $state @{
                Method = 'GET'
                Path   = Resolve-FgPath "$Path/{id}" $Bound
                Query  = ConvertTo-FgQuery $query
                Option = Get-FgOption $Bound
            }
        } catch { Write-FgFailure $Cmdlet $_.Exception }
        Write-FgObject $result $state $Path
        return
    }
    try {
        $first = $Bound['First']
        if ($null -ne $first) { Assert-FgCount First $first }
        $list = Get-FgList $Bound (Resolve-FgPath $Path $Bound)
    } catch { Write-FgFailure $Cmdlet $_.Exception }
    $left = $first
    $kind = Get-FgKind $Path
    # The objects are written outside the try: it would catch what a later
    # command of the pipeline throws.
    while (-not $list.Ended -and ($null -eq $left -or $left -gt 0)) {
        try { $page = Read-FgPage $list } catch { Write-FgFailure $Cmdlet $_.Exception }
        foreach ($item in $page.Data) {
            if ($item -is [System.Management.Automation.PSCustomObject]) { Add-FgOrigin @{ Object = $item } $list.State $kind }
        }
        if ($Bound['ByPage']) {
            $page
            if ($null -ne $left) { $left -= 1 }
            continue
        }
        foreach ($item in $page.Data) {
            $item
            if ($null -ne $left) {
                $left -= 1
                if ($left -le 0) { return }
            }
        }
    }
}

# A list that has not started. The query is made once, so every page sends the
# same filter, sort, fields and limit.
function Get-FgList {
    param([System.Collections.IDictionary] $Bound, [string] $Path)
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $cursor = $Bound['Cursor']
    if ($null -ne $cursor) { [void]$seen.Add((ConvertTo-FgSent Cursor $cursor)) }
    @{
        State    = Resolve-FgConnection $Bound
        Path     = $Path
        Option   = Get-FgOption $Bound
        Query    = ConvertTo-FgQuery ([ordered]@{
                filter = $Bound['Filter']
                fields = $Bound['Fields']
                sort   = $Bound['Sort']
                limit  = $Bound['Limit']
            })
        Cursor   = $cursor
        Seen     = $seen
        Repeated = $false
        Ended    = $false
    }
}

function Read-FgPage {
    param([hashtable] $List)
    if ($List.Repeated) { throw (Get-FgError 'The server repeated a cursor: the list cannot end.') }
    $parts = @($List.Query; ConvertTo-FgQuery @{ cursor = $List.Cursor }) -ne ''
    $result = Send-FgCall $List.State @{
        Method = 'GET'
        Path   = $List.Path
        Query  = $parts -join '&'
        Option = $List.Option
        Paged  = $true
    }
    $rules = $script:Rules.paging
    # The other fields of the answer, such as serverId of a remote export.
    $extra = Get-FgMember @{ Value = $result.Data }
    foreach ($name in $rules.items, $rules.page) { [void]$extra.Remove($name) }
    $page = Get-FgMember @{ Value = $result.Data.($rules.page) }
    $next = $page[$rules.nextCursor]
    if ($null -eq $next) { $List.Ended = $true }
    elseif (-not $List.Seen.Add($next)) { $List.Repeated = $true }
    $List.Cursor = $next
    $total = $null
    $previous = $null
    [void]$page.TryGetValue($rules.total, [ref]$total)
    [void]$page.TryGetValue($rules.prevCursor, [ref]$previous)
    [pscustomobject]@{
        Data       = $result.Data.($rules.items)
        Total      = $total
        NextCursor = $next
        PrevCursor = $previous
        RequestId  = $result.RequestId
        Status     = $result.Status
        Headers    = $result.Headers
        Extra      = $extra
    }
}

# Reads the object, calls -Change, and patches what it returns with If-Match.
# Without -Writable the client knows no list of fields.
function Edit-FgResource {
    param($Cmdlet, $Bound, [string] $Path, [string[]] $Writable, [string[]] $Masked)
    $ErrorActionPreference = 'Stop'
    # An error of the script block is the user's own: it goes on as it is.
    $own = @{ Error = $null }
    try {
        $state = Resolve-FgConnection $Bound
        $option = Get-FgOption $Bound
        $result = Invoke-FgEdit $state $own $Bound (Resolve-FgPath $Path $Bound) $option $Writable $Masked
    } catch {
        if ($own.Error) { $Cmdlet.ThrowTerminatingError($own.Error) }
        Write-FgFailure $Cmdlet $_.Exception
    }
    Write-FgObject $result $state $Path
}

function Invoke-FgEdit {
    param($State, [hashtable] $Own, $Bound, [string] $Path, [hashtable] $Option, [string[]] $Writable, [string[]] $Masked)
    $left = $Bound['PreconditionRetries']
    if ($null -eq $left) { $left = 0 }
    Assert-FgCount PreconditionRetries $left
    if ($Option['Header']) {
        foreach ($name in $Option['Header'].Keys) {
            if ($name -in 'If-Match', 'If-None-Match') {
                throw (Get-FgError 'This function sets If-Match itself: leave the conditional headers out.')
            }
        }
    }
    while ($true) {
        $current = Send-FgCall $State @{ Method = 'GET'; Path = $Path; Option = $Option }
        # Read again from the text, so a change of the copy changes nothing here.
        $copy = $null
        [void](Read-FgJson $current ([ref]$copy))
        try { $changed = @(& $Bound['Change'] $copy) }
        catch {
            $Own.Error = $_
            throw
        }
        if ($changed.Count -ne 1 -or $changed[0] -isnot [System.Collections.IDictionary]) {
            throw (Get-FgError '-Change must return one hashtable of the fields to change, and write nothing else.')
        }
        # Through JSON, so it compares as the server will read it.
        $body = $null
        [void](Read-FgJson @{ Text = ConvertTo-FgJson @{ Value = $changed[0] } } ([ref]$body))
        # The tag of the read is no change: If-Match sends it. In the body the
        # server would read it as a second If-Match.
        $sent = Get-FgMember @{ Value = $body }
        if ($sent.ContainsKey('etag')) {
            $read = $null
            if (-not (Get-FgMember @{ Value = $current.Data }).TryGetValue('etag', [ref]$read) -or $sent['etag'] -cne $read) {
                throw (Get-FgError 'This function sends the etag of its own read. Leave etag out of what -Change returns.')
            }
            [void]$sent.Remove('etag')
            if ($body -is [System.Collections.IDictionary]) { [void]$body.Remove('etag') }
            else { $body.PSObject.Properties.Remove('etag') }
        }
        if (-not $sent.Count) { return $current }
        if ($Writable) {
            $known = $Writable -split ' '
            $refused = @(foreach ($name in $sent.Keys) { if ($known -cnotcontains $name) { $name } })
            if ($refused.Count) {
                throw (Get-FgError ("Not writable: $($refused -join ', '). Return only what changes, with the names and " +
                        'the letter case of the API.'))
            }
        }
        if (-not $current.ETag) { throw (Get-FgError 'The answer has no ETag, so the change cannot be guarded.') }
        $guarded = $Option.Clone()
        $guarded['IfMatch'] = $current.ETag
        $call = @{ Method = 'PATCH'; Path = $Path; Option = $guarded; Body = $body }
        try { return Send-FgCall $State $call }
        catch {
            $failure = $_.Exception
            if ($failure -isnot $script:ErrorTypes.FogPreconditionFailedError) { throw }
            if (-not $call.Lost) {
                if ($left -le 0) { throw }
                $left -= 1
                continue
            }
            # An earlier attempt may have saved it. -Change is not called again:
            # it could run on top of its own write.
            $saved = Get-FgSaved $State $Path $Option $sent $Masked
            if ($saved) { return $saved }
            throw (Copy-FgError $failure ' The change may have been saved: an earlier attempt got no answer.')
        }
    }
}

# The object, when it reads back as it was sent.
function Get-FgSaved {
    param($State, [string] $Path, [hashtable] $Option, $Sent, [string[]] $Masked)
    $hidden = $Masked -split ' '
    foreach ($name in $Sent.Keys) { if ($hidden -ccontains $name) { return } }
    try { $fresh = Send-FgCall $State @{ Method = 'GET'; Path = $Path; Option = $Option } }
    catch { return }
    $read = Get-FgMember @{ Value = $fresh.Data }
    foreach ($name in $Sent.Keys) {
        if (-not $read.ContainsKey($name) -or -not (Compare-FgJson $read[$name] $Sent[$name])) { return }
    }
    $fresh
}

function Invoke-FgV2Request {
    <#
    .SYNOPSIS
    Reaches any path under /api/v2.
    .DESCRIPTION
    Uses the same credentials, retries and errors as the other functions, and writes the whole result: Data, ETag,
    RequestId, Status, Headers and NotModified.
    .PARAMETER Method
    The HTTP method.
    .PARAMETER Path
    The path after /api/v2. The query is not part of it.
    .PARAMETER Query
    A hashtable, such as @{ filter = @{ name = 'lab01' }; limit = 5 }.
    .PARAMETER Body
    The value to send as JSON. Names go out as they are written.
    .PARAMETER IfMatch
    The ETag of the version to change. If the object has changed, the function raises FogPreconditionFailedError and
    changes nothing.
    .PARAMETER IfNoneMatch
    An ETag. When the object still has it, NotModified is $true and there is no Data.
    .PARAMETER IdempotencyKey
    The key of a POST, in place of a new one. With the key of a call that failed, the server does the work once.
    .PARAMETER NoIdempotencyKey
    Sends no key. A POST that gets no answer is then not sent again.
    .PARAMETER Header
    A hashtable of more headers to send.
    .PARAMETER TimeoutSeconds
    The time for one attempt, its answer included, in place of the one of the connection.
    .PARAMETER MaxRetries
    How often the request is sent again, in place of the number of the connection.
    .PARAMETER Connection
    The connection to use, in place of the last one that Connect-FgV2Server made.
    .EXAMPLE
    Invoke-FgV2Request GET /hosts -Query @{ limit = 5 }
    #>
    [CmdletBinding(PositionalBinding = $false, SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)] [AllowNull()] [AllowEmptyString()] $Method,
        [Parameter(Mandatory, Position = 1)] [AllowNull()] [AllowEmptyString()] $Path,
        [System.Collections.IDictionary] $Query,
        $Body,
        $IfMatch,
        $IfNoneMatch,
        $IdempotencyKey,
        [switch] $NoIdempotencyKey,
        [System.Collections.IDictionary] $Header,
        $TimeoutSeconds,
        $MaxRetries,
        $Connection
    )
    if ($Method -notin 'GET', 'HEAD', 'OPTIONS' -and
        -not (Confirm-FgWrite $PSCmdlet $PSBoundParameters $Path $Method)) { return }
    try {
        $state = Resolve-FgConnection $PSBoundParameters
        $call = @{ Method = $Method; Path = $Path; Option = Get-FgOption $PSBoundParameters }
        if ($Query) { $call.Query = ConvertTo-FgQuery $Query }
        if ($PSBoundParameters.ContainsKey('Body')) { $call.Body = $Body }
        $result = Send-FgCall $state $call
    } catch { Write-FgFailure $PSCmdlet $_.Exception }
    [pscustomobject]@{
        Data        = $result.Data
        ETag        = $result.ETag
        RequestId   = $result.RequestId
        Status      = $result.Status
        Headers     = $result.Headers
        NotModified = $result.Status -eq 304
    }
}

function Get-FgV2Resource {
    <#
    .SYNOPSIS
    Gets one object, or lists the objects, of a path the module has no function for.
    .DESCRIPTION
    For a resource such as the one of a plugin. The rules of the other functions apply.
    .PARAMETER Path
    The path of the resource after /api/v2.
    .PARAMETER Id
    The id of the object. A piped object of the same path gives its own.
    .PARAMETER IfNoneMatch
    An ETag. When the object still has it, the function writes an object with NotModified = $true.
    .PARAMETER Filter
    A hashtable of the fields and what they must match, such as @{ name = @{ like = 'lab*' } }.
    .PARAMETER Sort
    The fields to sort by. A minus sign turns the order around, such as '-name'.
    .PARAMETER Limit
    The number of objects the server gives in one page.
    .PARAMETER Cursor
    The NextCursor or PrevCursor of a page, to start from there. -Sort must be the same.
    .PARAMETER First
    The number of objects to give, or of pages with -ByPage. No page is read after the last one that is needed.
    .PARAMETER ByPage
    Writes the pages, with Data, Total, NextCursor and PrevCursor, and not the objects.
    .PARAMETER Fields
    The fields to get, and not all of them.
    .PARAMETER Header
    A hashtable of more headers to send.
    .PARAMETER TimeoutSeconds
    The time for one attempt, its answer included, in place of the one of the connection.
    .PARAMETER MaxRetries
    How often the request is sent again, in place of the number of the connection.
    .PARAMETER Connection
    The connection to use, in place of the last one that Connect-FgV2Server made. A piped object uses the
    connection that it came from.
    .EXAMPLE
    Get-FgV2Resource -Path /ext/widgets -First 10
    #>
    [CmdletBinding(PositionalBinding = $false, DefaultParameterSetName = 'List')]
    param(
        [Parameter(Mandatory, Position = 0)] [AllowEmptyString()] [string] $Path,
        [Parameter(Mandatory, Position = 1, ValueFromPipelineByPropertyName, ParameterSetName = 'Get')] [AllowNull()] $Id,
        [Parameter(ParameterSetName = 'Get')] $IfNoneMatch,
        [Parameter(ParameterSetName = 'List')] [System.Collections.IDictionary] $Filter,
        [Parameter(ParameterSetName = 'List')] [object[]] $Sort,
        [Parameter(ParameterSetName = 'List')] $Limit,
        [Parameter(ParameterSetName = 'List')] $Cursor,
        [Parameter(ParameterSetName = 'List')] $First,
        [Parameter(ParameterSetName = 'List')] [switch] $ByPage,
        [object[]] $Fields,
        [System.Collections.IDictionary] $Header,
        $TimeoutSeconds,
        $MaxRetries,
        $Connection
    )
    begin {
        $pipe = New-FgPipe $PSCmdlet $PSBoundParameters
        if ($null -ne $pipe.Preference) { $ErrorActionPreference = $pipe.Preference }
    }
    process {
        Assert-FgPiped $PSCmdlet $PSBoundParameters $pipe @{ Object = $_ } $Path
        Read-FgResource $PSCmdlet $PSBoundParameters $Path
    }
}

function New-FgV2Resource {
    <#
    .SYNOPSIS
    Creates an object of a path the module has no function for.
    .DESCRIPTION
    For a resource such as the one of a plugin. -Body holds the fields with their names in the API.
    .PARAMETER Path
    The path of the resource after /api/v2.
    .PARAMETER Body
    A hashtable of the fields.
    .PARAMETER IdempotencyKey
    The key of the request, in place of a new one. With the key of a call that failed, the server does the work once.
    .PARAMETER NoIdempotencyKey
    Sends no key. A call that gets no answer is then not sent again.
    .PARAMETER Header
    A hashtable of more headers to send.
    .PARAMETER TimeoutSeconds
    The time for one attempt, its answer included, in place of the one of the connection.
    .PARAMETER MaxRetries
    How often the request is sent again, in place of the number of the connection.
    .PARAMETER Connection
    The connection to use, in place of the last one that Connect-FgV2Server made.
    .EXAMPLE
    New-FgV2Resource -Path /ext/widgets -Body @{ name = 'one' }
    #>
    [CmdletBinding(PositionalBinding = $false, SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)] [AllowEmptyString()] [string] $Path,
        [Parameter(Mandatory)] [AllowNull()] $Body,
        $IdempotencyKey,
        [switch] $NoIdempotencyKey,
        [System.Collections.IDictionary] $Header,
        $TimeoutSeconds,
        $MaxRetries,
        $Connection
    )
    if (Confirm-FgWrite $PSCmdlet $PSBoundParameters $Path 'POST') {
        Write-FgResource $PSCmdlet $PSBoundParameters 'POST' $Path
    }
}

function Set-FgV2Resource {
    <#
    .SYNOPSIS
    Replaces an object of a path the module has no function for.
    .DESCRIPTION
    For a resource such as the one of a plugin. -Body holds the fields with their names in the API.
    .PARAMETER Path
    The path of the resource after /api/v2.
    .PARAMETER Id
    The id of the object. A piped object of the same path gives its own.
    .PARAMETER Body
    A hashtable of the fields.
    .PARAMETER IfMatch
    The ETag of the version to change. If the object has changed, the function raises FogPreconditionFailedError and
    changes nothing. A piped object that has an ETag gives its own.
    .PARAMETER Header
    A hashtable of more headers to send.
    .PARAMETER TimeoutSeconds
    The time for one attempt, its answer included, in place of the one of the connection.
    .PARAMETER MaxRetries
    How often the request is sent again, in place of the number of the connection.
    .PARAMETER Connection
    The connection to use, in place of the last one that Connect-FgV2Server made. A piped object uses the
    connection that it came from.
    .EXAMPLE
    Set-FgV2Resource -Path /ext/widgets -Id 1 -Body @{ name = 'one' }
    #>
    [CmdletBinding(PositionalBinding = $false, SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)] [AllowEmptyString()] [string] $Path,
        [Parameter(Mandatory, Position = 1, ValueFromPipelineByPropertyName)] [AllowNull()] $Id,
        [Parameter(Mandatory)] [AllowNull()] $Body,
        [Parameter(ValueFromPipelineByPropertyName)] [Alias('ETag')] $IfMatch,
        [System.Collections.IDictionary] $Header,
        $TimeoutSeconds,
        $MaxRetries,
        $Connection
    )
    begin {
        $pipe = New-FgPipe $PSCmdlet $PSBoundParameters
        if ($null -ne $pipe.Preference) { $ErrorActionPreference = $pipe.Preference }
    }
    process {
        Assert-FgPiped $PSCmdlet $PSBoundParameters $pipe @{ Object = $_ } $Path
        if (Confirm-FgWrite $PSCmdlet $PSBoundParameters "$Path/$Id" 'PUT') {
            Write-FgResource $PSCmdlet $PSBoundParameters 'PUT' "$Path/{id}"
        }
    }
}

function Update-FgV2Resource {
    <#
    .SYNOPSIS
    Changes the fields that -Body holds, of a path the module has no function for.
    .DESCRIPTION
    For a resource such as the one of a plugin. -Body holds the fields with their names in the API.
    .PARAMETER Path
    The path of the resource after /api/v2.
    .PARAMETER Id
    The id of the object. A piped object of the same path gives its own.
    .PARAMETER Body
    A hashtable of the fields to change.
    .PARAMETER IfMatch
    The ETag of the version to change. If the object has changed, the function raises FogPreconditionFailedError and
    changes nothing. A piped object that has an ETag gives its own.
    .PARAMETER Header
    A hashtable of more headers to send.
    .PARAMETER TimeoutSeconds
    The time for one attempt, its answer included, in place of the one of the connection.
    .PARAMETER MaxRetries
    How often the request is sent again, in place of the number of the connection.
    .PARAMETER Connection
    The connection to use, in place of the last one that Connect-FgV2Server made. A piped object uses the
    connection that it came from.
    .EXAMPLE
    Update-FgV2Resource -Path /ext/widgets -Id 1 -Body @{ name = 'one' }
    #>
    [CmdletBinding(PositionalBinding = $false, SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)] [AllowEmptyString()] [string] $Path,
        [Parameter(Mandatory, Position = 1, ValueFromPipelineByPropertyName)] [AllowNull()] $Id,
        [Parameter(Mandatory)] [AllowNull()] $Body,
        [Parameter(ValueFromPipelineByPropertyName)] [Alias('ETag')] $IfMatch,
        [System.Collections.IDictionary] $Header,
        $TimeoutSeconds,
        $MaxRetries,
        $Connection
    )
    begin {
        $pipe = New-FgPipe $PSCmdlet $PSBoundParameters
        if ($null -ne $pipe.Preference) { $ErrorActionPreference = $pipe.Preference }
    }
    process {
        Assert-FgPiped $PSCmdlet $PSBoundParameters $pipe @{ Object = $_ } $Path
        if (Confirm-FgWrite $PSCmdlet $PSBoundParameters "$Path/$Id" 'PATCH') {
            Write-FgResource $PSCmdlet $PSBoundParameters 'PATCH' "$Path/{id}"
        }
    }
}

function Edit-FgV2Resource {
    <#
    .SYNOPSIS
    Reads an object, calls -Change, and sends what it returns with If-Match, on a path the module has no function for.
    .DESCRIPTION
    For a resource such as the one of a plugin. The module knows no list of writable or masked fields for it.
    .PARAMETER Path
    The path of the resource after /api/v2.
    .PARAMETER Id
    The id of the object. A piped object of the same path gives its own.
    .PARAMETER Change
    Gets the object, and returns a hashtable of only the fields to change.
    .PARAMETER PreconditionRetries
    How often -Change is called again when the object changed meanwhile.
    .PARAMETER Header
    A hashtable of more headers to send.
    .PARAMETER TimeoutSeconds
    The time for one attempt, its answer included, in place of the one of the connection.
    .PARAMETER MaxRetries
    How often the request is sent again, in place of the number of the connection.
    .PARAMETER Connection
    The connection to use, in place of the last one that Connect-FgV2Server made. A piped object uses the
    connection that it came from.
    .EXAMPLE
    Edit-FgV2Resource -Path /ext/widgets -Id 1 -Change { param($current) @{ count = $current.count + 1 } }
    #>
    [CmdletBinding(PositionalBinding = $false, SupportsShouldProcess)]
    param(
        [Parameter(Mandatory, Position = 0)] [AllowEmptyString()] [string] $Path,
        [Parameter(Mandatory, Position = 1, ValueFromPipelineByPropertyName)] [AllowNull()] $Id,
        [Parameter(Mandatory)] [scriptblock] $Change,
        $PreconditionRetries,
        [System.Collections.IDictionary] $Header,
        $TimeoutSeconds,
        $MaxRetries,
        $Connection
    )
    begin {
        $pipe = New-FgPipe $PSCmdlet $PSBoundParameters
        if ($null -ne $pipe.Preference) { $ErrorActionPreference = $pipe.Preference }
    }
    process {
        Assert-FgPiped $PSCmdlet $PSBoundParameters $pipe @{ Object = $_ } $Path
        if (Confirm-FgWrite $PSCmdlet $PSBoundParameters "$Path/$Id" 'PATCH') {
            Edit-FgResource $PSCmdlet $PSBoundParameters "$Path/{id}"
        }
    }
}

function Remove-FgV2Resource {
    <#
    .SYNOPSIS
    Deletes an object of a path the module has no function for.
    .DESCRIPTION
    For a resource such as the one of a plugin.
    .PARAMETER Path
    The path of the resource after /api/v2.
    .PARAMETER Id
    The id of the object. A piped object of the same path gives its own.
    .PARAMETER IfMatch
    The ETag of the version to delete. If the object has changed, the function raises FogPreconditionFailedError and
    deletes nothing. A piped object that has an ETag gives its own.
    .PARAMETER Header
    A hashtable of more headers to send.
    .PARAMETER TimeoutSeconds
    The time for one attempt, its answer included, in place of the one of the connection.
    .PARAMETER MaxRetries
    How often the request is sent again, in place of the number of the connection.
    .PARAMETER Connection
    The connection to use, in place of the last one that Connect-FgV2Server made. A piped object uses the
    connection that it came from.
    .EXAMPLE
    Remove-FgV2Resource -Path /ext/widgets -Id 1
    #>
    [CmdletBinding(PositionalBinding = $false, SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory, Position = 0)] [AllowEmptyString()] [string] $Path,
        [Parameter(Mandatory, Position = 1, ValueFromPipelineByPropertyName)] [AllowNull()] $Id,
        [Parameter(ValueFromPipelineByPropertyName)] [Alias('ETag')] $IfMatch,
        [System.Collections.IDictionary] $Header,
        $TimeoutSeconds,
        $MaxRetries,
        $Connection
    )
    begin {
        $pipe = New-FgPipe $PSCmdlet $PSBoundParameters
        if ($null -ne $pipe.Preference) { $ErrorActionPreference = $pipe.Preference }
    }
    process {
        Assert-FgPiped $PSCmdlet $PSBoundParameters $pipe @{ Object = $_ } $Path
        if (Confirm-FgWrite $PSCmdlet $PSBoundParameters "$Path/$Id" 'DELETE') {
            Write-FgResource $PSCmdlet $PSBoundParameters 'DELETE' "$Path/{id}"
        }
    }
}
