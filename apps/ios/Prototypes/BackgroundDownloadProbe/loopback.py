#!/usr/bin/env python3
"""Synthetic HTTP fixture. No inbound secrets, paths from disk, or external destinations."""

from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from time import sleep, time

HOST = "127.0.0.1"
PORT = 18765
ETAG = '"raiun-background-probe-v1"'
BODY = b"Raiun background lifecycle fixture.\n"
BODY = (BODY * (4096 // len(BODY) + 1))[:4096]


@dataclass(frozen=True)
class Reply:
    status: int
    body: bytes = b""
    headers: dict = field(default_factory=dict)
    delay: int = 0


def fixture_reply(path, headers):
    """Map an exact path and understood headers to a bounded, synthetic response."""
    if any(key in headers for key in ("Authorization", "Cookie", "Range", "Proxy-Authorization")):
        return Reply(400)
    if headers.get("If-Match") != ETAG or headers.get("Accept-Encoding") != "identity":
        return Reply(412)
    if path == "/redirect":
        return Reply(302, headers={"Location": "/normal"})
    if path == "/normal":
        return Reply(200, BODY, {"ETag": ETAG})
    if path == "/slow":
        return Reply(200, BODY, {"ETag": ETAG}, delay=15)
    if path == "/weak":
        return Reply(200, BODY, {"ETag": "W/" + ETAG})
    if path == "/wrongTag":
        return Reply(200, BODY, {"ETag": '"another"'})
    if path == "/wrongSize":
        return Reply(200, BODY[:-1], {"ETag": ETAG})
    if path == "/partial":
        return Reply(206, BODY, {"ETag": ETAG, "Content-Range": "bytes 0-4095/8192"})
    if path == "/encoded":
        return Reply(200, BODY, {"ETag": ETAG, "Content-Encoding": "synthetic"})
    return Reply(404)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        # Do not retain raw request lines or headers.
        pass

    def do_GET(self):
        if self.headers.get("Host") != f"{HOST}:{PORT}":
            reply = Reply(400)
        else:
            reply = fixture_reply(self.path, self.headers)
        route = self.path if self.path in {"/normal", "/slow"} else "other"
        transport = "foreground" if self.headers.get("X-Raiun-Probe-Transport") == "foreground" else "background"
        print(f"fixture response start {transport} {route} {reply.status} {time():.3f}", flush=True)
        if reply.delay:
            sleep(reply.delay)
        self.send_response(reply.status)
        for key, value in reply.headers.items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(reply.body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        try:
            self.wfile.write(reply.body)
            print(f"fixture response sent {transport} {route} {reply.status} {time():.3f}", flush=True)
        except (BrokenPipeError, ConnectionResetError):
            # Closing the fixture app may cancel the pending OS request.
            pass


if __name__ == "__main__":
    with ThreadingHTTPServer((HOST, PORT), Handler) as server:
        print(f"Synthetic iOS fixture on {HOST}:{PORT}", flush=True)
        server.serve_forever()
