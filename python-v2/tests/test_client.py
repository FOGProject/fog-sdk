# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import contextlib
import logging
import math
import pickle
import platform
import re
import socket
import ssl
import subprocess
import threading
import time
from concurrent.futures import Future
from pathlib import Path
from typing import Any

import httpx
import pytest
from conftest import TOKEN
from stub import (
    Answer,
    Drop,
    FakeClock,
    Hang,
    Stub,
    in_a_child,
    in_threads,
    page,
    problem,
    token,
    wait_for,
)

from fogsdk_v2 import (
    ClientCredentials,
    FogApiError,
    FogClient,
    FogConnectionError,
    FogError,
    FogTimeoutError,
    StaticToken,
    __version__,
)
from fogsdk_v2._transport import Clock

BASE = "https://fog.example.com/fog"


def test_cl_1_one_object_holds_the_options() -> None:
    fog = FogClient(
        base_url=BASE,
        credential=StaticToken("t"),
        timeout=5,
        connect_timeout=2,
        max_retries=4,
        app_id="app/1",
        allow_http=False,
        ca=None,
    )
    transport = fog._transport
    assert (transport.timeout, transport.connect_timeout, transport.max_retries) == (5, 2, 4)
    assert transport.user_agent.startswith("app/1 ")
    fog.close()


def test_cl_1_the_block_closes_the_connections(stub: Stub) -> None:
    with FogClient(stub.url, StaticToken("t"), allow_http=True) as fog:
        pass
    with pytest.raises(FogError, match="closed"):
        fog.hosts.get(1)


@pytest.mark.parametrize("retries", [0, 2])
@pytest.mark.parametrize("part", [None, 0.05], ids=["one wait", "short waits"])
def test_cl_1_close_ends_a_call_that_waits(
    make: Any, stub: Stub, monkeypatch: pytest.MonkeyPatch, part: float | None, retries: int
) -> None:
    monkeypatch.setattr("fogsdk_v2._transport._SLICE", part)
    fog = real_time(make, timeout=20, max_retries=retries)
    stub.script(Hang)
    started = time.monotonic()
    threads, results = in_threads(1, lambda: fog.hosts.create({"name": "a"}))
    wait_for(lambda: stub.requests)
    fog.close()
    threads[0].join(20)
    assert time.monotonic() - started < 10
    assert (type(results[0]), str(results[0])) == (FogError, "The client is closed.")
    assert results[0].idempotency_key == stub.last.headers["Idempotency-Key"]


@pytest.mark.parametrize("part", [None, 0.05], ids=["one wait", "short waits"])
def test_cl_6_a_wait_lasts_its_whole_time(
    monkeypatch: pytest.MonkeyPatch, part: float | None
) -> None:
    monkeypatch.setattr("fogsdk_v2._transport._SLICE", part)
    started = time.monotonic()
    Clock().sleep(0.3, Future())
    assert 0.29 < time.monotonic() - started < 5


def test_cl_1_close_ends_a_call_before_its_next_attempt(
    fog: FogClient, stub: Stub, clock: FakeClock
) -> None:
    clock.on_sleep = lambda _: fog.close()
    stub.script(Drop)
    with pytest.raises(FogError, match="closed") as caught:
        fog.hosts.create({"name": "a"})
    assert type(caught.value) is FogError
    assert caught.value.idempotency_key == stub.last.headers["Idempotency-Key"]


def test_cl_1_close_ends_a_wait_before_a_retry(make: Any, stub: Stub) -> None:
    fog = real_time(make)
    stub.script(problem(503, "server.unavailable", {"Retry-After": "100"}))
    threads, results = in_threads(1, lambda: fog.hosts.create({"name": "a"}))
    wait_for(lambda: stub.requests)
    # Time to read the answer and to start the wait.
    time.sleep(0.3)
    fog.close()
    threads[0].join(5)
    assert [(type(error), str(error)) for error in results] == [(FogError, "The client is closed.")]
    assert results[0].idempotency_key == stub.last.headers["Idempotency-Key"]


def test_cl_1_a_client_raises_after_a_fork(fog: FogClient, stub: Stub) -> None:
    stub.script(Answer(200, {}))
    # The child would share this connection with the parent.
    fog.hosts.get(1)
    for call in (lambda: fog.hosts.get(1), lambda: next(fog.hosts.list()), fog.close):
        assert in_a_child(call).startswith("FogError: Make a new client after a fork")
    assert len(stub.requests) == 1


