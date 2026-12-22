# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import re
import time
from collections.abc import Iterable, Mapping, Sequence
from hashlib import sha256
from hmac import compare_digest
from hmac import digest as hmac_digest
from typing import TypeGuard, cast

from ._check import check_number
from ._errors import FogWebhookSignatureError, read_json
from ._generated import rules
from ._generated.events import KNOWN_EVENT_TYPES
from ._generated.types import FogEvent, KnownFogEvent


def _header(headers: Mapping[str, str], name: str) -> str:
    for key, value in headers.items():
        if str(key).lower() == name.lower() and isinstance(value, str) and value:
            return value
    raise FogWebhookSignatureError(f"The {name} header is missing.", reason="headers")


def verify_webhook(
    raw_body: bytes | str,
    headers: Mapping[str, str],
    secrets: str | Sequence[str],
    *,
    tolerance: float = rules.WEBHOOK_TOLERANCE_SECONDS,
    now: float | None = None,
) -> FogEvent:
    """Checks a delivery and returns the event.

    Pass the body bytes as they arrived, not a parsed and reprinted copy. `tolerance` is in
    seconds, in the past and in the future. `now` is in seconds since the epoch, to check a
    stored delivery.
    """
    if now is None:
        now = int(time.time())
    # NaN would let any timestamp through.
    check_number("tolerance", tolerance)
    check_number("now", now)
    timestamp = _header(headers, "X-FOG-Timestamp")
    delivery = _header(headers, "X-FOG-Delivery")
    signature = _header(headers, "X-FOG-Signature")
    one = isinstance(secrets, str) or not isinstance(secrets, Iterable)
    keys = [key for key in cast("Sequence[str]", [secrets] if one else secrets) if key]
    if not keys or not all(isinstance(key, str) for key in keys):
        raise FogWebhookSignatureError(
            "No secret was given, or one that is not text.", reason="secret"
        )
    # float() and not int(), which raises on a very long number.
    if not re.fullmatch(r"[0-9]+", timestamp) or abs(now - float(timestamp)) > tolerance:
        raise FogWebhookSignatureError(
            "The timestamp is outside the tolerance.", reason="timestamp"
        )
    body = raw_body.encode(errors="replace") if isinstance(raw_body, str) else bytes(raw_body)
    signed = f"{timestamp}.{delivery}.".encode(errors="replace") + body
    parts = (re.fullmatch(r"v1=([0-9a-fA-F]{64})", part.strip()) for part in signature.split(","))
    given = [bytes.fromhex(part[1]) for part in parts if part]
    passed = False
    for key in keys:
        expected = hmac_digest(key.encode(), signed, sha256)
        # Every pair is compared, so the time does not tell which one matched.
        for candidate in given:
            if compare_digest(candidate, expected):
                passed = True
    if not passed:
        raise FogWebhookSignatureError("No signature matches.", reason="signature")
    try:
        return cast(FogEvent, read_json(body.decode(errors="replace")))
    except ValueError:
        raise FogWebhookSignatureError("The signed body is not JSON.", reason="body") from None


def is_known_event(event: FogEvent) -> TypeGuard[KnownFogEvent]:
    """Whether the document names the event's type, so a check of `type` narrows it."""
    return event.get("type") in KNOWN_EVENT_TYPES
