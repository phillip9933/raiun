#!/usr/bin/env python3
"""Observe three independent outcomes from the synthetic File Provider fixture."""

import argparse
from datetime import datetime
import json
from pathlib import Path
import subprocess
import time
import uuid


BUNDLE = "local.raiun.rehearsal.files.dec09"
FETCH_ENTERED = "FIXTURE_FETCH_ENTERED_V1"
STAGED_MATCH = "FIXTURE_STAGED_BYTES_MATCHED_V1"
MANAGER_TIMEOUT = 30
REGISTERED_OBSERVATION_SECONDS = 12
CLEANUP_TIMEOUT = 20
LOG_TIMEOUT = 45


def simulator(*args, timeout=8):
    return subprocess.run(
        ["xcrun", "simctl", *args], capture_output=True, text=True, timeout=timeout, check=True
    ).stdout


def receipt_for_stage(device, evidence, run, stage, timeout):
    start = time.monotonic()
    flag = "--raiun-files-fixture-hydration"
    if stage == "cleanup":
        flag += "-cleanup"
    expected = "completed" if stage == "manager" else "domain-absent"
    try:
        simulator("launch", "--terminate-running-process", device, BUNDLE, flag, run)
        container = Path(simulator("get_app_container", device, BUNDLE, "data").strip())
        if not container.is_absolute():
            return "invalid-container"
        receipt = (
            container / "Library" / "Caches" / f"raiun-files-fixture-hydration-{stage}-{run}.txt"
        )
        while time.monotonic() < start + timeout:
            try:
                outcome = receipt.read_text(encoding="utf-8").strip()
            except FileNotFoundError:
                time.sleep(0.5)
                continue
            (evidence / f"hydration-{stage}-receipt.txt").write_text(outcome + "\n", encoding="utf-8")
            if outcome == expected:
                return expected
            if outcome.startswith("failed "):
                return "failed"
            return "invalid-receipt"
        return "receipt-timeout"
    except (subprocess.SubprocessError, OSError, UnicodeError) as error:
        (evidence / f"hydration-{stage}-error.txt").write_text(str(error) + "\n", encoding="utf-8")
        return "command-timeout" if isinstance(error, subprocess.TimeoutExpired) else "command-failed"


def extension_observation(device, evidence, run):
    begin = f"FIXTURE_HYDRATION_BEGIN_V2 {run}"
    end = f"FIXTURE_HYDRATION_END_V2 {run}"
    predicate = (
        f'subsystem == "{BUNDLE}" AND category == "synthetic-hydration" AND ('
        f'(process == "FilesFixture" AND eventMessage IN {{"{begin}", "{end}"}}) OR '
        '(process == "FilesFixtureProvider" AND '
        f'eventMessage IN {{"{FETCH_ENTERED}", "{STAGED_MATCH}"}}))'
    )
    try:
        raw = simulator(
            "spawn", device, "log", "show", "--last", "5m", "--style", "json",
            "--predicate", predicate, timeout=LOG_TIMEOUT,
        )
    except (subprocess.SubprocessError, OSError) as error:
        (evidence / "hydration-extension-log-error.txt").write_text(str(error) + "\n", encoding="utf-8")
        status = "log-timeout" if isinstance(error, subprocess.TimeoutExpired) else "log-command-failed"
        return status, False, False

    (evidence / "hydration-extension-events.json").write_text(raw, encoding="utf-8")
    try:
        events = json.loads(raw)
        return matching_observation(events, begin, end)
    except (TypeError, KeyError, ValueError):
        return "invalid-log", False, False


def matching_observation(events, begin, end):
    if not isinstance(events, list):
        raise ValueError("Expected the unified log JSON array.")
    names = {begin, end, FETCH_ENTERED, STAGED_MATCH}
    entries = []
    for event in events:
        if not isinstance(event, dict):
            raise ValueError("Expected a unified log event object.")
        name = event.get("eventMessage")
        if name in names:
            timestamp = datetime.fromisoformat(event["timestamp"])
            if timestamp.tzinfo is None:
                raise ValueError("Expected a log timestamp with timezone.")
            entries.append((timestamp, name))

    starts = [timestamp for timestamp, name in entries if name == begin]
    stops = [timestamp for timestamp, name in entries if name == end]
    if len(starts) != 1 or len(stops) != 1 or starts[0] >= stops[0]:
        return "unverified-window", False, False
    in_window = [
        (timestamp, name) for timestamp, name in entries if starts[0] < timestamp < stops[0]
    ]
    fetches = [timestamp for timestamp, name in in_window if name == FETCH_ENTERED]
    matches = [timestamp for timestamp, name in in_window if name == STAGED_MATCH]
    verified = bool(fetches and matches and min(fetches) < max(matches))
    return ("verified" if verified else "not-observed"), bool(fetches), verified


def run_probe(device, evidence):
    run = str(uuid.uuid4())
    manager = "unobserved"
    try:
        manager = receipt_for_stage(device, evidence, run, "manager", MANAGER_TIMEOUT)
        if manager == "completed":
            # Manager completion can precede extension work. Keep it registered.
            time.sleep(REGISTERED_OBSERVATION_SECONDS)
    finally:
        cleanup = receipt_for_stage(device, evidence, run, "cleanup", CLEANUP_TIMEOUT)

    # Unified logging is evidence only. A stalled query cannot prevent domain cleanup.
    observation, entered, staged = extension_observation(device, evidence, run)
    outcomes = {
        "run": run,
        "managerRequest": manager,
        "fetchEntered": entered,
        "verifiedStaging": staged,
        "cleanup": cleanup,
        "observation": observation,
    }
    report = json.dumps(outcomes, indent=2) + "\n"
    (evidence / "hydration-outcomes.json").write_text(report, encoding="utf-8")
    print(report, end="")
    return manager == "completed" and observation == "verified" and cleanup == "domain-absent"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("device", type=uuid.UUID, help="UUID of a fresh, booted disposable simulator")
    parser.add_argument("evidence", type=Path, help="Directory for synthetic logs and outcomes")
    args = parser.parse_args()
    args.evidence.mkdir(parents=True, exist_ok=True)
    raise SystemExit(0 if run_probe(str(args.device).upper(), args.evidence) else 1)
