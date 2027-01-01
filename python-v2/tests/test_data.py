# MIT License
# Copyright (c) 2026 FOG Project

from __future__ import annotations

import io
import json
import math
from email.parser import BytesParser
from pathlib import Path
from typing import Any

import pytest
from stub import Answer, Drop, FakeClock, Request, Stub, problem

from fogsdk_v2 import (
    FogApiError,
    FogClient,
    FogConflictError,
    FogError,
    FogPreconditionFailedError,
    NotModified,
)
from fogsdk_v2._resource import Resource
from fogsdk_v2._transport import Result

HOST = {"id": 5, "name": "lab01", "description": "a", "imageId": 1, "macs": ["m1"]}
STALE = problem(412, "request.precondition_failed")


def host(etag: str | None = '"1"', **changes: Any) -> Answer:
    return Answer(200, {**HOST, **changes}, {"ETag": etag} if etag else {})


def tagged(tag: str, header: str = '"x"', **changes: Any) -> Answer:
    """A host with its tag in the body, and a header that a web server changed."""
    return Answer(200, {**HOST, "etag": tag, **changes}, {"ETag": header})


def test_dt_1_what_the_client_does_not_know_is_kept(fog: FogClient, stub: Stub) -> None:
    stub.script(Answer(200, {"id": 5, "newField": {"a": 1}, "biosExit": "new-value"}))
    assert fog.hosts.get(5).data == {"id": 5, "newField": {"a": 1}, "biosExit": "new-value"}
    stub.script(problem(418, "new.code", errors=[{"code": "new", "extra": 1}]))
    with pytest.raises(FogApiError) as caught:
        fog.hosts.get(5)
    assert caught.value.code == "new.code"
    assert caught.value.errors == [{"code": "new", "extra": 1}]


def test_dt_1_a_field_the_client_does_not_know_is_sent(fog: FogClient, stub: Stub) -> None:
    stub.script(Answer(201, {}), Answer(200, {}), Answer(200, {}))
    body: Any = {"name": "a", "newField": "caf\u00e9"}
    fog.hosts.create(body)
    fog.hosts.replace(5, body)
    fog.hosts.patch(5, body)
    assert [request.json for request in stub.requests] == [body] * 3
    assert [request.method for request in stub.requests] == ["POST", "PUT", "PATCH"]


def test_dt_2_a_result(fog: FogClient, stub: Stub) -> None:
    stub.script(Answer(201, {"id": 5}, {"ETag": 'W/"a"', "FOG-Request-Id": "r1", "X-A": "b"}))
    result = fog.hosts.create({"name": "a"})
    assert (result.data, result.etag, result.request_id) == ({"id": 5}, 'W/"a"', "r1")
    assert (result.status, result.headers["x-a"]) == (201, "b")
    stub.script(Answer(200, {}))
    result = fog.hosts.get(5)
    assert (result.etag, result.request_id) == (None, None)


@pytest.mark.parametrize(
    ("header", "body", "tag"),
    [
        # What a web server that compresses makes of the header.
        ('W/"1"', {"etag": '"1"'}, '"1"'),
        ('"1-gzip"', {"etag": '"1"'}, '"1"'),
        (None, {"etag": '"1"'}, '"1"'),
        ('W/"1-gzip"', {}, 'W/"1-gzip"'),
        ('"1"', {"etag": ""}, '"1"'),
        ('"1"', {"etag": None}, '"1"'),
        ('"1"', {"etag": 5}, '"1"'),
        ('"1"', [], '"1"'),
    ],
)
def test_dt_2_the_etag_of_the_body_comes_first(
    fog: FogClient, stub: Stub, header: str | None, body: Any, tag: str
) -> None:
    stub.script(Answer(200, body, {"ETag": header} if header else {}))
    result = fog.hosts.get(5)
    assert (result.etag, result.headers.get("ETag")) == (tag, header)


