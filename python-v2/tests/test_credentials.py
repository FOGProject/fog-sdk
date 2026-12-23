# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import base64
import threading
import time
from typing import Any
from urllib.parse import parse_qs

import pytest
from conftest import TOKEN
from stub import (
    NOW,
    Answer,
    Drop,
    FakeClock,
    Hang,
    Request,
    Stub,
    held,
    in_a_child,
    in_threads,
    problem,
    token,
    wait_for,
)

from fogsdk_v2 import (
    ClientCredentials,
    FogApiError,
    FogAuthenticationError,
    FogClient,
    FogConnectionError,
    FogError,
    FogNotFoundError,
    FogRateLimitError,
    FogServerError,
    StaticToken,
    TokenAnswer,
    TokenContext,
)

TOKEN_CALL = "POST /api/v1/oauth/token"
OK = Answer(200, {"id": 1})
EXPIRED = problem(401, "auth.token_expired")


@pytest.fixture
def fog(make: Any) -> FogClient:
    client: FogClient = make(credential=ClientCredentials("id", "secret"))
    return client


# --- The interface


def test_cr_1_a_credential_gets_its_context(make: Any, stub: Stub, clock: FakeClock) -> None:
    contexts: list[TokenContext] = []
    rejected: list[str | None] = []
    answers: list[TokenAnswer] = []

    class Mine:
        def get_token(self, context: TokenContext) -> str:
            contexts.append(context)
            rejected.append(context.rejected)
            answers.append(context.post(context.token_url, {"X-A": "b"}, "grant=x"))
            return f"mine{len(contexts)}"

    fog = make(credential=Mine(), timeout=33, app_id="app")
    stub.script(Drop, Answer(200, "one"), EXPIRED, Answer(200, "two"), OK)
    fog.hosts.get(1)
    assert [context.token_url for context in contexts] == [f"{stub.url}/api/v1/oauth/token"] * 2
    assert rejected == [None, "mine1"]
    assert [answer.text for answer in answers] == ["one", "two"]
    assert answers[0].status == 200 and answers[0].error is None
    # The post keeps the retry rules, the timeout and the user agent of the client.
    assert clock.sleeps == [0.5]
    assert clock.waits == [33] * 5
    first = stub.requests[0]
    assert first.headers["User-Agent"].startswith("app fog-sdk-python/")
    assert (first.headers["X-A"], first.body) == ("b", b"grant=x")
    assert not [name for name in dir(contexts[0]) if name in ("now", "clock", "time")]


def test_cr_1_the_post_gives_the_error_of_a_failed_answer(make: Any, stub: Stub) -> None:
    class Mine:
        def get_token(self, context: TokenContext) -> str:
            headers = {"Authorization": "Basic " + base64.b64encode(b"id:p%2Fw").decode()}
            body = "client_secret=cs%2F1&refresh_token=rt%2F2&assertion=as%2F3&scope=visible"
            answer = context.post(context.token_url, headers, body)
            assert answer.error and answer.text == answer.error.body
            raise answer.error

    def echo(request: Request) -> Answer:
        basic = request.headers["Authorization"]
        return Answer(400, f"{basic} p%2Fw p%2fw p/w cs/1 rt/2 as/3 cs%2f1 visible")

    stub.script(echo)
    with pytest.raises(FogApiError) as caught:
        make(credential=Mine()).hosts.get(1)
    assert caught.value.body == " ".join(["[redacted]"] * 8) + " visible"


@pytest.mark.parametrize(
    ("authorization", "echo", "expected"),
    [
        # Not form encoded by its maker, so only the password as it was sent matches.
        ("Basic " + base64.b64encode(b"id:p%ff").decode(), "p%ff", "[redacted]"),
        # Only a Basic value holds a password.
        ("Bearer " + base64.b64encode(b"id:visible").decode(), "visible", "visible"),
        ("Basic !", "visible", "visible"),
    ],
)
def test_cr_1_the_post_redacts_the_password_it_sent(
    make: Any, stub: Stub, authorization: str, echo: str, expected: str
) -> None:
    class Mine:
        def get_token(self, context: TokenContext) -> str:
            answer = context.post(context.token_url, {"Authorization": authorization}, "")
            assert answer.error
            raise answer.error

    stub.script(Answer(400, echo))
    with pytest.raises(FogApiError) as caught:
        make(credential=Mine()).hosts.get(1)
    assert caught.value.body == expected


