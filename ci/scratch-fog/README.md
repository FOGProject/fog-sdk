# Scratch FOG

A real FOG web API with a throwaway database, for live tests of the clients. It
runs the fogproject commit pinned in `spec/openapi/PROVENANCE.json`.

```bash
ci/scratch-fog/up [fogproject clone]   # podman or docker; CT=docker to choose
ci/scratch-fog/smoke.py                # the smoke check
ci/scratch-fog/down                    # removes containers, volumes and files
```

`up` needs bash, git, curl, openssl and php on the host. The first run is slow:
it builds the web image, and the schema deploy takes some minutes.

`up` writes `.work/scratch.env` (mode 0600):

| Key | What it is |
|---|---|
| `FOG_URL` | `https://127.0.0.1:<port>/fog` |
| `FOG_CA` | The CA certificate that signed the server's certificate |
| `FOG_TOKEN` | A full-access `fog_` token of the administrator |
| `FOG_OAUTH_CLIENT_ID`, `FOG_OAUTH_CLIENT_SECRET` | A client with `host.view`, `.create`, `.edit`, `.delete` |

- The API is on. One token may send 300 requests a minute (FOG's default is
  1200), so a test can reach the 429. `SCRATCH_RATE_LIMIT` changes it.
- There is no plugin and no storage node.
- The token and the client are made by FOG's own classes, so FOG writes their
  audit rows.
- The two containers share one network namespace. Only HTTPS is published, on a
  free port of 127.0.0.1.