def test_dt_3_conditional_calls(fog: FogClient, stub: Stub) -> None:
    ok = Answer(200, {})
    stub.script(ok, ok, ok, ok, Answer(304, None, {"ETag": '"1"', "FOG-Request-Id": "r1"}))
    fog.hosts.replace(5, {"name": "a"}, if_match='"1"')
    fog.hosts.patch(5, {}, if_match='"1"')
    fog.hosts.delete(5, if_match='"1"')
    # The option wins over a header.
    fog.hosts.patch(5, {}, if_match='"1"', headers={"if-match": '"other"'})
    assert [r.headers.get_list("If-Match") for r in stub.requests] == [['"1"']] * 4
    same = fog.hosts.get(5, if_none_match='"1"', headers={"If-None-Match": '"other"'})
    assert stub.last.headers.get_list("If-None-Match") == ['"1"']
    assert isinstance(same, NotModified)
    assert (same.etag, same.request_id, same.status) == ('"1"', "r1", 304)


@pytest.mark.parametrize(
    "call",
    [
        lambda fog: fog.hosts.delete(5, if_match=""),
        lambda fog: fog.hosts.patch(5, {}, if_match="  "),
        lambda fog: fog.hosts.get(5, if_none_match=""),
        lambda fog: fog.request("DELETE", "/hosts/5", headers={"If-Match": " \t"}),
    ],
)
def test_dt_3_a_blank_etag_raises_and_nothing_is_sent(
    fog: FogClient, stub: Stub, call: Any
) -> None:
    with pytest.raises(FogError, match="is empty"):
        call(fog)
    assert not stub.requests


# Through the transport: the generated cancel has the keyword when the pinned document does.
def test_dt_3_task_confirmation_is_sent_as_its_header(fog: FogClient, stub: Stub) -> None:
    path = "/tasks/5/actions/cancel"
    for blank in ("", "  "):
        with pytest.raises(FogError, match="FOG-Task-Confirmation is empty"):
            fog._transport.send("POST", path, task_confirmation=blank)
    assert not stub.requests
    stub.script(Answer(204), Answer(204))
    fog._transport.send("POST", path, task_confirmation="abc123")
    fog._transport.send("POST", path)
    assert [r.headers.get("FOG-Task-Confirmation") for r in stub.requests] == ["abc123", None]


def test_er_2_the_extra_members_of_a_task_conflict_stay_in_the_body(
    fog: FogClient, stub: Stub
) -> None:
    """Existing behavior that stays: an error keeps the raw body."""
    extra = {
        "requestedTask": {"typeId": 1},
        "conflicts": [{"host": {"id": 5}}],
        "targetHostIds": [5],
        "otherConflicts": True,
    }
    stub.script(problem(409, "task.active_conflict", **extra))
    with pytest.raises(FogConflictError) as raised:
        fog.hosts.start_task(5, {"taskTypeId": 1})
    assert raised.value.code == "task.active_conflict"
    body = json.loads(raised.value.body)
    assert {name: body[name] for name in extra} == extra


def test_dt_3_a_get_that_changed(fog: FogClient, stub: Stub) -> None:
    stub.script(host())
    read = fog.hosts.get(5, if_none_match='"0"')
    assert not isinstance(read, NotModified) and read.data == HOST


def test_dt_4_modify_patches_what_changed(fog: FogClient, stub: Stub) -> None:
    stub.script(host('"1"'), host('"2"', description="a!"))

    def change(current: Any) -> Any:
        # A copy: what `change` does to it is not sent.
        current["name"] = "other"
        current["macs"].append("m2")
        return {"description": current["description"] + "!", "imageId": None}

    result = fog.hosts.modify(5, change, headers={"X-A": "b"}, timeout=7)
    assert (result.etag, result.data["description"]) == ('"2"', "a!")
    get, patch = stub.requests
    assert stub.calls == ["GET /api/v2/hosts/5", "PATCH /api/v2/hosts/5"]
    assert patch.headers["If-Match"] == '"1"'
    assert patch.json == {"description": "a!", "imageId": None}
    assert get.headers["X-A"] == patch.headers["X-A"] == "b"


def test_dt_4_modify_sends_the_etag_of_the_body(fog: FogClient, stub: Stub) -> None:
    stub.script(tagged('"1"', 'W/"1-gzip"'), tagged('"2"'))
    result = fog.hosts.modify(5, lambda _: {"name": "b"})
    assert stub.last.headers["If-Match"] == '"1"'
    assert result.etag == '"2"'


