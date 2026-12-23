# MIT License
# Copyright (c) 2026 FOG Project
"""Preview Python client for the FOG Project API v2.

The v2 API, and this package, can change without notice.
"""

import os as _os
import warnings as _warnings

from ._body import File
from ._client import FogClient
from ._credentials import (
    ClientCredentials,
    Credential,
    StaticToken,
    TokenAnswer,
    TokenContext,
)
from ._errors import (
    FogApiError,
    FogAuthenticationError,
    FogConflictError,
    FogConnectionError,
    FogError,
    FogIdempotencyError,
    FogNotFoundError,
    FogPermissionError,
    FogPluginError,
    FogPreconditionFailedError,
    FogRateLimitError,
    FogRequestError,
    FogServerError,
    FogTimeoutError,
    FogValidationError,
    FogWebhookSignatureError,
)
from ._generated.rules import PREVIEW as _PREVIEW
from ._resource import ListPage, NotModified, Pager, UntypedResource
from ._transport import Result
from ._version import __version__
from ._webhooks import is_known_event, verify_webhook

__all__ = [
    "ClientCredentials",
    "Credential",
    "File",
    "FogApiError",
    "FogAuthenticationError",
    "FogClient",
    "FogConflictError",
    "FogConnectionError",
    "FogError",
    "FogIdempotencyError",
    "FogNotFoundError",
    "FogPermissionError",
    "FogPluginError",
    "FogPreconditionFailedError",
    "FogRateLimitError",
    "FogRequestError",
    "FogServerError",
    "FogTimeoutError",
    "FogValidationError",
    "FogWebhookSignatureError",
    "ListPage",
    "NotModified",
    "Pager",
    "Result",
    "StaticToken",
    "TokenAnswer",
    "TokenContext",
    "UntypedResource",
    "__version__",
    "is_known_event",
    "verify_webhook",
]

if _PREVIEW and not _os.environ.get("FOG_SDK_SILENCE_PREVIEW"):
    _warnings.warn(
        "fogsdk_v2 is a preview. FOG API v2 can change. "
        "Set FOG_SDK_SILENCE_PREVIEW=1 to silence this.",
        FutureWarning,
        stacklevel=2,
    )
