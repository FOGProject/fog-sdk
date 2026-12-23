# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import json
import re
from pathlib import Path
from typing import Any

import pytest
from stub import Answer, Drop, FakeClock, Stub, problem

import fogsdk_v2
from fogsdk_v2 import (
    FogApiError,
    FogClient,
    FogConnectionError,
    FogError,
    FogNotFoundError,
    FogServerError,
    FogTimeoutError,
    FogValidationError,
    FogWebhookSignatureError,
)

CONTRACT = (Path(__file__).parents[2] / "docs/v2-client-contract.md").read_text(encoding="utf-8")


def test_er_1_the_classes() -> None:
    assert issubclass(FogError, Exception)
    assert FogConnectionError.__bases__ == (FogError,)
    assert FogTimeoutError.__bases__ == (FogConnectionError,)
    assert FogApiError.__bases__ == (FogError,)
    assert FogWebhookSignatureError.__bases__ == (FogError,)


def test_er_2_an_error_carries_the_whole_answer(fog: FogClient, stub: Stub) -> None:
    errors = [{"field": "name", "code": "required", "message": "Give a name."}]
    answer = problem(
        422, "validation.failed", {"FOG-Request-Id": "r1", "Retry-After": "4"},
        title="Not valid", detail="Look at errors.", errors=errors,
    )  # fmt: skip
    stub.script(answer)
    with pytest.raises(FogValidationError) as caught:
        fog.hosts.create({"name": ""})
    error = caught.value
    assert (error.status, error.code, error.title) == (422, "validation.failed", "Not valid")
    assert (error.detail, error.errors) == ("Look at errors.", errors)
    assert (error.request_id, error.retry_after) == ("r1", 4)
    assert error.headers["content-type"] == "application/problem+json"
    assert json.loads(error.body) == answer.body
    assert str(error) == "422 validation.failed: Look at errors."


@pytest.mark.parametrize(
    "steps",
    [
        [Drop],
        [problem(422, "validation.failed")],
        [Answer(302)],
        [Answer(200, "<html>")],
        [problem(401, "auth.token_expired")],
    ],
    ids=str,
)
def test_er_2_a_failed_post_carries_its_key(fog: FogClient, stub: Stub, steps: list[Any]) -> None:
    for option in (None, "mine"):
        stub.script(*steps)
        with pytest.raises(FogError) as caught:
            fog.hosts.create({"name": "a"}, idempotency_key=option, max_retries=0)
        assert caught.value.idempotency_key == stub.last.headers["Idempotency-Key"]
    assert caught.value.idempotency_key == "mine"
    stub.script(*steps)
    with pytest.raises(FogError) as caught:
        fog.hosts.create({"name": "a"}, idempotency_key=False, max_retries=0)
    assert caught.value.idempotency_key is None


def test_er_2_ctrl_c_in_a_post_carries_its_key(
    fog: FogClient, stub: Stub, clock: FakeClock
) -> None:
    def interrupt(_: float) -> None:
        raise KeyboardInterrupt

    clock.on_sleep = interrupt
    stub.script(Drop)
    with pytest.raises(KeyboardInterrupt) as caught:
        fog.hosts.create({"name": "a"})
    key = caught.value.idempotency_key  # type: ignore[attr-defined]
    assert key and key == stub.last.headers["Idempotency-Key"]


def test_er_2_invalid_arguments_and_other_methods_carry_no_key(fog: FogClient, stub: Stub) -> None:
    with pytest.raises(FogError) as caught:
        fog.hosts.create({"name": b"a"})  # type: ignore[typeddict-item]
    assert caught.value.idempotency_key is None
    stub.script(problem(404, "host.not_found"))
    with pytest.raises(FogError) as caught:
        fog.hosts.get(1)
    assert caught.value.idempotency_key is None


@pytest.mark.parametrize(
    ("headers", "instance", "expected"),
    [
        ({"FOG-Request-Id": "h"}, "urn:fog:request:i", "h"),
        ({}, "urn:fog:request:i", "i"),
        ({}, "https://x/urn:fog:request:i", None),
        ({}, 5, None),
        ({}, None, None),
    ],
)
def test_er_3_request_id(
    fog: FogClient, stub: Stub, headers: Any, instance: Any, expected: Any
) -> None:
    stub.script(problem(404, "host.not_found", headers, instance=instance))
    with pytest.raises(FogApiError) as caught:
        fog.hosts.get(1)
    assert caught.value.request_id == expected


def table(start: str) -> list[list[str]]:
    """The rows of the contract's table that starts with this header."""
    lines = CONTRACT[CONTRACT.index(start) :].splitlines()[2:]
    rows = []
    for line in lines:
        if not line.strip().startswith("|"):
            break
        rows.append([cell.strip(" `") for cell in line.strip().strip("|").split("|")])
    return rows


FAMILIES = table("| Code | With status | Class |")
STATUSES = table("| Status | Class |")


def raised(fog: FogClient, stub: Stub, answer: Answer) -> type[FogApiError]:
    stub.script(answer)
    with pytest.raises(FogApiError) as caught:
        fog.hosts.get(1, max_retries=0)
    return type(caught.value)


