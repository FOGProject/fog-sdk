# MIT License
# Copyright (c) 2026 FOG Project
"""Request bodies and queries. What cannot be sent raises, it is never changed."""

from __future__ import annotations

import json
import os.path
import re
from collections.abc import Mapping
from typing import IO, Any, TypeAlias, Union
from urllib.parse import urlencode

import httpx

from ._check import is_number
from ._errors import FogError

# Union and not "|": the alias is also read at run time.
_Content: TypeAlias = Union[bytes, bytearray, memoryview, IO[bytes]]  # noqa: UP007
File: TypeAlias = Union[IO[bytes], tuple[str, Union[_Content, str]]]  # noqa: UP007
"""An upload: a file open in binary mode, or a pair of a file name and its content."""

_FILTER_KEY = re.compile(r"filter\[[^\[\]]+\](\[[^\[\]]+\])?")


def json_body(body: object) -> bytes:
    try:
        text = json.dumps(body, allow_nan=False)
        _check_keys(body)
    except (TypeError, ValueError, RecursionError) as error:
        raise FogError(f"The body cannot be sent as JSON: {error}") from error
    return text.encode()


def _check_keys(value: object) -> None:
    """json.dumps() would write None as "null" and 5 as "5"."""
    if isinstance(value, dict):
        if not all(isinstance(key, str) for key in value):
            raise TypeError("the name of a field must be text")
        value = list(value.values())
    if isinstance(value, (list, tuple)):
        for entry in value:
            _check_keys(entry)


def _text(name: str, value: object) -> str:
    if isinstance(value, str):
        # The text itself. str() of a member of a `class Kind(str, Enum)` is "Kind.NAME".
        return str.__str__(value)
    if isinstance(value, bool) or is_number(value):
        return json.dumps(value)
    raise FogError(f"{name} holds a value that cannot be sent.")


def _named(fields: Mapping[Any, Any]) -> list[tuple[str, Any]]:
    if not all(isinstance(name, str) for name in fields):
        raise FogError("The name of a field must be text.")
    return list(fields.items())


def query_string(query: Any) -> str:
    """Comma lists, and `filter[field][operator]`.

    A value that cannot be sent raises. A dropped filter would match more rows.
    """
    if not isinstance(query, Mapping):
        raise FogError("The query must be a mapping.")
    pairs: list[tuple[str, str]] = []
    for name, value in _named(query):
        if name == "filter" and value is not None:
            pairs += _filter(value)
        elif name.startswith("filter["):
            pairs.append(_filter_pair(name, value))
        elif isinstance(value, (list, tuple)):
            if value:
                pairs.append((name, ",".join(_text(name, entry) for entry in value)))
        elif value is not None:
            pairs.append((name, _text(name, value)))
    try:
        return urlencode(pairs)
    except UnicodeEncodeError:
        raise FogError("The query holds text that is not valid Unicode.") from None


def _filter_pair(key: str, value: object) -> tuple[str, str]:
    if not _FILTER_KEY.fullmatch(key):
        raise FogError(f"{key} is not the name of a filter.")
    return key, _text(key, value)


def _filter(fields: object) -> list[tuple[str, str]]:
    if not isinstance(fields, Mapping):
        raise FogError("filter must be a mapping of field to value.")
    pairs: list[tuple[str, str]] = []
    for field, test in _named(fields):
        key = f"filter[{field}]"
        if not isinstance(test, Mapping):
            pairs.append(_filter_pair(key, test))
        elif test:
            pairs += [_filter_pair(f"{key}[{name}]", value) for name, value in _named(test)]
        else:
            raise FogError(f"{key} has no operator.")
    return pairs


def multipart(fields: Any) -> tuple[bytes, str]:
    """The bytes and the content type. Made once, so every attempt sends the same."""
    if not isinstance(fields, Mapping):
        raise FogError("An upload takes a mapping of field to value.")
    try:
        parts = [
            (name, _part(name, entry))
            for name, value in _named(fields)
            for entry in (value if isinstance(value, list) else [value])
        ]
        if not parts:
            raise FogError("The upload has no field.")
        request = httpx.Request("POST", "http://localhost", files=parts)
    except UnicodeEncodeError:
        raise FogError("The upload holds text that is not valid Unicode.") from None
    return request.read(), request.headers["Content-Type"]


def _part(name: str, value: Any) -> tuple[str | None, bytes]:
    if isinstance(value, tuple) and len(value) == 2:
        filename, value = value
    elif hasattr(value, "read"):
        filename = getattr(value, "name", None)
        filename = os.path.basename(filename) if isinstance(filename, str) else None
    else:
        # A plain field. Bytes raise here: without a file name they are no upload.
        return None, _text(name, value).encode()
    if not isinstance(filename, str) or not filename:
        raise FogError(f"{name} needs a file name: give (name, content).")
    if isinstance(value, str):
        return filename, value.encode()
    read = getattr(value, "read", None)
    try:
        content = read() if read else value
    except (OSError, ValueError) as error:
        raise FogError(f"The file of {name} cannot be read: {error}") from error
    if not isinstance(content, (bytes, bytearray, memoryview)):
        raise FogError(f"{name} must hold text, bytes, or a file open in binary mode.")
    return filename, bytes(content)
