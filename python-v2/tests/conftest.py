# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import os
from collections.abc import Callable, Iterator
from typing import Any

import pytest

os.environ["FOG_SDK_SILENCE_PREVIEW"] = "1"

from stub import FakeClock, Stub  # noqa: E402

from fogsdk_v2 import FogClient, StaticToken  # noqa: E402

TOKEN = "fog_s3cret/token"


@pytest.fixture(autouse=True)
def clean_environment(monkeypatch: pytest.MonkeyPatch) -> None:
    for name in list(os.environ):
        if name.lower().endswith("_proxy") or name in ("FOG_SDK_SERVER", "FOG_SDK_TOKEN"):
            monkeypatch.delenv(name)


@pytest.fixture
def stub() -> Iterator[Stub]:
    server = Stub()
    yield server
    server.close()
    assert not server.unexpected, "a request the test has no step for"
    assert not server.steps, "steps that no request took"


@pytest.fixture
def clock() -> FakeClock:
    return FakeClock()


@pytest.fixture
def make(stub: Stub, clock: FakeClock) -> Iterator[Callable[..., FogClient]]:
    """Makes clients of the stub, on the fake clock and without the random part of a wait."""
    made: list[FogClient] = []

    def client(**options: Any) -> FogClient:
        options = {
            "base_url": stub.url,
            "credential": StaticToken(TOKEN),
            "allow_http": True,
            **options,
        }
        fog = FogClient(**options)
        fog._transport.clock = clock  # type: ignore[assignment]
        fog._transport.random = lambda: 0.0
        made.append(fog)
        return fog

    yield client
    for fog in made:
        fog.close()


@pytest.fixture
def fog(make: Callable[..., FogClient]) -> FogClient:
    return make()