def test_dt_4_the_etag_that_change_was_given_is_not_sent_as_a_field(
    fog: FogClient, stub: Stub
) -> None:
    # A resource with no list of fields takes the whole record back.
    widgets = fog.resource("/ext/widgets")
    stub.script(tagged('"1"'), tagged('"2"', name="b"))
    widgets.modify(5, lambda record: {**record, "name": "b"})
    assert stub.last.headers["If-Match"] == '"1"'
    assert stub.last.json == {**HOST, "name": "b"}
    # Nothing else in it: nothing to change.
    stub.requests.clear()
    stub.script(tagged('"1"'))
    only_the_tag: Any = lambda record: {"etag": record["etag"]}  # noqa: E731
    fog.hosts.modify(5, only_the_tag)
    assert len(stub.requests) == 1
    # The tag of the saved object is a new one, so it cannot be compared.
    stub.script(tagged('"1"'), Drop, STALE, tagged('"2"', name="b"))
    assert widgets.modify(5, lambda record: {**record, "name": "b"}).etag == '"2"'


@pytest.mark.parametrize("read", [tagged('"1"'), host('"1"')], ids=["body", "header"])
def test_dt_4_another_etag_raises(fog: FogClient, stub: Stub, read: Answer) -> None:
    stub.script(read)
    change: Any = lambda _: {"name": "a", "etag": '"0"'}  # noqa: E731
    with pytest.raises(FogError, match="etag"):
        fog.hosts.modify(5, change)
    assert len(stub.requests) == 1


def test_dt_4_an_empty_map_sends_nothing(fog: FogClient, stub: Stub) -> None:
    stub.script(host())

    def change(current: Any) -> Any:
        current.clear()
        return {}

    result = fog.hosts.modify(5, change)
    assert (result.data, result.etag, len(stub.requests)) == (HOST, '"1"', 1)


@pytest.mark.parametrize("returned", [None, [], "name", 5, [("name", "a")]], ids=repr)
def test_dt_4_anything_but_a_map_raises(fog: FogClient, stub: Stub, returned: Any) -> None:
    stub.script(host())
    with pytest.raises(FogError, match="dict"):
        fog.hosts.modify(5, lambda _: returned)


@pytest.mark.parametrize("name", ["id", "createdTime", "nmae"])
def test_dt_4_a_field_that_is_not_writable_raises(fog: FogClient, stub: Stub, name: str) -> None:
    stub.script(host())
    change: Any = lambda _: {"name": "a", name: 1}  # noqa: E731
    with pytest.raises(FogError, match=name):
        fog.hosts.modify(5, change)


def test_dt_4_a_read_with_no_etag_raises(fog: FogClient, stub: Stub) -> None:
    stub.script(host(None))
    with pytest.raises(FogError, match="ETag"):
        fog.hosts.modify(5, lambda _: {"name": "a"})


@pytest.mark.parametrize("name", ["If-Match", "if-none-match", "IF-MATCH", "If-None-Match"])
def test_dt_4_modify_owns_the_conditional_headers(fog: FogClient, stub: Stub, name: str) -> None:
    with pytest.raises(FogError, match="If-Match"):
        fog.hosts.modify(5, lambda _: {"name": "a"}, headers={name: '"1"'})
    assert stub.requests == []


@pytest.mark.parametrize("name", [5, None, b"X-A", "X A"])
def test_dt_4_modify_checks_the_names_of_headers(fog: FogClient, stub: Stub, name: Any) -> None:
    with pytest.raises(FogError, match="header"):
        fog.hosts.modify(5, lambda _: {"name": "a"}, headers={name: "a"})
    assert stub.requests == []


@pytest.mark.parametrize("tries", [-1, 1.5, math.nan, "1", True, None])
def test_dt_4_precondition_retries_is_a_whole_number(
    fog: FogClient, stub: Stub, tries: Any
) -> None:
    with pytest.raises(FogError, match="precondition_retries"):
        fog.hosts.modify(5, lambda _: {}, precondition_retries=tries)
    assert stub.requests == []


