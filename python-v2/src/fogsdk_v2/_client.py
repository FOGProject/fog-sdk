# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import os
from collections.abc import Mapping
from types import TracebackType
from typing import Any, Literal

from ._body import query_string
from ._credentials import Credential, StaticToken
from ._errors import FogError
from ._generated.resources import Resources
from ._resource import UntypedResource
from ._transport import Result, Transport


class FogClient(Resources):
    """The client of one FOG server. Several threads can share it.

    `base_url` is the FOG web root, such as `https://fog.example.com/fog`, and falls back to
    FOG_SDK_SERVER. `credential` falls back to a `StaticToken` of FOG_SDK_TOKEN. `timeout` is
    for one attempt, its answer included. `max_retries` counts the attempts after the first.
    `ca` is the text of PEM certificates to trust as well as the usual ones. `app_id` starts
    the User-Agent. Every time is in seconds.
    """

    def __init__(
        self,
        base_url: str | None = None,
        credential: Credential | None = None,
        *,
        timeout: float | None = None,
        connect_timeout: float | None = None,
        max_retries: int | None = None,
        ca: str | list[str] | None = None,
        app_id: str | None = None,
        allow_http: bool = False,
    ) -> None:
        if base_url is None:
            base_url = os.environ.get("FOG_SDK_SERVER")
        token = os.environ.get("FOG_SDK_TOKEN")
        if credential is None and token:
            credential = StaticToken(token)
        if not base_url:
            raise FogError("No server: give base_url or set FOG_SDK_SERVER.")
        if credential is None:
            raise FogError("No credential: give credential or set FOG_SDK_TOKEN.")
        self._transport = Transport(
            base_url=base_url,
            credential=credential,
            timeout=timeout,
            connect_timeout=connect_timeout,
            max_retries=max_retries,
            ca=ca,
            app_id=app_id,
            allow_http=allow_http,
        )
        super().__init__(self._transport)

    def __repr__(self) -> str:
        return f"FogClient(base_url={self._transport.root!r})"

    def __enter__(self) -> FogClient:
        return self

    def __exit__(
        self,
        kind: type[BaseException] | None,
        error: BaseException | None,
        traceback: TracebackType | None,
    ) -> None:
        self.close()

    def close(self) -> None:
        """Closes the connections. The client cannot be used after it."""
        self._transport.close()

    def request(
        self,
        method: str,
        path: str,
        *,
        query: Mapping[str, Any] | None = None,
        body: object = None,
        if_match: str | None = None,
        if_none_match: str | None = None,
        idempotency_key: str | Literal[False] | None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Result[Any]:
        """Any path under /api/v2, with the same credentials, retries and errors."""
        return self._transport.send(
            method,
            path,
            query="" if query is None else query_string(query),
            body=body,
            if_match=if_match,
            if_none_match=if_none_match,
            idempotency_key=idempotency_key,
            timeout=timeout,
            max_retries=max_retries,
            headers=headers,
        )

    def resource(self, path: str) -> UntypedResource:
        """A resource the package has no types for, such as `/ext/widgets`."""
        return UntypedResource(self._transport, path)