@pytest.mark.parametrize("bad", [None, "", "a b", "a\n", "caf\u00e9", 5, b"a", "a\x7f"])
def test_cr_1_a_token_that_cannot_be_sent_raises(make: Any, stub: Stub, bad: Any) -> None:
    class Mine:
        def get_token(self, context: TokenContext) -> Any:
            return bad

    with pytest.raises(FogError, match="credential") as caught:
        make(credential=Mine()).hosts.get(1)
    assert caught.value.__cause__ is None
    if isinstance(bad, str) and bad:
        assert bad not in str(caught.value)
    assert stub.requests == []


def test_cr_1_a_failure_of_the_credential_is_the_cause(make: Any, stub: Stub) -> None:
    failures: list[BaseException] = [ValueError("vault"), FogError("mine")]

    class Mine:
        def get_token(self, context: TokenContext) -> str:
            raise failures[0]

    fog = make(credential=Mine())
    with pytest.raises(FogError) as caught:
        fog.hosts.get(1)
    assert caught.value.__cause__ is failures.pop(0)
    with pytest.raises(FogError, match="^mine$"):
        fog.hosts.get(1)
    assert stub.requests == []


@pytest.mark.parametrize("bad", [None, "", 5, b"token"])
def test_cr_1_a_missing_value_raises_when_the_credential_is_made(bad: Any) -> None:
    with pytest.raises(FogError, match="token"):
        StaticToken(bad)
    with pytest.raises(FogError, match="client_id"):
        ClientCredentials(bad, "secret")
    with pytest.raises(FogError, match="client_secret"):
        ClientCredentials("id", bad)


def test_cr_2_a_static_token_is_sent_as_it_is(make: Any, stub: Stub) -> None:
    stub.script(OK)
    make().hosts.get(1)
    assert stub.last.headers["Authorization"] == f"Bearer {TOKEN}"
    assert stub.calls == ["GET /api/v2/hosts/1"]


# --- Client credentials


def test_cr_3_the_token_request(make: Any, stub: Stub) -> None:
    fog = make(credential=ClientCredentials("i:d é", "s+/ %", scope="hosts.read x"))
    stub.script(token("at1"), OK)
    fog.hosts.get(1)
    asked = stub.requests[0]
    assert stub.calls == [TOKEN_CALL, "GET /api/v2/hosts/1"]
    pair = base64.b64decode(asked.headers["Authorization"].removeprefix("Basic "))
    assert pair == b"i%3Ad+%C3%A9:s%2B%2F+%25"
    assert asked.headers["Content-Type"] == "application/x-www-form-urlencoded"
    assert "Idempotency-Key" not in asked.headers
    assert parse_qs(asked.body.decode()) == {
        "grant_type": ["client_credentials"],
        "scope": ["hosts.read x"],
    }
    assert stub.bearers == ["", "at1"]


def test_cr_3_no_scope_is_sent_when_none_is_given(fog: FogClient, stub: Stub) -> None:
    stub.script(token(), OK)
    fog.hosts.get(1)
    assert stub.requests[0].body == b"grant_type=client_credentials"


def test_cr_3_two_servers_do_not_share_a_token(make: Any, stub: Stub) -> None:
    credential = ClientCredentials("id", "secret")
    other = make(base_url=f"http://127.0.0.1:{stub.port}/other", credential=credential)
    stub.script(token("one"), OK, token("two"), OK, OK)
    first = make(credential=credential)
    first.hosts.get(1)
    other.hosts.get(1)
    first.hosts.get(1)
    assert stub.bearers == ["", "one", "", "two", "one"]


