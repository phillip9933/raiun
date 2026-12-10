#!/usr/bin/env python3
"""Export the active-only local TLS probe result from an isolated Simulator."""

import json
from pathlib import Path
import re
import sys

EXPECTED = {
    "url": "https://127.0.0.1:18765/normal",
    "sha256": "fb44b319a7fba914a1c4ac948ed1c2fb47535d22d29de58131403629c3188a37",
    "expectedBytes": "4096",
    "scope": "active-simulator-local-tls-background-session",
}
TRANSPORT = (
    r"transport (NSURLErrorDomain|NSOSStatusErrorDomain|NSPOSIXErrorDomain|"
    r"NSCocoaErrorDomain|kCFErrorDomainCFNetwork|NSBackgroundSessionErrorDomain|other-domain)"
    r" -?[0-9]{1,20}"
)


def validate(result):
    if not isinstance(result, dict) or any(result.get(k) != v for k, v in EXPECTED.items()):
        raise ValueError("Wrong fixture receipt")
    status = result.get("background")
    if status not in ("verified", "failed"):
        raise ValueError("Missing outcome")
    count = result.get("backgroundVerifiedBytes")
    diagnostic = result.get("backgroundDiagnostic")
    underlying = result.get("underlyingDiagnostic")
    if not isinstance(diagnostic, str) or not isinstance(underlying, str):
        raise ValueError("Missing diagnostic")
    if underlying != "none" and not re.fullmatch(TRANSPORT, underlying):
        raise ValueError("Invalid underlying diagnostic")
    if status == "verified":
        if (count, diagnostic, underlying) != ("4096", "verified", "none"):
            raise ValueError("Unverified success")
    elif count != "0" or (
        diagnostic not in ("response-rejected", "redirect-rejected")
        and not re.fullmatch(TRANSPORT, diagnostic)
    ):
        raise ValueError("Invalid failure")
    return dict(EXPECTED, status=status, verifiedBytes=count, diagnostic=diagnostic,
                underlyingDiagnostic=underlying)


def main():
    container = Path(sys.argv[1])
    path = container / "Library/Application Support/LocalTLSControl/result.json"
    try:
        if not container.is_absolute() or path.is_symlink() or not path.is_file():
            raise ValueError("Receipt unavailable")
        with path.open("rb") as source:
            encoded = source.read(4097)
        if len(encoded) > 4096:
            raise ValueError("Oversize receipt")
        result = validate(json.loads(encoded))
    except (OSError, ValueError, TypeError):
        result = dict(EXPECTED, status="receipt-unavailable")
    print(json.dumps(result))
    return result["status"] != "verified"


if __name__ == "__main__":
    sys.exit(main())
