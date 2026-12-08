#!/usr/bin/env python3
"""Observe the synthetic manager request, provider staging, and cleanup separately."""

import argparse
import json
import subprocess
import time
import uuid
from pathlib import Path


BUNDLE = "local.raiun.rehearsal.files.dec09"
PREDICATES = {
    "host": (
        f'subsystem == "{BUNDLE}" AND category == "synthetic-hydration" '
        'AND process == "FilesFixture"'
    ),
    "provider": (
        f'subsystem == "{BUNDLE}" AND category == "synthetic-hydration" '
        'AND process == "FilesFixtureProvider"'
    ),
}
REQUEST_SUCCESS = "FIXTURE_MANAGER_REQUEST_COMPLETED_V1"
REQUEST_FAILURE = "FIXTURE_MANAGER_REQUEST_FAILED_V1"
FETCH_ENTERED = "FIXTURE_FETCH_ENTERED_V1"
STAGED_MATCH = "FIXTURE_STAGED_BYTES_MATCHED_V1"
CLEANUP_SUCCESS = "FIXTURE_HYDRATION_DOMAIN_ABSENT_V1"
CLEANUP_FAILURE = "FIXTURE_HYDRATION_CLEANUP_FAILED_V1"
MARKERS = (
    REQUEST_SUCCESS, REQUEST_FAILURE, FETCH_ENTERED, STAGED_MATCH,
    CLEANUP_SUCCESS, CLEANUP_FAILURE,
)


def simulator(*args, timeout=6):
    return subprocess.run(
        ["xcrun", "simctl", *args], capture_output=True, text=True, timeout=timeout, check=True
    ).stdout


def logs(device, evidence, filename, process, deadline=None):
    output = simulator(
        "spawn", device, "log", "show", "--last", "5m", "--style", "compact",
        "--predicate", PREDICATES[process], timeout=remaining(deadline),
    )
    (evidence / filename).write_text(output, encoding="utf-8")
    return output


def remaining(deadline):
    return 6 if deadline is None else max(0.05, min(6, deadline - time.monotonic()))


def observe_request(device, evidence, outcomes):
    deadline = time.monotonic() + 30
    simulator("launch", "--terminate-running-process", device, BUNDLE,
              "--raiun-files-fixture-hydration", timeout=remaining(deadline))
    while time.monotonic() < deadline:
        host = logs(device, evidence, "hydration-manager.log", "host", deadline)
        provider = logs(device, evidence, "hydration-extension.log", "provider", deadline)
        outcomes["fetchEntered"] = FETCH_ENTERED in provider
        outcomes["verifiedStaging"] = (
            outcomes["fetchEntered"] and provider.find(FETCH_ENTERED) < provider.find(STAGED_MATCH)
        )
        if REQUEST_FAILURE in host:
            outcomes["managerRequest"] = "failed"
            return
        if REQUEST_SUCCESS in host:
            outcomes["managerRequest"] = "completed"
        if outcomes["managerRequest"] == "completed" and outcomes["verifiedStaging"]:
            return
        time.sleep(max(0, min(1, deadline - time.monotonic())))
    outcomes["observation"] = "deadline"


def cleanup_domain(device, evidence):
    deadline = time.monotonic() + 15
    simulator("launch", "--terminate-running-process", device, BUNDLE,
              "--raiun-files-fixture-hydration-cleanup", timeout=remaining(deadline))
    while time.monotonic() < deadline:
        host = logs(device, evidence, "hydration-cleanup.log", "host", deadline)
        if CLEANUP_FAILURE in host:
            return "failed"
        if CLEANUP_SUCCESS in host:
            return "domain-absent"
        time.sleep(max(0, min(1, deadline - time.monotonic())))
    return "deadline"


def run_probe(device, evidence):
    outcomes = {
        "managerRequest": "unobserved", "fetchEntered": False, "verifiedStaging": False,
        "cleanup": "not-needed", "observation": "finished",
    }
    try:
        for process in PREDICATES:
            before = logs(device, evidence, f"hydration-before-{process}.log", process)
            if any(marker in before for marker in MARKERS):
                raise ValueError("Use a fresh, dedicated simulator with no prior fixture markers.")
        try:
            observe_request(device, evidence, outcomes)
        finally:
            try:
                outcomes["cleanup"] = cleanup_domain(device, evidence)
            except (subprocess.SubprocessError, OSError) as error:
                outcomes["cleanup"] = type(error).__name__
    except (subprocess.SubprocessError, OSError, ValueError) as error:
        outcomes["observation"] = type(error).__name__
        (evidence / "hydration-observer-error.txt").write_text(str(error) + "\n", encoding="utf-8")
    report = json.dumps(outcomes, indent=2) + "\n"
    (evidence / "hydration-outcomes.json").write_text(report, encoding="utf-8")
    print(report, end="")
    return (
        outcomes["observation"] == "finished"
        and outcomes["managerRequest"] == "completed"
        and outcomes["verifiedStaging"]
        and outcomes["cleanup"] == "domain-absent"
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("device", type=uuid.UUID, help="UUID of a fresh, booted disposable simulator")
    parser.add_argument("evidence", type=Path, help="Directory for synthetic logs and outcomes")
    args = parser.parse_args()
    args.evidence.mkdir(parents=True, exist_ok=True)
    raise SystemExit(0 if run_probe(str(args.device).upper(), args.evidence) else 1)