@pytest.mark.parametrize(
    ("lifetime", "early"), [(3600, 3300), ("3600", 3300), (600, 300), (100, 50), ("100.5", 50.25)]
)
def test_cr_4_a_token_is_refreshed_early(
    fog: FogClient, stub: Stub, clock: FakeClock, lifetime: Any, early: float
) -> None:
    stub.script(token("one", expires_in=lifetime), OK, OK, token("two", expires_in=9999), OK)
    fog.hosts.get(1)
    clock.time = NOW + early - 0.01
    fog.hosts.get(1)
    clock.time = NOW + early
    fog.hosts.get(1)
    assert stub.bearers == ["", "one", "one", "", "two"]


@pytest.mark.parametrize("lifetime", [None, "soon", True, "", "-5", "1e3", [5], {}, "٣"])
def test_cr_4_a_token_without_a_lifetime_is_kept_until_a_401(
    fog: FogClient, stub: Stub, clock: FakeClock, lifetime: Any
) -> None:
    given = {} if lifetime is None else {"expires_in": lifetime}
    stub.script(token("one", **given), OK, OK, EXPIRED, token("two"), OK)
    fog.hosts.get(1)
    clock.time += 10 * 365 * 86400
    fog.hosts.get(1)
    fog.hosts.get(1)
    assert stub.bearers == ["", "one", "one", "one", "", "two"]


def test_cr_4_the_lifetime_counts_from_the_first_attempt(
    fog: FogClient, stub: Stub, clock: FakeClock
) -> None:
    def slow(_: Request) -> Answer:
        clock.time += 40
        return token("one", expires_in=100)

    stub.script(problem(503, "server.unavailable", {"Retry-After": "20"}), slow, OK, token("two"))
    stub.script(OK)
    fog.hosts.get(1)
    # 60 s of the 100 are gone, so the token is already past its half.
    fog.hosts.get(1)
    assert stub.bearers == ["", "", "one", "", "two"]


def hold_a_token(fog: FogClient, stub: Stub, clock: FakeClock) -> None:
    """Leaves a token that is valid for 200 s more and due for an early refresh."""
    stub.script(token("held", expires_in=1000), OK)
    fog.hosts.get(1)
    clock.time = NOW + 800


@pytest.mark.parametrize(
    "failure",
    [
        Drop,
        problem(503, "server.unavailable"),
        problem(429, "rate_limit.exceeded", {"Retry-After": "5"}),
        Answer(200, {}),
        Answer(400, {"error": "invalid_scope"}),
        Answer(401, {"error": "invalid_client"}),
    ],
    ids=str,
)
def test_cr_4_an_early_refresh_that_fails_is_one_attempt(
    fog: FogClient, stub: Stub, clock: FakeClock, failure: Any
) -> None:
    hold_a_token(fog, stub, clock)
    stub.script(failure, OK, OK, token("new", expires_in=1000), OK)
    fog.hosts.get(1)
    assert clock.sleeps == []
    clock.time += 29.9
    fog.hosts.get(1)
    clock.time += 0.1
    fog.hosts.get(1)
    assert stub.bearers == ["", "held", "", "held", "held", "", "new"]


def test_cr_4_a_held_token_that_ends_during_an_early_refresh(
    fog: FogClient, stub: Stub, clock: FakeClock
) -> None:
    hold_a_token(fog, stub, clock)

    def late(_: Request) -> Any:
        clock.time += 300
        return Drop

    # The call has no token left, so it asks again, now with its retries.
    stub.script(late, problem(503, "server.unavailable"), token("new"), OK)
    fog.hosts.get(1)
    assert stub.bearers == ["", "held", "", "", "", "new"]
    assert clock.sleeps == [0.5]


def test_cr_4_an_expired_token_is_never_sent(fog: FogClient, stub: Stub, clock: FakeClock) -> None:
    hold_a_token(fog, stub, clock)
    clock.time = NOW + 1000
    stub.script(Drop, Drop, Drop)
    with pytest.raises(FogConnectionError):
        fog.hosts.get(1)
    assert stub.calls[2:] == [TOKEN_CALL] * 3


def test_cr_4_a_token_that_is_expired_at_once_is_used_once(fog: FogClient, stub: Stub) -> None:
    stub.script(token("one", expires_in=0), OK, token("two", expires_in=0), OK)
    fog.hosts.get(1)
    fog.hosts.get(1)
    assert stub.bearers == ["", "one", "", "two"]


