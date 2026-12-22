# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import base64
import json
import math
import re
import threading
from collections.abc import Callable, Mapping
from concurrent.futures import Future
from dataclasses import dataclass, field
from typing import Any, Protocol, TypeAlias
from urllib.parse import quote_plus, urlencode

from ._errors import FogApiError, FogError
from ._generated import rules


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
    token: str
    refresh_at: float
    expires_at: float


class _Server:
    """What one credential holds for one token endpoint."""

    def __init__(self) -> None:
        self.issued: _Issued | None = None
        # The shared request, and whether it is an early refresh.
        self.pending: tuple[Future[str], bool] | None = None
        # The refusal of this client, and when it can ask again.
        self.refusal: FogError | None = None
        self.ask_again_at = 0.0

    def held(self, now: float) -> _Issued | None:
        return self.issued if self.issued and now < self.issued.expires_at else None


class ClientCredentials:
    """OAuth 2.0 client credentials. Refreshes the token before it expires."""

    __slots__ = ("_client_id", "_client_secret", "_lock", "_scope", "_servers")

    def __init__(self, client_id: str, client_secret: str, scope: str | None = None) -> None:
        _check_given("client_id", client_id)
        _check_given("client_secret", client_secret)
        self._client_id = client_id
        self._client_secret = client_secret
        self._scope = scope
        self._lock = threading.Lock()
        self._servers: dict[str, _Server] = {}

    def __repr__(self) -> str:
        return "ClientCredentials([hidden])"

    def _basic(self) -> str:
        # RFC 6749 section 2.3.1 form-encodes the two before Base64.
        pair = f"{quote_plus(self._client_id)}:{quote_plus(self._client_secret)}"
        return base64.b64encode(pair.encode()).decode()

    def get_token(self, context: TokenContext, /) -> str:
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
                    if held:
                        return held.token
                    raise server.refusal
                if not server.pending:
                    server.pending = self._start(context, server, early=held is not None)
                future, early = server.pending
            failure = future.exception()
            if not failure:
                return future.result()
            with self._lock:
                held = server.held(context._now())
            if held and held.token != context.rejected:
                return held.token
            # This caller has no token at all, so after an early refresh, which is one
            # quick attempt, it asks again under the full retry rules.
            if not early:
                raise failure

    def _start(
        self, context: TokenContext, server: _Server, *, early: bool
    ) -> tuple[Future[str], bool]:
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
                    server.issued, server.refusal = issued, None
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

        threading.Thread(target=run, name="fogsdk-token", daemon=True).start()
        return future, early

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
        answer: Any = json.loads(text)
    except (ValueError, RecursionError):
        return "", math.inf
    if not isinstance(answer, dict):
        return "", math.inf
    token, given = answer.get("access_token"), answer.get("expires_in")
    # Some servers write the number as a string.
    known = (isinstance(given, (int, float)) and not isinstance(given, bool)) or (
        isinstance(given, str) and re.fullmatch(r"[0-9]+(\.[0-9]+)?", given)
    )
    return token if isinstance(token, str) else "", float(str(given)) if known else math.inf