def test_cl_1_a_thread_that_cannot_start_raises(
    make: Any, stub: Stub, monkeypatch: pytest.MonkeyPatch
) -> None:
    clients = [make(), make(credential=ClientCredentials("id", "secret"))]

    def start(_: threading.Thread) -> None:
        raise RuntimeError("can't start new thread")

    monkeypatch.setattr(threading.Thread, "start", start)
    for fog in clients:
        with pytest.raises(FogError, match="thread"):
            fog.hosts.get(1)


@pytest.mark.parametrize("slashes", ["", "/", "///"])
def test_cl_2_slashes_at_the_end_are_dropped(make: Any, stub: Stub, slashes: str) -> None:
    stub.script(Answer(200, {"id": 5}))
    make(base_url=stub.url + slashes).hosts.get(5)
    assert stub.last.target == "/fog/api/v2/hosts/5"


def test_cl_2_there_is_no_default_server() -> None:
    with pytest.raises(FogError, match="FOG_SDK_SERVER"):
        FogClient(credential=StaticToken("t"))
    with pytest.raises(FogError, match="FOG_SDK_TOKEN"):
        FogClient(BASE)


@pytest.mark.parametrize(
    "url",
    [
        "http://fog.example.com/fog",
        "ftp://fog.example.com/fog",
        "fog.example.com",
        "https://",
        "https:///fog",
        "https://user@fog.example.com/fog",
        "https://user:pass@fog.example.com/fog",
        "https://fog.example.com/fog?x=1",
        "https://fog.example.com/fog?",
        "https://fog.example.com/fog#x",
        "https://fog.example.com/fog#",
        "https://fog.example.com:port/",
        5,
    ],
)
def test_cl_3_a_base_url_that_is_not_plain_https_raises(url: Any) -> None:
    with pytest.raises(FogError) as caught:
        FogClient(url, StaticToken("t"))
    assert "pass" not in str(caught.value).replace("password", "")


def test_cl_3_allow_http_allows_only_http() -> None:
    FogClient("http://fog.example.com", StaticToken("t"), allow_http=True).close()
    with pytest.raises(FogError, match="https"):
        FogClient("ftp://fog.example.com", StaticToken("t"), allow_http=True)


