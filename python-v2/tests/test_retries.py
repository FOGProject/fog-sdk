# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import threading
import uuid
from email.utils import formatdate
from typing import Any

import pytest
from stub import NOW, Answer, Drop, FakeClock, Hang, Request, Stub, problem

from fogsdk_v2 import (
    FogApiError,
    FogClient,
    FogConflictError,
    FogConnectionError,
    FogError,
    FogIdempotencyError,
    FogNotFoundError,
    FogRateLimitError,
    FogServerError,
)

OK = Answer(200, {"id": 1})
UNAVAILABLE = problem(503, "server.unavailable")
LIMITED = problem(429, "rate_limit.exceeded")
GONE = problem(404, "host.not_found")
METHODS = ["GET", "HEAD", "PUT", "PATCH", "DELETE", "POST"]


@pytest.mark.parametrize("method", METHODS)
def test_rt_1_every_method_is_retried(
    fog: FogClient, stub: Stub, clock: FakeClock, method: str
) -> None:
    stub.script(UNAVAILABLE, LIMITED, OK, Drop, Drop, OK)
    body = None if method in ("GET", "HEAD", "DELETE") else {"a": 1}
    assert fog.request(method, "/hosts/1", body=body).status == 200
    assert fog.request(method, "/hosts/1", body=body).status == 200
    assert clock.sleeps == [0.5, 1, 0.5, 1]
    assert len({(r.method, r.target, r.body) for r in stub.requests}) == 1


@pytest.mark.parametrize("status", [400, 401, 404, 408, 409, 412, 422, 500, 502, 504])
def test_rt_1_no_other_status_is_retried(fog: FogClient, stub: Stub, status: int) -> None:
    stub.script(Answer(status, "no"))
    with pytest.raises(FogApiError) as caught:
        fog.hosts.get(1)
    assert caught.value.status == status


def test_rt_1_a_refused_connection_is_retried(make: Any, stub: Stub, clock: FakeClock) -> None:
    closed = Stub()
    closed.close()
    with pytest.raises(FogConnectionError) as caught:
        make(base_url=closed.url).hosts.get(1)
    assert clock.sleeps == [0.5, 1]
    assert "ConnectError" in str(caught.value)


def test_rt_1_an_error_of_the_connection_is_a_lost_answer(fog: FogClient, stub: Stub) -> None:
    stub.script(Drop, GONE)
    result = fog.hosts.delete(1)
    assert (result.status, result.data) == (404, None)
    assert result.headers["Content-Type"] == "application/problem+json"


def test_rt_1_a_timeout_is_a_lost_answer(fog: FogClient, stub: Stub, clock: FakeClock) -> None:
    arrived = threading.Event()
    real = clock.wait

    def hang(_: Request) -> type:
        arrived.set()
        return Hang

    def wait(answer: Any, seconds: float) -> bool:
        clock.wait = real  # type: ignore[method-assign]
        assert arrived.wait(10)
        return False

    clock.wait = wait  # type: ignore[method-assign]
    stub.script(hang, GONE)
    assert fog.hosts.delete(1).status == 404


def test_rt_1_a_lost_answer_is_remembered_through_other_retries(fog: FogClient, stub: Stub) -> None:
    stub.script(Drop, UNAVAILABLE, GONE)
    assert fog.hosts.delete(1).status == 404


@pytest.mark.parametrize("first", [None, UNAVAILABLE, LIMITED], ids=str)
def test_rt_1_a_404_with_no_lost_answer_raises(fog: FogClient, stub: Stub, first: Any) -> None:
    stub.script(*filter(None, [first, GONE]))
    with pytest.raises(FogNotFoundError):
        fog.hosts.delete(1)


@pytest.mark.parametrize(
    "answer",
    [Answer(404, "<html>"), problem(404, "host.gone"), problem(410, "host.not_found")],
    ids=str,
)
def test_rt_1_any_other_answer_does_not_mean_deleted(
    fog: FogClient, stub: Stub, answer: Answer
) -> None:
    stub.script(Drop, answer)
    with pytest.raises(FogApiError):
        fog.hosts.delete(1)


