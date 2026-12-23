# MIT License
# Copyright (c) 2026 FOG Project
#
# Queries and uploads. What cannot be sent raises, it is never changed.

$script:LoneSurrogate = '[\ud800-\udbff](?![\udc00-\udfff])|(?<![\ud800-\udbff])[\udc00-\udfff]'

function ConvertTo-FgSent {
    # The text of a value in a query or an upload.
    param([string] $Name, $Value)
    $text = ConvertTo-FgScalar @{ Value = $Value }
    if ($null -eq $text) { throw (Get-FgError "$Name holds a value that cannot be sent.") }
    if ($text -cmatch $script:LoneSurrogate) { throw (Get-FgError "$Name holds text that is not valid Unicode.") }
    $text
}

function Join-FgPair {
    param([System.Collections.Generic.List[string]] $Out, $Name, $Value)
    if ($Name -isnot [string]) { throw (Get-FgError 'The name of a field must be text.') }
    $sent = ConvertTo-FgSent $Name $Value
    $Out.Add([System.Net.WebUtility]::UrlEncode((ConvertTo-FgSent 'The query' $Name)) + '=' +
        [System.Net.WebUtility]::UrlEncode($sent))
}

function Join-FgFilterPair {
    param([System.Collections.Generic.List[string]] $Out, [string] $Name, $Value)
    if ($Name -cnotmatch '^filter\[[^\[\]]+\](\[[^\[\]]+\])?\z') {
        throw (Get-FgError "$Name is not the name of a filter.")
    }
    Join-FgPair $Out $Name $Value
}

# Gives the query string: comma lists, and filter[field][operator]. A filter
# that cannot be sent raises. A dropped filter would match more rows.
function ConvertTo-FgQuery {
    param([System.Collections.IDictionary] $Query)
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $Query.GetEnumerator()) {
        $name = $entry.Key
        $value = $entry.Value
        if ($name -ceq 'filter' -and $null -ne $value) {
            if ($value -isnot [System.Collections.IDictionary]) {
                throw (Get-FgError 'The filter must be a hashtable of field to value.')
            }
            foreach ($test in $value.GetEnumerator()) {
                $key = "filter[$($test.Key)]"
                if ($test.Value -isnot [System.Collections.IDictionary]) {
                    Join-FgFilterPair $out $key $test.Value
                    continue
                }
                if (-not $test.Value.Count) { throw (Get-FgError "$key has no operator.") }
                foreach ($operator in $test.Value.GetEnumerator()) {
                    Join-FgFilterPair $out "$key[$($operator.Key)]" $operator.Value
                }
            }
        } elseif ($name -is [string] -and $name.StartsWith('filter[', 'Ordinal')) {
            Join-FgFilterPair $out $name $value
        } elseif ($value -is [System.Collections.IList]) {
            if ($value.Count) {
                Join-FgPair $out $name (@(foreach ($one in $value) { ConvertTo-FgSent $name $one }) -join ',')
            }
        } elseif ($null -ne $value) {
            Join-FgPair $out $name $value
        }
    }
    $out -join '&'
}

# Reads a file or a stream. Gives @{ Bytes }, or raises.
function Read-FgUpload {
    param([string] $Name, $Value)
    try {
        if ($Value -is [System.IO.FileInfo]) { return @{ Bytes = [System.IO.File]::ReadAllBytes($Value.FullName) } }
        $copy = [System.IO.MemoryStream]::new()
        $Value.CopyTo($copy)
        return @{ Bytes = $copy.ToArray() }
    } catch { throw (Get-FgError "The file of $Name cannot be read." FogError $_.Exception) }
}

# Gives @{ Bytes; Type } of an upload. Made once, so every attempt sends the same.
function ConvertTo-FgUpload {
    param($Fields)
    $boundary = "fog-sdk-$([guid]::NewGuid().ToString('N'))"
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $out = [System.IO.MemoryStream]::new()
    # The way a browser writes a name in a header.
    $quoted = { param($Text) $Text.Replace('"', '%22').Replace("`r", '%0D').Replace("`n", '%0A') }
    foreach ($field in $Fields.GetEnumerator()) {
        $name = $field.Key
        $entries = $field.Value
        if ($entries -isnot [System.Collections.IList] -or $entries -is [byte[]]) { $entries = , $entries }
        foreach ($entry in $entries) {
            $fileName = $null
            $part = $null
            $data = $entry
            if ($entry -is [System.IO.FileInfo]) {
                $fileName = $entry.Name
            } elseif ($entry -is [System.Collections.IDictionary]) {
                $fileName = $entry['name']
                $data = $entry['data']
                if ($fileName -isnot [string] -or -not $fileName) {
                    throw (Get-FgError "$name needs a file name: give @{ name = ...; data = ... }.")
                }
            }
            if ($null -eq $fileName) {
                # A plain field. Bytes raise here: without a file name they are no upload.
                $part = $utf8.GetBytes((ConvertTo-FgSent $name $data))
            } elseif ($data -is [string]) {
                $part = $utf8.GetBytes($data)
            } elseif ($data -is [byte[]]) {
                $part = $data
            } elseif ($data -is [System.IO.FileInfo] -or $data -is [System.IO.Stream]) {
                $part = (Read-FgUpload $name $data).Bytes
            } else {
                throw (Get-FgError "$name must hold text, bytes, a file or a stream.")
            }
            $head = "--$boundary`r`nContent-Disposition: form-data; name=`"$(& $quoted $name)`""
            if ($null -ne $fileName) {
                $head += "; filename=`"$(& $quoted $fileName)`"`r`nContent-Type: application/octet-stream"
            }
            $bytes = $utf8.GetBytes("$head`r`n`r`n")
            $out.Write($bytes, 0, $bytes.Length)
            $out.Write($part, 0, $part.Length)
            $out.WriteByte(13)
            $out.WriteByte(10)
        }
    }
    if (-not $out.Length) { throw (Get-FgError 'The upload has no field.') }
    $bytes = $utf8.GetBytes("--$boundary--`r`n")
    $out.Write($bytes, 0, $bytes.Length)
    @{ Bytes = $out.ToArray(); Type = "multipart/form-data; boundary=$boundary" }
}