def test_cl_4_the_environment_fills_what_is_missing(
    stub: Stub, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("FOG_SDK_SERVER", stub.url)
    monkeypatch.setenv("FOG_SDK_TOKEN", "fog_env")
    stub.script(Answer(200, {}), Answer(200, {}))
    with FogClient(allow_http=True) as fog:
        fog.hosts.get(1)
    monkeypatch.setenv("FOG_SDK_SERVER", "https://other.example.com")
    with FogClient(stub.url, StaticToken("fog_given"), allow_http=True) as fog:
        fog.hosts.get(1)
    assert stub.bearers == ["fog_env", "fog_given"]


def test_cl_4_an_empty_variable_is_not_set(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("FOG_SDK_SERVER", "")
    monkeypatch.setenv("FOG_SDK_TOKEN", "")
    with pytest.raises(FogError, match="No server"):
        FogClient(credential=StaticToken("t"))
    with pytest.raises(FogError, match="No credential"):
        FogClient(BASE)


BAD_TIMES = [0, -1, math.nan, math.inf, 2_147_484, "5", True]
BAD_COUNTS = [-1, 1.5, math.nan, math.inf, "2", True]


def test_cl_5_defaults(fog: FogClient, stub: Stub, clock: FakeClock) -> None:
    stub.script(Answer(200, {}))
    fog.hosts.get(1)
    assert clock.waits == [60]
    assert fog._transport.connect_timeout == 10


@pytest.mark.parametrize("value", BAD_TIMES)
@pytest.mark.parametrize("name", ["timeout", "connect_timeout"])
def test_cl_5_a_bad_time_raises_on_the_client(name: str, value: Any) -> None:
    with pytest.raises(FogError, match=name):
        FogClient(BASE, StaticToken("t"), **{name: value})


@pytest.mark.parametrize("value", BAD_COUNTS)
def test_cl_5_a_bad_count_raises_on_the_client(value: Any) -> None:
    with pytest.raises(FogError, match="max_retries"):
        FogClient(BASE, StaticToken("t"), max_retries=value)


def test_cl_5_a_bad_value_raises_on_a_call(fog: FogClient, stub: Stub) -> None:
    for time_value in BAD_TIMES:
        with pytest.raises(FogError, match="timeout"):
            fog.hosts.get(1, timeout=time_value)
    for count in BAD_COUNTS:
        with pytest.raises(FogError, match="max_retries"):
            fog.hosts.get(1, max_retries=count)
    assert stub.requests == []


def test_cl_5_the_largest_timeout_is_allowed() -> None:
    FogClient(BASE, StaticToken("t"), timeout=2_147_483, connect_timeout=2_147_483).close()


def real_time(make: Any, **options: Any) -> FogClient:
    fog: FogClient = make(**options)
    fog._transport.clock = Clock()
    return fog


def test_cl_5_the_timeout_covers_a_server_that_never_answers(make: Any, stub: Stub) -> None:
    stub.script(Hang)
    fog = real_time(make, max_retries=0)
    started = time.monotonic()
    with pytest.raises(FogTimeoutError):
        fog.hosts.get(1, timeout=0.2)
    assert time.monotonic() - started < 5


def test_cl_5_the_timeout_covers_a_slow_body(make: Any, stub: Stub) -> None:
    # Each byte comes in time, the whole answer does not.
    stub.script(Answer(200, {"name": "a" * 1000}, drip=0.05))
    fog = real_time(make, max_retries=0)
    started = time.monotonic()
    with pytest.raises(FogTimeoutError):
        fog.hosts.get(1, timeout=0.4)
    assert time.monotonic() - started < 5


def test_cl_5_a_timed_out_upload_never_arrives_complete(make: Any) -> None:
    # A PATCH that arrives after its caller gave up could undo a later change.
    arrived = bytearray()

    def read_slowly() -> None:
        connection, _ = listener.accept()
        # Windows can end a dropped connection with a reset.
        with connection, contextlib.suppress(ConnectionError):
            while data := connection.recv(65536):
                arrived.extend(data)
                time.sleep(0.005)

    with socket.create_server(("127.0.0.1", 0)) as listener:
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 65536)
        server = threading.Thread(target=read_slowly)
        server.start()
        fog = real_time(make, base_url=f"http://127.0.0.1:{listener.getsockname()[1]}")
        with pytest.raises(FogTimeoutError):
            fog.hosts.patch(1, {"description": "a" * 30_000_000}, timeout=1, max_retries=0)
        server.join(30)
    head, _, body = arrived.partition(b"\r\n\r\n")
    length = re.search(rb"content-length: (\d+)", head, re.IGNORECASE)
    assert length and int(length[1]) > 30_000_000
    assert 0 < len(body) < int(length[1])


def test_cl_5_a_large_body_arrives_as_it_is(fog: FogClient, stub: Stub) -> None:
    text = "".join(map(str, range(50_000)))
    stub.script(Answer(200, {}))
    fog.hosts.patch(1, {"description": text})
    assert stub.last.json == {"description": text}
    assert stub.last.headers["Content-Length"] == str(len(stub.last.body))
    assert "Transfer-Encoding" not in stub.last.headers


def test_cl_5_the_timeout_covers_a_slow_name_lookup(
    make: Any, monkeypatch: pytest.MonkeyPatch
) -> None:
    release = threading.Event()
    looked_up = threading.Event()
    real = socket.getaddrinfo

    def slow(*args: Any, **options: Any) -> Any:
        release.wait(20)
        looked_up.set()
        return real(*args, **options)

    monkeypatch.setattr(socket, "getaddrinfo", slow)
    fog = real_time(make, max_retries=0)
    try:
        with pytest.raises(FogTimeoutError):
            fog.hosts.delete(1, timeout=0.2)
    finally:
        release.set()
    # The stub fails the test when the abandoned request reaches it late.
    assert looked_up.wait(5)
    time.sleep(0.3)


def test_cl_5_the_connect_timeout_is_its_own(make: Any, stub: Stub) -> None:
    seen: list[Any] = []
    fog: FogClient = make(connect_timeout=3)
    original = fog._transport._http.stream

    def stream(*args: Any, **options: Any) -> Any:
        seen.append(options["timeout"])
        return original(*args, **options)

    fog._transport._http.stream = stream  # type: ignore[method-assign]
    stub.script(Answer(200, {}), Answer(200, {}))
    fog.hosts.get(1, timeout=7)
    fog.hosts.get(1, timeout=1)
    assert [(t.connect, t.read) for t in seen] == [(3, 7), (1, 1)]


def test_cl_6_a_call_overrides_the_client(make: Any, stub: Stub, clock: FakeClock) -> None:
    fog = make(max_retries=5, timeout=50)
    stub.script(problem(503, "server.unavailable"), Answer(200, {}))
    with pytest.raises(FogApiError):
        fog.hosts.get(1, max_retries=0, timeout=7, headers={"X-Mine": "yes"})
    assert clock.waits == [7]
    assert stub.last.headers["X-Mine"] == "yes"
    fog.hosts.get(1)


def test_cl_6_a_token_request_uses_the_values_of_the_client(
    make: Any, stub: Stub, clock: FakeClock
) -> None:
    fog = make(credential=ClientCredentials("a", "b"), max_retries=1, timeout=50)
    stub.script(Drop, token(), Answer(200, {}))
    fog.hosts.get(1, max_retries=0, timeout=7)
    assert clock.waits == [50, 50, 7]


@pytest.mark.parametrize("name", ["Authorization", "authorization", "AUTHORIZATION"])
def test_cl_6_a_header_never_replaces_the_credential(fog: FogClient, stub: Stub, name: str) -> None:
    stub.script(Answer(200, {}))
    fog.hosts.get(1, headers={name: "Bearer other"})
    assert stub.last.headers.get_list("Authorization") == [f"Bearer {TOKEN}"]


@pytest.mark.parametrize("bad", ["a\nb", "a\rb", "a\0b", "caf\u00e9", 5, None])
def test_cl_6_a_header_that_cannot_be_sent_raises(fog: FogClient, stub: Stub, bad: Any) -> None:
    with pytest.raises(FogError, match="X-Mine"):
        fog.hosts.get(1, headers={"X-Mine": bad})
    for name in ("X Mine\n", 5, None, b"X-Mine"):
        with pytest.raises(FogError):
            fog.hosts.get(1, headers={name: "a"})
    assert stub.requests == []


def interrupt(*_: Any) -> None:
    raise KeyboardInterrupt


def test_cl_6_ctrl_c_ends_a_wait_before_a_retry(
    fog: FogClient, stub: Stub, clock: FakeClock
) -> None:
    clock.on_sleep = interrupt
    stub.script(Drop)
    with pytest.raises(KeyboardInterrupt) as caught:
        fog.hosts.get(1)
    assert not hasattr(caught.value, "idempotency_key")


def test_cl_6_ctrl_c_ends_a_request_and_a_wait_for_a_token(make: Any, stub: Stub) -> None:
    class Asked:
        def get_token(self, context: Any) -> str:
            raise KeyboardInterrupt

    with pytest.raises(KeyboardInterrupt):
        make(credential=Asked()).hosts.get(1)
    fog = make()
    arrived = threading.Event()

    def hang(_: Any) -> type:
        arrived.set()
        return Hang

    def interrupted(*_: Any) -> bool:
        assert arrived.wait(5)
        raise KeyboardInterrupt

    fog._transport.clock.wait = interrupted
    stub.script(hang)
    with pytest.raises(KeyboardInterrupt):
        fog.hosts.get(1)


@pytest.mark.parametrize("app_id", [None, "my-app/2"])
def test_cl_7_user_agent(make: Any, stub: Stub, app_id: str | None) -> None:
    stub.script(token(), Answer(200, {}))
    make(app_id=app_id, credential=ClientCredentials("a", "b")).hosts.get(1)
    sdk, runtime = f"fog-sdk-python/{__version__}", f"python/{platform.python_version()}"
    start = f"{app_id} " if app_id else ""
    for request in stub.requests:
        agent = request.headers["User-Agent"]
        assert re.fullmatch(re.escape(f"{start}{sdk} {runtime} (") + r"[^()]+\)", agent)


def test_cl_7_an_app_id_that_is_no_header_raises() -> None:
    with pytest.raises(FogError, match="User-Agent"):
        FogClient(BASE, StaticToken("t"), app_id="a\r\nX: y")


def test_cl_8_request_reaches_any_path(fog: FogClient, stub: Stub) -> None:
    stub.script(Answer(200, {"ok": True}, {"ETag": '"1"'}), Answer(200, {}), Answer(200))
    answer = fog.request(
        "post", "/ext/widgets/5", query={"a": "b c", "n": 2}, body={"x": 1}, if_match='"0"'
    )
    assert (answer.data, answer.etag, answer.status) == ({"ok": True}, '"1"', 200)
    assert stub.last.target == "/fog/api/v2/ext/widgets/5?a=b+c&n=2"
    assert (stub.last.method, stub.last.json) == ("POST", {"x": 1})
    assert stub.last.headers["If-Match"] == '"0"'
    assert stub.last.headers["Idempotency-Key"]
    assert stub.last.headers["Content-Type"] == "application/json"
    fog.request("GET", "/a/../b/%41 c", if_none_match='"2"')
    assert stub.last.target == "/fog/api/v2/b/%41%20c"
    assert stub.last.headers["If-None-Match"] == '"2"'
    fog.request("M-SEARCH", "/a")
    assert stub.last.method == "M-SEARCH"


@pytest.mark.parametrize(
    "path",
    [
        "",
        "hosts",
        "//hosts",
        "//evil.example.com/hosts",
        "https://evil.example.com/",
        "/hosts?x=1",
        "/hosts#x",
        "/hosts\\5",
        "/hosts\n",
        "/hosts\x00",
        "/hosts\x7f",
        "/hosts\x85",
        "/a%2fb",
        "/a%2Fb",
        "/a%5cb",
        "/a%5Cb",
        "/a%00b",
        "/..",
        "/../v1/oauth/token",
        "/a/../../v1/x",
        "/%2e%2e/v1/x",
        "/%2E./v1/x",
        "/a/%2e%2e/%2e%2e/v1/x",
        "/\ud800",
        None,
        5,
    ],
)
def test_cl_8_a_path_that_can_leave_the_api_raises(fog: FogClient, stub: Stub, path: Any) -> None:
    with pytest.raises(FogError):
        fog.request("GET", path)
    assert stub.requests == []


@pytest.mark.parametrize("method", ["GET", "HEAD", "get", "Head"])
def test_cl_8_a_get_or_a_head_with_a_body_raises(fog: FogClient, stub: Stub, method: str) -> None:
    for body in ({}, [], "", 0, False):
        with pytest.raises(FogError, match="body"):
            fog.request(method, "/hosts", body=body)
    assert stub.requests == []


@pytest.mark.parametrize("method", ["", "GE T", "GET\r\n", "GET\n", None, 5, "G\u00c9T"])
def test_cl_8_a_method_that_is_no_token_raises(fog: FogClient, stub: Stub, method: Any) -> None:
    with pytest.raises(FogError, match="method"):
        fog.request(method, "/hosts")
    assert stub.requests == []


def cycle() -> list[Any]:
    around: list[Any] = []
    around.append(around)
    return around


@pytest.mark.parametrize(
    "value",
    [
        b"a",
        bytearray(b"a"),
        memoryview(b"a"),
        math.nan,
        math.inf,
        -math.inf,
        {1, 2},
        object(),
        len,
        1j,
        cycle(),
        Path("x"),
        {5: "a"},
        {None: "a"},
        ({"b": {True: "a"}},),
    ],
    ids=lambda value: type(value).__name__,
)
def test_cl_8_a_body_that_is_not_json_raises(fog: FogClient, stub: Stub, value: Any) -> None:
    for body in (value, {"a": [{"b": value}]}):
        with pytest.raises(FogError, match="JSON"):
            fog.request("POST", "/x", body=body)
        with pytest.raises(FogError, match="JSON"):
            fog.hosts.patch(1, body)
    assert stub.requests == []


@pytest.mark.parametrize("status", [300, 301, 302, 303, 307, 308, 399])
def test_cl_9_a_redirect_is_never_followed(fog: FogClient, stub: Stub, status: int) -> None:
    stub.script(Answer(status, None, {"Location": stub.url + "/api/v2/hosts/2"}))
    with pytest.raises(FogConnectionError, match=str(status)):
        fog.hosts.get(1)
    assert len(stub.requests) == 1


def test_cl_9_a_redirect_of_a_token_request_is_not_followed(make: Any, stub: Stub) -> None:
    fog = make(credential=ClientCredentials("a", "b"))
    stub.script(Answer(307, None, {"Location": stub.url + "/x"}))
    with pytest.raises(FogConnectionError, match="307"):
        fog.hosts.get(1)
    assert len(stub.requests) == 1


def openssl(folder: Path, *args: str) -> None:
    subprocess.run(["openssl", *args], cwd=folder, check=True, capture_output=True)


@pytest.fixture(scope="module")
def certificates(tmp_path_factory: pytest.TempPathFactory) -> Path:
    folder = tmp_path_factory.mktemp("tls")
    key = ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes"]
    openssl(
        folder, "req", "-x509", *key, "-keyout", "ca.key", "-out", "ca.pem", "-days", "2",
        "-subj", "/CN=Test CA", "-addext", "keyUsage=critical,keyCertSign,cRLSign",
    )  # fmt: skip
    openssl(
        folder, "req", *key, "-keyout", "leaf.key", "-out", "leaf.csr", "-subj", "/CN=127.0.0.1"
    )
    (folder / "leaf.ext").write_text(
        "subjectAltName=IP:127.0.0.1\nauthorityKeyIdentifier=keyid\nsubjectKeyIdentifier=hash\n"
    )
    openssl(
        folder, "x509", "-req", "-in", "leaf.csr", "-CA", "ca.pem", "-CAkey", "ca.key",
        "-CAcreateserial", "-out", "leaf.pem", "-days", "2", "-extfile", "leaf.ext",
    )  # fmt: skip
    return folder


@pytest.fixture
def tls_stub(certificates: Path) -> Any:
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(certificates / "leaf.pem", certificates / "leaf.key")
    server = Stub(context)
    yield server
    server.close()


def test_cl_10_a_custom_ca_adds_to_the_trust(certificates: Path, tls_stub: Stub) -> None:
    pem = (certificates / "ca.pem").read_text()
    tls_stub.script(Answer(200, {"id": 1}), Answer(200, {"id": 1}))
    usual = FogClient(tls_stub.url, StaticToken("t"), max_retries=0)
    with usual as fog, pytest.raises(FogConnectionError, match="CERTIFICATE_VERIFY_FAILED"):
        fog.hosts.get(1)
    before = len(usual_authorities(usual))
    assert before > 10
    for ca in (pem, [pem]):
        with FogClient(tls_stub.url, StaticToken("t"), max_retries=0, ca=ca) as fog:
            assert fog.hosts.get(1).data == {"id": 1}
            assert len(usual_authorities(fog)) == before + 1


def usual_authorities(fog: FogClient) -> list[Any]:
    context = fog._transport._http._transport._pool._ssl_context  # type: ignore[attr-defined]
    assert context.verify_mode is ssl.CERT_REQUIRED
    assert context.check_hostname
    return list(context.get_ca_certs())


@pytest.mark.parametrize("ca", ["not a certificate", "", b"x", 5, False, ["x"], [None]])
def test_cl_10_no_value_of_ca_turns_verification_off(ca: Any) -> None:
    with pytest.raises(FogError, match="PEM"):
        FogClient(BASE, StaticToken("t"), ca=ca)


SECRET = 'p/a"s+s wörd%'
FORMS = {
    "raw": SECRET,
    "json": 'p/a\\"s+s wörd%',
    "json, slash": 'p\\/a\\"s+s wörd%',
    "json, ascii": 'p/a\\"s+s w\\u00f6rd%',
    "json, ascii, upper case": "p\\u002Fa\\u0022s+s w\\u00F6rd%",
    "form": "p%2Fa%22s%2Bs+w%C3%B6rd%25",
    "form, lower case": "p%2fa%22s%2bs+w%c3%b6rd%25",
    "percent": "p%2Fa%22s%2Bs%20w%C3%B6rd%25",
}


def shown(error: BaseException) -> str:
    """Everything a log or a crash report could print of an error."""
    parts = [str(error), repr(error), repr(vars(error))]
    if isinstance(error, FogApiError):
        parts += [repr(list(error.headers.items())), error.body, repr(error.errors)]
    if error.__cause__:
        parts.append(shown(error.__cause__))
    if error.__context__:
        parts.append(shown(error.__context__))
    return "\n".join(parts)


@pytest.mark.parametrize("form", FORMS)
def test_cl_11_the_client_secret_never_shows(make: Any, stub: Stub, form: str) -> None:
    fog = make(credential=ClientCredentials("id", SECRET), max_retries=0)
    written = FORMS[form]
    stub.script(Answer(400, f"<b>{written}</b>"))
    with pytest.raises(FogApiError) as caught:
        fog.hosts.get(1)
    assert caught.value.body == "<b>[redacted]</b>"
    assert written not in shown(caught.value)


def test_cl_11_nothing_of_a_problem_shows_a_secret(make: Any, stub: Stub) -> None:
    fog = make(credential=ClientCredentials("id", SECRET), max_retries=0)
    basic: list[str] = []

    def refuse(request: Any) -> Answer:
        basic.append(request.headers["Authorization"].removeprefix("Basic "))
        return problem(
            400,
            "request.invalid",
            {"X-Echo": f"a {basic[0]} b"},
            title=f"t {SECRET}",
            detail=f"d {basic[0]}",
            errors=[{"field": SECRET, "code": "x", SECRET: 1}],
        )

    stub.script(refuse)
    with pytest.raises(FogApiError) as caught:
        fog.hosts.get(1)
    error = caught.value
    assert (error.title, error.detail) == ("t [redacted]", "d [redacted]")
    assert error.errors == [{"field": "[redacted]", "code": "x", "[redacted]": 1}]
    assert error.headers["X-Echo"] == "a [redacted] b"
    text = shown(error)
    assert SECRET not in text and basic[0] not in text
    assert "[redacted]" in str(error)


def test_cl_11_one_secret_inside_another_or_inside_the_mark(make: Any, stub: Stub) -> None:
    fog = make(credential=ClientCredentials("id", "red"), max_retries=0)
    stub.script(token("red-token"), Answer(500, "red-token red"))
    with pytest.raises(FogApiError) as caught:
        fog.hosts.get(1)
    assert caught.value.body == "[redacted] [redacted]"


def test_cl_11_the_token_and_the_refused_token_never_show(make: Any, stub: Stub) -> None:
    fog = make(credential=ClientCredentials("id", SECRET), max_retries=0)
    basic = ClientCredentials("id", SECRET)._basic()
    stub.script(
        token("tok/one"),
        problem(401, "auth.token_expired"),
        token("tok/two"),
        Answer(500, f"tok/one tok%2ftwo tok\\/two {SECRET} {basic}"),
    )
    with pytest.raises(FogApiError) as caught:
        fog.hosts.get(1)
    assert caught.value.body == " ".join(["[redacted]"] * 5)


@pytest.mark.parametrize("wrapped", [False, True])
def test_cl_11_the_secrets_of_a_shared_credential_never_show(
    make: Any, stub: Stub, wrapped: bool
) -> None:
    credential = ClientCredentials("id", SECRET)

    class Mine:
        def get_token(self, context: Any) -> str:
            return credential.get_token(context)

    stub.script(token("tok/one"), problem(401, "auth.token_expired"), token("tok/two"))
    stub.script(Answer(200, {}))
    make(credential=credential).hosts.get(1)
    # This client never asked for a token, and never saw the first one.
    other = make(credential=Mine() if wrapped else credential, max_retries=0)
    echo = f"tok/one tok/two {SECRET} {credential._basic()}"
    stub.script(Answer(500, echo), problem(401, "auth.token_expired"), Answer(400, echo))
    for _ in range(2):
        with pytest.raises(FogApiError) as caught:
            other.hosts.get(1)
        assert caught.value.body == " ".join(["[redacted]"] * 4)


def test_cl_11_a_success_answer_that_cannot_be_read_is_redacted(fog: FogClient, stub: Stub) -> None:
    stub.script(Answer(200, f"<p>{TOKEN}</p>"), Answer(200, {"data": TOKEN}))
    with pytest.raises(FogApiError) as caught:
        fog.hosts.get(1)
    assert caught.value.body == "<p>[redacted]</p>"
    with pytest.raises(FogApiError) as caught:
        next(fog.hosts.list())
    assert TOKEN not in shown(caught.value)


def test_cl_11_a_secret_that_only_parsing_shows(fog: FogClient, stub: Stub) -> None:
    # Percent encoded, and then the "%" as a JSON escape.
    spelled = TOKEN.replace("/", "\\u00252F")
    stub.script(Answer(422, f'{{"code":"validation.failed","{spelled}":"{spelled}"}}'))
    with pytest.raises(FogApiError) as caught:
        fog.hosts.get(1)
    assert caught.value.body == '{"code": "validation.failed", "[redacted]": "[redacted]"}'
    assert caught.value.code == "validation.failed"


def test_cl_11_objects_and_logs_never_show_a_credential(
    make: Any, stub: Stub, caplog: pytest.LogCaptureFixture
) -> None:
    caplog.set_level(logging.DEBUG)
    credential = ClientCredentials("id", SECRET)
    fog = make(credential=credential)
    basic = credential._basic()
    seen: list[str] = []

    class Mine:
        def get_token(self, context: Any) -> str:
            seen.append(repr(context))
            return credential.get_token(context)

    stub.script(token("tok1"), problem(401, "auth.token_expired"), token("tok2"), Answer(200, {}))
    stub.script(Answer(200, "tok2"))
    fog._transport._credential = Mine()
    result = fog.hosts.get(1)
    printed = [
        repr(credential), repr(StaticToken("tok1")), repr(fog), str(fog), repr(fog.hosts),
        repr(result), repr(vars(fog)), caplog.text, *seen,
    ]  # fmt: skip
    # What a debugger or a crash report prints of the parts.
    server = credential._servers[f"{stub.url}/api/v1/oauth/token"]
    received = fog._transport._once("GET", stub.url, httpx.Headers(), None, 5)
    printed += [repr(server), repr(server.issued), repr(received), repr(fog._transport)]
    for secret in (SECRET, basic, "tok1", "tok2"):
        assert not any(secret in text for text in printed)
    assert caplog.records


def test_cl_11_a_lost_answer_does_not_chain_the_request(fog: FogClient, stub: Stub) -> None:
    stub.script(Drop)
    with pytest.raises(FogConnectionError) as caught:
        fog.hosts.get(1, max_retries=0)
    error: BaseException | None = caught.value
    while error:
        assert not hasattr(error, "request")
        assert TOKEN not in shown(error)
        error = error.__cause__ or (None if error.__suppress_context__ else error.__context__)


def test_cl_11_errors_can_be_pickled(fog: FogClient, stub: Stub) -> None:
    stub.script(problem(404, "host.not_found", detail="gone"))
    with pytest.raises(FogApiError) as caught:
        fog.hosts.get(1)
    again = pickle.loads(pickle.dumps(caught.value))
    assert (type(again), str(again), again.code) == (
        type(caught.value), str(caught.value), "host.not_found",
    )  # fmt: skip


def test_cl_12_resource_reaches_a_plugin(fog: FogClient, stub: Stub) -> None:
    widgets = fog.resource("/ext/widgets")
    thing = Answer(200, {"id": 5, "size": 1}, {"ETag": '"1"'})
    stub.script(page([{"id": 5}]), thing, thing, thing, thing, thing, thing, Answer(204))
    assert list(widgets.list(filter={"size": {"gt": 0}})) == [{"id": 5}]
    widgets.get(5)
    widgets.create({"size": 1})
    widgets.replace(5, {"size": 1})
    widgets.patch(5, {"size": 1})
    # The client knows no writable field here, so it refuses none.
    widgets.modify(5, lambda w: {"anything": w["size"]})
    widgets.delete(5)
    assert stub.calls == [
        "GET /api/v2/ext/widgets?filter%5Bsize%5D%5Bgt%5D=0",
        "GET /api/v2/ext/widgets/5",
        "POST /api/v2/ext/widgets",
        "PUT /api/v2/ext/widgets/5",
        "PATCH /api/v2/ext/widgets/5",
        "GET /api/v2/ext/widgets/5",
        "PATCH /api/v2/ext/widgets/5",
        "DELETE /api/v2/ext/widgets/5",
    ]


@pytest.mark.parametrize("path", ["ext", "/..", "/a?b", "//a"])
def test_cl_12_the_path_follows_the_same_rules(fog: FogClient, stub: Stub, path: str) -> None:
    with pytest.raises(FogError):
        fog.resource(path).get(5)
    with pytest.raises(FogError):
        next(fog.resource(path).list())
    assert stub.requests == []


def test_cl_11_a_proxy_never_reads_the_token(
    make: Any, stub: Stub, monkeypatch: pytest.MonkeyPatch, tls_stub: Stub, certificates: Path
) -> None:
    proxy = Stub()
    try:
        address = f"http://127.0.0.1:{proxy.port}"
        for name in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"):
            monkeypatch.setenv(name, address)
        # Plain http goes to the server itself: a proxy would read the token.
        stub.script(Answer(200, {}))
        make().hosts.get(1)
        assert proxy.requests == []
        # https asks the proxy for a tunnel only.
        proxy.script(Answer(502))
        fog = FogClient(tls_stub.url, StaticToken(TOKEN), max_retries=0)
        with fog, pytest.raises(FogConnectionError):
            fog.hosts.get(1)
        assert [request.method for request in proxy.requests] == ["CONNECT"]
        assert TOKEN not in repr(proxy.requests)
    finally:
        proxy.close()


def test_cl_11_a_bad_proxy_variable_raises_a_fog_error(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("HTTPS_PROXY", "nonsense://x")
    with pytest.raises(FogError, match="proxy"):
        FogClient(BASE, StaticToken("t"))


def test_cl_11_a_bad_proxy_variable_never_shows(monkeypatch: pytest.MonkeyPatch) -> None:
    # The "#" is not percent encoded, so the URL parser takes "pr0xy" for a port.
    monkeypatch.setenv("HTTPS_PROXY", "http://user:pr0xy#secret@proxy.example.com:3128")
    with pytest.raises(FogError, match="proxy") as caught:
        FogClient(BASE, StaticToken("t"))
    assert caught.value.__cause__ is None and caught.value.__context__ is None
    assert "pr0xy" not in shown(caught.value) and "secret" not in shown(caught.value)


def test_cl_11_a_cookie_is_not_kept(fog: FogClient, stub: Stub) -> None:
    stub.script(Answer(200, {}, {"Set-Cookie": "session=1; Path=/"}), Answer(200, {}))
    fog.hosts.get(1)
    fog.hosts.get(1)
    assert "Cookie" not in stub.last.headers
