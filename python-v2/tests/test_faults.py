# MIT License
# Copyright (c) 2026 FOG Project
"""Answers that are broken or hostile, and waits."""

from __future__ import annotations

import base64
import copy
import dataclasses
import socket
import threading
import time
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
    FogTimeoutError,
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
                # The body too: a close with bytes unread resets the connection on Windows.
                head, _, body = read.partition(b"\r\n\r\n")
                length = next((int(x.split(b":")[1]) for x in head.lower().split(b"\r\n")
                               if x.startswith(b"content-length:")), 0)  # fmt: skip
                while len(body) < length and (more := connection.recv(65536)):
                    body += more
                lines = head.decode("latin-1").split("\r\n")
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


def short(status: int, part: str) -> str:
    """A Content-Length that the body does not reach."""
    return f"HTTP/1.1 {status} X\r\nContent-Length: 500\r\nConnection: close\r\n\r\n{part}"


def bad_chunk(status: int, part: str) -> str:
    return (
        f"HTTP/1.1 {status} X\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
        f"{len(part):x}\r\n{part}\r\nzz\r\n"
    )


@pytest.fixture(params=[short, bad_chunk], ids=["short", "chunk"])
def cut(request: pytest.FixtureRequest) -> Iterator[Callable[..., tuple[Raw, list[str]]]]:
    """A server whose answers stop early. Each call takes the next one; the last repeats."""
    made: list[Raw] = []

    def serve(*answers: tuple[int, str]) -> tuple[Raw, list[str]]:
        seen: list[str] = []

        def answer(sent: str) -> str:
            seen.append(sent)
            return request.param(*answers[min(len(seen), len(answers)) - 1])

        made.append(Raw(answer))
        return made[-1], seen

    yield serve
    for server in made:
        server.close()


def over(server: Raw, credential: Any = None, **options: Any) -> FogClient:
    fog = FogClient(
        server.url, credential or StaticToken("fog_PROBEtoken"), allow_http=True, **options
    )
    fog._transport.clock = FakeClock()
    return fog


@pytest.mark.parametrize(
    "status, expected, sent",
    [(500, FogServerError, 1), (403, FogApiError, 1), (503, FogServerError, 3)],
)
def test_er_7_an_error_body_that_is_cut_off_keeps_the_status(
    cut: Any, status: int, expected: type[FogApiError], sent: int
) -> None:
    server, seen = cut((status, '{"code":"server.broken"'))
    with pytest.raises(expected) as caught:
        over(server).hosts.create({"name": "a"})
    error = caught.value
    assert (error.status, error.code, error.body) == (status, "", '{"code":"server.broken"')
    assert error.idempotency_key and len(seen) == sent


def test_er_7_a_delete_with_a_cut_500_does_not_report_success(cut: Any) -> None:
    server, seen = cut((500, "x"), (404, ""))
    with pytest.raises(FogServerError):
        over(server).hosts.delete(1)
    assert len(seen) == 1


def test_er_7_a_token_answer_that_is_cut_off_keeps_the_status(cut: Any) -> None:
    server, seen = cut((401, '{"error":"invalid_client"'))
    with pytest.raises(FogApiError) as caught:
        over(server, ClientCredentials("a", "b")).hosts.get(1)
    assert (caught.value.status, caught.value.code) == (401, "")
    assert len(seen) == 1


def test_er_7_a_200_that_is_cut_off_is_a_lost_connection(cut: Any) -> None:
    server, seen = cut((200, '{"id"'))
    with pytest.raises(FogConnectionError):
        over(server).hosts.get(1)
    assert len(seen) == 3


def test_cl_11_the_start_of_a_secret_at_the_end_of_a_cut_body_is_redacted(cut: Any) -> None:
    server, _ = cut((500, "saw Bearer fog_PROBE"))
    with pytest.raises(FogServerError) as caught:
        over(server).hosts.get(1)
    assert caught.value.body == "saw Bearer [redacted]"


def test_er_7_a_redirect_with_a_cut_body_is_one_refused_redirect(cut: Any) -> None:
    server, seen = cut((302, "x"))
    with pytest.raises(FogConnectionError, match="302, a redirect"):
        over(server).hosts.get(1)
    assert len(seen) == 1


@pytest.mark.parametrize("status, expected", [(500, FogServerError), (200, FogTimeoutError)])
def test_er_7_a_body_that_arrives_too_slowly_ends_at_the_timeout(
    stub: Stub, status: int, expected: type[FogError]
) -> None:
    stub.script(Answer(status, "a" * 500, drip=0.02))
    fog = FogClient(stub.url, StaticToken("fog_t"), allow_http=True, max_retries=0, timeout=0.5)
    started = time.monotonic()
    with pytest.raises(expected) as caught:
        fog.hosts.get(1)
    assert time.monotonic() - started < 3
    if isinstance(caught.value, FogApiError):
        assert set(caught.value.body) == {"a"}
    fog.close()


@pytest.mark.parametrize("secret", ["fog_a'b\\c", "fog_a'b\"c"])
def test_cl_11_a_token_with_a_quote_is_redacted_in_the_text_of_a_broken_answer(
    broken: Raw, secret: str
) -> None:
    fog = FogClient(broken.url, StaticToken(secret), allow_http=True, max_retries=0)
    with pytest.raises(FogError) as caught:
        fog.hosts.get(1)
    seen = "".join(traceback.format_exception(caught.value)) + str(caught.value)
    for piece in ("a'b", "a\\'b", "b\\\\c", 'b"c'):
        assert piece not in seen


@pytest.mark.parametrize(
    "secret, character",
    [("p\u00e4ssw\u00f6rd-x", "\u00f6"), ("p\u00e4ssw\U0001f511rd-x", "\U0001f511")],
    ids=["2-bytes", "4-bytes"],
)
def test_cl_11_a_secret_cut_inside_a_character_is_redacted(secret: str, character: str) -> None:
    # Half of the bytes of the character arrive.
    encoded = character.encode()
    part = f"saw {secret.partition(character)[0]}".encode() + encoded[: len(encoded) // 2]
    server = Raw(lambda sent: short(401, part.decode("latin-1")))
    try:
        with pytest.raises(FogApiError) as caught:
            over(server, ClientCredentials("a", secret)).hosts.get(1)
        assert caught.value.body == "saw [redacted]"
    finally:
        server.close()