def test_er_4_the_family_of_the_code_comes_first(fog: FogClient, stub: Stub) -> None:
    assert len(FAMILIES) > 10
    for pattern, status, name in FAMILIES:
        # A status whose own class is another one, where the row allows it.
        number = 418 if status == "any" else int(status)
        if name == "FogRequestError":
            number = 500
        code = pattern.replace("*", "thing")
        assert raised(fog, stub, problem(number, code)).__name__ == name, pattern


def test_er_4_the_first_row_wins(fog: FogClient, stub: Stub) -> None:
    for code, name in {
        "request.not_found": "FogNotFoundError",
        "plugin.not_found": "FogNotFoundError",
        "request.precondition_failed": "FogPreconditionFailedError",
        "request.conflict": "FogConflictError",
    }.items():
        assert raised(fog, stub, problem(400, code)).__name__ == name
    assert raised(fog, stub, problem(401, "auth.not_found")).__name__ == "FogAuthenticationError"


def test_er_4_then_the_status(fog: FogClient, stub: Stub) -> None:
    assert len(STATUSES) == 10
    examples = {"any other 4xx": [400, 410, 499], "any 5xx": [500, 502, 599]}
    for status, name in STATUSES[:-1]:
        for number in examples.get(status) or [int(status)]:
            for code in ("", "unknown.code", "authx", "resource.duplicates"):
                assert raised(fog, stub, problem(number, code)).__name__ == name
    assert raised(fog, stub, problem(404, "auth.unauthenticated")) is FogNotFoundError


def test_er_4_every_class_is_public() -> None:
    names = {name for *_, name in [*FAMILIES, *STATUSES]}
    assert names == {name for name in names if issubclass(getattr(fogsdk_v2, name), FogApiError)}


BODIES = ["", "<html>Bad gateway</html>", "[]", "null", "5", '"text"', "{", "[" * 100_000]


@pytest.mark.parametrize("body", BODIES, ids=lambda body: body[:20])
def test_er_5_an_answer_that_is_no_problem_document(fog: FogClient, stub: Stub, body: str) -> None:
    stub.script(Answer(502, body))
    with pytest.raises(FogServerError) as caught:
        fog.hosts.get(1)
    error = caught.value
    assert (error.status, error.code, error.errors) == (502, "", [])
    assert str(error) == "502"
    assert error.body == body


def test_er_5_fields_of_the_wrong_type(fog: FogClient, stub: Stub) -> None:
    stub.script(Answer(500, {"code": 5, "title": None, "detail": [], "errors": "x"}))
    with pytest.raises(FogServerError) as caught:
        fog.hosts.get(1)
    error = caught.value
    assert (error.code, error.title, error.detail, error.errors) == ("", "", "", [])


def test_er_5_bytes_that_are_not_text(fog: FogClient, stub: Stub) -> None:
    stub.script(Answer(500, b"\xff\xfe"))
    with pytest.raises(FogServerError) as caught:
        fog.hosts.get(1)
    assert caught.value.body == "\ufffd\ufffd"


def test_er_6_a_success_that_is_not_json_raises(fog: FogClient, stub: Stub) -> None:
    for call in (lambda: fog.hosts.get(1), lambda: fog.hosts.delete(1)):
        stub.script(Answer(200, "<html>", {"FOG-Request-Id": "r1"}))
        with pytest.raises(FogApiError, match="not JSON") as caught:
            call()
        error = caught.value
        assert (type(error), error.status, error.body) == (FogApiError, 200, "<html>")
        assert error.request_id == "r1"


@pytest.mark.parametrize("number", ["NaN", "Infinity", "-Infinity"])
def test_er_6_a_number_that_json_does_not_have_raises(
    fog: FogClient, stub: Stub, number: str
) -> None:
    body = f'{{"code":"host.not_found","size":{number}}}'
    stub.script(Answer(200, body), Answer(500, body))
    with pytest.raises(FogApiError, match="not JSON"):
        fog.hosts.get(1)
    # No problem document either, so the status decides.
    with pytest.raises(FogServerError) as caught:
        fog.hosts.get(1)
    assert (caught.value.code, caught.value.body) == ("", body)


def test_er_6_an_empty_body_and_a_bom_are_fine(fog: FogClient, stub: Stub) -> None:
    stub.script(Answer(204), Answer(200, ""), Answer(200, b'\xef\xbb\xbf{"id":1}'))
    assert fog.hosts.delete(1).data is None
    assert fog.hosts.get(1).data is None
    assert fog.hosts.get(1).data == {"id": 1}


def test_er_1_the_message_names_the_kind_of_failure(fog: FogClient, stub: Stub) -> None:
    stub.script(Drop)
    with pytest.raises(FogConnectionError) as caught:
        fog.hosts.get(1, max_retries=0)
    assert not isinstance(caught.value, FogTimeoutError)
    assert re.search(r"\(\w+Error: .+\)", str(caught.value))
