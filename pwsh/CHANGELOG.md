# Changelog: FogSdk (PowerShell, API v1)

## 0.3.0

### Breaks

- `dataState` of an image is 0, 1 or 2. It was true or false.

### Added

- `captureFacts` of an image.

### Fixed

- `diskselect` of a task and `newest` of an image association show the 2 that
  FOG can send. The value was empty.

## 0.2.0

No version of this module was published before. The changes below break a
script or a setup that used an earlier build from source.

### Breaks

- One saved token per server. A token for a second user replaces the first.
  PowerShell and Python share it, on Windows and macOS too.
- A named user (`-User`) needs a token that was saved for that user. A token
  saved for another user, or with no user, is not used.
- Sign-out removes every copy of the token: for a server name with a port or a
  path, and also a token that was saved to the file.
- On macOS, the module uses `/usr/bin/security` for the login keychain, and
  checks the token after it saves it.
- The client is generated from the v1 document of FOG 1.9, not 1.6, so some
  cmdlet names changed. `spec/generators/surface.txt` in the repository lists
  the names.
- Requests go to `<web root>/api/v1`.
- The saved token of a server with an IPv6 address or an international name has
  a new store name: the short form of the address, or the ASCII form of the
  name. A token saved under the old name is not found. Connect again.
- `$WhatIfPreference` and `$ConfirmPreference` that a script or a function sets
  now count for every command that has `-WhatIf` and `-Confirm`. Before, only
  the global ones did. A script that sets `$WhatIfPreference = $true` now sends
  no change, as PowerShell documents. An explicit `-WhatIf` or `-Confirm`,
  `-WhatIf:$false` and `-Confirm:$false` included, wins.
- `$ErrorActionPreference` of a script or a function counts too. A script with
  `$ErrorActionPreference = 'Stop'` now stops at the first error answer. An
  explicit `-ErrorAction` wins.
- A `-Body` that cannot be sent as it is given is an error, and nothing is
  sent: a value that the field does not take, a `$null`, a field that only the
  server sets, or a name that the API does not have. Before, the command left
  it out and sent the rest. An object with members, such as one from
  `Select-Object`, can have empty fields and fields of the server. They are left
  out, as before.
- `Update-Fg*` sends a PATCH also with `-IfMatch`. Before, that was a PUT. FOG
  does the same for both.
- An answer of 400 or more is a PowerShell error with the status, the code and
  the text of the server. Before, the command gave a `Problem` object as its
  result, `$Error` stayed empty and `-ErrorAction Stop` did nothing. A script
  that looks for a `Problem` must use `try` and `catch`.
- `Invoke-FgTokenOauth` has no `-GrantType` any more. It had one possible value,
  and the command now sends that by itself. Remove it from a script.
- A redirect to another server name or port, or from https to http, is an error
  that names the target. Before, it was followed, and a 307 or a 308 sent the
  body there, such as `-ClientSecret` or `-AdPass`. A redirect on the same server
  is followed as before, and so is one from http to https on the default ports.

### Fixed

- PowerShell and Python use the same store name for those servers.

- On Windows, a failed save keeps the old token.
- A web root other than `/fog` works.
- A POST or a PATCH is sent again only on 429 and 503. Before, it was sent
  again on 408 and on other 5xx answers too, so a create or a task start could
  run twice. It is not sent again after a redirect. GET, PUT and DELETE keep
  their retries.
- `Retry-After`, in seconds or as a date, is followed on 429 and on 503, up to
  120 s. Above that, the command gives the answer and does not wait. Without
  it, the wait before a retry grows from 0.5 s to 8 s. Before, a 503 was
  repeated at once, and a 429 with a date was not repeated. A server that always
  answers 429 gets three retries, as with 503. Before, there was no limit.
  `PS_HTTP_MAX_RETRIES_FOR_429` sets another number.
- A task can be started. The task type and ten more values of the `New-Fg*Task`
  commands and of `New-FgTaskQueue` did not bind, such as `-TaskTypeId 1`, and
  were left out of a `-Body` with no error. The same is fixed for `-Image` of
  the multicast session commands and `-Identity` of `Invoke-FgAgentenrollSystem`.
- A field that takes more than one type gets the value with the type that you
  give, because FOG acts on the type: `-DeploySnapins $true` is all snapins, and
  `-DeploySnapins 1` is the snapin with the id 1. Give a boolean as a value, as
  in `-Shutdown $true`.
- `Update-Fg*` takes `-Body`. Before, it was always the error "Parameter set
  cannot be resolved".
- `New-Fg*` takes `-Body` with a field such as `hostID`. Before, 37 of these
  commands ended with the error "An item with the same key has already been added".
- The error for a `-Body` that cannot be sent does not show its value, which can
  hold a password. Before, PowerShell repeated the JSON text or the object.
- A null in a field that the API document does not have stays a null. Before, it
  was read as the text "null", and `Update-Fg*` with that object wrote the text
  back.
- A date and time with no zone, such as `-Deployed '2026-01-02 03:04:05'`, goes
  out as local time with its offset. Before, it had none, and FOG answered 422.
- `''` in a `-Body` clears a date with no time, such as `installDate`.
  `PACKAGE.md` shows how to clear each kind of field.
- `Invoke-FgTokenOauth`, `Find-FgSystemPost`, `Export-FgSystem` and
  `Get-FgSystemMetric` work. Before, each one ended with a null reference, and
  the first two sent nothing.
- A computed field, such as `Hostcount` of a group, has the value that the
  server sent: a number, a text, a boolean, a list or an object. Before, 298 of
  these fields were an empty object.
- `-Generation`, an archived image of a deploy, is on `New-FgHostTask` only. FOG
  refuses a start of any other task that has it.
- `Get-FgImagetransferFirmwareCache` lists the firmware files that a paired
  server shares. The readme says how a script gets one of the files.
- An object with names of its own is a dictionary, so `.Keys`, `ConvertTo-Json`
  and `Format-List` show its values: the firmware files, the preferences of a
  user, the image of an image transfer, the target of an agent poll, the counts of
  a search, and the rows of an export. Before, it looked empty.
- A search gives its matches: `(Find-FgSystem -Q pc7).host[0].Id`. Before,
  `Find-FgSystem`, `Find-FgSystemPost`, `Find-FgSystemPath` and
  `Find-FgSystemPathPost` gave the counts only.
- An error shows `[redacted]` where the server repeats the token, a password or
  another secret of the request in its text.
- A field of an answer that the API document does not name, such as one of a
  plugin, is a member of the object. `Format-List` and `ConvertTo-Json` show it.
  Before, it was only in `AdditionalProperties`. In an error, it is in
  `$_.Exception.AdditionalProperties`, with no secret in it. Before, it was lost.
  Objects of one list can have different fields of this kind, so `Export-Csv
  -Append` needs `-Force`, or the columns first: `Select-Object Id, Name`.
- A number in such a field is read the same in every culture. Before, 1.5 was 15
  in German, and an update with that object wrote 15 back.
- A `[datetimeoffset]`, a `[dateonly]` or a `[timeonly]` in such a field goes out
  in the ISO form. Before, it was a text in the format of the culture.
- `Connect-FgServer` and `Disconnect-FgServer` leave nothing in `$Error` when
  they succeed. Before, there were entries on a machine without `secret-tool`.
