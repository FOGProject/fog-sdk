# MIT License
# Copyright (c) 2026 FOG Project
"""The operations whose answer holds a secret, and the agent operations."""

from __future__ import annotations

import inspect
from collections.abc import Callable
from typing import Any

import pytest
from stub import Answer, Drop, FakeClock, Stub, page, problem

from fogsdk_v2 import FogApiError, FogClient, FogConnectionError, FogError
from fogsdk_v2._generated import rules

SECRET = "whsec_not_to_be_shown"
ISSUED = Answer(201, {"id": 3, "secret": SECRET, "pin": SECRET, "token": SECRET})
URL = "https://example.com/in"

Call = Callable[..., Any]
ANSWERS: list[tuple[str, str, Call]] = [
    ("/webhooks", "secret", lambda fog, **o: fog.webhooks.create({"url": URL}, **o)),
    (
        "/webhooks/3/actions/rotate-secret",
        "secret",
        lambda fog, **o: fog.webhooks.rotate_secret(3, **o),
    ),
    ("/boot-pins", "pin", lambda fog, **o: fog.boot_pins.create({"imageId": 1}, **o)),
    (
        "/agent-tokens",
        "token",
        lambda fog, **o: fog.agent_tokens.create(
            {"name": "a", "expiresTime": "2030-01-01T00:00:00Z"}, **o
        ),
    ),
    ("/webhooks", "secret", lambda fog, **o: fog.request("POST", "/webhooks", body={}, **o)),
    ("/webhooks", "secret", lambda fog, **o: fog.resource("/webhooks").create({"url": URL}, **o)),
]


def refuses(path: str) -> bool:
    """Whether the document lists no key on it. That can be none of them."""
    return path.replace("/3/", "/{id}/") in rules.KEYLESS_POSTS


KEYLESS = [answer for answer in ANSWERS if refuses(answer[0])]
KEYED = [answer for answer in ANSWERS if not refuses(answer[0])]


@pytest.mark.parametrize(("path", "field", "call"), KEYED)
def test_rt_4_a_post_that_answers_with_a_secret_sends_a_key(
    fog: FogClient, stub: Stub, path: str, field: str, call: Call
) -> None:
    stub.script(Drop, ISSUED)
    call(fog, idempotency_key="mine")
    assert [r.headers["idempotency-key"] for r in stub.requests] == ["mine", "mine"]


@pytest.mark.parametrize(("path", "field", "call"), KEYLESS)
def test_rt_9_a_post_the_document_lists_no_key_on_sends_none(
    fog: FogClient, stub: Stub, path: str, field: str, call: Call
) -> None:
    stub.script(ISSUED, ISSUED)
    call(fog)
    call(fog, idempotency_key=False)
    assert [r.target for r in stub.requests] == [f"/fog/api/v2{path}"] * 2
    assert all("idempotency-key" not in r.headers for r in stub.requests)


@pytest.mark.parametrize(("path", "field", "call"), KEYLESS)
def test_rt_9_a_key_the_caller_gives_is_refused(
    fog: FogClient, stub: Stub, path: str, field: str, call: Call
) -> None:
    for options in ({"idempotency_key": "mine"}, {"headers": {"Idempotency-Key": "mine"}}):
        with pytest.raises(FogError, match="takes no Idempotency-Key"):
            call(fog, **options)
    assert stub.requests == []


@pytest.mark.skipif(not refuses("/webhooks"), reason="the document lists a key on it")
def test_rt_9_a_path_with_escapes_is_read_as_the_server_reads_it(
    fog: FogClient, stub: Stub
) -> None:
    with pytest.raises(FogError, match="takes no Idempotency-Key"):
        fog.request("POST", "/%77ebhooks", body={}, idempotency_key="mine")
    assert not stub.requests


@pytest.mark.parametrize(("path", "field", "call"), KEYLESS)
def test_rt_9_a_lost_connection_and_a_5xx_are_not_retried(
    fog: FogClient, stub: Stub, path: str, field: str, call: Call
) -> None:
    for failure in (Drop, problem(500, "server.internal"), problem(503, "server.unavailable")):
        stub.requests.clear()
        stub.script(failure)
        with pytest.raises((FogApiError, FogConnectionError)) as raised:
            call(fog)
        assert raised.value.idempotency_key is None
        assert len(stub.requests) == 1


