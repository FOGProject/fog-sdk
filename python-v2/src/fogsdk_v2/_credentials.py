# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import base64
import math
import os
import re
import threading
from collections.abc import Callable, Mapping
from concurrent.futures import Future
from dataclasses import dataclass, field
from typing import Any, Protocol, TypeAlias
from urllib.parse import quote_plus, urlencode

from ._check import check_process
from ._errors import FogApiError, FogError, read_json
from ._generated import rules

_KEPT_TOKENS = 8


def start_thread(name: str, run: Callable[[], None]) -> None:
    try:
        threading.Thread(target=run, name=name, daemon=True).start()
    except RuntimeError as error:
        raise FogError("The request needs a thread, and none can start.") from error


@dataclass(frozen=True)
class TokenAnswer:
    """An answer from the token endpoint."""

    status: int
    headers: Mapping[str, str] = field(repr=False)
    text: str = field(repr=False)
    error: FogApiError | None = None
    """The error of an answer that is no success, with the secrets removed."""


Post: TypeAlias = Callable[[str, Mapping[str, str], str], TokenAnswer]


@dataclass(frozen=True)
class TokenContext:
    """What the client hands a credential for one request."""

    token_url: str
    """The token endpoint of this server."""
    post: Post = field(repr=False)
    """`post(url, headers, body)` is one POST with the client's trust, timeout, user agent
    and retry rules. A rejected client is not retried."""
    _rejected: Callable[[], str | None] = field(repr=False)
    # The same as `post` with one attempt and no wait, for an early refresh.
    _post_once: Post = field(repr=False)
    # Seconds since the epoch, from the client's clock.
    _now: Callable[[], float] = field(repr=False)
    # Tells the client how to read the secrets its errors must not show.
    _hide: Callable[[Callable[[], list[str]]], None] = field(repr=False)
    # Waits for a shared token request. Raises when the client is closed.
    _wait: Callable[[Future[str]], None] = field(repr=False)

    @property
    def rejected(self) -> str | None:
        """The token the server refused last, until you give another one.

        Read it when you use it: the server can refuse a token while you wait.
        """
        return self._rejected()


class Credential(Protocol):
    """Gives the token for one request. Several threads can call it at once."""

    def get_token(self, context: TokenContext, /) -> str: ...


def _check_given(name: str, value: object) -> None:
    if not isinstance(value, str) or not value:
        raise FogError(f"{name} must be text that is not empty.")


class StaticToken:
    """A `fog_` API token, sent as it is."""

    __slots__ = ("_token",)

    def __init__(self, token: str) -> None:
        _check_given("token", token)
        self._token = token

    def __repr__(self) -> str:
        return "StaticToken([hidden])"

    def get_token(self, context: TokenContext, /) -> str:
        return self._token


@dataclass
class _Issued:
    token: str = field(repr=False)
    refresh_at: float
    expires_at: float


class _Server:
    """What one credential holds for one token endpoint."""

    def __init__(self) -> None:
        self.issued: _Issued | None = None
        # The shared request, whether it is an early refresh, and who asked.
        self.pending: tuple[Future[str], bool, TokenContext] | None = None
        # The refusal of this client, and when it can ask again.
        self.refusal: FogError | None = None
        self.ask_again_at = 0.0

    def held(self, now: float) -> _Issued | None:
        return self.issued if self.issued and now < self.issued.expires_at else None


