# MIT License
# Copyright (c) 2026 FOG Project
"""The blocks of the README run, one after the other, against a stub."""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any

from stub import Answer, Stub, page, token

import fogsdk_v2

README = Path(__file__).parents[1] / "README.md"


def test_the_readme_blocks_run_in_order(stub: Stub, monkeypatch: Any) -> None:
    blocks = re.findall(r"^```python\n(.*?)^```", README.read_text(encoding="utf-8"), re.M | re.S)
    # The block of a task conflict only defines a function: its cancel needs the next pin.
    assert len(blocks) == 5
    init = fogsdk_v2.FogClient.__init__

    made: list[Any] = []

    def to_the_stub(self: Any, base_url: Any = None, credential: Any = None) -> None:
        made.append(self)
        init(self, stub.url, credential or fogsdk_v2.StaticToken("fog_readme"), allow_http=True)

    monkeypatch.setattr(fogsdk_v2.FogClient, "__init__", to_the_stub)
    one = Answer(200, {"id": 5, "name": "lab01", "description": "d"}, {"ETag": '"1"'})
    # Use signs in as the OAuth client that Sign in made last. Then a list, a get, a create,
    # a modify and a task. Errors: a get.
    stub.script(token(), page([{"id": 5, "name": "lab01"}]), one, one, one, one, one, one)
    given = {"token": "fog_t", "client_id": "a", "client_secret": "b", "webhook_secret": "s"}
    try:
        for block in blocks:
            exec(block, given)
    finally:
        for fog in made:
            fog.close()