def counting(value: str = "b") -> tuple[list[str], Any]:
    seen: list[str] = []

    def change(current: Any) -> Any:
        seen.append(current["name"])
        return {"description": value}

    return seen, change


def test_dt_4_a_412_raises_by_default(fog: FogClient, stub: Stub) -> None:
    seen, change = counting("a")
    stub.script(host(), STALE)
    with pytest.raises(FogPreconditionFailedError) as caught:
        fog.hosts.modify(5, change)
    assert (len(seen), len(stub.requests)) == (1, 2)
    assert "may have been saved" not in str(caught.value)


def test_dt_4_a_412_starts_again_while_tries_remain(fog: FogClient, stub: Stub) -> None:
    seen, change = counting()
    stub.script(host('"1"'), STALE, host('"2"', name="n2"), STALE, host('"3"', name="n3"), host())
    fog.hosts.modify(5, change, precondition_retries=2)
    assert seen == ["lab01", "n2", "n3"]
    assert [r.headers.get("If-Match") for r in stub.requests[1::2]] == ['"1"', '"2"', '"3"']
    seen.clear()
    stub.script(host(), STALE, host(), STALE)
    with pytest.raises(FogPreconditionFailedError):
        fog.hosts.modify(5, change, precondition_retries=1)
    assert len(seen) == 2


def test_dt_4_a_429_or_a_503_is_no_lost_answer(fog: FogClient, stub: Stub) -> None:
    seen, change = counting("a")
    busy = [problem(503, "server.unavailable"), problem(429, "rate_limit.exceeded")]
    # The read has what was sent, and still nothing is compared.
    stub.script(host(), *busy, STALE)
    with pytest.raises(FogPreconditionFailedError):
        fog.hosts.modify(5, change)
    assert len(stub.requests) == 4


def test_dt_4_a_lost_answer_that_was_saved(fog: FogClient, stub: Stub) -> None:
    seen, change = counting("b")
    stub.script(host('"1"'), Drop, STALE, Drop, host('"2"', description="b"))
    result = fog.hosts.modify(5, change, precondition_retries=5)
    assert (result.etag, result.data["description"], len(seen)) == ('"2"', "b", 1)
    assert stub.calls[-1] == "GET /api/v2/hosts/5"


@pytest.mark.parametrize(
    "read",
    [
        [host(description="B")],
        [Answer(200, {"id": 5}, {"ETag": '"2"'})],
        [Answer(200, [], {"ETag": '"2"'})],
        [Answer(204)],
        [Answer(200, "<html>")],
        [Answer(302)],
        [problem(404, "host.not_found")],
        [Drop, Drop, Drop],
    ],
    ids=[
        "normalized",
        "without the field",
        "no object",
        "empty",
        "not JSON",
        "redirect",
        "gone",
        "failed",
    ],  # fmt: skip
)
def test_dt_4_a_lost_answer_that_cannot_be_confirmed(
    fog: FogClient, stub: Stub, read: list[Any]
) -> None:
    seen, change = counting("b")
    stub.script(host(), Drop, STALE, *read)
    with pytest.raises(FogPreconditionFailedError, match="may have been saved") as caught:
        fog.hosts.modify(5, change, precondition_retries=5)
    assert len(seen) == 1
    assert caught.value.status == 412


def test_dt_4_ctrl_c_in_the_last_read_is_raised(
    fog: FogClient, stub: Stub, clock: FakeClock
) -> None:
    seen, change = counting("b")

    def interrupt(_: Request) -> type:
        def stop(*_: Any) -> bool:
            raise KeyboardInterrupt

        clock.on_sleep = stop
        return Drop

    stub.script(host(), Drop, STALE, interrupt)
    with pytest.raises(KeyboardInterrupt):
        fog.hosts.modify(5, change)


