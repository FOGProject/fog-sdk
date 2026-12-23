# MIT License
# Copyright (c) 2026 FOG Project
"""Runs the client against the scratch FOG of ci/scratch-fog.

It creates and deletes hosts, so it refuses a server that is not on loopback.
FOG_SCRATCH_ENV names the scratch.env file. Default: ci/scratch-fog/.work.
"""

from __future__ import annotations

import contextlib
import os
import uuid
from collections.abc import Callable, Iterator
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

import httpx
import pytest

from fogsdk_v2 import (
    ClientCredentials,
    FogAuthenticationError,
    FogClient,
    FogConnectionError,
    FogError,
    FogNotFoundError,
    FogPreconditionFailedError,
    FogValidationError,
    StaticToken,
)

pytestmark = pytest.mark.live

Connect = Callable[..., FogClient]


@pytest.fixture(scope="module")
def env() -> dict[str, str]:
    default = Path(__file__).parents[3] / "ci/scratch-fog/.work/scratch.env"
    text = Path(os.environ.get("FOG_SCRATCH_ENV") or default).read_text()
    found = dict(line.split("=", 1) for line in text.splitlines() if line)
    host = httpx.URL(found["FOG_URL"]).host
    assert host in ("127.0.0.1", "::1", "localhost"), "FOG_URL is not a loopback address"
    return found


@pytest.fixture
def connect(env: dict[str, str]) -> Iterator[Connect]:
    made: list[FogClient] = []

    def client(credential: Any, **options: Any) -> FogClient:
        options = {"ca": Path(env["FOG_CA"]).read_text(), **options}
        made.append(FogClient(env["FOG_URL"], credential, **options))
        return made[-1]

    yield client
    for fog in made:
        fog.close()


@pytest.fixture
def fog(env: dict[str, str], connect: Connect) -> FogClient:
    return connect(StaticToken(env["FOG_TOKEN"]))


@pytest.fixture
def hosts(fog: FogClient) -> Iterator[list[int]]:
    """The ids of the hosts a test made, which are deleted after it."""
    made: list[int] = []
    yield made
    for host in made:
        # One that fails must not leave the others. The test deleted some itself.
        with contextlib.suppress(FogError):
            fog.hosts.delete(host)


def named(prefix: str) -> str:
    return prefix + uuid.uuid4().hex[:8]


@pytest.mark.parametrize("kind", ["token", "client credentials"])
def test_create_read_change_and_delete_a_host(
    env: dict[str, str], connect: Connect, hosts: list[int], kind: str
) -> None:
    credential = (
        StaticToken(env["FOG_TOKEN"])
        if kind == "token"
        else ClientCredentials(env["FOG_OAUTH_CLIENT_ID"], env["FOG_OAUTH_CLIENT_SECRET"])
    )
    fog = connect(credential)
    made = fog.hosts.create({"name": named("py")})
    host = made.data["id"]
    hosts.append(host)
    assert made.status == 201

    read = fog.hosts.get(host)
    assert read.etag and read.request_id
    fog.hosts.patch(host, {"description": "one"}, if_match=read.etag)
    with pytest.raises(FogPreconditionFailedError) as stale:
        fog.hosts.patch(host, {"description": "two"}, if_match=read.etag)
    assert stale.value.status == 412

    saved = fog.hosts.modify(host, lambda h: {"description": f"{h['description']}!"})
    assert saved.data["description"] == "one!"

    fog.hosts.delete(host)
    with pytest.raises(FogNotFoundError) as gone:
        fog.hosts.get(host)
    assert gone.value.request_id


def test_a_list_reads_every_cursor_page(fog: FogClient, hosts: list[int]) -> None:
    prefix = named("pl")
    for n in range(5):
        hosts.append(fog.hosts.create({"name": f"{prefix}-{n}"}).data["id"])
    query: Any = {"filter": {"name": {"like": f"{prefix}*"}}, "sort": ["name"], "limit": 2}
    assert [host["id"] for host in fog.hosts.list(**query)] == hosts


def test_the_same_post_twice_with_one_key_makes_one_host(fog: FogClient, hosts: list[int]) -> None:
    name, key = named("pk"), str(uuid.uuid4())
    first = fog.hosts.create({"name": name}, idempotency_key=key)
    hosts.append(first.data["id"])
    second = fog.hosts.create({"name": name}, idempotency_key=key)
    assert second.data["id"] == first.data["id"]


def test_refusals_become_the_right_error_class(fog: FogClient, connect: Connect) -> None:
    with pytest.raises(FogAuthenticationError):
        connect(StaticToken("fog_" + "0" * 40)).hosts.get(1)
    with pytest.raises(FogValidationError) as invalid:
        fog.hosts.create({"name": ""})
    assert invalid.value.errors


def test_without_the_ca_the_certificate_is_refused(env: dict[str, str], connect: Connect) -> None:
    with pytest.raises(FogError) as caught:
        connect(StaticToken(env["FOG_TOKEN"]), ca=None, max_retries=0).hosts.get(1)
    assert isinstance(caught.value, FogConnectionError)


def test_a_webhook_is_made_its_secret_rotated_and_deleted(fog: FogClient) -> None:
    made = fog.webhooks.create({"name": named("pw"), "url": "https://example.com/in"})
    hook, secret = made.data["id"], made.data["secret"]
    try:
        assert made.status == 201
        assert made.data["apiVersion"] == "v2"
        assert secret and secret not in repr(made)
        rotated = fog.webhooks.rotate_secret(hook)
        assert rotated.data["secret"] not in ("", secret)
    finally:
        fog.webhooks.delete(hook)
    with pytest.raises(FogNotFoundError):
        fog.webhooks.get(hook)


def test_an_agent_token_is_made_and_deleted(fog: FogClient) -> None:
    expires = (datetime.now(timezone.utc) + timedelta(hours=1)).strftime("%Y-%m-%dT%H:%M:%SZ")
    made = fog.agent_tokens.create({"name": named("pa"), "expiresTime": expires})
    assert made.data["token"]
    fog.agent_tokens.delete(made.data["id"])
    assert made.data["id"] not in [row["id"] for row in fog.agent_tokens.list()]
