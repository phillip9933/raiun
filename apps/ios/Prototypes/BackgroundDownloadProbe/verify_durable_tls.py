#!/usr/bin/env python3
"""Export server arrival, native completion and stage checks independently."""

import json
from pathlib import Path
import re
import sys

from verify_container import verify


def report(server, native, stage_verified, test_exit):
    started = re.findall(r"^fixture response start background /normal (\d+) ", server, re.MULTILINE)
    sent = re.findall(r"^fixture response sent background /normal (\d+) ", server, re.MULTILINE)
    callbacks = native.count("Durable TLS control received a download callback.")
    terminal = re.findall(r"Durable TLS control terminal active=(true|false) transport=(success|failure)",
                          native)
    errors = re.findall(r"Fixture transport background (top|underlying): ([A-Za-z0-9]+ -?\d+)\s*$",
                        native, re.MULTILINE)
    verified = (test_exit == "0" and started == sent == ["200"] and callbacks == 1
                and terminal == [("true", "success")] and stage_verified)
    return {
        "scope": "active-simulator-durable-tls-normal",
        "status": "verified" if verified else "unverified",
        "server_request_http_statuses": started,
        "server_body_sent_http_statuses": sent,
        "download_callback_count": callbacks,
        "terminal_callbacks": [{"active": active == "true", "transport": result}
                               for active, result in terminal],
        "transport_errors": [{"level": level, "domain_and_code": error} for level, error in errors],
        "stage_verified": stage_verified,
        "stage_verified_bytes": 4096 if stage_verified else 0,
    }


def evidence_text(path):
    return path.read_text() if path.is_file() else ""


def main():
    evidence, container, test_exit = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
    try:
        stage_verified = verify(
            container / "Library/Application Support/IsolatedBackgroundDownloadProbe", "tlsNormal"
        )
    except (OSError, ValueError, TypeError, AttributeError):
        stage_verified = False
    result = report(
        evidence_text(evidence / "local-tls-server.log"),
        evidence_text(evidence / "local-tls-native.log"),
        stage_verified, test_exit,
    )
    print(json.dumps(result))
    return result["status"] != "verified"


if __name__ == "__main__":
    sys.exit(main())
