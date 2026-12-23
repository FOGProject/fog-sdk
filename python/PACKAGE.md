# fogsdk

Python client for the FOG Project API v1. It has two packages:

- `fogsdk`: the generated client, one method for each operation of the server.
- `fogsdk_auth`: sign-in and the credential store.

It needs Python 3.11 or later.

```python
from fogsdk_auth import connect
import fogsdk

# The first time, give the token. connect() saves it.
with connect("fog.example.com", token="fog_...") as client:
    hosts = fogsdk.HostApi(client).host_list()
```

The token goes into the credential store of your system: Windows Credential
Manager, the macOS Keychain or libsecret. Where there is none, it goes into a
file that only you can read. It stores one token for each server. The
PowerShell module `FogSdk` uses the same store.

For API v2 there is a separate preview package, `fogsdk-v2`.

Source, changelog and issues: <https://github.com/FOGProject/fog-sdk>.