def test_cr_4_after_invalid_client_no_request_for_30_s(
    fog: FogClient, stub: Stub, clock: FakeClock
) -> None:
    refusal = Answer(401, {"error": "invalid_client", "error_description": "no"})
    stub.script(refusal, token("one"), OK)
    seen = []
    for later in (0, 10, 19.9):
        clock.time += later
        with pytest.raises(FogAuthenticationError) as caught:
            fog.hosts.create({"name": "a"})
        seen.append(caught.value)
    assert len(stub.requests) == 1
    assert {error.code for error in seen} == {"invalid_client"}
    # Each call has its own error, with its own key.
    assert len({error.idempotency_key for error in seen}) == 3
    clock.time += 0.1
    fog.hosts.get(1)
    assert stub.bearers == ["", "", "one"]


def test_cr_4_after_invalid_client_a_new_token_ends_the_pause(
    fog: FogClient, stub: Stub, clock: FakeClock
) -> None:
    refusal = Answer(401, {"error": "invalid_client"})
    stub.script(refusal, token("one", expires_in=20), OK, token("two"), OK)
    with pytest.raises(FogAuthenticationError):
        fog.hosts.get(1)
    clock.time += 30
    fog.hosts.get(1)
    clock.time += 21
    fog.hosts.get(1)
    assert stub.bearers == ["", "", "one", "", "two"]


@pytest.mark.parametrize(
    "body",
    [
        {},
        {"access_token": ""},
        {"access_token": 5},
        '{"access_token":"hidden-token","expires_in":NaN}',
        {"token": "hidden-token"},
        ["hidden-token"],
        "hidden-token",
        "",
    ],
    ids=repr,
)
def test_cr_4_an_answer_with_no_token_raises(fog: FogClient, stub: Stub, body: Any) -> None:
    stub.script(Answer(200, body, {"FOG-Request-Id": "r1"}))
    with pytest.raises(FogApiError) as caught:
        fog.hosts.get(1)
    error = caught.value
    assert (type(error), error.status, error.body, error.request_id) == (FogApiError, 200, "", "r1")
    assert "hidden-token" not in repr(vars(error)) + str(error)


def test_cl_11_the_last_tokens_of_a_credential_are_hidden(
    make: Any, stub: Stub, clock: FakeClock
) -> None:
    credential = ClientCredentials("id", "secret")
    fog = make(credential=credential, max_retries=0)
    other = make(base_url=f"http://127.0.0.1:{stub.port}/other", credential=credential)
    stub.script(token("kept"), OK)
    other.hosts.get(1)
    for name in "abcdefghij":
        stub.script(token(f"tok-{name}", expires_in=100), OK)
        fog.hosts.get(1)
        clock.time += 200
    # The last 8, expired or not, and the one the other server still takes.
    shown = [f"tok-{name}" for name in "abcdefghijk"] + ["kept"]
    stub.script(token("tok-k"), Answer(500, " ".join(shown)))
    with pytest.raises(FogServerError) as caught:
        fog.hosts.get(1)
    assert caught.value.body == " ".join(shown[:3] + ["[redacted]"] * 9)


@pytest.mark.parametrize("status", [201, 202, 203, 206])
def test_cr_4_only_a_200_is_a_success(fog: FogClient, stub: Stub, status: int) -> None:
    stub.script(Answer(status, {"access_token": "hidden-token"}, {"FOG-Request-Id": "r1"}))
    with pytest.raises(FogApiError) as caught:
        fog.hosts.get(1)
    error = caught.value
    assert (type(error), error.status, error.body) == (FogApiError, status, "")
    assert error.request_id == "r1"
    assert "hidden-token" not in repr(vars(error)) + str(error)


def test_cr_5_calls_in_threads_share_one_token_request(fog: FogClient, stub: Stub) -> None:
    gate = threading.Event()
    stub.script(held(gate, token("one")), *[OK] * 20)
    threads, results = in_threads(20, lambda: fog.hosts.get(1).status)
    wait_for(lambda: stub.requests)
    time.sleep(0.1)
    gate.set()
    for thread in threads:
        thread.join(10)
    assert results == [200] * 20
    assert stub.calls.count(TOKEN_CALL) == 1
    assert stub.bearers.count("one") == 20


