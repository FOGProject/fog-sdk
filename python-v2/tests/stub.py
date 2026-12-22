# MIT License
# Copyright (c) 2026 FOG Project
"""A server that answers what a test tells it, and a clock that does not wait."""

from __future__ import annotations

import json
import ssl
import threading
from collections.abc import Callable
from concurrent import futures
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any

import httpx

NOW = 1_800_000_000.0


@dataclass
class Request:
    method: str
    target: str
    headers: httpx.Headers
    body: bytes

    @property
    def json(self) -> Any:
        return json.loads(self.body)


@dataclass
class Answer:
    status: int = 200
    # Text is sent as it is, anything else as JSON. None sends no body.
    body: Any = None
    headers: dict[str, str] = field(default_factory=dict)
    # Seconds between two bytes of the body.
    drip: float = 0


class Drop:
    """Closes the connection without an answer."""


class Hang:
    """Never answers."""


def problem(status: int, code: str, headers: dict[str, str] | None = None, **more: Any) -> Answer:
    body = {"type": "about:blank", "title": "Title", "status": status, "code": code, **more}
    return Answer(status, body, {"Content-Type": "application/problem+json", **(headers or {})})


def page(items: list[Any], cursor: str | None = None, **more: Any) -> Answer:
    return Answer(
        200,
        {"data": items, "page": {"total": 9, "nextCursor": cursor, "prevCursor": None, **more}},
    )


def token(value: str = "at1", **more: Any) -> Answer:
    return Answer(200, {"access_token": value, "token_type": "Bearer", **more})


Step = Any


class Stub:
    """Each request takes the next step. A callable step gets the request."""

    def __init__(self, tls: ssl.SSLContext | None = None) -> None:
        self.requests: list[Request] = []
        self.steps: list[Step] = []
        self.unexpected: list[str] = []
        self.released = threading.Event()
        self._lock = threading.Lock()
        stub = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            # Two writes of one answer must not wait for the ACK of the first.
            disable_nagle_algorithm = True

            def log_message(self, format: str, *args: Any) -> None:
                pass

            def handle_one_request(self) -> None:
                self.raw_requestline = self.rfile.readline(65537)
                if not self.raw_requestline or not self.parse_request():
                    self.close_connection = True
                    return
                length = int(self.headers.get("Content-Length") or 0)
                request = Request(
                    self.command,
                    self.path,
                    httpx.Headers(list(self.headers.items())),
                    self.rfile.read(length),
                )
                step = stub._next(request)
                if callable(step) and not isinstance(step, type):
                    step = step(request)
                self._give(step)

            def _give(self, step: Step) -> None:
                if step is Hang:
                    stub.released.wait(30)
                if step is Hang or step is Drop:
                    self.close_connection = True
                    return
                body = step.body
                if body is None:
                    data = b""
                elif isinstance(body, bytes):
                    data = body
                else:
                    data = (body if isinstance(body, str) else json.dumps(body)).encode()
                self.send_response_only(step.status)
                for name, value in step.headers.items():
                    self.send_header(name, value)
                if step.status not in (204, 304):
                    self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                if self.command == "HEAD":
                    return
                if not step.drip:
                    self.wfile.write(data)
                    return
                for i in range(len(data)):
                    if stub.released.wait(step.drip):
                        break
                    self.wfile.write(data[i : i + 1])
                    self.wfile.flush()

        class Server(ThreadingHTTPServer):
            daemon_threads = True

            def handle_error(self, request: Any, client_address: Any) -> None:
                pass  # A client that went away.

        self._server = Server(("127.0.0.1", 0), Handler)
        if tls:
            self._server.socket = tls.wrap_socket(self._server.socket, server_side=True)
        self.scheme = "https" if tls else "http"
        self.port = self._server.server_address[1]
        self.url = f"{self.scheme}://127.0.0.1:{self.port}/fog"
        self._thread = threading.Thread(
            target=self._server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True
        )
        self._thread.start()

    def script(self, *steps: Step) -> None:
        self.steps += steps

    def _next(self, request: Request) -> Step:
        with self._lock:
            self.requests.append(request)
            if self.steps:
                return self.steps.pop(0)
            self.unexpected.append(f"{request.method} {request.target}")
            return Answer(418, "no step is left")

    @property
    def last(self) -> Request:
        return self.requests[-1]

    @property
    def calls(self) -> list[str]:
        """Each request as "METHOD /target", without the web root."""
        return [f"{r.method} {r.target.removeprefix('/fog')}" for r in self.requests]

    @property
    def bearers(self) -> list[str]:
        """The token of each request, "" for a token request."""
        return [
            r.headers["Authorization"].removeprefix("Bearer ")
            if r.headers.get("Authorization", "").startswith("Bearer ")
            else ""
            for r in self.requests
        ]

    def close(self) -> None:
        self.released.set()
        self._server.shutdown()
        self._server.server_close()
        self._thread.join(5)


class FakeClock:
    def __init__(self) -> None:
        self.time = NOW
        self.sleeps: list[float] = []
        self.waits: list[float] = []
        # Called instead of a sleep.
        self.on_sleep: Callable[[float], None] | None = None

    def now(self) -> float:
        return self.time

    def sleep(self, seconds: float) -> None:
        self.sleeps.append(seconds)
        self.time += seconds
        if self.on_sleep:
            self.on_sleep(seconds)

    def wait(self, answer: futures.Future[Any], seconds: float) -> bool:
        self.waits.append(seconds)
        return bool(futures.wait([answer], min(seconds, 20)).done)
