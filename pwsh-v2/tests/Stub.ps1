# MIT License
# Copyright (c) 2026 FOG Project
#
# A server that answers what a test tells it. It runs in runspaces of its own,
# on a free port of loopback. A step is a hashtable:
#
#   Status, Body (text or bytes as they are, anything else as JSON), Headers
#   Drop = $true      close the connection without an answer
#   Gate = <event>    wait for the event first (Set() of a ManualResetEventSlim)
#   Drip = <ms>       write the body one byte at a time

# Every wait of the tests has a limit, so a stuck test fails with its name.
$script:WaitSeconds = 30

# Stops a [powershell]. Stop() and Dispose() wait with no limit, so a script can
# be disposed only after this.
function Stop-Shell {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param($Shell, [string] $What = 'a background script')
    $end = $Shell.BeginStop($null, $null)
    if (-not $end.AsyncWaitHandle.WaitOne($script:WaitSeconds * 1000)) { throw "$What did not stop in $script:WaitSeconds s" }
    $Shell.EndStop($end)
}

# What a [powershell] writes. Without -Handle it is started first.
function Receive-Shell {
    param($Shell, $Handle, [string] $What = 'a background script')
    if (-not $Handle) { $Handle = $Shell.BeginInvoke() }
    if (-not $Handle.AsyncWaitHandle.WaitOne($script:WaitSeconds * 1000)) { throw "$What did not end in $script:WaitSeconds s" }
    $Shell.EndInvoke($Handle)
}

# Runs a call of .NET that takes no timeout.
function Invoke-Limited {
    param([string] $What, [scriptblock] $Script, $With)
    $shell = [powershell]::Create()
    [void]$shell.AddScript($Script).AddArgument($With)
    try { $null = Receive-Shell $shell -What $What } finally {
        Stop-Shell $shell $What
        $shell.Dispose()
    }
}

$script:StubHandler = {
    param($Stub, $Context)
    $request = $Context.Request
    $response = $Context.Response
    try {
        $memory = [System.IO.MemoryStream]::new()
        $request.InputStream.CopyTo($memory)
        $headers = @{}
        foreach ($name in $request.Headers.AllKeys) { $headers[$name] = $request.Headers[$name] }
        $seen = [pscustomobject]@{
            Method  = $request.HttpMethod
            Target  = $request.RawUrl
            Headers = $headers
            Bytes   = $memory.ToArray()
            Text    = [System.Text.Encoding]::UTF8.GetString($memory.ToArray())
        }
        [System.Threading.Monitor]::Enter($Stub.Lock)
        try {
            $Stub.Requests.Add($seen)
            if ($Stub.Steps.Count) { $step = $Stub.Steps.Dequeue() }
            else {
                $Stub.Unexpected.Add("$($seen.Method) $($seen.Target)")
                $step = @{ Status = 418; Body = 'no step is left' }
            }
        } finally { [System.Threading.Monitor]::Exit($Stub.Lock) }
        if ($step['Gate']) { while (-not $step.Gate.Wait(10) -and -not $Stub.Released.IsSet) { $null = 1 } }
        if ($step['Drop']) {
            # Abort() alone sends an empty 200, so the answer ends in the middle.
            $response.ContentLength64 = 100
            $response.OutputStream.WriteByte(123)
            $response.OutputStream.Flush()
            $response.Abort()
            return
        }
        $response.StatusCode = if ($step['Status']) { $step.Status } else { 200 }
        $response.KeepAlive = $false
        if ($step['Headers']) {
            foreach ($name in $step.Headers.Keys) { $response.AddHeader($name, $step.Headers[$name]) }
        }
        $body = $step['Body']
        $bytes = if ($null -eq $body) { [byte[]]@() }
        elseif ($body -is [byte[]]) { $body }
        elseif ($body -is [string]) { [System.Text.Encoding]::UTF8.GetBytes($body) }
        else { [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $body -Depth 20 -Compress)) }
        if ($response.StatusCode -notin 204, 304) { $response.ContentLength64 = $bytes.Length }
        if ($request.HttpMethod -ne 'HEAD') {
            if ($step['Drip']) {
                foreach ($byte in $bytes) {
                    if ($Stub.Released.Wait($step.Drip)) { break }
                    $response.OutputStream.WriteByte($byte)
                    $response.OutputStream.Flush()
                }
            } elseif ($bytes.Length) { $response.OutputStream.Write($bytes, 0, $bytes.Length) }
        }
        $response.Close()
    } catch {
        # A client that went away.
        try { $response.Abort() } catch { $null = $_ }
    }
}

$script:StubLoop = {
    param($Stub, $Handler, $Pool)
    while ($true) {
        # Not GetContext(): on Windows it can miss a Close() that comes just as it
        # starts, and then it waits for ever.
        try {
            $next = $Stub.Listener.GetContextAsync()
            while (-not $next.Wait(50)) { if ($Stub.Released.IsSet) { return } }
            $context = $next.Result
        } catch { return }
        $worker = [powershell]::Create()
        $worker.RunspacePool = $Pool
        [void]$worker.AddScript($Handler).AddArgument($Stub).AddArgument($context)
        $Stub.Workers.Add($worker.BeginInvoke())
    }
}

