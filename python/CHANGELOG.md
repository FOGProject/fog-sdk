# Changelog: fogsdk (Python, API v1)

## 0.2.0 (not published yet)

No version of this package was published before. The changes below break a
script or a setup that used an earlier build from source.

### Breaks

- One saved token per server. A token for a second user replaces the first.
  Python and PowerShell share it, on Windows and macOS too.
- A named user (`user=`) needs a token that was saved for that user. A token
  saved for another user, or with no user, is not used.
- Sign-out (`disconnect(..., forget=True)`) removes every copy of the token:
  for a server name with a port or a path, and also a token that was saved to
  the file.
- On macOS, the package uses `/usr/bin/security` for the login keychain, and
  checks the token after it saves it.
- The client is generated from the v1 document of FOG 1.9, not 1.6, so some
  names changed. `python/surface.txt` in the repository lists them.
- Requests go to `<web root>/api/v1`.
- The client does not follow a redirect. It sent the token to the new address.
  A 3xx answer raises `fogsdk.ApiException`.
- The saved token of a server with a long IPv6 address or an international name
  has a new store name: the short form of the address, or the ASCII form of the
  name. A token saved under the old name is not found. Connect again.

### Fixed

- Python and PowerShell use the same store name for those servers.

- On Windows, a failed save keeps the old token.
- A web root other than `/fog` works.
