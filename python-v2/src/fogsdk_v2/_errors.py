# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import json
import re
from collections.abc import Mapping, Sequence
from email.utils import parsedate_to_datetime
from typing import TYPE_CHECKING, Any, Literal, TypeAlias, TypeVar

import httpx

from ._generated import rules
from ._redact import REDACTED, redact, redact_cut_end, redact_value

if TYPE_CHECKING:
    from ._generated.types import ProblemCode, ProblemField

ErrorT = TypeVar("ErrorT", bound="FogError")
WebhookFailure: TypeAlias = Literal["headers", "secret", "timestamp", "signature", "body"]


class FogError(Exception):
    """Base of every error this package raises."""

    idempotency_key: str | None = None
    """The Idempotency-Key of the POST that failed. Send it again to resume."""

    # Set when close() ended the request, so another client can still make it.
    _client_closed = False


class FogConnectionError(FogError):
    """There was no answer, or one the client refuses to follow."""


class FogTimeoutError(FogConnectionError):
    """There was no answer in time."""


class FogApiError(FogError):
    """The server, or something in front of it, answered with an error."""

    # Set when an earlier attempt got no answer, so it may have been applied.
    _answer_lost = False

    # Every field has a default, so the error can be copied and pickled.
    def __init__(
        self,
        message: str = "",
        *,
        status: int = 0,
        code: ProblemCode = "",
        title: str = "",
        detail: str = "",
        errors: list[ProblemField] | None = None,
        request_id: str | None = None,
        retry_after: float | None = None,
        headers: Mapping[str, str] | None = None,
        body: str = "",
    ) -> None:
        super().__init__(message)
        self.status = status
        self.code: ProblemCode = code
        self.title = title
        self.detail = detail
        self.errors: list[ProblemField] = errors or []
        self.request_id = request_id
        self.retry_after = retry_after
        """Seconds, from Retry-After."""
        self.headers: Mapping[str, str] = httpx.Headers() if headers is None else headers
        """The answer's headers, with the secrets removed."""
        self.body = body
        """The raw body, with the secrets removed."""


class FogAuthenticationError(FogApiError):
    pass


class FogPermissionError(FogApiError):
    pass


class FogNotFoundError(FogApiError):
    pass


class FogValidationError(FogApiError):
    pass


class FogPreconditionFailedError(FogApiError):
    pass


class FogConflictError(FogApiError):
    pass


class FogIdempotencyError(FogApiError):
    pass


class FogRateLimitError(FogApiError):
    pass


class FogServerError(FogApiError):
    pass


class FogRequestError(FogApiError):
    pass


class FogPluginError(FogApiError):
    pass


class FogWebhookSignatureError(FogError):
    """A webhook did not pass the check."""

    def __init__(self, message: str = "", *, reason: WebhookFailure = "signature") -> None:
        super().__init__(message)
        self.reason: WebhookFailure = reason


def copied(error: ErrorT) -> ErrorT:
    """A copy, for an error that several calls share: each has its own key."""
    copy = type(error).__new__(type(error))
    copy.args = error.args
    copy.__dict__.update(error.__dict__)
    return copy.with_traceback(error.__traceback__)


def closed_error() -> FogError:
    error = FogError("The client is closed.")
    error._client_closed = True
    return error


def _no_constant(name: str) -> None:
    raise ValueError(f"{name} is not JSON.")


def read_json(text: str) -> Any:
    """The parsed value. What JSON does not have, NaN included, raises ValueError."""
    try:
        return json.loads(text, parse_constant=_no_constant)
    except RecursionError:
        raise ValueError("The JSON is too deep.") from None


_CLASSES = {cls.__name__: cls for cls in FogApiError.__subclasses__()}


def _matches(pattern: str, code: str) -> bool:
    if pattern.startswith("*"):
        return code.endswith(pattern[1:])
    if pattern.endswith("*"):
        return code.startswith(pattern[:-1])
    return code == pattern


def error_class(status: int, code: str) -> type[FogApiError]:
    for pattern, only, name in rules.ERROR_FAMILIES:
        if _matches(pattern, code) and only in (None, status):
            return _CLASSES[name]
    by_status = rules.ERROR_STATUSES
    found = by_status.get(str(status)) or by_status.get(f"{status // 100}xx")
    return _CLASSES[found] if found else FogApiError


_HTTP_DATE = re.compile(
    r"(Mon|Tue|Wed|Thu|Fri|Sat|Sun), [0-9]{2} (Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) "
    r"[0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2} GMT"
)


def retry_after_seconds(value: str | None, now: float) -> float | None:
    """Seconds from digits, or from an HTTP date that is still to come.

    Anything else gives None, and the client uses its own wait.
    """
    if value is None:
        return None
    if re.fullmatch(r"[0-9]+", value):
        return float(value)
    if not _HTTP_DATE.fullmatch(value):
        return None
    try:
        wait = parsedate_to_datetime(value).timestamp() - now
    except (ValueError, OverflowError):
        return None
    return wait if wait > 0 else None


def api_error(
    status: int,
    headers: httpx.Headers,
    raw: str,
    *,
    now: float,
    secrets: Sequence[str],
    token_endpoint: bool = False,
    unusable: str = "",
    cut: bool = False,
) -> FogApiError:
    """The error for an answer. Never fails on a body it cannot read.

    `token_endpoint` also reads an RFC 6749 body. `unusable` says why a success
    answer cannot be used. A body that was `cut` off is not parsed: it stays raw text.
    """
    # In the encoding of the answer: a header can hold other bytes than ASCII.
    shown = httpx.Headers(
        [(name, redact(value, secrets)) for name, value in headers.multi_items()],
        encoding=headers.encoding,
    )
    body = redact(raw, secrets)
    if cut:
        body = redact_cut_end(body, secrets)
    problem: dict[str, Any] = {}
    try:
        parsed = None if cut else read_json(body)
        # A body can spell a secret so that only parsing shows it.
        cleaned = redact_value(parsed, secrets)
        if cleaned != parsed:
            body = json.dumps(cleaned, ensure_ascii=False)
        if isinstance(cleaned, dict):
            problem = cleaned
    except ValueError:
        pass  # A proxy's HTML page, or nothing: the status decides.
    except RecursionError:
        body = REDACTED  # Too deep to walk: what cannot be checked is not kept.

    def text(name: str) -> str:
        value = problem.get(name)
        return value if isinstance(value, str) else ""

    errors = problem.get("errors")
    code, title, detail = text("code"), text("title"), text("detail")
    if unusable:
        cls, code, title, detail = FogApiError, "", unusable, ""
    elif token_endpoint and isinstance(problem.get("error"), str):
        cls, code = FogAuthenticationError, text("error")
        title, detail, errors = code, text("error_description"), None
    else:
        cls = error_class(status, code)
    instance = re.fullmatch(r"urn:fog:request:(.+)", text("instance"))
    what = f"{status} {code}" if code else str(status)
    return cls(
        f"{what}: {detail or title}" if detail or title else what,
        status=status,
        code=code,
        title=title,
        detail=detail,
        errors=errors if isinstance(errors, list) else [],
        request_id=shown.get("FOG-Request-Id") or (instance[1] if instance else None),
        retry_after=retry_after_seconds(shown.get("Retry-After"), now),
        headers=shown,
        body=body,
    )
