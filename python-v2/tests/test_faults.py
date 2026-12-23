# MIT License
# Copyright (c) 2026 FOG Project
"""Answers that are broken or hostile, and waits."""

from __future__ import annotations

import base64
import copy
import dataclasses
import socket
import threading
import traceback
from collections.abc import Callable, Iterator
from typing import Any

import pytest
from stub import Answer, FakeClock, Stub, held, in_threads, page, problem, token, wait_for

from fogsdk_v2 import (
    ClientCredentials,
    FogApiError,
    FogAuthenticationError,
    FogClient,
    FogConnectionError,
    FogError,
    FogNotFoundError,
    FogPreconditionFailedError,
    FogServerError,
    StaticToken,
)

Make = Callable[..., FogClient]
BASIC = base64.b64encode(b"probe-id:probe-secret-XYZ").decode()
SECRETS = ("fog_PROBEtok", "probe-secret-XYZ", BASIC, "whsec_ONETIME")


class Raw:
    """A server that answers bytes which are no HTTP. `answer` gets the Authorization sent."""

    def __init__(self, answer: Callable[[str], str]) -> None:
        self._socket = socket.create_server(("127.0.0.1", 0))
        self.url = f"http://127.0.0.1:{self._socket.getsockname()[1]}/fog"
        self._answer = answer
        threading.Thread(target=self._serve, daemon=True).start()

    def _serve(self) -> None:
        while True:
            try:
                connection, _ = self._socket.accept()
            except OSError:
                return
            with connection:
                read = b""
                while b"\r\n\r\n" not in read and (more := connection.recv(65536)):
                    read += more
                lines = read.decode("latin-1").split("\r\n")
                sent = next((v for k, _, v in (x.partition(": ") for x in lines)
                             if k.lower() == "authorization"), "")  # fmt: skip
                connection.sendall(self._answer(sent).encode("latin-1"))

    def close(self) -> None:
        self._socket.close()


BROKEN = {
    "header": lambda sent: f"HTTP/1.1 200 OK\r\nbad header {sent}\r\n\r\n",
    "status": lambda sent: f"{sent} nope\r\n\r\n",
    "chunk": lambda sent: (
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
        f'{sent}\r\n{{"secret":"whsec_ONETIME"}}\r\n'
    ),
}


@pytest.fixture(params=list(BROKEN))
def broken(request: pytest.FixtureRequest) -> Iterator[Raw]:
    server = Raw(BROKEN[request.param])
    yield server
    server.close()


@pytest.mark.parametrize(
    "credential",
    [StaticToken("fog_PROBEtok"), ClientCredentials("probe-id", "probe-secret-XYZ")],
    ids=["static", "oauth"],
)
def test_cl_11_a_broken_answer_puts_no_credential_in_the_error(
    broken: Raw, credential: Any
) -> None:
    fog = FogClient(broken.url, credential, allow_http=True, max_retries=0)
    calls = (
        lambda: fog.hosts.get(1),
        lambda: fog.webhooks.create({"name": "a", "url": "https://example.com/"}),
    )
    for call in calls:
        with pytest.raises(FogError) as caught:
            call()
        seen: list[str] = ["".join(traceback.format_exception(caught.value))]
        error: BaseException | None = caught.value
        while error:
            seen += [str(error), repr(error.args), repr(vars(error))]
            # The error of httpx is not handed on: it holds the request.
            assert type(error).__module__.startswith("fogsdk_v2")
            error = error.__cause__ or error.__context__
        for secret in SECRETS:
            assert not any(secret in text for text in seen), f"{secret} is shown"
    fog.close()


def test_cl_11_a_very_long_token_is_redacted(make: Make, stub: Stub) -> None:
    long = "fog_" + "ab/cd" * 4000
    stub.script(*[problem(503, "server.busy", detail=f"saw Bearer {long}")] * 3)
    with pytest.raises(FogServerError) as caught:
        make(credential=StaticToken(long)).hosts.get(1)
    assert caught.value.detail == "saw Bearer [redacted]"
    assert long[:40] not in str(caught.value) + caught.value.body


