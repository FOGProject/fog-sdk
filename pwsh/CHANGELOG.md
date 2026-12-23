# Changelog: FogSdk (PowerShell, API v1)

## 0.2.0 (not published yet)

### Breaks

- `$WhatIfPreference` and `$ConfirmPreference` that a script or a function sets
  now count for every command that has `-WhatIf` and `-Confirm`. Before, only
  the global ones did. A script that sets `$WhatIfPreference = $true` now sends
  no change, as PowerShell documents. An explicit `-WhatIf` or `-Confirm`,
  `-WhatIf:$false` and `-Confirm:$false` included, wins.
