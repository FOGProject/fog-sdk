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
  run twice. GET, PUT and DELETE keep their retries.
