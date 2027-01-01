# MIT License
# Copyright (c) 2026 FOG Project
"""Calls every generated operation once against a mock made from the pinned document.

Prism lists what does not match in the sl-violations header. A request violation fails the
test. A response violation is Prism's own example value, so it is only counted.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
from collections.abc import Iterator
from pathlib import Path
from threading import Thread
from typing import Any

import httpx
import pytest

from fogsdk_v2 import FogApiError, FogClient, StaticToken

pytestmark = pytest.mark.prism

ROOT = Path(__file__).parents[2]
PRISM = ROOT / "spec/tools/prism/node_modules/@stoplight/prism-cli/dist/index.js"
SPEC = ROOT / "spec/openapi/fog-v2.json"
DOCUMENT = json.loads(SPEC.read_bytes())
GAPS = json.loads((ROOT / "spec/fixtures/prism-gaps.json").read_bytes())
CRUD = {"get": "get", "put": "replace", "patch": "patch", "delete": "delete"}


def sample(schema: dict[str, Any]) -> Any:
    """The smallest value the schema accepts, from its required fields."""
    if "$ref" in schema:
        return sample(DOCUMENT["components"]["schemas"][schema["$ref"].rpartition("/")[2]])
    if "anyOf" in schema:
        return sample(schema["anyOf"][0])
    if "enum" in schema:
        return next(filter(None, schema["enum"]))
    kind = schema.get("type")
    kind = kind[0] if isinstance(kind, list) else kind
    if kind == "object":
        # "One of these" has no required list: minProperties says how many to take.
        properties = schema.get("properties", {})
        names = schema.get("required", list(properties)[: schema.get("minProperties", 0)])
        return {name: sample(properties[name]) for name in names}
    if kind == "array":
        return [sample(schema["items"])]
    if kind in ("integer", "number"):
        return schema.get("minimum", 1)
    if kind == "boolean":
        return True
    if schema.get("format") == "binary":
        return ("a.sh", b"echo a")
    if schema.get("format") == "date-time":
        return "2027-01-01T00:00:00Z"
    if schema.get("format") == "date":
        return "2027-01-01"
    if schema.get("format") == "uuid":
        return "00000000-0000-4000-8000-000000000000"
    # The MAC pattern, the one pattern a required list of strings has.
    if "(:[0-9A-Fa-f]{2}){5}" in schema.get("pattern", ""):
        return "00:11:22:33:44:55"
    return "a" * max(1, schema.get("minLength", 1))


@pytest.fixture
def mock() -> Iterator[str]:
    assert PRISM.exists(), 'Prism is not installed: run "npm ci" in spec/tools/prism'
    child = subprocess.Popen(
        ["node", str(PRISM), "mock", "-p", "0", "-h", "127.0.0.1", str(SPEC)],
        env={**os.environ, "SCARF_ANALYTICS": "false", "NO_COLOR": "1"},
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    assert child.stdout
    drain = None
    try:
        log = ""
        for line in child.stdout:
            log += line
            found = re.search(r"listening on (http://127\.0\.0\.1:\d+)", line)
            if found:
                break
        else:
            pytest.fail(f"Prism ended: {log[-2000:]}")
        # A full stdout pipe stops Prism from answering the remaining requests.
        drain = Thread(target=child.stdout.read, daemon=True)
        drain.start()
        yield found[1]
    finally:
        child.kill()
        child.wait()
        if drain is not None:
            drain.join()
        child.stdout.close()


# What HTTP and the library send by themselves. Every other header of a request must be one
# the operation declares.
TRANSPORT = {
    "accept", "accept-encoding", "authorization", "connection", "content-length", "content-type",
    "host", "user-agent",
}  # fmt: skip


def resolved(parameter: dict[str, Any]) -> dict[str, Any]:
    ref = parameter.get("$ref", "")
    return DOCUMENT["components"]["parameters"][ref.rpartition("/")[2]] if ref else parameter


def undeclared(operation: dict[str, Any], request: httpx.Request) -> list[str]:
    """The query names and headers that the operation does not declare.

    The mock ignores them, so a misspelled sort or If-Match would pass it.
    """
    declared = [resolved(one) for one in operation.get("parameters", [])]
    headers = {one["name"].lower() for one in declared if one["in"] == "header"}
    query = {one["name"] for one in declared if one["in"] == "query"}
    deep = tuple(f"{one['name']}[" for one in declared if one.get("style") == "deepObject")
    return [
        f"query {name}"
        for name in request.url.params.keys()
        if name not in query and not (deep and name.startswith(deep))
    ] + [f"header {name}" for name in request.headers if name not in TRANSPORT | headers]


def snake(name: str) -> str:
    return re.sub(r"(?<=[a-z0-9])(?=[A-Z])", "_", name.replace("-", "_")).lower()


def test_cl_8_every_generated_operation_is_accepted(mock: str) -> None:
    fog = FogClient(mock, StaticToken("fog_mock"), allow_http=True, max_retries=0, timeout=120)
    transport = fog._transport
    sent: list[httpx.Request] = []

    def see(request: httpx.Request) -> None:
        # Prism serves the paths at its root. The client itself still sees /api/v2.
        request.url = request.url.copy_with(path=request.url.path.replace("/api/v2/", "/", 1))
        sent.append(request)

    transport._http.event_hooks = {**transport._http.event_hooks, "request": [see]}
    by_path = {
        resource._path: resource for resource in vars(fog).values() if hasattr(resource, "_path")
    }
    called, failures, response_only = 0, {}, []
    methods_used = set()
    for path, item in DOCUMENT["paths"].items():
        for verb, op in item.items():
            called += 1
            base, has_id, action = path.partition("/{id}")
            # A list of what belongs to one object is a resource with the whole path.
            own = by_path.get(path) if verb == "get" else None
            resource = own or by_path.get(base)
            resource = resource or by_path[max(filter(base.startswith, by_path), key=len)]
            args: list[Any] = [1 for _ in re.finditer(r"\{[a-zA-Z][a-zA-Z0-9]*\}", path)]
            match: dict[str, Any] = {}
            request_body = op.get("requestBody", {})
            content = request_body.get("content")
            if content:
                body = sample(next(iter(content.values()))["schema"])
                # A body that the document makes optional is a keyword argument.
                if request_body.get("required"):
                    args.append(body)
                else:
                    match["body"] = body
            listed = verb == "get" and (not has_id or resource._path == path)
            listed = listed and hasattr(resource, "list")
            if listed:
                name = "list"
            elif action or resource._path != base:
                name = snake(op["operationId"].partition("_")[2])
            elif verb == "post":
                name = "create"
            else:
                name = CRUD[verb]
            if not hasattr(resource, name):
                name = snake(op["operationId"].partition("_")[2])
            methods_used.add((type(resource).__name__, name))
            # Where the operation takes one, so a misspelled name shows.
            names = {resolved(one)["name"] for one in op.get("parameters", [])}
            if "If-Match" in names:
                match["if_match"] = '"1"'
            if "If-None-Match" in names:
                match["if_none_match"] = '"1"'
            sent.clear()
            try:
                if listed:
                    # Rows with no id are asked about by the first field the document names.
                    fields = [
                        DOCUMENT["components"]["schemas"][
                            one["schema"]["items"]["$ref"].rpartition("/")[2]
                        ]["enum"]
                        for one in map(resolved, op.get("parameters", []))
                        if one["name"] == "fields"
                    ]
                    key = "id" if not fields or "id" in fields[0] else fields[0][0]
                    options = {"limit": 2, "sort": [key], "fields": [key], "filter": {key: 1}}
                    query: Any = {key: value for key, value in options.items() if key in names}
                    answer: Any = next(resource.list(*args, **query).by_page())
                    assert isinstance(answer.data, list)
                else:
                    answer = getattr(resource, name)(*args, **match)
                    assert 200 <= answer.status < 300
                    if answer.status not in (202, 204):
                        assert isinstance(answer.data, (dict, list))
                found = json.loads(answer.headers.get("sl-violations", "[]"))
                asked = [v for v in found if (v.get("location") or [""])[0] != "response"]
                assert asked == [], "the request does not match the document"
                wrong = [found for request in sent for found in undeclared(op, request)]
                assert sent and wrong == [], f"sent, and not declared: {wrong}"
                if found:
                    response_only.append(op["operationId"])
            except (FogApiError, AssertionError) as error:
                more = error.headers.get("sl-violations") if isinstance(error, FogApiError) else ""
                failures[op["operationId"]] = f"{error} {more}"[:500]
    fog.close()
    assert called > 300 and len(methods_used) == called
    print(f"operations: {called}; answers with a response violation: {response_only}")
    assert {key: why for key, why in failures.items() if key not in GAPS} == {}
    assert [key for key in GAPS if key not in failures] == [], "listed gaps that now pass"