@pytest.mark.parametrize(("path", "field", "call"), KEYLESS)
def test_rt_9_a_429_and_a_503_with_retry_after_are_retried(
    fog: FogClient, stub: Stub, clock: FakeClock, path: str, field: str, call: Call
) -> None:
    stub.script(problem(429, "rate_limit.exceeded"), ISSUED)
    call(fog)
    stub.script(problem(503, "server.unavailable", {"Retry-After": "3"}), ISSUED)
    call(fog)
    assert clock.sleeps == [0.5, 3]
    assert len(stub.requests) == 4


@pytest.mark.parametrize(("path", "field", "call"), ANSWERS)
def test_dt_8_the_text_of_the_data_shows_no_secret(
    fog: FogClient, stub: Stub, path: str, field: str, call: Call
) -> None:
    stub.script(Answer(201, {"id": 3, field: SECRET}))
    answer = call(fog)
    assert answer.data[field] == SECRET
    for shown in (repr(answer), str(answer), repr(answer.data), str(answer.data), f"{answer.data}"):
        assert SECRET not in shown
        assert "[redacted]" in shown


def test_dt_8_an_answer_that_is_not_json_keeps_no_body(fog: FogClient, stub: Stub) -> None:
    stub.script(Answer(201, f'{{"secret":"{SECRET}"'))
    with pytest.raises(FogApiError) as raised:
        fog.webhooks.create({"url": URL})
    assert raised.value.body == ""
    assert SECRET not in repr(raised.value)


def test_the_agent_operations_reach_their_paths(fog: FogClient, stub: Stub) -> None:
    decided = Answer(200, {"id": 2, "hostId": 5, "state": "issued"})
    gone = Answer(204)
    stub.script(page([{"id": 2}]), decided, decided, page([{"id": 4}]), gone, gone, gone)
    assert [row["id"] for row in fog.agent_enrollments.list()] == [2]
    assert fog.agent_enrollments.approve(2).data["hostId"] == 5
    fog.agent_enrollments.deny(2)
    assert [row["id"] for row in fog.agent_tokens.list()] == [4]
    fog.agent_tokens.delete(4)
    fog.boot_pins.delete(6)
    fog.hosts.remove_agent_seat(5, {"os": "linux"})
    assert [f"{r.method} {r.target.removeprefix('/fog/api/v2')}" for r in stub.requests] == [
        "GET /agent-enrollments",
        "POST /agent-enrollments/2/actions/approve",
        "POST /agent-enrollments/2/actions/deny",
        "GET /agent-tokens",
        "DELETE /agent-tokens/4",
        "DELETE /boot-pins/6",
        "POST /hosts/5/actions/remove-agent-seat",
    ]
    assert all("idempotency-key" in r.headers for r in stub.requests if r.method == "POST")
    assert stub.requests[6].json == {"os": "linux"}


def test_a_delete_with_no_version_to_compare_offers_no_if_match(fog: FogClient) -> None:
    for resource in (fog.boot_pins, fog.agent_tokens):
        assert "if_match" not in inspect.signature(resource.delete).parameters
    assert "if_match" in inspect.signature(fog.hosts.delete).parameters


def test_a_denied_enrollment_can_be_reopened_with_its_version(fog: FogClient, stub: Stub) -> None:
    version = "2:0123456789abcdef0123456789abcdef"
    stub.script(
        page([{"id": 2, "state": "denied", "decisionVersion": version}]),
        Answer(200, {"id": 2, "hostId": 5, "state": "pending"}),
    )
    rows = list(fog.agent_enrollments.list(filter={"state": "denied"}))
    result = fog.agent_enrollments.allow_again(rows[0]["id"], {"decisionVersion": version})
    assert result.data["state"] == "pending"
    assert "filter%5Bstate%5D=denied" in stub.requests[0].target
    assert stub.requests[1].target.endswith("/agent-enrollments/2/actions/allow-again")
    assert stub.requests[1].json == {"decisionVersion": version}