class ClientCredentials:
    """OAuth 2.0 client credentials. Refreshes the token before it expires."""

    __slots__ = ("_client_id", "_client_secret", "_given", "_lock", "_maker", "_scope", "_servers")

    def __init__(self, client_id: str, client_secret: str, scope: str | None = None) -> None:
        _check_given("client_id", client_id)
        _check_given("client_secret", client_secret)
        self._client_id = client_id
        self._client_secret = client_secret
        self._scope = scope
        self._maker = os.getpid()
        self._lock = threading.Lock()
        self._servers: dict[str, _Server] = {}
        # The last tokens of any server, for the errors to hide.
        self._given: list[str] = []

    def __repr__(self) -> str:
        return "ClientCredentials([hidden])"

    def _basic(self) -> str:
        # RFC 6749 section 2.3.1 form-encodes the two before Base64.
        pair = f"{quote_plus(self._client_id)}:{quote_plus(self._client_secret)}"
        return base64.b64encode(pair.encode()).decode()

    def _secrets(self) -> list[str]:
        with self._lock:
            current = [server.issued.token for server in self._servers.values() if server.issued]
            return [self._client_secret, self._basic(), *self._given, *current]

    def get_token(self, context: TokenContext, /) -> str:
        check_process(self._maker)
        context._hide(self._secrets)
        while True:
            with self._lock:
                server = self._servers.setdefault(context.token_url, _Server())
                # A late refusal of an older token does not throw the new one away.
                if server.issued and server.issued.token == context.rejected:
                    server.issued = None
                now = context._now()
                held = server.held(now)
                if held and now < held.refresh_at:
                    return held.token
                if server.refusal and now < server.ask_again_at:
                    raise server.refusal
                if not server.pending:
                    server.pending = self._start(context, server, early=held is not None)
                elif held:
                    # Another caller is refreshing early, and only that one waits.
                    return held.token
                future, early, asker = server.pending
            context._wait(future)
            failure = future.exception()
            if not failure:
                return future.result()
            # Another client asked and was closed. This one asks for itself.
            if asker is not context and getattr(failure, "_client_closed", False):
                continue
            # An early refresh is one quick attempt. After it, the held token is used if it
            # is still valid. If not, this caller asks under the full retry rules.
            if not early:
                raise failure

    def _start(
        self, context: TokenContext, server: _Server, *, early: bool
    ) -> tuple[Future[str], bool, TokenContext]:
        """Asks in a thread of its own, so no caller's Ctrl+C stops it for the others."""
        future: Future[str] = Future()

        def run() -> None:
            failure: BaseException | None = None
            issued = None
            try:
                issued = self._fetch(context, early=early)
            except BaseException as error:
                failure = error
            with self._lock:
                server.pending = None
                ask_again_at = context._now() + rules.AUTH_REFRESH_FAILURE_SECONDS
                if issued:
                    server.issued = issued
                    self._given = [*self._given, issued.token][-_KEPT_TOKENS:]
                elif server.issued:
                    server.issued.refresh_at = ask_again_at
                if (
                    isinstance(failure, FogApiError)
                    and failure.code in rules.AUTH_REJECTED_CLIENT_ERRORS
                ):
                    # Asking again counts toward the server's lockout.
                    server.refusal, server.ask_again_at = failure, ask_again_at
            if issued:
                future.set_result(issued.token)
            else:
                future.set_exception(failure)

        start_thread("fogsdk-token", run)
        return future, early, context

    def _fetch(self, context: TokenContext, *, early: bool) -> _Issued:
        form = {"grant_type": "client_credentials"}
        if self._scope is not None:
            form["scope"] = self._scope
        asked = context._now()
        answer = (context._post_once if early else context.post)(
            context.token_url,
            {
                "Authorization": f"Basic {self._basic()}",
                "Content-Type": "application/x-www-form-urlencoded",
                "Accept": "application/json",
            },
            urlencode(form),
        )
        if answer.error:
            raise answer.error
        token, lifetime = _read(answer.text)
        if not token:
            # The body is not kept: it may hold a token under another name.
            title = "The token answer has no access_token."
            raise FogApiError(
                f"{answer.status}: {title}",
                status=answer.status,
                title=title,
                request_id=answer.headers.get("FOG-Request-Id"),
            )
        margin = min(rules.AUTH_REFRESH_EARLY_SECONDS, lifetime * rules.AUTH_REFRESH_EARLY_FRACTION)
        return _Issued(token, asked + lifetime - margin, asked + lifetime)


def _read(text: str) -> tuple[str, float]:
    """The token, or "" when there is none, and its lifetime in seconds."""
    try:
        answer: Any = read_json(text)
    except ValueError:
        return "", math.inf
    if not isinstance(answer, dict):
        return "", math.inf
    token, given = answer.get("access_token"), answer.get("expires_in")
    # Some servers write the number as a string.
    known = (isinstance(given, (int, float)) and not isinstance(given, bool)) or (
        isinstance(given, str) and re.fullmatch(r"[0-9]+(\.[0-9]+)?", given)
    )
    return token if isinstance(token, str) else "", float(str(given)) if known else math.inf