function New-Stub {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param()
    for ($try = 0; $true; $try += 1) {
        # HttpListener takes no port 0, so a free one is found first.
        $probe = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $probe.Start()
        $port = $probe.LocalEndpoint.Port
        $probe.Stop()
        $listener = [System.Net.HttpListener]::new()
        $listener.Prefixes.Add("http://localhost:$port/")
        try {
            $listener.Start()
            break
        } catch { if ($try -ge 20) { throw } }
    }
    $stub = @{
        Listener   = $listener
        Url        = "http://localhost:$port/fog"
        Port       = $port
        Steps      = [System.Collections.Generic.Queue[object]]::new()
        Requests   = [System.Collections.Generic.List[object]]::new()
        Unexpected = [System.Collections.Generic.List[string]]::new()
        Released   = [System.Threading.ManualResetEventSlim]::new($false)
        Lock       = [object]::new()
        Workers    = [System.Collections.Generic.List[object]]::new()
    }
    $stub.Pool = [runspacefactory]::CreateRunspacePool(1, 12)
    $stub.Pool.Open()
    $stub.Loop = [powershell]::Create()
    [void]$stub.Loop.AddScript($script:StubLoop).AddArgument($stub).AddArgument($script:StubHandler).AddArgument($stub.Pool)
    $stub.LoopEnd = $stub.Loop.BeginInvoke()
    $stub
}

function Remove-Stub {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param($Stub)
    $Stub.Released.Set()
    Invoke-Limited 'closing the listener of the stub' { param($Listener) $Listener.Close() } $Stub.Listener
    # Its loop ends by itself. PowerShell can crash when a script that is just
    # ending is stopped.
    $null = Receive-Shell $Stub.Loop $Stub.LoopEnd 'the loop of the stub'
    $Stub.Loop.Dispose()
    # A pool that closes under a running script can end the process.
    foreach ($worker in $Stub.Workers) { [void]$worker.AsyncWaitHandle.WaitOne(5000) }
    Invoke-Limited 'closing the runspaces of the stub' { param($Pool) $Pool.Close() } $Stub.Pool
}

# A server for one raw connection after another: TLS, and what arrives of a body.
$script:RawLoop = {
    param($Raw)
    while ($true) {
        try { $client = $Raw.Listener.AcceptTcpClient() } catch { return }
        $Raw.Accepted += 1
        $started = $false
        try {
            # A client can hold a connection open and send nothing.
            $client.ReceiveTimeout = $client.SendTimeout = 20000
            $stream = $client.GetStream()
            if ($Raw.Certificate) {
                $stream = [System.Net.Security.SslStream]::new($stream)
                $stream.AuthenticateAsServer($Raw.Certificate, $false, [System.Security.Authentication.SslProtocols]::Tls12, $false)
            }
            $all = [System.IO.MemoryStream]::new()
            $buffer = [byte[]]::new(65536)
            $need = $null
            while ($true) {
                $read = 0
                try { $read = $stream.Read($buffer, 0, $buffer.Length) } catch { $read = 0 }
                if ($read -le 0) { break }
                $all.Write($buffer, 0, $read)
                $Raw.Bytes = $all.Length
                if (-not $started) {
                    # Windows PowerShell opens a connection first that sends nothing.
                    $started = $true
                    $Raw.Started += 1
                    if ($Raw.Delay) { [void]$Raw.Go.Wait(20000) }
                }
                if ($null -eq $need) {
                    $text = [System.Text.Encoding]::ASCII.GetString($all.ToArray())
                    $end = $text.IndexOf("`r`n`r`n")
                    if ($end -lt 0) { continue }
                    $Raw.Head = $text.Substring(0, $end)
                    $length = [regex]::Match($Raw.Head, '(?i)content-length: ([0-9]+)')
                    $need = $end + 4 + $(if ($length.Success) { [int]$length.Groups[1].Value } else { 0 })
                }
                if ($all.Length -ge $need) { break }
            }
            $Raw.Complete = $null -ne $need -and $all.Length -ge $need
            if ($Raw.Complete) {
                $text = "HTTP/1.1 200 OK`r`nContent-Length: 8`r`nConnection: close`r`n`r`n{`"id`":1}"
                if ($Raw.Answer) {
                    $text = $Raw.Answer.Replace('{sent}', [regex]::Match($Raw.Head, '(?im)^authorization: (.*?)\r?$').Groups[1].Value)
                }
                # Latin-1: a test can send other bytes than ASCII.
                $answer = [System.Text.Encoding]::GetEncoding(28591).GetBytes($text)
                $stream.Write($answer, 0, $answer.Length)
                $stream.Flush()
                $Raw.Served += 1
            }
        } catch { $Raw.Error = "$_" } finally {
            $client.Close()
            if ($started) { $Raw.Finished += 1 }
        }
    }
}

function New-RawServer {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    # -Answer replaces the whole answer. {sent} is the Authorization that came.
    param($Certificate, [switch] $Delay, [string] $Answer, $Address = [System.Net.IPAddress]::Loopback)
    $listener = [System.Net.Sockets.TcpListener]::new($Address, 0)
    $listener.Start()
    $raw = [hashtable]::Synchronized(@{
            Listener = $listener; Certificate = $Certificate; Delay = [bool]$Delay
            Go = [System.Threading.ManualResetEventSlim]::new($false)
            Port = $listener.LocalEndpoint.Port; Accepted = 0; Started = 0; Finished = 0; Served = 0
            Complete = $null; Head = $null; Error = $null; Bytes = 0; Answer = $Answer
        })
    $raw.Shell = [powershell]::Create()
    [void]$raw.Shell.AddScript($script:RawLoop).AddArgument($raw)
    $raw.LoopEnd = $raw.Shell.BeginInvoke()
    $raw
}

function Remove-RawServer {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param($Raw)
    $Raw.Go.Set()
    $Raw.Listener.Stop()
    # As in Remove-Stub, it ends by itself.
    $null = Receive-Shell $Raw.Shell $Raw.LoopEnd 'the loop of the raw server'
    $Raw.Shell.Dispose()
}
