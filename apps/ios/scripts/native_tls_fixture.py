"""Synthetic TLS fixture for a task-owned iOS Simulator."""
import argparse
from contextlib import ExitStack
import hashlib
import http.server
import json
from pathlib import Path
import secrets
import socket
import socketserver
import ssl
import subprocess
import threading


VERSIONS = {"1.2": ssl.TLSVersion.TLSv1_2, "1.3": ssl.TLSVersion.TLSv1_3}


def openssl(directory, *args, executable):
    subprocess.run(
        [executable, *args], cwd=directory, check=True, capture_output=True,
        timeout=15,
    )


def generate(keys, resources, executable):
    def run(*args):
        openssl(keys, *args, executable=executable)

    for root in ("trusted", "untrusted"):
        (keys / f"{root}.cnf").write_text(
            "[req]\nprompt = no\ndistinguished_name = subject\nx509_extensions = ca\n"
            f"[subject]\nCN = Raiun disposable {root} root\n"
            "[ca]\nbasicConstraints = critical, CA:TRUE, pathlen:0\n"
            "keyUsage = critical, keyCertSign, cRLSign\nsubjectKeyIdentifier = hash\n"
        )
        run(
            "req", "-x509", "-new", "-newkey", "ec", "-pkeyopt",
            "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", f"{root}.key",
            "-out", f"{root}.pem", "-config", f"{root}.cnf", "-days", "2", "-sha256",
        )
    for name, root, purpose in (
        ("origin", "trusted", "serverAuth"),
        ("untrusted-origin", "untrusted", "serverAuth"),
        ("client", "trusted", "clientAuth"),
    ):
        common_name = "localhost" if purpose == "serverAuth" else "Raiun disposable client"
        (keys / f"{name}.ext").write_text(
            f"basicConstraints = critical, CA:FALSE\n"
            f"keyUsage = critical, digitalSignature\nextendedKeyUsage = {purpose}\n"
            "subjectKeyIdentifier = hash\nauthorityKeyIdentifier = keyid:always\n"
            + ("subjectAltName = DNS:localhost\n" if purpose == "serverAuth" else "")
        )
        run(
            "req", "-new", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
            "-nodes", "-keyout", f"{name}.key", "-out", f"{name}.csr",
            "-subj", f"/CN={common_name}",
        )
        run(
            "x509", "-req", "-in", f"{name}.csr", "-out", f"{name}.pem",
            "-CA", f"{root}.pem", "-CAkey", f"{root}.key",
            "-set_serial", f"0x{secrets.token_hex(16)}", "-days", "2", "-sha256",
            "-extfile", f"{name}.ext",
        )

    passphrase = secrets.token_urlsafe(32)
    (keys / "client-passphrase").write_text(passphrase + "\n")
    run(
        "pkcs12", "-export", "-in", "client.pem", "-inkey", "client.key",
        "-out", str(resources / "client.p12"), "-passout", "file:client-passphrase",
    )
    run("x509", "-in", "trusted.pem", "-outform", "DER", "-out", "trusted.cer")
    return passphrase


