# Changelog: FogSdk (PowerShell, API v1)

## 0.2.0 (not published yet)

### Breaks

- `$WhatIfPreference` and `$ConfirmPreference` that a script or a function sets
  now count for every command that has `-WhatIf` and `-Confirm`. Before, only
  the global ones did. A script that sets `$WhatIfPreference = $true` now sends
  no change, as PowerShell documents. An explicit `-WhatIf` or `-Confirm`,
  `-WhatIf:$false` and `-Confirm:$false` included, wins.

### Fixed

- A POST or a PATCH is sent again only on 429 and 503. Before, it was sent
  again on 408 and on other 5xx answers too, so a create or a task start could
  run twice. It is not sent again after a redirect. GET, PUT and DELETE keep
  their retries.
- `Retry-After`, in seconds or as a date, is followed on 429 and on 503, up to
  120 s. Above that, the command gives the answer and does not wait. Without
  it, the wait before a retry grows from 0.5 s to 8 s. Before, a 503 was
  repeated at once, and a 429 with a date was not repeated.