def test_cr_5_calls_in_threads_share_one_failure(fog: FogClient, stub: Stub) -> None:
    gate = threading.Event()
    stub.script(held(gate, Answer(401, {"error": "invalid_client"})))
    threads, results = in_threads(8, lambda: fog.hosts.create({"name": "a"}))
    wait_for(lambda: stub.requests)
    time.sleep(0.1)
    gate.set()
    for thread in threads:
        thread.join(10)
    assert [type(error) for error in results] == [FogAuthenticationError] * 8
    assert len({id(error) for error in results}) == 8
    keys = {error.idempotency_key for error in results}
    assert len(keys) == 8 and None not in keys


def test_cr_5_ctrl_c_in_one_caller_does_not_stop_the_others(
    make: Any, stub: Stub, clock: FakeClock, monkeypatch: pytest.MonkeyPatch
) -> None:
    credential = ClientCredentials("id", "secret")
    fog = make(credential=credential)
    gate = threading.Event()
    stub.script(held(gate, token("one")), OK)
    real = clock.wait
    first = threading.Event()

    def wait(*args: Any) -> bool:
        if threading.current_thread().name == "stopped":
            wait_for(lambda: stub.requests)
            first.set()
            raise KeyboardInterrupt
        return real(*args)

    monkeypatch.setattr(clock, "wait", wait)
    stopped: list[BaseException] = []

    def call() -> None:
        try:
            fog.hosts.get(1)
        except BaseException as error:
            stopped.append(error)

    one = threading.Thread(target=call, name="stopped")
    one.start()
    assert first.wait(10)
    threads, results = in_threads(1, lambda: fog.hosts.get(1).status)
    one.join(10)
    gate.set()
    threads[0].join(10)
    assert isinstance(stopped[0], KeyboardInterrupt)
    assert results == [200]
    assert stub.calls == [TOKEN_CALL, "GET /api/v2/hosts/1"]


def test_cr_5_a_late_401_does_not_throw_a_new_token_away(fog: FogClient, stub: Stub) -> None:
    gate = threading.Event()
    stub.script(token("old"), held(gate, EXPIRED), EXPIRED, token("new"), OK, OK)
    threads, results = in_threads(1, lambda: fog.hosts.get(1).status)
    wait_for(lambda: len(stub.requests) == 2)
    fog.hosts.get(1)
    gate.set()
    threads[0].join(10)
    assert results == [200]
    assert stub.bearers == ["", "old", "old", "", "new", "new"]


def test_cr_5_a_closed_client_does_not_fail_the_others(make: Any, stub: Stub) -> None:
    credential = ClientCredentials("id", "secret")
    closed, other = make(credential=credential), make(credential=credential)
    stub.script(Hang, token("two"), OK)
    asked, failed = in_threads(1, lambda: closed.hosts.create({"name": "a"}))
    wait_for(lambda: stub.requests)
    waiting, results = in_threads(1, lambda: other.hosts.get(1).status)
    time.sleep(0.1)
    closed.close()
    for thread in asked + waiting:
        thread.join(10)
    assert type(failed[0]) is FogError and failed[0].idempotency_key
    assert results == [200]
    assert stub.bearers == ["", "", "two"]


def test_cr_5_close_ends_a_wait_for_the_token_request_of_another_client(
    make: Any, stub: Stub
) -> None:
    credential = ClientCredentials("id", "secret")
    asker, closed = make(credential=credential), make(credential=credential)
    gate = threading.Event()
    stub.script(held(gate, token("one")), OK)
    asked, results = in_threads(1, lambda: asker.hosts.get(1).status)
    wait_for(lambda: stub.requests)
    waiting, failed = in_threads(1, lambda: closed.hosts.create({"name": "a"}))
    time.sleep(0.1)
    closed.close()
    waiting[0].join(5)
    assert [type(error) for error in failed] == [FogError] and failed[0].idempotency_key
    gate.set()
    asked[0].join(10)
    assert results == [200]


def test_cl_1_a_credential_raises_after_a_fork(stub: Stub) -> None:
    credential = ClientCredentials("id", "secret")
    context: Any = None
    # Another thread holds it while the process forks, and is not in the child.
    with credential._lock:
        raised = in_a_child(lambda: credential.get_token(context))
    assert raised.startswith("FogError: Make a new client after a fork")


