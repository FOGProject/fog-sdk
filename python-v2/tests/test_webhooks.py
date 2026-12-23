# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import math
import time
from pathlib import Path
from typing import Any

import pytest

import fogsdk_v2._webhooks as webhooks
from fogsdk_v2 import FogError, FogWebhookSignatureError, is_known_event, verify_webhook

ROOT = Path(__file__).parents[2]
VECTORS = json.loads((ROOT / "spec/fixtures/webhook-vectors.json").read_bytes())
AT = 1_800_000_000
# The same number in digits that Python reads and the server never writes.
ARABIC = "".join(chr(0x660 + int(digit)) for digit in str(AT))
BODY = b'{"id":"d1","type":"host.created","data":{"id":5}}'


def sign(secret: str, body: bytes = BODY, at: Any = AT, delivery: str = "d1") -> str:
    signed = f"{at}.{delivery}.".encode() + body
    return "v1=" + hmac.new(secret.encode(), signed, hashlib.sha256).hexdigest()


def delivered(signature: str | None = None, at: Any = AT) -> dict[str, str]:
    return {
        "X-FOG-Timestamp": str(at),
        "X-FOG-Delivery": "d1",
        "X-FOG-Signature": signature if signature is not None else sign("s", at=at),
    }


def reason(*args: Any, **options: Any) -> str:
    with pytest.raises(FogWebhookSignatureError) as caught:
        verify_webhook(*args, **{"now": AT, **options})
    return caught.value.reason


@pytest.mark.parametrize("vector", VECTORS, ids=lambda vector: vector["name"])
def test_wh_1_the_shared_vectors(vector: dict[str, Any]) -> None:
    raw = (
        base64.b64decode(vector["bodyBase64"])
        if "bodyBase64" in vector
        else vector["body"].encode()
    )
    headers = {
        "X-FOG-Timestamp": str(vector["timestamp"]),
        "X-FOG-Delivery": vector["delivery"],
        "X-FOG-Signature": vector["signature"],
    }
    now = vector["timestamp"]
    for secret in vector["secrets"]:
        event = verify_webhook(raw, headers, secret, now=now)
        assert event["id"] == vector["delivery"]
    assert verify_webhook(raw, headers, vector["secrets"], now=now)["type"]
    assert reason(raw + b" ", headers, vector["secrets"], now=now) == "signature"
    assert reason(raw, headers, "wrong", now=now) == "signature"


def test_wh_1_headers_in_any_letter_case_and_a_text_body() -> None:
    for change in (str.lower, str.upper):
        headers = {change(name): value for name, value in delivered().items()}
        assert verify_webhook(BODY.decode(), headers, "s", now=AT)["id"] == "d1"
    for body in (bytearray(BODY), memoryview(BODY)):
        assert verify_webhook(body, delivered(), "s", now=AT)  # type: ignore[arg-type]


@pytest.mark.parametrize("name", ["X-FOG-Timestamp", "X-FOG-Delivery"])
def test_wh_1_every_signed_part_counts(name: str) -> None:
    headers = delivered()
    headers[name] = str(AT + 1)
    assert reason(BODY, headers, "s") == "signature"


@pytest.mark.parametrize(
    ("signature", "secrets"),
    [
        (f"{sign('other')},{sign('s')}", "s"),
        (f"{sign('s')} , {sign('other')}", ["s"]),
        (sign("s"), ["other", "s"]),
        (sign("s"), ("s", "other")),
        (f"v2=abc,{sign('s')},v1=short", ["", "s"]),
        (sign("s").replace("v1=", "").upper().join(["v1=", ""]), "s"),
    ],
)
def test_wh_2_any_part_and_any_secret(signature: str, secrets: Any) -> None:
    assert verify_webhook(BODY, delivered(signature), secrets, now=AT)["id"] == "d1"


@pytest.mark.parametrize(
    "signature",
    [
        sign("s").replace("v1", "v2"),
        sign("s")[3:],
        sign("s")[:-2],
        sign("s") + "00",
        "v1=" + "zz" * 32,
        "v1=",
        ",",
        sign("s").replace("=", " = "),
    ],
)
def test_wh_2_other_forms_do_not_pass(signature: str) -> None:
    assert reason(BODY, delivered(signature), "s") == "signature"


@pytest.mark.parametrize("secrets", ["", [], [""], ["", ""]])
def test_wh_2_an_empty_secret_is_no_key(secrets: Any) -> None:
    assert reason(BODY, delivered(sign("")), secrets) == "secret"


