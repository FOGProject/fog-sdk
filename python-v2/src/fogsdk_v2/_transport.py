# MIT License
# Copyright (c) 2026 FOG Project
"""One request: credentials, retries, timeouts and errors."""

from __future__ import annotations

import contextlib
import contextvars
import os
import random
import re
import ssl
import sys
import threading
import time
import uuid
from collections.abc import Callable, Iterator, Mapping
from concurrent import futures
from dataclasses import dataclass
from http.cookiejar import CookieJar, DefaultCookiePolicy
from typing import Any, Generic, Literal, NamedTuple, TypeVar
from urllib.parse import unquote

import httpx

from ._body import json_body, multipart
from ._check import (
    check_count,
    check_key,
    check_method,
    check_process,
    check_timeout,
    header_value,
)
from ._credentials import Credential, TokenAnswer, TokenContext, start_thread
from ._errors import (
    FogApiError,
    FogConnectionError,
    FogError,
    FogTimeoutError,
    api_error,
    closed_error,
    copied,
    read_json,
)
from ._generated import rules
from ._redact import REDACTED, redact, sent_secrets
from ._version import user_agent

T = TypeVar("T")

# Bytes of a body between two checks that its caller still waits.
_CHUNK = 16_384

# On Windows, Ctrl+C does not end a wait on a lock. Python sees it between two
# short waits.
_SLICE = 0.5 if sys.platform == "win32" else None


def _wait_first(of: list[futures.Future[Any]], seconds: float | None) -> None:
    """Waits for the first of these futures, or for the time."""
    end = None if seconds is None else time.monotonic() + seconds
    while True:
        left = None if end is None else max(0.0, end - time.monotonic())
        part = left if _SLICE is None else _SLICE if left is None else min(left, _SLICE)
        if futures.wait(of, part, futures.FIRST_COMPLETED).done or part == left:
            return


def _template(path: str) -> re.Pattern[str]:
    """A path of the document, `{id}` and all, as a pattern."""
    return re.compile(f"{path.replace('{id}', '[0-9]+')}/?")


_KEYLESS_POSTS = tuple(_template(path) for path in rules.KEYLESS_POSTS)
_SECRET_ANSWERS = tuple((_template(path), fields) for path, fields in rules.SECRET_ANSWERS.items())


def _tag(data: Any, headers: Mapping[str, str]) -> str | None:
    """The tag of the body, or the header as it is, W/ and all (DT-2).

    A web server that compresses the answer changes the header.
    """
    tag = data.get("etag") if isinstance(data, dict) else None
    return tag if isinstance(tag, str) and tag else headers.get("ETag")


def _did_no_work(failure: FogError) -> bool:
    """Whether the answer says that the server did nothing, so a POST with no key can go again."""
    if not isinstance(failure, FogApiError):
        return False
    return failure.status in rules.RETRY_KEYLESS_STATUSES or (
        failure.status in rules.RETRY_KEYLESS_STATUSES_WITH_RETRY_AFTER
        and failure.retry_after is not None
    )


# Every field that holds a secret on some path.
_ALL_SECRET_FIELDS = tuple({field for fields in rules.SECRET_ANSWERS.values() for field in fields})


class _Hidden(dict[str, Any]):
    """The data of an answer with a secret. Its text form does not show the secret."""

    # dataclasses.asdict() and astuple() make a new one from the pairs alone.
    def __init__(self, data: Any, fields: tuple[str, ...] = _ALL_SECRET_FIELDS) -> None:
        super().__init__(data)
        self._fields = fields

    def __repr__(self) -> str:
        return repr({k: "[redacted]" if k in self._fields else v for k, v in self.items()})


@dataclass(frozen=True)
class Result(Generic[T]):
    """An answer: its data, and what came with it."""

    data: T
    etag: str | None
    request_id: str | None
    status: int
    headers: Mapping[str, str]


class Clock:
    """The time, in seconds. Tests replace it."""

    def now(self) -> float:
        return time.time()

    def sleep(self, seconds: float, closing: futures.Future[None]) -> None:
        """Ends early when the client is closed."""
        _wait_first([closing], seconds)

    def wait(
        self, answer: futures.Future[Any], closing: futures.Future[None], seconds: float | None
    ) -> bool:
        """Whether the answer came in time, and before the client was closed."""
        _wait_first([answer, closing], seconds)
        return answer.done()