# --- A refused token


@pytest.mark.parametrize("code", ["token_expired", "token_revoked", "token_invalid"])
def test_cr_6_a_refused_token_gets_one_new_token(
    make: Any, stub: Stub, clock: FakeClock, code: str
) -> None:
    fog = make(credential=ClientCredentials("id", "secret"), max_retries=0)
    stub.script(token("one"), problem(401, f"auth.{code}"), token("two"), OK)
    # It does not count toward max_retries, and a POST with a key gets it too.
    assert fog.hosts.create({"name": "a"}).data == {"id": 1}
    assert stub.bearers == ["", "one", "", "two"]
    keys = [r.headers["Idempotency-Key"] for r in stub.requests if "v2" in r.target]
    assert len(keys) == 2 and len(set(keys)) == 1
    assert clock.sleeps == []


def test_cr_6_only_once_in_a_call(fog: FogClient, stub: Stub) -> None:
    stub.script(token("one"), EXPIRED, token("two"), EXPIRED)
    with pytest.raises(FogAuthenticationError):
        fog.hosts.get(1)
    assert stub.bearers == ["", "one", "", "two"]


@pytest.mark.parametrize(
    "answer", [problem(401, "auth.unauthenticated"), problem(403, "auth.token_expired")], ids=str
)
def test_cr_6_other_answers_get_no_new_token(fog: FogClient, stub: Stub, answer: Answer) -> None:
    stub.script(token("one"), answer, OK)
    with pytest.raises(FogApiError):
        fog.hosts.get(1)
    fog.hosts.get(1)
    assert stub.bearers == ["", "one", "one"]


def test_cr_6_a_static_token_gets_no_second_attempt(make: Any, stub: Stub) -> None:
    stub.script(EXPIRED, OK)
    fog = make()
    with pytest.raises(FogAuthenticationError):
        fog.hosts.get(1)
    assert len(stub.requests) == 1
    # A later call still tries it.
    fog.hosts.get(1)


def test_cr_6_a_post_without_a_key_only_marks_the_token(fog: FogClient, stub: Stub) -> None:
    stub.script(token("one"), EXPIRED, token("two"), OK, OK)
    with pytest.raises(FogAuthenticationError):
        fog.hosts.create({"name": "a"}, idempotency_key=False)
    assert stub.bearers == ["", "one"]
    # The client remembers the refusal for the next call.
    fog.hosts.create({"name": "a"}, idempotency_key=False)
    fog.hosts.get(1)
    assert stub.bearers == ["", "one", "", "two", "two"]


def test_cr_6_the_refused_token_is_given_until_another_one_comes(make: Any, stub: Stub) -> None:
    given = ["one", "one", "one", "two", "two"]
    rejected: list[str | None] = []

    class Mine:
        def get_token(self, context: TokenContext) -> str:
            rejected.append(context.rejected)
            return given.pop(0)

    fog = make(credential=Mine())
    stub.script(EXPIRED, OK, OK, OK)
    with pytest.raises(FogAuthenticationError):
        fog.hosts.get(1)
    fog.hosts.get(1)
    fog.hosts.get(1)
    fog.hosts.get(1)
    assert rejected == [None, "one", "one", "one", None]


def test_cr_6_a_failed_token_request_is_raised(fog: FogClient, stub: Stub) -> None:
    stub.script(token("one"), EXPIRED, Answer(400, {"error": "invalid_scope"}))
    with pytest.raises(FogAuthenticationError) as caught:
        fog.hosts.get(1)
    assert caught.value.code == "invalid_scope"


