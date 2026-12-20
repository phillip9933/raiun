"""Serve known synthetic PUTs on a disposable simulator's loopback interface."""
import argparse
import http.server
import json
from pathlib import Path
import ssl

from native_tls_fixture import generate


UPLOADS = {
    "/dav/spaces/sync/empty.bin": (b"", "If-None-Match", "*", 201),
    "/dav/spaces/sync/empty-replacement.bin": (b"", "If-Match", '"original"', 204),
    "/dav/spaces/sync/body.bin": (b"Raiun synthetic sync bytes\n", "If-Match", '"original"', 204),
}


class SyncFixtureServer(http.server.HTTPServer):
    def __init__(self, context, receipt):
        self.context = context
        self.receipt = receipt
        super().__init__(("127.0.0.1", 0), Handler)

    def get_request(self):
        connection, address = super().get_request()
        connection.settimeout(4)
        try:
            return self.context.wrap_socket(connection, server_side=True), address
        except OSError:
            connection.close()
            raise


class Handler(http.server.BaseHTTPRequestHandler):
    def do_PUT(self):
        expected = UPLOADS.get(self.path)
        if expected is None:
            self.send_error(404)
            return
        content, header, value, status = expected
        try:
            valid = (
                self.headers.get_all("Content-Length") == [str(len(content))]
                and self.headers.get_all(header) == [value]
                and self.headers.get("Transfer-Encoding") is None
                and self.headers.get("Authorization") == "Bearer raiun-simulator-fixture"
                and self.rfile.read(len(content)) == content
            )
        except OSError:
            valid = False
        with self.server.receipt.open("a") as evidence:
            evidence.write(json.dumps({
                "fixture": self.path.rsplit("/", 1)[1],
                "bytes": len(content),
                "accepted": valid,
            }) + "\n")
        self.send_response(status if valid else 400)
        self.send_header("Content-Length", "0")
        self.send_header("Connection", "close")
        self.end_headers()

    def log_message(self, *_args):
        pass


def serve(work, resources, executable):
    keys = work / "keys"
    keys.mkdir(mode=0o700)
    generate(keys, keys, executable)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(keys / "origin.pem", keys / "origin.key")
    with SyncFixtureServer(context, work / "put.jsonl") as server:
        (resources / "sync.json").write_text(
            json.dumps({"port": server.server_port}) + "\n")
        print("fixture ready", flush=True)
        server.serve_forever()


def verify(work):
    receipt = work / "put.jsonl"
    if not receipt.is_file():
        raise SystemExit("The simulator fixture received no PUT requests")
    received = [json.loads(line) for line in receipt.read_text().splitlines()]
    expected = [
        {"fixture": path.rsplit("/", 1)[1], "bytes": len(value[0]), "accepted": True}
        for path, value in UPLOADS.items()
    ]
    if sorted(received, key=lambda row: row["fixture"]) != sorted(
        expected, key=lambda row: row["fixture"]
    ):
        raise SystemExit("Expected exactly one accepted PUT for each synthetic file")
    print("Verified the empty create, empty replacement and nonempty replacement")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("work", type=Path)
    parser.add_argument("--resources", type=Path)
    parser.add_argument("--openssl")
    args = parser.parse_args()
    if args.resources:
        serve(args.work, args.resources, args.openssl)
    else:
        verify(args.work)
