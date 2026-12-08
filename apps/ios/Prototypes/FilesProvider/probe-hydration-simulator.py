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
LAUNCH_TIMEOUT = 30
REGISTRATION_TIMEOUT = 30
COMBINED_TIMEOUT = 85
LOG_TIMEOUT = 45


def simulator(*args, timeout=8):
    return subprocess.run(
        ["xcrun", "simctl", *args], capture_output=True, text=True, timeout=timeout, check=True
    ).stdout


def simulator_error(evidence, stage, error):
    (evidence / f"hydration-{stage}-error.txt").write_text(str(error) + "\n", encoding="utf-8")
    return "command-timeout" if isinstance(error, subprocess.TimeoutExpired) else "command-failed"


def read_receipt(cache, name, evidence, filename, allowed):
    try:
        outcome = (cache / name).read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        return None
    except (OSError, UnicodeError) as error:
        (evidence / f"{filename}.error").write_text(str(error) + "\n", encoding="utf-8")
        return "unreadable-receipt"
    (evidence / filename).write_text(outcome + "\n", encoding="utf-8")
    if outcome in allowed:
        return outcome
    return "failed" if outcome.startswith(("failed ", "REGISTRATION_FAILED ")) else "invalid-receipt"


def observe_host(device, evidence, run, registration_only, outcomes):
    suffix = ["--raiun-files-fixture-registration"] if registration_only else [
        "--raiun-files-fixture-combined", run
    ]
    try:
        simulator("launch", device, BUNDLE, *suffix, timeout=LAUNCH_TIMEOUT)
        outcomes["launch"] = "completed"
    except (subprocess.SubprocessError, OSError) as error:
        # Launch may have reached the device before the wrapper timed out.
        outcomes["launch"] = simulator_error(evidence, "launch", error)

    try:
        container = Path(simulator("get_app_container", device, BUNDLE, "data", timeout=15).strip())
        if not container.is_absolute():
            outcomes["receiptCollection"] = "invalid-container"
            return
    except (subprocess.SubprocessError, OSError) as error:
        outcomes["receiptCollection"] = simulator_error(evidence, "container", error)
        return

    cache = container / "Library" / "Caches"
    targets = [
        ("registration", "raiun-files-fixture-registration.txt", "registration-receipt.txt",
         {"REGISTERED_AND_REMOVED"}),
    ]
    if not registration_only:
        targets += [
            ("managerRequest", f"raiun-files-fixture-hydration-manager-{run}.txt",
             "hydration-manager-receipt.txt",
             {"completed", "request-timeout", "skipped-registration-failure"}),
            ("cleanup", f"raiun-files-fixture-hydration-cleanup-{run}.txt",
             "hydration-cleanup-receipt.txt", {"domain-absent"}),
        ]

    deadline = time.monotonic() + (REGISTRATION_TIMEOUT if registration_only else COMBINED_TIMEOUT)
    while time.monotonic() < deadline:
        for stage, source, destination, allowed in targets:
            if outcomes[stage] == "unobserved":
                outcome = read_receipt(cache, source, evidence, destination, allowed)
                if outcome is not None:
                    outcomes[stage] = outcome
                    if stage == "registration":
                        write_phase(
                            evidence, "registration", "success"
                            if outcome == "REGISTERED_AND_REMOVED" else "failure"
                        )
        if all(outcomes[stage] != "unobserved" for stage, *_ in targets):
            outcomes["receiptCollection"] = "complete"
            return
        time.sleep(min(0.5, max(0, deadline - time.monotonic())))
    outcomes["receiptCollection"] = "receipt-timeout"


def write_phase(evidence, name, value):
    (evidence / f"{name}-phase.txt").write_text(value + "\n", encoding="utf-8")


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