class TLSListener(http.server.HTTPServer):
    def __init__(self, name, keys, record, family, tls_version, port=0):
        self.name = name
        self.record = record
        self.redirect_to = None
        self.address_family = family
        self.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.tls.minimum_version = self.tls.maximum_version = tls_version
        if tls_version == ssl.TLSVersion.TLSv1_2:
            self.tls.set_ciphers("ECDHE-ECDSA-AES128-GCM-SHA256")
        else:
            self.tls.num_tickets = 0
        self.tls.options |= ssl.OP_NO_TICKET
        leaf = "untrusted-origin" if name == "untrusted" else "origin"
        self.tls.load_cert_chain(keys / f"{leaf}.pem", keys / f"{leaf}.key")
        self.tls.load_verify_locations(keys / "trusted.pem")
        self.tls.verify_mode = ssl.CERT_NONE if name == "plain" else ssl.CERT_OPTIONAL

        # CPython's test hook observes failed handshakes as well as completed
        # ones. Without it an early TLS error cannot prove no certificate arrived.
        if not hasattr(self.tls, "_msg_callback"):
            raise RuntimeError("Use a CPython build with the TLS message callback")
        self.tls._msg_callback = self.observe_handshake
        address = "::1" if family == socket.AF_INET6 else "127.0.0.1"
        super().__init__((address, port), Handler)

    def server_bind(self):
        if self.address_family == socket.AF_INET6:
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        # This fixture already knows its canonical TLS name. Avoid a reverse lookup at startup.
        socketserver.TCPServer.server_bind(self)
        self.server_name = "localhost"
        self.server_port = self.server_address[1]

    @property
    def url(self):
        return f"https://localhost:{self.server_port}/"

    def observe_handshake(self, _sock, direction, _version, content_type, message_type, data):
        if content_type != 22:
            return
        phase = {
            ("read", 1): "client_hello",
            ("write", 2): "server_hello",
            ("write", 11): "server_certificate",
            ("write", 13): "certificate_request",
        }.get((direction, message_type))
        if phase == "certificate_request" and self.tls.maximum_version == ssl.TLSVersion.TLSv1_2:
            # TLS 1.2 certificate types and signature algorithms are length-prefixed.
            # The final vector contains the advertised CA names. Keep their data private.
            algorithm_offset = 5 + data[4] if len(data) >= 5 else len(data)
            algorithm_length = int.from_bytes(data[algorithm_offset:algorithm_offset + 2], "big")
            authority_offset = algorithm_offset + 2 + algorithm_length
            if authority_offset + 2 > len(data):
                self.record(self.name, "certificate_request_decode_error")
            else:
                authority_length = int.from_bytes(data[authority_offset:authority_offset + 2], "big")
                if authority_length == len(data) - authority_offset - 2:
                    self.record(self.name, phase, authorities_advertised=authority_length != 0)
                else:
                    self.record(self.name, "certificate_request_decode_error")
        elif phase is not None:
            self.record(self.name, phase)
        if direction == "read" and message_type == 25:
            # A compressed Certificate is treated as potentially disclosing an
            # identity even if it later fails server-side parsing.
            if len(data) <= 12 or int.from_bytes(data[9:12], "big") != len(data) - 12:
                self.record(self.name, "certificate_decode_error")
            else:
                self.record(self.name, "certificate_message", nonempty=True, compressed=True)
        if direction == "read" and message_type == 11:
            # TLS 1.3 prefixes the certificate list with the request context.
            list_offset = 4
            if self.tls.maximum_version == ssl.TLSVersion.TLSv1_3:
                list_offset = 5 + data[4] if len(data) >= 5 else len(data)
            list_start = list_offset + 3
            if (len(data) < list_start
                    or int.from_bytes(data[list_offset:list_start], "big") != len(data) - list_start):
                self.record(self.name, "certificate_decode_error")
            else:
                self.record(self.name, "certificate_message", nonempty=len(data) > list_start)

    def get_request(self):
        connection, address = super().get_request()
        connection.settimeout(4)
        self.record(self.name, "connection")
        try:
            return self.tls.wrap_socket(connection, server_side=True), address
        except OSError as error:
            connection.close()
            self.record(self.name, "handshake_failed", reason=getattr(error, "reason", None))
            raise


class Handler(http.server.BaseHTTPRequestHandler):
    def do_HEAD(self):
        self.reply()

    def do_GET(self):
        self.reply()

    def reply(self):
        certificate = self.connection.getpeercert(binary_form=True)
        browsing = self.command == "GET" and self.path == "/graph/v1.0/me/drives"
        download = self.command == "GET" and self.path == "/dav/spaces/root$space/fixture.txt"
        body = b'{"value":[]}' if browsing else (b"fixture-content" if download else b"")
        self.server.record(
            self.server.name, "request", method=self.command, path=self.path,
            fingerprint=hashlib.sha256(certificate).hexdigest() if certificate else None,
            reused=self.connection.session_reused, version=self.connection.version(),
            has_authorization=self.headers.get("Authorization") is not None,
            has_expected_version=self.headers.get("If-Match") == '"fixture-v1"',
        )
        self.send_response(302 if self.server.redirect_to else 200)
        if self.server.redirect_to:
            self.send_header("Location", self.server.redirect_to)
        if download:
            self.send_header("ETag", '"fixture-v1"')
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        if body:
            self.wfile.write(body)

    def log_message(self, *_args):
        pass


