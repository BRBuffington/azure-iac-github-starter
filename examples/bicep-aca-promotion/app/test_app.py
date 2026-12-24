import json
import os
import unittest
from http.client import HTTPConnection
from http.server import ThreadingHTTPServer
from threading import Thread
from unittest.mock import patch

from app import Handler


class AppTest(unittest.TestCase):
    @patch.dict(os.environ, APP_VERSION="fixture-v2", CONTAINER_APP_REVISION="example--green")
    def test_endpoints(self):
        with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
            worker = Thread(target=server.serve_forever)
            worker.start()
            self.addCleanup(worker.join)
            conn = HTTPConnection(*server.server_address, timeout=2)
            self.addCleanup(conn.close)
            try:
                for path, status, body in [
                    ("/health", 200, {"status": "ok"}),
                    ("/ready", 200, {"status": "ok"}),
                    ("/version", 200, {"version": "fixture-v2", "revision": "example--green"}),
                    ("/missing", 404, {"error": "not found"}),
                ]:
                    conn.request("GET", path)
                    response = conn.getresponse()
                    self.assertEqual((response.status, json.load(response)), (status, body), path)
            finally:
                server.shutdown()
