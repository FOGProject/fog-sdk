# MIT License
# Copyright (c) 2026 FOG Project
"""What every resource does. The generated classes pick their methods from here."""

from __future__ import annotations

import copy
import json
from collections.abc import Callable, Iterator, Mapping, Sequence
from dataclasses import dataclass, field
from typing import Any, ClassVar, Generic, Literal, TypeVar, overload

from ._body import json_body, query_string
from ._check import check_count, header_value
from ._errors import FogError, FogPreconditionFailedError
from ._generated import rules
from ._transport import Result, Transport

T = TypeVar("T")
ItemT = TypeVar("ItemT")
PartialT = TypeVar("PartialT")
BodyT = TypeVar("BodyT")
FilterT = TypeVar("FilterT")
FieldT = TypeVar("FieldT")
SortT = TypeVar("SortT")

_MAX_ID = 2**53 - 1


@dataclass(frozen=True)
class NotModified:
    """The answer of a get whose `if_none_match` still holds."""

    etag: str | None
    request_id: str | None
    status: int
    headers: Mapping[str, str]


@dataclass(frozen=True)
class ListPage(Generic[T]):
    data: list[T]
    total: int
    next_cursor: str | None
    prev_cursor: str | None
    request_id: str | None
    status: int
    headers: Mapping[str, str]
    extra: Mapping[str, Any] = field(default_factory=dict)
    """The other fields of the answer, such as `serverId` of a remote export."""


class Pager(Iterator[T]):
    """Iterates items. A page is read when its first item is needed."""

    def __init__(
        self, transport: Transport, path: str, query: Mapping[str, Any], options: Mapping[str, Any]
    ) -> None:
        self._transport = transport
        self._path = path
        self._cursor = query.get("cursor")
        # Made once, so every page sends the same filter, sort, fields and limit.
        self._query = query_string({**query, "cursor": None})
        self._first = query_string({"cursor": self._cursor})
        self._options = dict(options)
        self._items = (item for page in self.by_page() for item in page.data)

    def __iter__(self) -> Pager[T]:
        return self

    def __next__(self) -> T:
        return next(self._items)

    def by_page(self) -> Iterator[ListPage[T]]:
        """The pages, from the first one."""
        cursor, part = self._cursor, self._first
        seen = {cursor}
        while True:
            answer = self._transport.send(
                "GET",
                self._path,
                query="&".join(filter(None, [self._query, part])),
                paged=True,
                **self._options,
            )
            page = answer.data[rules.PAGING_PAGE]
            cursor = page[rules.PAGING_NEXT_CURSOR]
            yield ListPage(
                data=answer.data[rules.PAGING_ITEMS],
                total=page.get(rules.PAGING_TOTAL),
                next_cursor=cursor,
                prev_cursor=page.get(rules.PAGING_PREV_CURSOR),
                request_id=answer.request_id,
                status=answer.status,
                headers=answer.headers,
                extra={
                    name: value
                    for name, value in answer.data.items()
                    if name not in (rules.PAGING_ITEMS, rules.PAGING_PAGE)
                },
            )
            if cursor is None:
                return
            if cursor in seen:
                raise FogError("The server repeated a cursor: the list cannot end.")
            seen.add(cursor)
            part = query_string({"cursor": cursor})


class Resource:
    _path: str
    # The fields a PATCH takes, when the package knows them.
    _writable: ClassVar[tuple[str, ...] | None] = None
    # The fields the server masks or never answers.
    _masked: ClassVar[tuple[str, ...]] = ()

    def __init__(self, transport: Transport) -> None:
        self._transport = transport

    def __repr__(self) -> str:
        return f"{type(self).__name__}({self._path!r})"

    def _at(self, id: int, action: str = "", **path_ids: int) -> str:
        if isinstance(id, bool) or not isinstance(id, int) or not 1 <= id <= _MAX_ID:
            raise FogError(f"An id is a whole number from 1 to {_MAX_ID}.")
        # The path of a list of what belongs to one object names the place of the id.
        if "{id}" in self._path:
            return self._path.replace("{id}", str(id))
        for name, value in path_ids.items():
            if isinstance(value, bool) or not isinstance(value, int) or not 1 <= value <= _MAX_ID:
                raise FogError(f"{name} is a whole number from 1 to {_MAX_ID}.")
            action = action.replace("{" + name + "}", str(value))
        return f"{self._path}/{id}{action}"

    def _write(
        self, method: str, path: str, body: object, *, multipart: bool = False, **options: Any
    ) -> Result[Any]:
        if body is None:
            raise FogError("The call needs a body.")
        options["form" if multipart else "body"] = body
        return self._transport.send(method, path, **options)


