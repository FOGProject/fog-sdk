"""Tests of fogsdk_auth.client against a local server.

MIT License. Copyright (c) FOG Project.

Run after a generation:  python -m unittest discover -s python/tests
"""

import http.server
import sys
import threading
import unittest
from pathlib import Path

PYTHON = Path(__file__).resolve().parent.parent
sys.path[:0] = [str(PYTHON), str(PYTHON / "src")]

import fogsdk  # noqa: E402
from fogsdk_auth.client import connect  # noqa: E402


class RedirectTest(unittest.TestCase):
    def setUp(self):
        self.seen = seen = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                seen.append(self.path)
                self.send_response(302 if len(seen) == 1 else 200)
                self.send_header("Location", "/other/app")
                self.send_header("Content-Length", "0")
                self.end_headers()

            def log_message(self, *args):
                pass

        self.server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

    def test_a_redirect_is_not_followed(self):
        """The token would go to the new address, even on the same host."""
        client = connect(
            server=f"http://127.0.0.1:{self.server.server_port}/custom", token="fog_test", save=False
        )
        with self.assertRaises(fogsdk.ApiException) as raised:
            fogsdk.HostApi(client).host_get(2)
        self.assertEqual(302, raised.exception.status)
        self.assertEqual(["/custom/api/v1/host/2"], self.seen)


if __name__ == "__main__":
    unittest.main()