def serve(keys, resources, executable, tls_version):
    keys.mkdir(mode=0o700)
    resources = resources.resolve()
    passphrase = generate(keys, resources, executable)
    print("fixture generated synthetic identities", flush=True)
    events = keys / "events.jsonl"
    lock = threading.Lock()

    def record(listener, event, **details):
        with lock, events.open("a") as stream:
            stream.write(json.dumps({"listener": listener, "event": event, **details}) + "\n")

    with ExitStack() as stack:
        listeners = []
        routes = {}
        for name in ("origin", "plain", "redirect", "alternate", "untrusted"):
            v4 = stack.enter_context(TLSListener(name, keys, record, socket.AF_INET, tls_version))
            print(f"fixture bound IPv4 {name}", flush=True)
            v6 = stack.enter_context(
                TLSListener(name, keys, record, socket.AF_INET6, tls_version, v4.server_port)
            )
            print(f"fixture bound IPv6 {name}", flush=True)
            listeners.extend((v4, v6))
            routes[name] = v4.url
        for listener in listeners:
            if listener.name == "redirect":
                listener.redirect_to = routes["alternate"]
            threading.Thread(target=listener.serve_forever, daemon=True).start()
        (resources / "fixture.json").write_text(json.dumps({
            "origin": routes["origin"], "plain": routes["plain"],
            "redirect": routes["redirect"],
            "untrusted": routes["untrusted"],
            "passphrase": passphrase,
        }))
        print("fixture ready", flush=True)
        threading.Event().wait(900)
        for listener in listeners:
            listener.shutdown()


def verify(keys, tls_version):
    expected = hashlib.sha256(
        ssl.PEM_cert_to_DER_cert((keys / "client.pem").read_text())
    ).hexdigest()
    events = [json.loads(line) for line in (keys / "events.jsonl").read_text().splitlines()]

    def select(listener, event):
        return [e for e in events if e["listener"] == listener and e["event"] == event]

    def require(condition, message):
        if not condition:
            raise RuntimeError(message)

    def requests(listener):
        return [(e["method"], e["path"], e["fingerprint"], e["reused"])
                for e in select(listener, "request")]

    require(requests("origin") == [
        ("HEAD", "/", expected, False), ("GET", "/", None, False),
        ("GET", "/graph/v1.0/me/drives", expected, False),
        ("GET", "/dav/spaces/root$space/fixture.txt", expected, False),
    ], "Expected the selected identity only on the probe and authorized file reads")
    require([e["has_authorization"] for e in select("origin", "request")]
            == [False, False, True, True],
            "Expected HTTP authentication only on the authorized file reads")
    require([e["has_expected_version"] for e in select("origin", "request")]
            == [False, False, False, True],
            "Expected a version condition only on the selected file download")
    require([e["nonempty"] for e in select("origin", "certificate_message")]
            == [True, False, True, True],
            "Expected a nonempty client Certificate on the probe and authorized file reads")
    require(requests("plain") == [("HEAD", "/", None, False)]
            and not select("plain", "certificate_request")
            and not select("plain", "certificate_message"),
            "The plain HTTPS control must neither request nor receive a client certificate")
    require(requests("redirect") == [
        ("HEAD", "/", expected, False), ("GET", "/graph/v1.0/me/drives", expected, False),
    ], "Expected both requests to stop at the redirecting origin")
    require(not any(e["listener"] == "alternate" for e in events),
            "The alternate-port listener received a connection")
    untrusted_count = len(select("untrusted", "connection"))
    require(untrusted_count > 0
            and len(select("untrusted", "handshake_failed")) == untrusted_count
            and not requests("untrusted")
            and not any(e["nonempty"] for e in select("untrusted", "certificate_message")),
            "Expected every untrusted handshake to fail without a nonempty client Certificate")
    require(all(e["version"] == f"TLSv{tls_version}" for e in events if e["event"] == "request"),
            "A request negotiated a different TLS version")
    require(not any(e["event"] == "certificate_decode_error" for e in events),
            "The TLS Certificate observer did not parse the handshake")
    print("TLS server evidence passed")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subcommands = parser.add_subparsers(dest="command", required=True)
    listener = subcommands.add_parser("serve")
    listener.add_argument("keys", type=Path)
    listener.add_argument("resources", type=Path)
    listener.add_argument("--openssl", default="openssl")
    listener.add_argument("--tls-version", choices=VERSIONS, default="1.2")
    checker = subcommands.add_parser("verify")
    checker.add_argument("keys", type=Path)
    checker.add_argument("--tls-version", choices=VERSIONS, default="1.2")
    args = parser.parse_args()
    if args.command == "serve":
        try:
            serve(args.keys.resolve(), args.resources, args.openssl, VERSIONS[args.tls_version])
        except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
            reason = error.errno if isinstance(error, OSError) else None
            print(f"fixture startup error {type(error).__name__} {reason}", flush=True)
            raise SystemExit(1)
    else:
        verify(args.keys, args.tls_version)


if __name__ == "__main__":
    main()
