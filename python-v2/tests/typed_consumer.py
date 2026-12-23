# MIT License
# Copyright (c) 2026 FOG Project
#
# Type checks of the public API. Never run. Each "type: ignore" must be needed:
# mypy fails on one that is not, and so does pyright on its own comments.
#
# pyright: strict, reportUnnecessaryTypeIgnoreComment=true

from fogsdk_v2 import (
    ClientCredentials,
    Credential,
    FogApiError,
    FogClient,
    NotModified,
    StaticToken,
    TokenContext,
    is_known_event,
)
from fogsdk_v2.types import (
    FogEvent,
    Host,
    HostCreate,
    HostPatch,
    KnownFogEvent,
    ProblemCode,
    SnapinFilesUpload,
)


class Vault:
    """A credential of the caller's own."""

    def get_token(self, context: TokenContext) -> str:
        return context.post(context.token_url, {}, "").text


credentials: list[Credential] = [StaticToken("t"), ClientCredentials("a", "b"), Vault()]


def usage(token: str) -> None:
    fog = FogClient("https://fog.example.com/fog", StaticToken(token))
    for host in fog.hosts.list(filter={"name": {"like": "lab*"}}, sort=["name"]):
        # The server sends every field.
        name: str = host["name"]
        print(name)
    for some in fog.hosts.list(fields=["name"]):
        # A narrowed object may lack any field but the id.
        number: int = some["id"]
        maybe: str | None = some.get("description")
        print(number, maybe)
    first: Host = next(fog.hosts.list())
    print(first["name"])
    for page in fog.hosts.list().by_page():
        cursor: str | None = page.next_cursor
        print(page.data[0]["name"], cursor)

    host5 = fog.hosts.get(5)
    fog.hosts.patch(5, {"description": "x"}, if_match=host5.etag)
    fog.hosts.modify(5, lambda h: {"description": h["description"] + "!"})
    fog.hosts.start_task(5, {"taskTypeId": 1}, idempotency_key="mine")
    fog.webhooks.test(3, idempotency_key=False)
    read = fog.hosts.get(5, if_none_match='"a"')
    print(read.data["id"])  # type: ignore[union-attr]  # pyright: ignore
    if not isinstance(read, NotModified):
        print(read.data["id"])

    fog.hosts.list(filter={"nmae": "x"})  # type: ignore[call-overload]  # pyright: ignore
    fog.hosts.create({})  # type: ignore[typeddict-item]  # pyright: ignore


def deliveries(event: FogEvent) -> None:
    if is_known_event(event) and event["type"] == "host.created":
        number: int = event["data"]["hostId"]
        print(number)


def known(event: KnownFogEvent) -> str | None:
    return str(event["data"]["taskId"]) if event["type"] == "task.completed" else None


def failed(error: FogApiError) -> str:
    return error.errors[0]["code"] if error.errors else error.code


# DT-1: a value the package does not know still types.
unknown_code: ProblemCode = "ext.something_new"

# DT-5: read-only fields are not in the write types.
in_create: HostCreate = {"name": "a", "createdTime": "x"}  # type: ignore[typeddict-unknown-key]  # pyright: ignore
in_patch: HostPatch = {"id": 5}  # type: ignore[typeddict-unknown-key]  # pyright: ignore

# DT-7: one file under snapinFiles, or a list under snapinFiles[], never both.
one: SnapinFilesUpload = {"snapinFiles": ("a.sh", b"echo a")}
several: SnapinFilesUpload = {"snapinFiles[]": [("a.sh", b"a"), ("b.sh", "b")]}
both: SnapinFilesUpload = {"snapinFiles": ("a", b""), "snapinFiles[]": []}  # type: ignore[assignment]  # pyright: ignore
listed: SnapinFilesUpload = {"snapinFiles": [("a", b"")]}  # type: ignore[typeddict-item]  # pyright: ignore
unnamed: SnapinFilesUpload = {"snapinFiles": b"a"}  # type: ignore[typeddict-item]  # pyright: ignore