class _Received(NamedTuple):
    status: int
    headers: httpx.Headers
    text: str
    # The body did not match its Content-Encoding.
    undecodable: bool = False
    # The body of an error answer did not arrive in full.
    cut: bool = False

    def __repr__(self) -> str:
        # The text of a token answer is a secret.
        return f"_Received(status={self.status})"


class _Stopped(Exception):
    """The caller of an attempt no longer waits for it."""


class TransportFailure(Exception):
    """Why a request got no answer: the name, the code and the redacted text of the failure.

    The error of httpx itself holds the request, and so the token, and can quote the answer.
    """

    def __init__(self, message: str = "", *, name: str = "", code: int | None = None) -> None:
        super().__init__(message)
        self.name = name
        self.code = code


def _reason(failure: BaseException, secrets: list[str], unknown: bool) -> TransportFailure:
    """`unknown` says that the answer can hold a secret the client does not know."""
    code: int | None = None
    seen: BaseException | None = failure
    while seen and code is None:
        code = seen.errno if isinstance(seen, OSError) else None
        seen = seen.__cause__ or seen.__context__
    quotes = unknown and isinstance(failure, httpx.ProtocolError)
    message = REDACTED if quotes else redact(str(failure), secrets)
    name = type(failure).__name__
    return TransportFailure(f"{name}: {message}", name=name, code=code)


def _is_redirect(status: int) -> bool:
    """A redirect is never followed: the token would go with it."""
    return 300 <= status < 400 and status != 304


def _text(parts: list[bytes]) -> str:
    return b"".join(parts).decode("utf-8-sig", "replace")


def _drop_location(response: httpx.Response) -> None:
    # httpx reads the Location of a redirect even when it does not follow it, and fails
    # on one it cannot parse. The client refuses every redirect, so it needs none.
    if _is_redirect(response.status_code) and "Location" in response.headers:
        del response.headers["Location"]


def _trust(ca: str | list[str] | None) -> ssl.SSLContext:
    context = httpx.create_ssl_context()
    if ca is None:
        return context
    try:
        for pem in [ca] if isinstance(ca, str) else ca:
            context.load_verify_locations(cadata=pem)
    except (ssl.SSLError, TypeError, ValueError) as error:
        raise FogError("ca must be the text of one or more PEM certificates.") from error
    return context


def _is_page(data: Any) -> bool:
    if not isinstance(data, dict) or not isinstance(data.get(rules.PAGING_ITEMS), list):
        return False
    page = data.get(rules.PAGING_PAGE)
    # A page that does not say whether there is another one would end the list early.
    return (
        isinstance(page, dict)
        and rules.PAGING_NEXT_CURSOR in page
        and isinstance(page[rules.PAGING_NEXT_CURSOR], (str, type(None)))
    )


