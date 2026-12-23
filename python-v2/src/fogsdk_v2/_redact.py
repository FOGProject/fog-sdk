# MIT License
# Copyright (c) 2026 FOG Project
"""Keeps secrets out of errors."""

from __future__ import annotations

import base64
import contextlib
import json
import re
from collections.abc import Iterable, Mapping
from typing import Any
from urllib.parse import parse_qsl, quote, unquote_plus

REDACTED = "[redacted]"


def _spelled(char: str) -> str:
    """Every way a body can write one character: as it is, in JSON, in a form."""
    units = char.encode("utf-16-be", "surrogatepass")
    escaped = "".join(rf"\\u{units[i : i + 2].hex()}" for i in range(0, len(units), 2))
    percent = "".join(f"%{byte:02x}" for byte in char.encode("utf-8", "surrogatepass"))
    short = json.dumps(char, ensure_ascii=False)[1:-1]
    # The escaped forms come first, so "\\" is read as one character, not two.
    # An error text can hold the repr() of a str or of bytes, such as `\\'` or `\\xc3\\xb6`.
    quoted = ["\\'"] if char == "'" else []
    quoted += [repr(char)[1:-1], repr(char.encode("utf-8", "surrogatepass"))[2:-1]]
    escapes = [re.escape(form) for form in quoted if form != char]
    forms = [f"(?i:{escaped}|{percent})", *escapes, re.escape(short), re.escape(char)]
    if char == "/":
        forms.insert(0, r"\\/")
    if char == " ":
        forms.append(r"\+")
    return f"(?:{'|'.join(forms)})"


def redact(text: str, secrets: Iterable[str]) -> str:
    """The text without the secrets. It never raises: what it cannot check is not kept."""
    try:
        # The longest first, as one secret can hold another. In one pass, so nothing is
        # replaced inside a replacement.
        longest_first = sorted(set(filter(None, secrets)), key=len, reverse=True)
        pattern = "|".join("".join(map(_spelled, secret)) for secret in longest_first)
        return re.sub(pattern, REDACTED, text) if pattern else text
    except Exception:
        return REDACTED


# Shorter than this, the start of a secret says nothing.
_SHORTEST_CUT = 4


def redact_cut_end(text: str, secrets: Iterable[str]) -> str:
    """A cut body can end inside a secret, and then no spelling of it is whole.

    So an end that is the start of one goes too.
    """
    try:
        # A cut inside a character of several bytes leaves U+FFFD after the start of the secret.
        whole = text.rstrip("\ufffd")
        start = len(whole)
        for secret in filter(None, secrets):
            escaped = json.dumps(secret)[1:-1]
            percent = "".join(f"%{byte:02x}" for byte in secret.encode("utf-8", "surrogatepass"))
            for form in (secret, escaped, escaped.replace("/", r"\/"), quote(secret, ""), percent):
                tail, wanted = whole[-len(form) :].lower(), form.lower()
                at = tail.find(wanted[:_SHORTEST_CUT])
                while at >= 0 and not wanted.startswith(tail[at:]):
                    at = tail.find(wanted[:_SHORTEST_CUT], at + 1)
                if at >= 0:
                    start = min(start, len(whole) - len(tail) + at)
        return whole[:start] + REDACTED if start < len(whole) else text
    except Exception:
        return REDACTED


def sent_secrets(headers: Mapping[str, str], body: str) -> list[str]:
    """What a token request sent that its answer must not show."""
    sent = headers.get("Authorization", "")
    scheme, _, value = sent.partition(" ")
    secrets = [sent, value]
    if scheme.lower() == "basic":
        with contextlib.suppress(ValueError):
            password = base64.b64decode(value).decode().partition(":")[2]
            secrets += [password, unquote_plus(password)]
    named = ("client_secret", "refresh_token", "assertion")
    return secrets + [given for name, given in parse_qsl(body) if name in named]


def redact_value(value: Any, secrets: Iterable[str]) -> Any:
    """The same for every string in a parsed JSON value, names included."""
    if isinstance(value, str):
        return redact(value, secrets)
    if isinstance(value, list):
        return [redact_value(entry, secrets) for entry in value]
    if isinstance(value, dict):
        return {
            redact(name, secrets): redact_value(entry, secrets) for name, entry in value.items()
        }
    return value
