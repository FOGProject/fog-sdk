# Changelog: FogSdk (PowerShell, API v1)

## 0.2.0 (not published yet)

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
- An answer of 400 or more is a PowerShell error with the status, the code and
  the text of the server. Before, the command gave a `Problem` object as its
  result, `$Error` stayed empty and `-ErrorAction Stop` did nothing. A script
  that looks for a `Problem` must use `try` and `catch`.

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
  repeated at once, and a 429 with a date was not repeated.
- A task can be started. The task type and ten more values of the `New-Fg*Task`
  commands and of `New-FgTaskQueue` did not bind, such as `-TaskTypeId 1`, and
  were left out of a `-Body` with no error. The same is fixed for `-Image` of
  the multicast session commands and `-Identity` of `Invoke-FgAgentenrollSystem`.