@pytest.mark.xfail(
    strict=True,
    reason="v2.config.json names request.not_found, which does not exist. It becomes "
    "route.not_found on feat/v2-clients.",
)
def test_rt_1_a_route_that_does_not_exist_does_not_mean_deleted(fog: FogClient, stub: Stub) -> None:
    stub.script(Drop, problem(404, "route.not_found"))
    with pytest.raises(FogNotFoundError):
        fog.hosts.delete(1)


def test_rt_1_the_codes_that_do_not_mean_deleted_come_from_the_rules(
    fog: FogClient, stub: Stub, monkeypatch: pytest.MonkeyPatch
) -> None:
    from fogsdk_v2._generated import rules

    monkeypatch.setattr(rules, "DELETE_NOT_GONE_CODES", ("route.not_found",))
    stub.script(Drop, problem(404, "route.not_found"))
    with pytest.raises(FogNotFoundError):
        fog.hosts.delete(1)


@pytest.mark.parametrize("method", ["GET", "PATCH", "POST"])
def test_rt_1_only_a_delete_counts_as_done(fog: FogClient, stub: Stub, method: str) -> None:
    stub.script(Drop, GONE)
    with pytest.raises(FogNotFoundError):
        fog.request(method, "/hosts/1")


def test_rt_2_the_waits(make: Any, stub: Stub, clock: FakeClock) -> None:
    fog = make(max_retries=7)
    stub.script(*[UNAVAILABLE] * 8)
    with pytest.raises(FogServerError):
        fog.hosts.get(1)
    assert clock.sleeps == [0.5, 1, 2, 4, 8, 8, 8]


def test_rt_2_the_random_part_takes_up_to_a_quarter_off(
    fog: FogClient, stub: Stub, clock: FakeClock
) -> None:
    parts = iter([1.0, 0.5])
    fog._transport.random = lambda: next(parts)
    stub.script(UNAVAILABLE, UNAVAILABLE, OK)
    fog.hosts.get(1)
    assert clock.sleeps == [0.375, 0.875]


def test_rt_2_two_retries_by_default(fog: FogClient, stub: Stub, clock: FakeClock) -> None:
    stub.script(UNAVAILABLE, Drop, LIMITED)
    with pytest.raises(FogRateLimitError):
        fog.hosts.get(1)
    assert len(stub.requests) == 3


def test_rt_2_many_retries_do_not_overflow(fog: FogClient) -> None:
    assert fog._transport._backoff(5000) == 8


def at(seconds: float) -> str:
    return formatdate(NOW + seconds, usegmt=True)


@pytest.mark.parametrize(
    ("header", "wait"),
    [
        ("0", 0),
        ("7", 7),
        ("120", 120),
        (at(30), 30),
        (at(120), 120),
        (at(0), 0.5),
        (at(-30), 0.5),
        ("", 0.5),
        ("soon", 0.5),
        ("-5", 0.5),
        ("1.5", 0.5),
        ("+5", 0.5),
        ("0x10", 0.5),
        ("2027-01-15T08:00:30Z", 0.5),
        ("Fri, 99 Jan 2027 08:00:30 GMT", 0.5),
        (at(30).replace("GMT", "+0000"), 0.5),
    ],
)
def test_rt_3_retry_after(
    fog: FogClient, stub: Stub, clock: FakeClock, header: str, wait: float
) -> None:
    stub.script(problem(503, "server.unavailable", {"Retry-After": header}), OK)
    fog.hosts.get(1)
    assert clock.sleeps == [wait]


@pytest.mark.parametrize("header", ["121", at(121), "9" * 400])
def test_rt_3_a_long_wait_raises_at_once(
    fog: FogClient, stub: Stub, clock: FakeClock, header: str
) -> None:
    stub.script(problem(429, "rate_limit.exceeded", {"Retry-After": header}))
    with pytest.raises(FogRateLimitError) as caught:
        fog.hosts.get(1)
    assert clock.sleeps == []
    assert caught.value.retry_after and caught.value.retry_after > 120


def test_rt_4_a_post_sends_one_key_and_the_same_bytes(fog: FogClient, stub: Stub) -> None:
    stub.script(Drop, UNAVAILABLE, OK, OK)
    fog.hosts.create({"name": "a"})
    fog.hosts.create({"name": "a"})
    keys = [request.headers["Idempotency-Key"] for request in stub.requests]
    assert len(set(keys[:3])) == 1 and keys[3] != keys[0]
    assert len({request.body for request in stub.requests}) == 1
    assert str(uuid.UUID(keys[0], version=4)) == keys[0]


