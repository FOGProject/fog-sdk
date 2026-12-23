# MIT License
# Copyright (c) 2026 FOG Project
#
# The error classes. FogSdk.V2.psm1 runs this file once in a process: every
# runspace shares the classes, so "catch [FogNotFoundError]" works in each.

class FogError : System.Exception {
    # The Idempotency-Key of the POST that failed. Give it again to resume.
    [object] $IdempotencyKey
    FogError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}

# There was no answer, or one the client refuses to follow.
class FogConnectionError : FogError {
    FogConnectionError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}

# There was no answer in time.
class FogTimeoutError : FogConnectionError {
    FogTimeoutError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}

# The server, or something in front of it, answered with an error. The secrets
# are removed from every member.
class FogApiError : FogError {
    [object] $Status
    [object] $Code
    [object] $Title
    [object] $Detail
    [object[]] $Errors
    [object] $RequestId
    # Seconds, from Retry-After.
    [object] $RetryAfter
    [object] $Headers
    [object] $Body
    FogApiError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}

class FogAuthenticationError : FogApiError {
    FogAuthenticationError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}
class FogPermissionError : FogApiError {
    FogPermissionError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}
class FogNotFoundError : FogApiError {
    FogNotFoundError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}
class FogValidationError : FogApiError {
    FogValidationError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}
class FogPreconditionFailedError : FogApiError {
    FogPreconditionFailedError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}
class FogConflictError : FogApiError {
    FogConflictError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}
class FogIdempotencyError : FogApiError {
    FogIdempotencyError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}
class FogRateLimitError : FogApiError {
    FogRateLimitError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}
class FogServerError : FogApiError {
    FogServerError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}
class FogRequestError : FogApiError {
    FogRequestError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}
class FogPluginError : FogApiError {
    FogPluginError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}

# A webhook did not pass the check.
class FogWebhookSignatureError : FogError {
    # The first check that failed: headers, secret, timestamp, signature or body.
    [object] $Reason
    FogWebhookSignatureError([string] $Message, [System.Exception] $Cause) : base($Message, $Cause) {}
}

@(
    [FogError], [FogConnectionError], [FogTimeoutError], [FogApiError], [FogAuthenticationError],
    [FogPermissionError], [FogNotFoundError], [FogValidationError], [FogPreconditionFailedError],
    [FogConflictError], [FogIdempotencyError], [FogRateLimitError], [FogServerError], [FogRequestError],
    [FogPluginError], [FogWebhookSignatureError]
)