@pytest.mark.parametrize(
    ("sent", "read", "equal"),
    [
        (True, True, True),
        (True, 1, False),
        (0, False, False),
        (1, 1.0, True),
        ("1", 1, False),
        (None, None, True),
        (None, 0, False),
        ({"a": 1, "b": [2]}, {"b": [2], "a": 1}, True),
        ({"a": 1}, {"a": 1, "b": 2}, False),
        ({"a": True}, {"a": 1}, False),
        ([1, 2], [2, 1], False),
        ([1], [1, 2], False),
        ([True], [1], False),
        ((1, 2), [1, 2], True),
    ],
)
def test_dt_4_equal_as_json_values(
    fog: FogClient, stub: Stub, sent: Any, read: Any, equal: bool
) -> None:
    stub.script(host(), Drop, STALE, host('"2"', description=read))
    change: Any = lambda _: {"description": sent}  # noqa: E731
    if equal:
        assert fog.hosts.modify(5, change).etag == '"2"'
    else:
        with pytest.raises(FogPreconditionFailedError):
            fog.hosts.modify(5, change)


@pytest.mark.parametrize("field", ["productKey", "adPass"])
def test_dt_4_a_masked_field_cannot_be_confirmed(fog: FogClient, stub: Stub, field: str) -> None:
    stub.script(host(), Drop, STALE)
    change: Any = lambda _: {"description": "a", field: "x"}  # noqa: E731
    with pytest.raises(FogPreconditionFailedError, match="may have been saved"):
        fog.hosts.modify(5, change)
    assert len(stub.requests) == 3


def test_dt_5_writable_fields_come_from_the_document() -> None:
    root = Path(__file__).parents[2]
    schemas = json.loads((root / "spec/openapi/fog-v2.json").read_bytes())["components"]["schemas"]
    from fogsdk_v2 import types
    from fogsdk_v2._generated.resources import HostsResource

    read_only = {name for name, p in schemas["Host"]["properties"].items() if p.get("readOnly")}
    expected = set(schemas["HostPatch"]["properties"]) - read_only
    assert "id" in read_only and "name" in expected
    assert set(HostsResource._writable or ()) == expected
    patch = types.HostPatch
    assert patch.__optional_keys__ | patch.__required_keys__ == expected


BAD_IDS: list[Any] = [0, -1, 1.0, 1.5, math.nan, "5", True, None, 2**53, [5]]


@pytest.mark.parametrize("bad", BAD_IDS, ids=repr)
def test_dt_6_an_id_that_is_no_whole_number_raises(fog: FogClient, stub: Stub, bad: Any) -> None:
    calls = [
        lambda: fog.hosts.get(bad),
        lambda: fog.hosts.replace(bad, {"name": "a"}),
        lambda: fog.hosts.patch(bad, {}),
        lambda: fog.hosts.modify(bad, lambda _: {}),
        lambda: fog.hosts.delete(bad),
        lambda: fog.hosts.start_task(bad, {"taskTypeId": 1}),
        lambda: fog.resource("/x").get(bad),
    ]
    for call in calls:
        with pytest.raises(FogError, match="id"):
            call()
    assert stub.requests == []


def test_dt_6_the_largest_id(fog: FogClient, stub: Stub) -> None:
    stub.script(Answer(200, {}))
    fog.hosts.get(2**53 - 1)
    assert stub.last.target.endswith("/hosts/9007199254740991")


def parts(request: Request) -> list[tuple[str, str | None, bytes]]:
    head = f"Content-Type: {request.headers['Content-Type']}\r\n\r\n".encode()
    message = BytesParser().parsebytes(head + request.body)
    found = []
    for part in message.get_payload():
        name = part.get_param("name", header="Content-Disposition")
        found.append((name, part.get_filename(), part.get_payload(decode=True)))
    return found


@pytest.mark.parametrize(
    "data",
    [b"echo a", bytearray(b"echo a"), memoryview(b"echo a"), io.BytesIO(b"echo a"), "echo a"],
    ids=lambda data: type(data).__name__,
)
def test_dt_7_a_name_and_its_content(fog: FogClient, stub: Stub, data: Any) -> None:
    stub.script(Drop, Answer(204))
    fog.storage_groups.upload_snapin_files(1, {"snapinFiles": ("a.sh", data)})
    assert stub.calls == ["POST /api/v2/storage-groups/1/snapin-files"] * 2
    assert parts(stub.last) == [("snapinFiles", "a.sh", b"echo a")]
    # A file is read once, and every attempt sends the same bytes.
    first, second = stub.requests
    assert first.body == second.body
    assert first.headers["Content-Type"] == second.headers["Content-Type"]