def test_rt_4_only_a_post_has_a_key(fog: FogClient, stub: Stub) -> None:
    stub.script(OK, OK, OK, OK)
    fog.hosts.get(1)
    fog.hosts.patch(1, {})
    fog.request("PUT", "/hosts/1", body={}, idempotency_key="k")
    fog.hosts.delete(1)
    assert not [r for r in stub.requests if "Idempotency-Key" in r.headers]


@pytest.mark.parametrize("name", ["Idempotency-Key", "idempotency-key"])
def test_rt_4_the_caller_gives_the_key(fog: FogClient, stub: Stub, name: str) -> None:
    stub.script(OK, OK, OK, OK)
    fog.hosts.create({"name": "a"}, idempotency_key="mine")
    fog.hosts.create({"name": "a"}, headers={name: "header"})
    fog.hosts.create({"name": "a"}, headers={name: "header"}, idempotency_key="option")
    fog.hosts.create({"name": "a"}, headers={name: "header"}, idempotency_key=False)
    sent = [request.headers.get_list("Idempotency-Key") for request in stub.requests]
    assert sent == [["mine"], ["header"], ["option"], []]


@pytest.mark.parametrize("key", ["", " ", "   ", "a" * 256, "a\nb", "a\tb", "caf\u00e9", 5, True])
def test_rt_4_a_key_that_cannot_be_used_raises(fog: FogClient, stub: Stub, key: Any) -> None:
    with pytest.raises(FogError):
        fog.hosts.create({"name": "a"}, idempotency_key=key)
    with pytest.raises(FogError):
        fog.hosts.create({"name": "a"}, headers={"Idempotency-Key": key})
    assert stub.requests == []


def test_rt_4_the_longest_key(fog: FogClient, stub: Stub) -> None:
    stub.script(OK)
    fog.hosts.create({"name": "a"}, idempotency_key="~" * 255)
    assert stub.last.headers["Idempotency-Key"] == "~" * 255


@pytest.mark.parametrize(
    "step", [UNAVAILABLE, LIMITED, Drop, problem(409, "idempotency.in_progress")], ids=str
)
def test_rt_5_a_post_without_a_key_is_never_retried(fog: FogClient, stub: Stub, step: Any) -> None:
    stub.script(step)
    with pytest.raises(FogError) as caught:
        fog.hosts.create({"name": "a"}, idempotency_key=False)
    assert len(stub.requests) == 1
    assert caught.value.idempotency_key is None


def test_rt_6_a_first_attempt_that_still_runs_is_waited_for(
    fog: FogClient, stub: Stub, clock: FakeClock
) -> None:
    running = problem(409, "idempotency.in_progress", {"Retry-After": "3"})
    stub.script(running, OK, running, running, running)
    fog.hosts.create({"name": "a"})
    assert clock.sleeps == [3]
    with pytest.raises(FogIdempotencyError):
        fog.hosts.create({"name": "a"})


@pytest.mark.parametrize("code", ["idempotency.key_reused", "request.conflict"])
def test_rt_6_no_other_409_is_retried(fog: FogClient, stub: Stub, code: str) -> None:
    stub.script(problem(409, code))
    with pytest.raises((FogIdempotencyError, FogConflictError)):
        fog.hosts.create({"name": "a"})


@pytest.mark.parametrize("headers", [{}, {"Retry-After": "1"}])
def test_rt_7_auth_failures_are_never_retried(fog: FogClient, stub: Stub, headers: Any) -> None:
    stub.script(problem(429, "rate_limit.auth_failures", headers))
    with pytest.raises(FogRateLimitError):
        fog.hosts.get(1)
    assert len(stub.requests) == 1


def test_rt_8_no_retries(make: Any, stub: Stub, clock: FakeClock) -> None:
    stub.script(UNAVAILABLE, Drop)
    with pytest.raises(FogServerError):
        make(max_retries=0).hosts.get(1)
    with pytest.raises(FogConnectionError):
        make().hosts.get(1, max_retries=0)
    assert clock.sleeps == []
