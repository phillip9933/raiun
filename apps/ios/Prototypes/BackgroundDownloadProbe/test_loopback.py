import unittest
from contextlib import redirect_stdout
from io import BytesIO, StringIO
from threading import Thread
from types import SimpleNamespace

from loopback import BODY, ETAG, Handler, HeldResponse, fixture_reply


class MemoryPeer:
    def __init__(self, request):
        self.request = BytesIO(request)
        self.response = bytearray()

    def makefile(self, *_):
        return self.request

    def sendall(self, response):
        self.response.extend(response)


class SyntheticResponses(unittest.TestCase):
    def setUp(self):
        self.headers = {"If-Match": ETAG, "Accept-Encoding": "identity"}

    def test_nominal_size_and_content(self):
        normal = fixture_reply("/normal", self.headers)
        self.assertEqual((normal.status, len(normal.body), normal.headers["ETag"]), (200, 4096, ETAG))
        slow = fixture_reply("/slow", self.headers)
        self.assertEqual(slow.body, BODY)
        self.assertEqual(slow.delay, 15)

    def test_redirect_never_leaves_own_server(self):
        reply = fixture_reply("/redirect", self.headers)
        self.assertEqual((reply.status, reply.headers["Location"]), (302, "/normal"))
        self.assertEqual(fixture_reply("/normal?other=true", self.headers).status, 404)

    def test_bad_responses_each_change_one_dimension(self):
        self.assertEqual(fixture_reply("/weak", self.headers).headers["ETag"], "W/" + ETAG)
        self.assertNotEqual(fixture_reply("/wrongTag", self.headers).headers["ETag"], ETAG)
        self.assertEqual(len(fixture_reply("/wrongSize", self.headers).body), 4095)
        self.assertEqual(fixture_reply("/partial", self.headers).status, 206)
        self.assertIn("Content-Encoding", fixture_reply("/encoded", self.headers).headers)

    def test_discards_credential_and_partial_request_headers(self):
        for name in ("Authorization", "Cookie", "Range", "Proxy-Authorization"):
            with self.subTest(name=name):
                self.assertEqual(
                    fixture_reply("/normal", self.headers | {name: "synthetic"}).status, 400
                )
        self.assertEqual(fixture_reply("/normal", {}).status, 412)


    def test_actual_http_handler_serializes_exact_loopback_response(self):
        request = (
            f"GET /normal HTTP/1.1\r\nHost: 127.0.0.1:18765\r\nIf-Match: {ETAG}\r\n"
            "Accept-Encoding: identity\r\nConnection: close\r\n\r\n"
        ).encode("ascii")
        peer = MemoryPeer(request)
        with redirect_stdout(StringIO()):
            Handler(peer, ("127.0.0.1", 0), None)
        header, body = bytes(peer.response).split(b"\r\n\r\n", 1)
        self.assertIn(b"200 OK", header)
        self.assertIn(b"Content-Length: 4096", header)
        self.assertIn(f"ETag: {ETAG}".encode("ascii"), header)
        self.assertEqual(body, BODY)


    def test_held_route_waits_for_release_before_emitting_bytes(self):
        fixture = SimpleNamespace(gate=HeldResponse())

        def request(method, route, extra=""):
            return MemoryPeer((
                f"{method} {route} HTTP/1.1\r\nHost: 127.0.0.1:18765\r\n"
                f"{extra}Connection: close\r\n\r\n"
            ).encode("ascii"))

        body = request("GET", "/held", f"If-Match: {ETAG}\r\nAccept-Encoding: identity\r\n")
        worker = Thread(target=Handler, args=(body, ("127.0.0.1", 0), fixture), daemon=True)
        with redirect_stdout(StringIO()):
            worker.start()
            try:
                self.assertTrue(fixture.gate.waiting.wait(timeout=1))
                self.assertFalse(body.response)
                ready = request("GET", "/held-ready")
                Handler(ready, ("127.0.0.1", 0), fixture)
                self.assertIn(b"204 No Content", ready.response)
                release = request("POST", "/release-held")
                Handler(release, ("127.0.0.1", 0), fixture)
                self.assertIn(b"204 No Content", release.response)
                worker.join(timeout=1)
                self.assertFalse(worker.is_alive())
                self.assertEqual(bytes(body.response).split(b"\r\n\r\n", 1)[1], BODY)
            finally:
                fixture.gate.release.set()
                worker.join(timeout=1)


if __name__ == "__main__":
    unittest.main()