def test_dt_7_a_list_a_file_and_plain_values(fog: FogClient, stub: Stub, tmp_path: Path) -> None:
    path = tmp_path / "b.sh"
    path.write_bytes(b"echo b")
    stub.script(Answer(204))
    with path.open("rb") as file:
        body: Any = {
            "snapinFiles[]": [("a.sh", b"a"), file],
            "text": "caf\u00e9",
            "number": 5,
            "yes": True,
        }
        fog.storage_groups.upload_snapin_files(1, body)
    assert parts(stub.last) == [
        ("snapinFiles[]", "a.sh", b"a"),
        ("snapinFiles[]", "b.sh", b"echo b"),
        ("text", None, "caf\u00e9".encode()),
        ("number", None, b"5"),
        ("yes", None, b"true"),
    ]


def closed_file() -> io.BufferedReader:
    file = open(__file__, "rb")
    file.close()
    return file


@pytest.mark.parametrize(
    "body",
    [
        None,
        {},
        [],
        b"a",
        {"f": None},
        {"f": None, "g": ("a.sh", b"a")},
        {"f": [("a.sh", b"a"), None]},
        {"f": b"a"},
        {"f": bytearray(b"a")},
        {"f": memoryview(b"a")},
        {"f": [b"a"]},
        {"f": io.BytesIO(b"a")},
        {"f": []},
        {"f": {"a": 1}},
        {"f": object()},
        {"f": math.nan},
        {"f": ("a.sh", None)},
        {"f": ("a.sh", 5)},
        {"f": ("a.sh", ["a"])},
        {"f": ("a.sh", {"a": 1})},
        {"f": ("", b"a")},
        {"f": (5, b"a")},
        {"f": ("a", b"a", "text/plain")},
        {"f": io.StringIO("text")},
        {"f": "\ud800"},
        {"f": ("a.sh", "\ud800")},
        {"f": ("\ud800", b"a")},
        {5: "a"},
        {None: "a"},
        {b"f": ("a.sh", b"a")},
        {"f": closed_file()},
        {"f": ("a.sh", closed_file())},
    ],
    ids=repr,
)
def test_dt_7_what_cannot_be_uploaded_raises(fog: FogClient, stub: Stub, body: Any) -> None:
    with pytest.raises(FogError):
        fog.storage_groups.upload_snapin_files(1, body)
    assert stub.requests == []


class Widgets(Resource):
    """What the generator writes for an optional body."""

    _path = "/widgets"

    def spin(
        self,
        id: int,
        *,
        body: dict[str, int] | None = None,
        timeout: float | None = None,
    ) -> Result[Any]:
        return self._transport.send(
            "POST",
            self._at(id, "/actions/spin"),
            body=body,
            timeout=timeout,
        )


def test_an_action_with_an_optional_body_sends_one_only_when_it_is_given(
    fog: FogClient, stub: Stub
) -> None:
    stub.steps += [Answer(200, {}), Answer(200, {})]
    widgets = Widgets(fog._transport)
    widgets.spin(5)
    widgets.spin(5, body={"speed": 3})
    assert [(r.target, r.body, r.headers.get("content-type")) for r in stub.requests] == [
        ("/fog/api/v2/widgets/5/actions/spin", b"", None),
        ("/fog/api/v2/widgets/5/actions/spin", b'{"speed": 3}', "application/json"),
    ]


def test_dt_7_a_call_that_needs_a_body_raises_without_one(fog: FogClient, stub: Stub) -> None:
    nothing: Any = None
    for call in (
        lambda: fog.hosts.create(nothing),
        lambda: fog.hosts.replace(5, nothing),
        lambda: fog.hosts.patch(5, nothing),
        lambda: fog.hosts.start_task(5, nothing),
    ):
        with pytest.raises(FogError, match="body"):
            call()
    assert stub.requests == []