class Transport:
    def __init__(
        self,
        *,
        base_url: str,
        credential: Credential,
        timeout: float | None,
        connect_timeout: float | None,
        max_retries: int | None,
        ca: str | list[str] | None,
        app_id: str | None,
        allow_http: bool,
    ) -> None:
        try:
            url = httpx.URL(base_url)
        except (httpx.InvalidURL, TypeError, ValueError):
            raise FogError("base_url is not a URL.") from None
        # The text is checked: a lone "?" or "#" parses to an empty query.
        if url.userinfo or re.search(r"[?#]", base_url):
            raise FogError("base_url must not hold a user, a password, a query or a fragment.")
        if url.scheme != "https" and not (url.scheme == "http" and allow_http):
            raise FogError("base_url must be https. Set allow_http to use plain HTTP.")
        if not url.host:
            raise FogError("base_url has no host.")
        self.root = str(url).rstrip("/")
        self.timeout = rules.DEFAULTS_TIMEOUT_SECONDS if timeout is None else timeout
        self.connect_timeout = (
            rules.DEFAULTS_CONNECT_TIMEOUT_SECONDS if connect_timeout is None else connect_timeout
        )
        self.max_retries = rules.RETRY_MAX_RETRIES if max_retries is None else max_retries
        check_timeout("timeout", self.timeout)
        check_timeout("connect_timeout", self.connect_timeout)
        check_count("max_retries", self.max_retries)
        self.user_agent = header_value("User-Agent", user_agent(app_id))
        self.clock = Clock()
        self.random = random.random
        self._credential = credential
        # The last token the credential gave, and the one the server refused until the
        # credential gives another one.
        self._given: str | None = None
        self._refused: str | None = None
        # What any answer could echo: the secrets of the last token request, and the ones
        # a shared credential holds, which another client may have sent.
        self._posted: list[str] = []
        self._held: Callable[[], list[str]] = list
        self._maker = os.getpid()
        # Done when the client is closed. Every wait of a call ends then.
        self._closing: futures.Future[None] = futures.Future()
        trust = _trust(ca)
        http: httpx.Client | None = None
        with contextlib.suppress(ImportError, ValueError, httpx.InvalidURL):
            http = httpx.Client(
                verify=trust,
                follow_redirects=False,
                event_hooks={"response": [_drop_location]},
                # A proxy tunnels https and never sees the token. It would read a plain
                # http request, so the proxy variables are not used for one.
                trust_env=url.scheme == "https",
                # No cookie is kept: the token is the only credential.
                cookies=CookieJar(DefaultCookiePolicy(allowed_domains=[])),
            )
        if not http:
            # Raised here, with no cause and no context: httpx quotes the proxy password.
            raise FogError("The proxy settings of the environment cannot be used.")
        self._http = http

    def close(self) -> None:
        check_process(self._maker)
        # It can be closed twice.
        with contextlib.suppress(futures.InvalidStateError):
            self._closing.set_result(None)
        self._http.close()

    def _check_open(self) -> None:
        if self._closing.done():
            raise closed_error()

    def _wait(self, token: futures.Future[str]) -> None:
        if not self.clock.wait(token, self._closing, None):
            raise closed_error()

    def _target(self, path: str) -> str:
        """The URL a path gives, only if it stays under /api/v2/."""
        # A server may decode %2f, %5c and %00 into a separator or an end.
        if (
            not isinstance(path, str)
            or not re.match(r"/(?!/)", path)
            or re.search(r"[\x00-\x1f\x7f-\x9f\\?#]|%(2f|5c|00)", path, re.IGNORECASE)
        ):
            raise FogError(
                'A path starts with one "/" and holds no control character, backslash, query, '
                "fragment, %2f, %5c or %00."
            )
        try:
            # httpx resolves "." and "..", and a server also reads %2e as a dot.
            dotted = re.sub("%2e", ".", path, flags=re.IGNORECASE)
            target = str(httpx.URL(f"{self.root}/api/v2{dotted}"))
        except (httpx.InvalidURL, ValueError):
            raise FogError("The path cannot be part of a URL.") from None
        if not target.startswith(f"{self.root}/api/v2/"):
            raise FogError("The path leaves /api/v2/.")
        return target

    def send(
        self,
        method: str,
        path: str,
        *,
        query: str = "",
        body: object = None,
        form: object = None,
        if_match: str | None = None,
        if_none_match: str | None = None,
        task_confirmation: str | None = None,
        idempotency_key: str | Literal[False] | None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
        paged: bool = False,
    ) -> Result[Any]:
        """Sends one call. `paged` asks for an answer that is a page of a list."""
        check_process(self._maker)
        timeout = self.timeout if timeout is None else timeout
        retries = self.max_retries if max_retries is None else max_retries
        check_timeout("timeout", timeout)
        check_count("max_retries", retries)
        self._check_open()
        url = self._target(path)
        verb = check_method(method)
        if verb in ("GET", "HEAD") and (body is not None or form is not None):
            raise FogError(f"A {verb} cannot have a body.")
        if query:
            url += f"?{query}"

        sent = httpx.Headers({"Accept": "application/json", "User-Agent": self.user_agent})
        content: bytes | None = None
        if form is not None:
            content, sent["Content-Type"] = multipart(form)
        elif body is not None:
            content, sent["Content-Type"] = json_body(body), "application/json"
        in_headers: str | None = None
        for name, value in (headers or {}).items():
            sent[name] = header_value(name, value)
            if name.lower() == "idempotency-key":
                # As the caller wrote it: header_value() trims it.
                in_headers = value
        if if_match is not None:
            sent["If-Match"] = header_value("If-Match", if_match)
        if if_none_match is not None:
            sent["If-None-Match"] = header_value("If-None-Match", if_none_match)
        if task_confirmation is not None:
            sent["FOG-Task-Confirmation"] = header_value("FOG-Task-Confirmation", task_confirmation)
        # The server reads a blank If-Match or If-None-Match as none, so the write would have no
        # guard. It answers a blank FOG-Task-Confirmation with 409 task.confirmation_changed.
        for name in ("If-Match", "If-None-Match", "FOG-Task-Confirmation"):
            if sent.get(name) == "":
                give = "an ETag" if name.startswith("If-") else "its value"
                raise FogError(f"{name} is empty. Give {give}, or leave it out.")

        # The path under /api/v2 that is sent, with its dots resolved and its
        # escapes decoded, as the server reads it.
        under = unquote(url.partition("?")[0][len(f"{self.root}/api/v2") :])
        posting = verb == "POST"
        keyless = posting and any(pattern.fullmatch(under) for pattern in _KEYLESS_POSTS)
        secrets = next(
            (fields for pattern, fields in _SECRET_ANSWERS if posting and pattern.fullmatch(under)),
            (),
        )
        key: str | None = None
        if keyless:
            if in_headers is not None or idempotency_key not in (None, False):
                raise FogError(
                    f"POST {under} takes no Idempotency-Key, and the server refuses one. Give none."
                )
            sent.pop("Idempotency-Key", None)
        elif posting:
            sent.pop("Idempotency-Key", None)
            given = in_headers if idempotency_key is None else idempotency_key
            if given is not False:
                key = check_key(str(uuid.uuid4()) if given is None else given)
                sent["Idempotency-Key"] = key
        try:
            return self._attempts(
                verb,
                url,
                sent,
                content,
                timeout=timeout,
                retries=retries,
                repeatable=verb != "POST" or key is not None,
                keyless=keyless,
                secret_fields=secrets,
                paged=paged,
            )
        except BaseException as error:
            # KeyboardInterrupt too: whoever catches it can send the same key again.
            if key is not None:
                with contextlib.suppress(AttributeError):
                    error.idempotency_key = key  # type: ignore  # pyright: ignore
            raise

    def _attempts(
        self,
        method: str,
        url: str,
        headers: httpx.Headers,
        content: bytes | None,
        *,
        timeout: float,
        retries: int,
        repeatable: bool,
        keyless: bool,
        secret_fields: tuple[str, ...],
        paged: bool,
    ) -> Result[Any]:
        attempt = 0
        # Whether an earlier attempt may have done its work unseen.
        lost = False
        # The token a 401 refused, and that 401 until a new token replaces it.
        rejected: str | None = None
        refusal: FogApiError | None = None
        while True:
            # A failure here is the credential's own and is not retried here.
            token = self._token(rejected)
            if refusal and token == rejected:
                raise refusal
            refusal = None
            headers["Authorization"] = f"Bearer {token}"
            failure: FogError
            known = [token, headers["Authorization"], *self._posted, *self._held()]
            try:
                # The answer to a POST with a secret can hold one that is new.
                received = self._once(
                    method, url, headers, content, timeout, known, bool(secret_fields)
                )
            except FogConnectionError as error:
                lost, failure = True, error
            else:
                self._refuse_redirect(received.status)
                secrets = [token, rejected or "", *self._posted, *self._held()]
                if received.status < 300 or received.status == 304:
                    return self._result(received, secrets, paged=paged, secret_fields=secret_fields)
                failure = answered = api_error(
                    *received[:3], now=self.clock.now(), secrets=secrets, cut=received.cut
                )
                answered._answer_lost = lost
                if (
                    method == "DELETE"
                    and lost
                    and answered.status == 404
                    and answered.code.endswith(rules.DELETE_GONE_CODE_SUFFIX)
                    and answered.code not in rules.DELETE_NOT_GONE_CODES
                ):
                    # An earlier attempt deleted it, and its answer was lost.
                    return self._result(received._replace(text=""), secrets)
                if answered.status == 401 and answered.code in rules.AUTH_REFRESH_CODES:
                    # A late answer about an older token says nothing about the last one.
                    if token == self._given:
                        self._refused = token
                    if rejected is None and repeatable:
                        rejected, refusal = token, answered
                        continue
            again = repeatable or (keyless and _did_no_work(failure))
            if not again or not self._sleep_before_retry(failure, attempt, retries):
                raise failure
            attempt += 1

    def _result(
        self,
        received: _Received,
        secrets: list[str],
        *,
        paged: bool = False,
        secret_fields: tuple[str, ...] = (),
    ) -> Result[Any]:
        data: Any = None
        unusable = ""
        if received.undecodable and received.status != 304:
            unusable = "The body of the answer cannot be decoded."
        elif received.text:
            try:
                data = read_json(received.text)
            except ValueError:
                unusable = "The answer is not JSON."
        if paged and not unusable and not _is_page(data):
            unusable = "The answer is not a page of a list."
        if unusable:
            if secret_fields:
                # The broken text may hold the secret.
                received = received._replace(text="")
            raise api_error(
                *received[:3], now=self.clock.now(), secrets=secrets, unusable=unusable
            ) from None
        if secret_fields and isinstance(data, dict):
            data = _Hidden(data, secret_fields)
        return Result(
            data=data,
            etag=_tag(data, received.headers),
            request_id=received.headers.get("FOG-Request-Id"),
            status=received.status,
            headers=received.headers,
        )

    def _sleep_before_retry(self, failure: FogError, attempt: int, retries: int) -> bool:
        """Waits, and says whether to send the request again."""
        if attempt >= retries:
            return False
        wait = self._backoff(attempt)
        if isinstance(failure, FogApiError):
            status, code = failure.status, failure.code
            if code in rules.RETRY_NEVER_RETRY_CODES or (
                status not in rules.RETRY_STATUSES and (status, code) not in rules.RETRY_RETRY_CODES
            ):
                return False
            if failure.retry_after is not None:
                wait = failure.retry_after
                if wait > rules.RETRY_MAX_RETRY_AFTER_SECONDS:
                    return False
        self.clock.sleep(wait, self._closing)
        self._check_open()
        return True

    def _backoff(self, attempt: int) -> float:
        # Past 32 the wait is at its limit, and the power would overflow a float.
        wait = min(
            rules.RETRY_BASE_DELAY_SECONDS * 2 ** min(attempt, 32), rules.RETRY_MAX_DELAY_SECONDS
        )
        return wait * (1 - rules.RETRY_JITTER * self.random())

    def _refuse_redirect(self, status: int) -> None:
        if _is_redirect(status):
            raise FogConnectionError(
                f"The server answered {status}, a redirect. It is not followed: "
                "the token would go with it."
            )

    def _token(self, rejected: str | None) -> str:
        """The token of one attempt. `rejected` is the one this call saw refused."""
        remembered = self._refused
        context = TokenContext(
            token_url=f"{self.root}/api/v1/oauth/token",
            post=lambda url, headers, body: self._token_post(url, headers, body, self.max_retries),
            _rejected=lambda: self._refused or rejected,
            _post_once=lambda url, headers, body: self._token_post(url, headers, body, 0),
            _now=self.clock.now,
            _hide=lambda secrets: setattr(self, "_held", secrets),
            _wait=self._wait,
        )
        try:
            token = self._credential.get_token(context)
        except FogError as error:
            # Many calls can share this error, and each has its own key.
            raise copied(error) from error.__cause__
        except Exception as error:
            raise FogError("The credential failed.") from error
        if not isinstance(token, str) or not re.fullmatch(r"[\x21-\x7e]+", token):
            raise FogError("The credential gave a token that cannot go in a header.")
        self._given = token
        # Another call can have remembered a newer refusal by now. That one stays.
        if token != remembered and self._refused == remembered:
            self._refused = None
        return token

    def _token_post(
        self, url: str, headers: Mapping[str, str], body: str, retries: int
    ) -> TokenAnswer:
        """The token request. It is safe to repeat, so it is retried without a key."""
        sent = httpx.Headers({"User-Agent": self.user_agent})
        for name, value in headers.items():
            sent[name] = header_value(name, value)
        self._posted = posted = sent_secrets(sent, body)
        attempt = 0
        while True:
            try:
                # A token answer can hold a token that is new, however it breaks.
                received = self._once(
                    "POST", url, sent, body.encode(), self.timeout, [*posted, *self._held()], True
                )
            except FogConnectionError as error:
                if not self._sleep_before_retry(error, attempt, retries):
                    raise
            else:
                self._refuse_redirect(received.status)
                # RFC 6749 section 5.1: a success is a 200.
                if received.status == 200:
                    return TokenAnswer(received.status, received.headers, received.text)
                if received.status < 300:
                    # The body is not kept: it may hold a token.
                    received = received._replace(text="")
                answered = api_error(
                    received.status,
                    received.headers,
                    received.text,
                    now=self.clock.now(),
                    secrets=[*posted, *self._held()],
                    token_endpoint=True,
                    cut=received.cut,
                )
                rejected = answered.code in rules.AUTH_REJECTED_CLIENT_ERRORS
                if rejected or not self._sleep_before_retry(answered, attempt, retries):
                    return TokenAnswer(answered.status, answered.headers, answered.body, answered)
            attempt += 1

    def _once(
        self,
        method: str,
        url: str,
        headers: httpx.Headers,
        content: bytes | None,
        timeout: float,
        secrets: list[str] | None = None,
        unknown: bool = True,
    ) -> _Received:
        """One attempt, its answer included.

        It runs in a thread of its own. httpx limits each read and not the whole answer, and
        nothing limits a name lookup, so only the caller's own wait keeps `timeout`.
        """
        answer: futures.Future[_Received] = futures.Future()
        # The status, the headers and the body so far, for a caller that stops waiting.
        arrived: list[tuple[int, httpx.Headers, list[bytes]]] = []
        stopped = threading.Event()
        sent = httpx.Headers(headers)
        if content is not None:
            sent["Content-Length"] = str(len(content))

        # A request whose caller has gone must not reach the server late: a PATCH could
        # undo a later change. So it does not start, and its body is never completed.
        def trace(event: str, _info: Mapping[str, Any]) -> None:
            if stopped.is_set() and event.endswith("send_request_headers.started"):
                raise _Stopped

        def chunks(content: bytes) -> Iterator[bytes]:
            for start in range(0, len(content), _CHUNK):
                if stopped.is_set():
                    raise _Stopped
                yield content[start : start + _CHUNK]

        def run() -> None:
            try:
                with self._http.stream(
                    method,
                    url,
                    headers=sent,
                    content=None if content is None else chunks(content),
                    timeout=httpx.Timeout(timeout, connect=min(self.connect_timeout, timeout)),
                    extensions={"trace": trace},
                ) as response:
                    parts: list[bytes] = []
                    status, undecodable, cut = response.status_code, False, False
                    arrived.append((status, response.headers, parts))
                    # A redirect is refused, so its body is not waited for.
                    if not _is_redirect(status):
                        try:
                            for part in response.iter_bytes():
                                if stopped.is_set():
                                    raise _Stopped
                                parts.append(part)
                        except httpx.DecodingError:
                            # The status arrived, and this does not undo it.
                            parts, undecodable = [], True
                        except httpx.TransportError:
                            # Nor does a body that is cut off undo the status of an error.
                            if status < 400:
                                raise
                            cut = True
                received = _Received(status, response.headers, _text(parts), undecodable, cut)
                answer.set_result(received)
            except BaseException as error:
                answer.set_exception(error)

        self._check_open()
        context = contextvars.copy_context()
        start_thread("fogsdk", lambda: context.run(run))
        try:
            if not self.clock.wait(answer, self._closing, timeout):
                self._check_open()
                if arrived and arrived[0][0] >= 400:
                    # A body that is too slow does not undo the status of an error.
                    status, shown, parts = arrived[0]
                    return _Received(status, shown, _text(list(parts)), cut=True)
                raise FogTimeoutError(f"No answer in {timeout} s.")
        finally:
            stopped.set()
        failure = answer.exception()
        if failure:
            self._check_open()
        # Whatever the library raises, the caller gets a FogError.
        if isinstance(failure, Exception) and not isinstance(failure, FogError):
            timed_out = isinstance(failure, httpx.TimeoutException)
            cls = FogTimeoutError if timed_out else FogConnectionError
            why = _reason(failure, secrets or [], unknown)
            raise cls(f"The request did not get an answer ({why}).") from why
        return answer.result()