@pytest.mark.parametrize(
    "status, code, expected",
    [
        (404, "resource.not_found", FogNotFoundError),
        (412, "request.precondition_failed", FogPreconditionFailedError),
    ],
)
@pytest.mark.parametrize("value", ["1.1 pr\u00f6xy", "1.1 pr\u00c3\u00b6xy", "\u00ff"])
def test_er_7_a_header_with_other_bytes_than_ascii_keeps_the_status(
    make: Make, stub: Stub, status: int, code: str, expected: type[FogApiError], value: str
) -> None:
    stub.script(problem(status, code, {"Via": value}))
    with pytest.raises(expected) as caught:
        make().hosts.get(1)
    assert caught.value.headers["Via"]


def test_er_7_a_refused_client_is_remembered_past_such_a_header(make: Make, stub: Stub) -> None:
    stub.script(Answer(401, {"error": "invalid_client"}, {"Via": "\u00ff"}))
    fog = make(credential=ClientCredentials("a", "b"))
    for _ in range(3):
        with pytest.raises(FogAuthenticationError):
            fog.hosts.get(1)


@pytest.mark.parametrize(
    "location",
    ["http://[zz]/", "http://999.999.999.999/", "http://xn--a/", "http://[", "/" + "a" * 60000],
)
@pytest.mark.parametrize("status", [302, 307])
def test_er_7_a_redirect_that_cannot_be_parsed_is_one_refused_redirect(
    make: Make, stub: Stub, location: str, status: int
) -> None:
    stub.script(Answer(status, None, {"Location": location}))
    with pytest.raises(FogConnectionError, match=f"{status}, a redirect"):
        make().hosts.create({"name": "a"})


BAD_GZIP = Answer(500, b"<html>not gzip</html>", {"Content-Encoding": "gzip"})


@pytest.mark.parametrize(
    "status, expected", [(500, FogServerError), (403, FogApiError), (200, FogApiError)]
)
def test_er_7_a_body_that_cannot_be_decoded_keeps_the_status(
    make: Make, stub: Stub, status: int, expected: type[FogApiError]
) -> None:
    stub.script(dataclasses.replace(BAD_GZIP, status=status))
    with pytest.raises(expected) as caught:
        make().hosts.create({"name": "a"})
    assert caught.value.status == status
    assert caught.value.idempotency_key


def test_cl_5_a_long_timeout_is_taken(make: Make, stub: Stub) -> None:
    stub.script(page([]))
    assert list(make(timeout=2147483, connect_timeout=2147483).hosts.list()) == []


def test_dt_8_a_copy_of_a_result_with_a_secret_is_made(make: Make, stub: Stub) -> None:
    stub.script(Answer(201, {"id": 1, "secret": "ONE-TIME"}))
    result = make().webhooks.create({"name": "a", "url": "https://example.com/"})
    for copied in (
        dataclasses.asdict(result)["data"],
        dataclasses.astuple(result)[0],
        copy.deepcopy(result).data,
    ):
        assert copied["secret"] == "ONE-TIME"
        assert "ONE-TIME" not in repr(copied)


def test_cr_4_during_an_early_refresh_a_valid_token_does_not_wait(
    make: Make, stub: Stub, clock: FakeClock
) -> None:
    gate = threading.Event()
    fog = make(credential=ClientCredentials("id", "secret"))
    stub.script(token("t1", expires_in=100), page([]))
    list(fog.hosts.list())
    clock.time += 60
    stub.script(held(gate, token("t2", expires_in=100)), page([]), page([]), page([]))
    starter, _ = in_threads(1, lambda: list(fog.hosts.list()))
    wait_for(lambda: len(stub.requests) == 3)
    others, results = in_threads(2, lambda: list(fog.hosts.list()))
    for thread in others:
        thread.join(5)
    assert results == [[], []] and starter[0].is_alive()
    gate.set()
    starter[0].join(5)
    assert stub.bearers == ["", "t1", "", "t1", "t1", "t2"]