def run_probe(device, evidence, registration_only=False, skip_provider_log=False):
    run = str(uuid.uuid4())
    outcomes = {
        "run": run, "launch": "unobserved", "receiptCollection": "unobserved",
        "registration": "unobserved", "managerRequest": "unobserved",
        "fetchEntered": False, "verifiedStaging": False,
        "cleanup": "unobserved", "observation": "skipped",
    }
    write_phase(evidence, "registration", "interrupted")
    write_phase(evidence, "hydration", "skipped" if registration_only else "interrupted")
    observe_host(device, evidence, run, registration_only, outcomes)

    registered = outcomes["registration"] == "REGISTERED_AND_REMOVED"
    write_phase(evidence, "registration", "success" if registered else "failure")
    passed = registered
    if not registration_only:
        if outcomes["cleanup"] == "domain-absent" and not skip_provider_log:
            observation, entered, staged = extension_observation(device, evidence, run)
            outcomes.update(observation=observation, fetchEntered=entered, verifiedStaging=staged)
        elif outcomes["cleanup"] != "domain-absent":
            outcomes["observation"] = "skipped-cleanup-unverified"
        lifecycle = (
            registered and outcomes["managerRequest"] == "completed"
            and outcomes["cleanup"] == "domain-absent"
        )
        passed = lifecycle and outcomes["verifiedStaging"]
        if passed:
            phase = "success"
        elif lifecycle and skip_provider_log:
            phase = "unverified"
        else:
            phase = "failure"
        write_phase(evidence, "hydration", phase)

    report = json.dumps(outcomes, indent=2) + "\n"
    (evidence / "hydration-outcomes.json").write_text(report, encoding="utf-8")
    print(report, end="")
    return passed



def observe_ui_opt_in(device, evidence):
    # One invocation on a fresh disposable simulator, matching FilesFixtureOptInTests.
    run = "83efc813-88af-412c-be90-798e0bcb8109"
    outcomes = {
        "managerRequest": "unobserved", "cleanup": "unobserved",
        "observation": "skipped-cleanup-unverified", "fetchEntered": False, "verifiedStaging": False,
    }
    try:
        try:
            value = simulator("get_app_container", device, BUNDLE, "data", timeout=15)
        except subprocess.TimeoutExpired:
            # XCTest can leave the host briefly busy. This query has no side effect.
            value = simulator("get_app_container", device, BUNDLE, "data", timeout=25)
        container = Path(value.strip())
        if not container.is_absolute():
            outcomes["receiptCollection"] = "invalid-container"
        else:
            cache = container / "Library" / "Caches"
            for stage, key, allowed in (
                ("manager", "managerRequest", {"completed", "request-timeout"}),
                ("cleanup", "cleanup", {"domain-absent"}),
            ):
                receipt = f"raiun-files-fixture-hydration-{stage}-{run}.txt"
                status = read_receipt(cache, receipt, evidence, f"opt-in-{stage}-receipt.txt", allowed)
                if status is not None:
                    outcomes[key] = status
    except (subprocess.SubprocessError, OSError) as error:
        outcomes["receiptCollection"] = simulator_error(evidence, "opt-in-container", error)

    if outcomes["cleanup"] == "domain-absent":
        observed, entered, staged = extension_observation(device, evidence, run)
        outcomes.update(observation=observed, fetchEntered=entered, verifiedStaging=staged)

    report = json.dumps(outcomes, indent=2) + "\n"
    (evidence / "opt-in-hydration-outcomes.json").write_text(report, encoding="utf-8")
    print(report, end="")
    return outcomes["managerRequest"] == "completed" and outcomes["verifiedStaging"]

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("device", type=uuid.UUID, help="UUID of a fresh, booted disposable simulator")
    parser.add_argument("evidence", type=Path, help="Directory for synthetic logs and outcomes")
    parser.add_argument("--registration-only", action="store_true")
    parser.add_argument("--skip-provider-log", action="store_true")
    parser.add_argument("--observe-ui-opt-in", action="store_true")
    args = parser.parse_args()
    args.evidence.mkdir(parents=True, exist_ok=True)
    if args.observe_ui_opt_in:
        raise SystemExit(0 if observe_ui_opt_in(str(args.device).upper(), args.evidence) else 1)
    raise SystemExit(0 if run_probe(
        str(args.device).upper(), args.evidence, args.registration_only, args.skip_provider_log
    ) else 1)
