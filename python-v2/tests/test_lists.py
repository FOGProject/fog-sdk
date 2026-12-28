# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import datetime
import math
from typing import Any
from urllib.parse import parse_qsl

import pytest
from stub import Answer, Drop, Stub, page

from fogsdk_v2 import FogApiError, FogClient, FogError, ListPage
from fogsdk_v2._resource import ListOfOneMethods


def sent(stub: Stub) -> list[list[tuple[str, str]]]:
    return [parse_qsl(r.target.partition("?")[2], keep_blank_values=True) for r in stub.requests]


def test_pg_1_pages_are_read_when_they_are_needed(fog: FogClient, stub: Stub) -> None:
    hosts = fog.hosts.list()
    assert iter(hosts) is hosts
    assert stub.requests == []
    stub.script(page([{"id": 1}, {"id": 2}], "c2"))
    assert [next(hosts), next(hosts)] == [{"id": 1}, {"id": 2}]
    assert len(stub.requests) == 1
    stub.script(page([{"id": 3}]))
    assert list(hosts) == [{"id": 3}]
    assert sent(stub) == [[], [("cursor", "c2")]]


def test_pg_2_a_short_or_empty_page_is_not_the_end(fog: FogClient, stub: Stub) -> None:
    stub.script(page([], "c2"), page([{"id": 1}], "c3"), page([], "c4"), page([{"id": 2}]))
    assert [host["id"] for host in fog.hosts.list(limit=50)] == [1, 2]


def test_pg_2_an_empty_cursor_is_followed(fog: FogClient, stub: Stub) -> None:
    stub.script(page([{"id": 1}], ""), page([{"id": 2}]))
    assert len(list(fog.hosts.list())) == 2
    assert sent(stub)[1] == [("cursor", "")]


@pytest.mark.parametrize(
    ("start", "cursors"), [(None, ["a", "a"]), (None, ["a", "b", "a"]), ("a", ["b", "a"])]
)
def test_pg_2_a_repeated_cursor_raises(
    fog: FogClient, stub: Stub, start: str | None, cursors: list[str]
) -> None:
    stub.script(*[page([{"id": n}], cursor) for n, cursor in enumerate(cursors)])
    seen = []
    with pytest.raises(FogError, match="cursor"):
        for host in fog.hosts.list(cursor=start):
            seen.append(host["id"])
    # The page that repeats it is still given.
    assert seen == list(range(len(cursors)))


def test_pg_3_by_page(fog: FogClient, stub: Stub) -> None:
    first = page([{"id": 1}], "c2", prevCursor="c0")
    first.headers["FOG-Request-Id"] = "r1"
    stub.script(first, page([]))
    one, two = fog.hosts.list().by_page()
    assert (one.data, one.total, one.next_cursor, one.prev_cursor) == ([{"id": 1}], 9, "c2", "c0")
    assert (one.request_id, one.status, one.headers["FOG-Request-Id"]) == ("r1", 200, "r1")
    assert (two.data, two.next_cursor, two.prev_cursor) == ([], None, None)


def test_pg_3_a_page_gives_the_other_fields_of_its_answer(fog: FogClient, stub: Stub) -> None:
    answer = page([])
    answer.body = {**answer.body, "serverId": "aa", "version": 1}
    stub.script(answer)
    (only,) = fog.resource("/remote-export/hosts").list().by_page()
    assert only.extra == {"serverId": "aa", "version": 1}


def test_pg_3_a_page_made_by_hand_needs_no_extra() -> None:
    made = ListPage(
        data=[1],
        total=1,
        next_cursor=None,
        prev_cursor=None,
        request_id=None,
        status=200,
        headers={},
    )
    assert made.extra == {}


def test_pg_4_every_page_sends_the_same_query(fog: FogClient, stub: Stub) -> None:
    stub.script(page([], "c2"), Drop, page([]))
    where: Any = {"name": {"like": "lab*"}}
    fields: Any = ["id", "name"]
    hosts = fog.hosts.list(
        filter=where, fields=fields, sort=["-name", "id"], limit=5, cursor="c1", headers={"X": "y"}
    )
    where["name"] = "changed"
    fields.append("changed")
    list(hosts)
    same = [
        ("filter[name][like]", "lab*"),
        ("fields", "id,name"),
        ("sort", "-name,id"),
        ("limit", "5"),
    ]
    assert sent(stub) == [
        [*same, ("cursor", "c1")],
        [*same, ("cursor", "c2")],
        [*same, ("cursor", "c2")],
    ]
    assert {request.headers["X"] for request in stub.requests} == {"y"}


FILTERS: list[tuple[Any, list[tuple[str, str]]]] = [
    ({"name": "x"}, [("filter[name]", "x")]),
    ({"name": ""}, [("filter[name]", "")]),
    ({"id": {"gt": 5, "lt": 9}}, [("filter[id][gt]", "5"), ("filter[id][lt]", "9")]),
    ({"pending": True}, [("filter[pending]", "true")]),
    ({"pending": {"ne": False}}, [("filter[pending][ne]", "false")]),
    ({"x": 1.5}, [("filter[x]", "1.5")]),
    ({"x": 0}, [("filter[x]", "0")]),
    ({"name": "a&b=c d/é"}, [("filter[name]", "a&b=c d/é")]),
    ({}, []),
    (None, []),
]