def test_cr_6_a_late_401_does_not_hide_a_newer_refusal(make: Any, stub: Stub) -> None:
    given = ["old", "new", "new", "third"]
    rejected: list[str | None] = []

    class Mine:
        def get_token(self, context: TokenContext) -> str:
            rejected.append(context.rejected)
            return given.pop(0)

    fog = make(credential=Mine())
    gate = threading.Event()

    def post() -> Any:
        return fog.hosts.create({"name": "a"}, idempotency_key=False)

    stub.script(held(gate, EXPIRED), OK, EXPIRED, OK)
    threads, results = in_threads(1, post)
    wait_for(lambda: len(stub.requests) == 1)
    post()
    with pytest.raises(FogAuthenticationError):
        post()
    # The 401 of the first call is about "old". "new" stays the refused one.
    gate.set()
    threads[0].join(10)
    assert type(results[0]) is FogAuthenticationError
    post()
    assert rejected == [None, None, None, "new"]


def test_cr_4_a_token_refused_during_an_early_refresh_is_not_used(
    fog: FogClient, stub: Stub, clock: FakeClock
) -> None:
    answer, refresh = threading.Event(), threading.Event()
    stub.script(token("held", expires_in=1000), held(answer, EXPIRED))
    # One call sends the held token, and its answer takes a while.
    one, refused = in_threads(1, lambda: fog.hosts.create({"name": "a"}, idempotency_key=False))
    wait_for(lambda: len(stub.requests) == 2)
    clock.time = NOW + 800
    stub.script(held(refresh, problem(503, "server.unavailable")))
    # Another call waits for the early refresh.
    two, results = in_threads(1, lambda: fog.hosts.get(1).status)
    wait_for(lambda: len(stub.requests) == 3)
    answer.set()
    one[0].join(10)
    assert type(refused[0]) is FogAuthenticationError
    stub.script(token("new"), OK)
    refresh.set()
    two[0].join(10)
    assert results == [200]
    assert stub.bearers == ["", "held", "", "", "new"]


# --- Errors of the token endpoint


@pytest.mark.parametrize("status", [400, 401, 403, 500])
def test_cr_7_an_rfc_6749_error(fog: FogClient, stub: Stub, status: int) -> None:
    stub.script(Answer(status, {"error": "invalid_scope", "error_description": "No such scope."}))
    with pytest.raises(FogAuthenticationError) as caught:
        fog.hosts.get(1)
    error = caught.value
    assert (error.status, error.code, error.detail) == (status, "invalid_scope", "No such scope.")
    assert str(error) == f"{status} invalid_scope: No such scope."


@pytest.mark.parametrize(
    ("answer", "cls"),
    [
        (problem(404, "route.not_found"), FogNotFoundError),
        (Answer(500, "<html>"), FogServerError),
        (Answer(500, {"error": {"nested": 1}}), FogServerError),
        (problem(429, "rate_limit.auth_failures"), FogRateLimitError),
    ],
    ids=str,
)
def test_cr_7_any_other_error_is_read_as_a_problem(
    fog: FogClient, stub: Stub, answer: Answer, cls: type[FogApiError]
) -> None:
    stub.script(answer)
    with pytest.raises(FogApiError) as caught:
        fog.hosts.get(1)
    assert type(caught.value) is cls


def test_cr_7_a_token_request_is_retried(make: Any, stub: Stub, clock: FakeClock) -> None:
    fog = make(credential=ClientCredentials("id", "secret"), max_retries=3)
    limited = problem(429, "rate_limit.exceeded", {"Retry-After": "7"})
    stub.script(limited, problem(503, "server.unavailable"), Drop, token("one"), OK)
    fog.hosts.create({"name": "a"}, idempotency_key=False)
    assert clock.sleeps == [7, 1, 2]


def test_cr_7_the_retries_of_a_token_request_end(
    fog: FogClient, stub: Stub, clock: FakeClock
) -> None:
    stub.script(*[problem(503, "server.unavailable")] * 3)
    with pytest.raises(FogServerError):
        fog.hosts.get(1)
    stub.script(Drop, Drop, Drop)
    with pytest.raises(FogConnectionError):
        fog.hosts.get(1)
    assert clock.sleeps == [0.5, 1] * 2


@pytest.mark.parametrize("status", [401, 429, 503])
def test_cr_7_a_rejected_client_is_never_retried(fog: FogClient, stub: Stub, status: int) -> None:
    stub.script(Answer(status, {"error": "invalid_client"}))
    with pytest.raises(FogAuthenticationError):
        fog.hosts.get(1)
    assert len(stub.requests) == 1