class ListMethods(Resource, Generic[ItemT, PartialT, FilterT, FieldT, SortT]):
    @overload
    def list(
        self,
        *,
        filter: FilterT | None = None,
        fields: None = None,
        sort: Sequence[SortT] | None = None,
        limit: int | None = None,
        cursor: str | None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Pager[ItemT]: ...

    @overload
    def list(
        self,
        *,
        filter: FilterT | None = None,
        fields: Sequence[FieldT],
        sort: Sequence[SortT] | None = None,
        limit: int | None = None,
        cursor: str | None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Pager[PartialT]: ...

    def list(
        self,
        *,
        filter: FilterT | None = None,
        fields: Sequence[FieldT] | None = None,
        sort: Sequence[SortT] | None = None,
        limit: int | None = None,
        cursor: str | None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Pager[Any]:
        """Iterates the objects. Pages are read when they are needed.

        With `fields`, an object holds its id and the fields named.
        """
        return Pager(
            self._transport,
            self._path,
            {"filter": filter, "fields": fields, "sort": sort, "limit": limit, "cursor": cursor},
            {"timeout": timeout, "max_retries": max_retries, "headers": headers},
        )


class ListOfOneMethods(Resource, Generic[ItemT, PartialT, FilterT, FieldT, SortT]):
    """The list of what belongs to one object: `id` is the one of that object."""

    @overload
    def list(
        self,
        id: int,
        *,
        filter: FilterT | None = None,
        fields: None = None,
        sort: Sequence[SortT] | None = None,
        limit: int | None = None,
        cursor: str | None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Pager[ItemT]: ...

    @overload
    def list(
        self,
        id: int,
        *,
        filter: FilterT | None = None,
        fields: Sequence[FieldT],
        sort: Sequence[SortT] | None = None,
        limit: int | None = None,
        cursor: str | None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Pager[PartialT]: ...

    def list(
        self,
        id: int,
        *,
        filter: FilterT | None = None,
        fields: Sequence[FieldT] | None = None,
        sort: Sequence[SortT] | None = None,
        limit: int | None = None,
        cursor: str | None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Pager[Any]:
        """Iterates the objects. Pages are read when they are needed.

        With `fields`, an object holds what its type always has and the fields named.
        """
        return Pager(
            self._transport,
            self._at(id),
            {"filter": filter, "fields": fields, "sort": sort, "limit": limit, "cursor": cursor},
            {"timeout": timeout, "max_retries": max_retries, "headers": headers},
        )


class GetMethods(Resource, Generic[ItemT, PartialT, FieldT]):
    @overload
    def get(
        self,
        id: int,
        *,
        fields: None = None,
        if_none_match: None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Result[ItemT]: ...

    @overload
    def get(
        self,
        id: int,
        *,
        fields: Sequence[FieldT],
        if_none_match: None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Result[PartialT]: ...

    @overload
    def get(
        self,
        id: int,
        *,
        fields: None = None,
        if_none_match: str,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Result[ItemT] | NotModified: ...

    @overload
    def get(
        self,
        id: int,
        *,
        fields: Sequence[FieldT],
        if_none_match: str,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Result[PartialT] | NotModified: ...

    def get(
        self,
        id: int,
        *,
        fields: Sequence[FieldT] | None = None,
        if_none_match: str | None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Result[Any] | NotModified:
        """Gets one object.

        With `if_none_match`, an object that did not change gives `NotModified`.
        """
        answer = self._transport.send(
            "GET",
            self._at(id),
            query=query_string({"fields": fields}),
            if_none_match=if_none_match,
            timeout=timeout,
            max_retries=max_retries,
            headers=headers,
        )
        if answer.status == 304:
            return NotModified(answer.etag, answer.request_id, answer.status, answer.headers)
        return answer


class CreateMethods(Resource, Generic[BodyT, ItemT]):
    def create(
        self,
        body: BodyT,
        *,
        idempotency_key: str | Literal[False] | None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Result[ItemT]:
        """Creates an object. `idempotency_key=False` sends no key, and turns retries off."""
        return self._write(
            "POST",
            self._path,
            body,
            idempotency_key=idempotency_key,
            timeout=timeout,
            max_retries=max_retries,
            headers=headers,
        )


class ReplaceMethods(Resource, Generic[BodyT, ItemT]):
    def replace(
        self,
        id: int,
        body: BodyT,
        *,
        if_match: str | None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Result[ItemT]:
        """Replaces every writable field. `if_match` is the etag of the version to replace."""
        return self._write(
            "PUT",
            self._at(id),
            body,
            if_match=if_match,
            timeout=timeout,
            max_retries=max_retries,
            headers=headers,
        )


class PatchMethods(Resource, Generic[BodyT, ItemT]):
    def patch(
        self,
        id: int,
        body: BodyT,
        *,
        if_match: str | None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Result[ItemT]:
        """Changes the fields the body holds. `if_match` is the etag of the version to change."""
        return self._write(
            "PATCH",
            self._at(id),
            body,
            if_match=if_match,
            timeout=timeout,
            max_retries=max_retries,
            headers=headers,
        )


class ModifyMethods(Resource, Generic[BodyT, ItemT]):
    def modify(
        self,
        id: int,
        change: Callable[[ItemT], BodyT],
        *,
        precondition_retries: int = 0,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Result[ItemT]:
        """Gets the object, calls `change`, and patches what it returns with If-Match.

        `change` returns only the fields to change. An empty dict sends nothing.
        `precondition_retries` is how often it is called again after a 412.
        """
        check_count("precondition_retries", precondition_retries)
        for name, value in (headers or {}).items():
            header_value(name, value)
            if name.lower() in ("if-match", "if-none-match"):
                raise FogError("modify() sets If-Match itself: leave the conditional headers out.")
        path = self._at(id)
        options: dict[str, Any] = {
            "timeout": timeout,
            "max_retries": max_retries,
            "headers": headers,
        }
        tries = 0
        while True:
            current = self._transport.send("GET", path, **options)
            changed: Any = change(copy.deepcopy(current.data))
            if not isinstance(changed, Mapping):
                raise FogError("change must return a dict of the fields to change.")
            # Through JSON, so it compares as the server will read it.
            body: dict[str, Any] = json.loads(json_body(dict(changed)))
            # The tag of the read is no change: If-Match sends it. In the body the server would
            # read it as a second If-Match.
            if "etag" in body:
                read = current.data if isinstance(current.data, dict) else {}
                if "etag" not in read or body["etag"] != read["etag"]:
                    raise FogError(
                        "modify() sends the etag of its own read. "
                        "Leave etag out of what change returns."
                    )
                del body["etag"]
            if not body:
                return current
            writable = body if self._writable is None else self._writable
            refused = [name for name in body if name not in writable]
            if refused:
                raise FogError(f"Not writable: {', '.join(refused)}. Return only what changes.")
            if not current.etag:
                raise FogError("The answer has no ETag, so the change cannot be guarded.")
            try:
                return self._transport.send(
                    "PATCH", path, body=body, if_match=current.etag, **options
                )
            except FogPreconditionFailedError as error:
                if not error._answer_lost:
                    if tries >= precondition_retries:
                        raise
                    tries += 1
                    continue
                saved = self._saved(path, body, options)
                if saved:
                    return saved
                error.args = (
                    f"{error} The change may have been saved: an earlier attempt got no answer.",
                )
                raise

    def _saved(
        self, path: str, body: Mapping[str, Any], options: Mapping[str, Any]
    ) -> Result[Any] | None:
        """The object, when it reads back as it was sent.

        An earlier attempt may have saved it. `change` is not called again: it could run on
        top of its own write.
        """
        if any(name in self._masked for name in body):
            return None
        try:
            fresh = self._transport.send("GET", path, **options)
        except FogError:
            return None
        read = fresh.data
        if isinstance(read, dict) and all(
            name in read and _same(read[name], value) for name, value in body.items()
        ):
            return fresh
        return None


def _same(a: Any, b: Any) -> bool:
    """Equal as JSON values. In Python, True == 1."""
    if isinstance(a, bool) or isinstance(b, bool):
        return a is b
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(_same(value, b[name]) for name, value in a.items())
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(map(_same, a, b))
    return bool(a == b)


class DeleteMethods(Resource):
    def delete(
        self,
        id: int,
        *,
        if_match: str | None = None,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Result[None]:
        """Deletes an object. `if_match` is the etag of the version to delete."""
        return self._transport.send(
            "DELETE",
            self._at(id),
            if_match=if_match,
            timeout=timeout,
            max_retries=max_retries,
            headers=headers,
        )


class PlainDeleteMethods(Resource):
    def delete(
        self,
        id: int,
        *,
        timeout: float | None = None,
        max_retries: int | None = None,
        headers: Mapping[str, str] | None = None,
    ) -> Result[None]:
        """Deletes an object of a kind that has no version to compare."""
        return self._transport.send(
            "DELETE",
            self._at(id),
            timeout=timeout,
            max_retries=max_retries,
            headers=headers,
        )


_Item = dict[str, Any]


class UntypedResource(
    ListMethods[_Item, _Item, _Item, str, str],
    GetMethods[_Item, _Item, str],
    CreateMethods[_Item, _Item],
    ReplaceMethods[_Item, _Item],
    PatchMethods[_Item, _Item],
    ModifyMethods[_Item, _Item],
    DeleteMethods,
):
    """A resource the package has no types for, such as a plugin's."""

    def __init__(self, transport: Transport, path: str) -> None:
        super().__init__(transport)
        self._path = path
