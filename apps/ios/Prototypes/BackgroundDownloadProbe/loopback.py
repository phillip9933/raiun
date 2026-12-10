#!/usr/bin/env python3
"""Synthetic HTTP fixture. No inbound secrets, paths from disk, or external destinations."""

import argparse
import ssl
from threading import Event, Lock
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


class HeldResponse:
    def __init__(self):
        self.waiting = Event()
        self.release = Event()
        self.lock = Lock()

    def claim(self):
        with self.lock:
            if self.waiting.is_set():
                return False
            print(f"fixture request held {time():.3f}", flush=True)
            self.waiting.set()
            return True

    def open(self):
        with self.lock:
            if not self.waiting.is_set() or self.release.is_set():
                return False
            print(f"fixture gate released {time():.3f}", flush=True)
            self.release.set()
            return True


class TLSFixtureServer(ThreadingHTTPServer):
    def __init__(self, context):
        self.context = context
        self.gate = HeldResponse()
        super().__init__((HOST, PORT), Handler)

    def process_request_thread(self, request, client_address):
        request.settimeout(8)
        try:
            secured = self.context.wrap_socket(request, server_side=True)
        except OSError:
            self.shutdown_request(request)
            return
        super().process_request_thread(secured, client_address)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        # Do not retain raw request lines or headers.
        pass

    def gate_request(self):
        return (
            getattr(self.server, "gate", None) is not None
            and self.headers.get("Host") == f"{HOST}:{PORT}"
            and not any(name in self.headers for name in (
                "Authorization", "Cookie", "Range", "Proxy-Authorization"
            ))
        )

    def do_POST(self):
        if self.path != "/release-held" or not self.gate_request():
            self.send_error(404)
            return
        gate = self.server.gate
        if not gate.open():
            self.send_error(409)
            return
        self.send_response(204)
        self.send_header("Cache-Control", "no-store")
        self.end_headers()

    def do_GET(self):
        if self.path == "/held-ready" and self.gate_request():
            self.send_response(204 if self.server.gate.waiting.is_set() else 409)
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return
        if self.path == "/held" and self.gate_request():
            reply = fixture_reply("/normal", self.headers)
            if reply.status == 200:
                gate = self.server.gate
                if not gate.claim():
                    self.send_error(409)
                    return
                if not gate.release.wait(timeout=45):
                    self.send_error(504)
                    return
            self.send_fixture_reply(reply, "held")
            return
        if self.headers.get("Host") != f"{HOST}:{PORT}":
            reply = Reply(400)
        else:
            reply = fixture_reply(self.path, self.headers)
        route = self.path if self.path in {"/normal", "/slow"} else "other"
        self.send_fixture_reply(reply, route)

    def send_fixture_reply(self, reply, route):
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
    parser = argparse.ArgumentParser()
    parser.add_argument("--tls", nargs=2, metavar=("LEAF_CHAIN", "LEAF_KEY"))
    args = parser.parse_args()
    if args.tls:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(*args.tls)
        fixture = TLSFixtureServer(context)
    else:
        fixture = ThreadingHTTPServer((HOST, PORT), Handler)
    with fixture as server:
        print(f"Synthetic iOS fixture on {HOST}:{PORT}", flush=True)
        server.serve_forever()
