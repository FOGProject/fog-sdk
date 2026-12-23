# MIT License
# Copyright (c) 2026 FOG Project
"""Checks on what a caller gives."""

from __future__ import annotations

import math
import os
import re
from typing import TypeGuard

from ._errors import FogError
from ._generated import rules

# An HTTP token (RFC 9110): a method or the name of a header.
_TOKEN = re.compile(r"[!#$%&'*+.^_`|~0-9A-Za-z-]+")
_HEADER_VALUE = re.compile(r"[\t\x20-\x7e]*")


def is_number(value: object) -> TypeGuard[int | float]:
    """A finite int or float. A bool is not a number here."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return False
    return not isinstance(value, float) or math.isfinite(value)


def check_number(name: str, value: object) -> None:
    if not (is_number(value) and value >= 0):
        raise FogError(f"{name} must be a number that is 0 or more.")


def check_process(maker: int) -> None:
    """Raises in a child of the process `maker`.

    A fork copies a lock as it is and shares the connections, so nothing is repaired there.
    """
    if os.getpid() != maker:
        raise FogError("Make a new client after a fork, and a new credential.")


def check_count(name: str, value: object) -> None:
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        raise FogError(f"{name} must be a whole number that is 0 or more.")


def check_timeout(name: str, value: object) -> None:
    if not (is_number(value) and 0 < value <= rules.MAX_TIMEOUT_SECONDS):
        raise FogError(
            f"{name} must be a number above 0 and at most {rules.MAX_TIMEOUT_SECONDS} seconds."
        )


def check_method(value: object) -> str:
    if not isinstance(value, str) or not _TOKEN.fullmatch(value):
        raise FogError("The method is not valid.")
    return value.upper()


def check_key(value: object) -> str:
    """An Idempotency-Key. The server reads an empty one as none, so a retry would repeat."""
    longest = rules.MAX_IDEMPOTENCY_KEY_LENGTH
    if (
        not isinstance(value, str)
        or not re.fullmatch(r"[\x21-\x7e]([\x20-\x7e]*[\x21-\x7e])?", value)
        or len(value) > longest
    ):
        raise FogError(
            f"The idempotency key must be 1 to {longest} printable ASCII characters, with no "
            "space at either end. False sends none."
        )
    return value


def header_value(name: str, value: object) -> str:
    """The value without the space around it. No error message ever repeats it."""
    if isinstance(value, str) and isinstance(name, str) and _TOKEN.fullmatch(name):
        value = value.strip(" \t")
        if _HEADER_VALUE.fullmatch(value):
            return value
    shown = re.sub(r"[^\w-]", "?", str(name), flags=re.ASCII)
    raise FogError(f'The value or the name of the header "{shown}" is not valid.')