@pytest.mark.parametrize("secrets", [None, [None], 5, b"s", ["s", b"s"], ["s", 5]], ids=repr)
def test_wh_5_a_secret_that_is_missing_or_no_text(secrets: Any) -> None:
    assert reason(BODY, delivered(), secrets) == "secret"


def test_wh_3_every_pair_is_compared(monkeypatch: pytest.MonkeyPatch) -> None:
    assert webhooks.compare_digest is hmac.compare_digest
    count = []

    def compare(a: bytes, b: bytes) -> bool:
        count.append((a, b))
        return hmac.compare_digest(a, b)

    monkeypatch.setattr(webhooks, "compare_digest", compare)
    signature = f"{sign('s')},{sign('t')},{sign('u')}"
    verify_webhook(BODY, delivered(signature), ["s", "t"], now=AT)
    assert len(count) == 6


@pytest.mark.parametrize("away", [-300, 300, 0, -299.5])
def test_wh_4_inside_the_tolerance(away: float) -> None:
    assert verify_webhook(BODY, delivered(), "s", now=AT + away)


@pytest.mark.parametrize("away", [-301, 301, 300.5, -300.5])
def test_wh_4_outside_the_tolerance(away: float) -> None:
    assert reason(BODY, delivered(), "s", now=AT + away) == "timestamp"
    assert verify_webhook(BODY, delivered(), "s", now=AT + away, tolerance=301)


@pytest.mark.parametrize("at", ["", " ", "-5", "1e9", f"{AT}.0", f" {AT}", "9" * 5000, "x", ARABIC])
def test_wh_4_a_timestamp_that_is_not_digits(at: str) -> None:
    expected = "headers" if at == "" else "timestamp"
    assert reason(BODY, delivered(sign("s", at=at), at=at), "s") == expected


def test_wh_4_now_is_the_current_time_in_whole_seconds(monkeypatch: pytest.MonkeyPatch) -> None:
    now = int(time.time())
    assert verify_webhook(BODY, delivered(at=now), "s")
    monkeypatch.setattr(time, "time", lambda: AT + 300.9)
    assert verify_webhook(BODY, delivered(), "s")
    monkeypatch.setattr(time, "time", lambda: AT + 301.0)
    with pytest.raises(FogWebhookSignatureError):
        verify_webhook(BODY, delivered(), "s")


@pytest.mark.parametrize("bad", [math.nan, math.inf, -math.inf, -1, "300", True])
def test_wh_4_numbers_that_switch_the_check_off_raise(bad: Any) -> None:
    with pytest.raises(FogError, match="tolerance"):
        verify_webhook(BODY, delivered(), "s", now=AT, tolerance=bad)
    with pytest.raises(FogError, match="now"):
        verify_webhook(BODY, delivered(), "s", now=bad)


def test_wh_5_the_first_check_that_failed() -> None:
    old = delivered("v1=bad", at=5)
    for name in old:
        for headers in ({k: v for k, v in old.items() if k != name}, {**old, name: ""}):
            assert reason(b"{", headers, []) == "headers"
    assert reason(b"{", old, []) == "secret"
    assert reason(b"{", old, "s") == "timestamp"
    assert reason(b"{", delivered("v1=bad"), "s") == "signature"
    for body in (b"{", b'{"size":NaN}'):
        assert reason(body, delivered(sign("s", body)), "s") == "body"
    named: Any = {**delivered(), 5: "a", None: "b"}
    assert verify_webhook(BODY, named, "s", now=AT)


def test_wh_5_the_error_never_holds_the_expected_signature() -> None:
    with pytest.raises(FogWebhookSignatureError) as caught:
        verify_webhook(BODY, delivered("v1=" + "0" * 64), "s3cret", now=AT)
    text = str(caught.value) + repr(vars(caught.value))
    assert sign("s3cret")[3:] not in text and "s3cret" not in text


def test_wh_5_a_type_the_client_does_not_know_is_returned() -> None:
    body = b'{"type":"new.type","data":{"x":1}}'
    event = verify_webhook(body, delivered(sign("s", body)), "s", now=AT)
    assert event == {"type": "new.type", "data": {"x": 1}}
    assert not is_known_event(event)


def test_wh_6_the_known_types_are_the_ones_of_the_document() -> None:
    document = json.loads((ROOT / "spec/openapi/fog-v2.json").read_bytes())
    types = list(document["webhooks"])
    assert len(types) > 5
    event: Any
    for kind in types:
        event = {"type": kind}
        assert is_known_event(event)
    for event in ({"type": "host.exploded"}, {}, {"type": None}):
        assert not is_known_event(event)
