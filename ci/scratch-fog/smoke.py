#!/usr/bin/env python3
"""Smoke check of a scratch FOG. Prints each result and exits 1 on a failure.

MIT License. Copyright (c) FOG Project.

Usage: smoke.py [env file]   default: .work/scratch.env beside this script

It creates and deletes hosts, so it refuses a server that is not on loopback.
"""

import base64
import json
import os
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request
import uuid

env_file = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
    os.path.dirname(os.path.abspath(__file__)), ".work", "scratch.env")
with open(env_file) as handle:
    env = dict(line.rstrip("\n").split("=", 1) for line in handle if "=" in line)

if urllib.parse.urlsplit(env["FOG_URL"]).hostname not in ("127.0.0.1", "::1", "localhost"):
    sys.exit("smoke: FOG_URL is not a loopback address")

tls = ssl.create_default_context(cafile=env["FOG_CA"])
failed = []


def call(method, path, body=None, headers=None, token=env["FOG_TOKEN"], form=False):
    headers = dict(headers or {})
    if token:
        headers["Authorization"] = "Bearer " + token
    data = None
    if body is not None:
        data = (urllib.parse.urlencode(body) if form else json.dumps(body)).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded" if form else "application/json"
    request = urllib.request.Request(env["FOG_URL"] + path, data=data, headers=headers, method=method)
    try:
        response = urllib.request.urlopen(request, context=tls, timeout=60)
    except urllib.error.HTTPError as error:
        response = error
    raw = response.read()
    try:
        parsed = json.loads(raw) if raw else None
    except ValueError:
        parsed = raw[:200]
    return response.status, response.headers, parsed


def check(label, ok, detail=""):
    print("%-4s %s%s" % ("ok" if ok else "FAIL", label, " -- %s" % (detail,) if detail != "" else ""))
    if not ok:
        failed.append(label)


status, _, body = call("GET", "/api/v1/system/info")
check("GET /api/v1/system/info", status == 200, "%s, version %s" % (status, (body or {}).get("version")))

status, _, body = call("GET", "/api/v2/hosts")
check("GET /api/v2/hosts with the token", status == 200, "%s, total %s" % (status, body["page"]["total"]))

basic = base64.b64encode(("%s:%s" % (env["FOG_OAUTH_CLIENT_ID"], env["FOG_OAUTH_CLIENT_SECRET"])).encode()).decode()
status, _, body = call("POST", "/api/v1/oauth/token", {"grant_type": "client_credentials"},
                       {"Authorization": "Basic " + basic}, token=None, form=True)
oauth = (body or {}).get("access_token", "")
check("POST /api/v1/oauth/token", status == 200 and oauth.startswith("fog_"),
      "%s, expires_in %s, scope %s" % (status, (body or {}).get("expires_in"), (body or {}).get("scope")))
status, _, body = call("GET", "/api/v2/hosts", token=oauth)
check("GET /api/v2/hosts with the OAuth token", status == 200, status)

prefix = "smk" + uuid.uuid4().hex[:6]
ids = []
status, headers, body = call("POST", "/api/v2/hosts",
                             {"name": prefix + "-0", "macs": ["02:00:00:5c:00:00"]})
host = (body or {}).get("id")
check("create a host", status == 201 and host, "%s, id %s, Location %s" % (status, host, headers.get("Location")))
if not host:
    print(body)
    sys.exit(1)

status, headers, body = call("GET", "/api/v2/hosts/%s" % host)
etag = headers.get("ETag")
check("read it", status == 200 and etag and body["name"] == prefix + "-0", "%s, ETag %s" % (status, etag))
status, headers, body = call("PATCH", "/api/v2/hosts/%s" % host, {"description": "one"}, {"If-Match": etag or ""})
check("PATCH with If-Match", status == 200 and body.get("description") == "one",
      "%s, new ETag %s" % (status, headers.get("ETag")))
status, _, body = call("PATCH", "/api/v2/hosts/%s" % host, {"description": "two"}, {"If-Match": etag or ""})
check("PATCH with the old ETag answers 412", status == 412, "%s, code %s" % (status, (body or {}).get("code")))
status, _, _ = call("DELETE", "/api/v2/hosts/%s" % host)
check("delete it", status == 204, status)
status, _, _ = call("GET", "/api/v2/hosts/%s" % host)
check("it is gone", status == 404, status)

for n in range(1, 6):
    status, _, body = call("POST", "/api/v2/hosts", {"name": "%s-%d" % (prefix, n)})
    if status == 201:
        ids.append(body["id"])
seen, pages, cursor = [], 0, None
while True:
    query = {"limit": 2, "sort": "name", "filter[name][like]": prefix + "*"}
    if cursor:
        query["cursor"] = cursor
    status, _, body = call("GET", "/api/v2/hosts?" + urllib.parse.urlencode(query))
    if status != 200:
        break
    pages += 1
    seen += [row["id"] for row in body["data"]]
    cursor = body["page"]["nextCursor"]
    if not cursor or pages > 10:
        break
check("a list over three cursor pages", pages == 3 and sorted(seen) == sorted(ids),
      "%s pages, %d rows of %d" % (pages, len(seen), len(ids)))

key = str(uuid.uuid4())
first = call("POST", "/api/v2/hosts", {"name": prefix + "-i"}, {"Idempotency-Key": key})
second = call("POST", "/api/v2/hosts", {"name": prefix + "-i"}, {"Idempotency-Key": key})
status, _, body = call("GET", "/api/v2/hosts?" + urllib.parse.urlencode({"filter[name]": prefix + "-i"}))
check("the same POST twice with one Idempotency-Key gives one object",
      first[0] == second[0] == 201 and first[2]["id"] == second[2]["id"] and body["page"]["total"] == 1,
      "%s then %s (Idempotent-Replayed: %s), rows %s"
      % (first[0], second[0], second[1].get("Idempotent-Replayed"), body["page"]["total"]))
if first[0] == 201:
    ids.append(first[2]["id"])

for host in ids:
    call("DELETE", "/api/v2/hosts/%s" % host)

print("%d failure(s)" % len(failed))
sys.exit(1 if failed else 0)
