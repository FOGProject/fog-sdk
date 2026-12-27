"""Calls of an earlier v1 client that a later document must not break.

MIT License. Copyright (c) FOG Project.

Run after a generation:  python -m unittest discover -s python/tests
"""

import http.server
import json
import sys
import threading
import unittest
from pathlib import Path

PYTHON = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(PYTHON), str(PYTHON / "src")]

import fogsdk  # noqa: E402


class SearchTest(unittest.TestCase):
    def test_the_matches_of_a_search_arrive(self):
        """The document has no name for them: each class is a further key."""
        text = '{"_query": "x", "_results": {"host": 1}, "host": [{"id": 7, "name": "pc7"}]}'
        found = fogsdk.UnisearchResult.from_json(text)
        self.assertEqual(7, found.additional_properties["host"][0]["id"])
        self.assertEqual(json.loads(text), json.loads(found.to_json()))


class ThirdValueTest(unittest.TestCase):
    def test_an_answer_with_the_number_2_in_a_boolean_field_is_read(self):
        """FOG 1.8 and later send it. See UNTYPED in builders/v1compat.py."""
        for value in (True, False, 2):
            task = fogsdk.Task.from_dict({"id": 1, "hostID": 1, "stateID": 1, "typeID": 1, "diskselect": value})
            self.assertIs(value, task.diskselect)
            link = {"imageID": 1, "storagegroupID": 1, "newest": value}
            self.assertIs(value, fogsdk.Imageassociation.from_dict(link).newest)


class UpdateTest(unittest.TestCase):
    def test_an_update_sends_only_the_fields_that_the_script_sets(self):
        updates = [name for name in dir(fogsdk) if name.endswith("Update")]
        self.assertGreater(len(updates), 40)
        for name in updates:
            with self.subTest(name):
                self.assertEqual({}, getattr(fogsdk, name).model_construct().to_dict())
        self.assertEqual({"name": "x", "protected": 0}, fogsdk.ImageUpdate(name="x", protected=0).to_dict())


class HostTaskTest(unittest.TestCase):
    def setUp(self):
        self.seen = seen = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                body = self.rfile.read(int(self.headers["Content-Length"]))
                seen.append((self.path, json.loads(body)))
                self.send_response(201)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", "13")
                self.end_headers()
                self.wfile.write(b'{"tasks": []}')

            def log_message(self, *args):
                pass

        self.server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        host = f"http://127.0.0.1:{self.server.server_port}/fog/api/v1"
        self.hosts = fogsdk.HostApi(fogsdk.ApiClient(fogsdk.Configuration(host=host)))

    def test_task_request_takes_the_old_object_the_new_one_and_a_dict(self):
        for body in (
            fogsdk.TaskRequest(taskTypeID=fogsdk.TaskRequestTaskTypeID(1)),
            fogsdk.HostTaskRequest(taskTypeID=fogsdk.TaskRequestTaskTypeID(1), generation=2),
            {"taskTypeID": fogsdk.TaskRequestTaskTypeID(1), "generation": 2},
        ):
            self.hosts.host_create_task(id=5, task_request=body)
        self.assertEqual(["/fog/api/v1/host/5/task"] * 3, [path for path, _ in self.seen])
        self.assertEqual(
            [{"taskTypeID": 1}, {"taskTypeID": 1, "generation": 2}, {"taskTypeID": 1, "generation": 2}],
            [body for _, body in self.seen],
        )


class RequiredFieldsTest(unittest.TestCase):
    """The server decides what a new object needs, and a read object may lack it."""

    def test_an_object_without_a_newly_required_field(self):
        fogsdk.Image(name="a", path="a", imageTypeID=1, osID=1)
        fogsdk.Image.from_dict({"name": "a", "path": "a", "imageTypeID": 1, "osID": 1})
        fogsdk.Filedeletequeue.from_dict({"path": "a", "pathtype": "Image", "storagegroupID": 1})
        fogsdk.Multicastsession.from_dict({})
        fogsdk.Snapintask.from_dict({"jobID": 1, "snapinID": 1})
        fogsdk.Storagenode.from_dict(
            {"ip": "a", "path": "a", "ftppath": "a", "user": "a", "pass": "a"}
        )


if __name__ == "__main__":
    unittest.main()
