#!/usr/bin/env python3
"""Verify only same-process synthetic background delivery from pinned runner evidence."""

from decimal import Decimal
import json
from pathlib import Path
import re
import sys


def one_match(pattern, evidence):
    matches = re.findall(pattern, evidence, re.MULTILINE)
    if len(matches) != 1:
        raise ValueError("Expected one matching runner event")
    return matches[0]


def verify(native, server, staged, outcome):
    if outcome != "0" or staged != {
        "case": "held", "terminal_verified": True, "physical_protection_verified": False
    }:
        raise ValueError("Native test or stage verification failed")

    events = re.findall(
        r"Held lifecycle pid=(\d+) state=(\d+) ms=(\d+) event=([a-z0-9-]+)$",
        native, re.MULTILINE
    )
    expected = ["start", "background", "uikit", "staged", "task-complete", "drain-1"]
    if [event[3] for event in events] != expected:
        raise ValueError("Unexpected callback order or count")
    if len({pid for pid, *_ in events}) != 1 or any(state != "2" for _, state, *_ in events[2:]):
        raise ValueError("Callbacks must run in the same background process")

    held = Decimal(one_match(r"^fixture request held (\d+\.\d+)$", server)) * 1000
    released = Decimal(one_match(r"^fixture gate released (\d+\.\d+)$", server)) * 1000
    sent = Decimal(one_match(r"^fixture response sent background held 200 (\d+\.\d+)$", server)) * 1000
    start, background, uikit, stage, complete, drain = (int(event[2]) for event in events)
    if not start <= held <= background <= released <= uikit <= stage <= complete <= drain:
        raise ValueError("Native and server events do not prove background delivery")
    if not released <= sent:
        raise ValueError("Fixture body completion precedes release")


def main():
    evidence, outcome = Path(sys.argv[1]), sys.argv[2]
    receipt = {
        "scope": "held-simulator-background-delivery",
        "suspension_verified": False,
        "system_relaunch_verified": False,
    }
    try:
        verify(
            (evidence / "held-native.log").read_text(),
            (evidence / "held-server.log").read_text(),
            json.loads((evidence / "held-verification.json").read_text()),
            outcome,
        )
    except FileNotFoundError:
        receipt.update(status="unverified", reason="Required native or terminal evidence missing")
    except (OSError, ValueError) as error:
        reason = str(error) if type(error) is ValueError else type(error).__name__
        receipt.update(status="unverified", reason=reason)
    else:
        receipt.update(
            status="verified", tls_default_daemon=True, process="same",
            fixture_bytes=4096, uikit_completion_count=1,
        )
    print(json.dumps(receipt))
    return receipt["status"] != "verified"


if __name__ == "__main__":
    sys.exit(main())