@pytest.mark.parametrize(("where", "query"), FILTERS)
def test_pg_5_filters(fog: FogClient, stub: Stub, where: Any, query: Any) -> None:
    stub.script(page([]), page([]), page([]))
    list(fog.hosts.list(filter=where))
    list(fog.resource("/ext/x").list(filter=where))
    fog.request("GET", "/x", query={"filter": where})
    assert sent(stub) == [query] * 3


BAD_VALUES: list[Any] = [
    None,
    math.nan,
    math.inf,
    [1],
    ("a",),
    {"a"},
    b"a",
    datetime.date(2027, 1, 1),
    object(),
]


@pytest.mark.parametrize("value", BAD_VALUES, ids=repr)
def test_pg_5_a_value_that_cannot_be_sent_raises(fog: FogClient, stub: Stub, value: Any) -> None:
    for where in (
        {"name": value},
        {"name": {"eq": value}},
        {"id": 1, "name": {"a": 1, "b": value}},
    ):
        calls = [
            lambda where=where: fog.hosts.list(filter=where),
            lambda where=where: fog.resource("/x").list(filter=where),
            lambda where=where: fog.request("GET", "/x", query={"filter": where}),
        ]
        for call in calls:
            with pytest.raises(FogError):
                call()
    for key in ("filter[name]", "filter[name][eq]"):
        with pytest.raises(FogError):
            fog.request("GET", "/x", query={key: value})
    assert stub.requests == []


@pytest.mark.parametrize(
    "where",
    [{"name": {}}, {"a]b": 1}, {"a[b": 1}, {"": 1}, {"a": {"g[t": 1}}, {"a": {"g]t": 1}},
     {"a": {"": 1}}, {"a": {"gt": {"b": 1}}}, "name", ["name"], 5],
    ids=repr,
)  # fmt: skip
def test_pg_5_a_filter_is_never_dropped(fog: FogClient, stub: Stub, where: Any) -> None:
    with pytest.raises(FogError):
        fog.hosts.list(filter=where)
    with pytest.raises(FogError):
        fog.request("GET", "/x", query={"filter": where})
    assert stub.requests == []


def test_pg_5_the_key_can_be_written_out(fog: FogClient, stub: Stub) -> None:
    stub.script(Answer(200, {}))
    fog.request("GET", "/x", query={"filter[name]": "a", "filter[id][gt]": 5})
    assert sent(stub) == [[("filter[name]", "a"), ("filter[id][gt]", "5")]]
    for key in ("filter[]", "filter[a", "filter[a]b", "filter[a][b][c]", "filter[a][]"):
        with pytest.raises(FogError):
            fog.request("GET", "/x", query={key: "a"})


def test_pg_6_comma_lists(fog: FogClient, stub: Stub) -> None:
    stub.script(page([]), page([]), Answer(200, {}), Answer(200, {}))
    list(fog.hosts.list(fields=("id", "name"), sort=["-id"]))
    list(fog.hosts.list(fields=[], sort=[]))
    fog.hosts.get(1, fields=["id"])
    fog.request("GET", "/x", query={"fields": ["a", "b"], "none": None})
    assert sent(stub) == [
        [("fields", "id,name"), ("sort", "-id")],
        [],
        [("fields", "id")],
        [("fields", "a,b")],
    ]


@pytest.mark.parametrize(
    "query",
    [{"a": {"b": 1}}, {"a": [None]}, {"a": math.nan}, {"a": "\ud800"}, ["a"], "a=b",
     {5: "a"}, {None: "a"}, {b"a": "b"}, {"filter": {5: "a"}}, {"filter": {"a": {None: 1}}}],
)  # fmt: skip
def test_pg_6_a_query_that_cannot_be_sent_raises(fog: FogClient, stub: Stub, query: Any) -> None:
    with pytest.raises(FogError):
        fog.request("GET", "/x", query=query)
    assert stub.requests == []


def test_a_list_of_one_object_keeps_its_id_on_every_page(fog: FogClient, stub: Stub) -> None:
    # The pinned document has no such list yet, so the class is made here, as the generator does.
    class LogFiles(ListOfOneMethods[Any, Any, Any, str, str]):
        _path = "/storage-nodes/{id}/log-files"

    stub.script(page([{"path": "/a"}], "c2"), page([{"path": "/b"}]))
    logs = LogFiles(fog._transport)
    where = {"name": {"like": "*.log"}}
    rows = list(logs.list(12, filter=where, sort=["name"], fields=["name"]))
    assert rows == [{"path": "/a"}, {"path": "/b"}]
    assert [request.target.partition("?")[0] for request in stub.requests] == [
        "/fog/api/v2/storage-nodes/12/log-files"
    ] * 2
    same = [("filter[name][like]", "*.log"), ("fields", "name"), ("sort", "name")]
    assert sent(stub) == [same, [*same, ("cursor", "c2")]]
    for wrong in (0, True, "12"):
        with pytest.raises(FogError, match="An id is a whole number"):
            logs.list(wrong)  # type: ignore[call-overload]


NOT_PAGES: list[Any] = [
    None,
    {},
    [],
    {"data": []},
    {"data": {}, "page": {"nextCursor": None}},
    {"data": [], "page": {}},
    {"data": [], "page": []},
    {"data": [], "page": {"nextCursor": 5}},
    "<html>",
]


@pytest.mark.parametrize("body", NOT_PAGES, ids=repr)
def test_er_6_a_list_answer_that_is_no_page_raises(fog: FogClient, stub: Stub, body: Any) -> None:
    stub.script(Answer(200, body))
    with pytest.raises(FogApiError) as caught:
        list(fog.hosts.list())
    assert (type(caught.value), caught.value.status) == (FogApiError, 200)
