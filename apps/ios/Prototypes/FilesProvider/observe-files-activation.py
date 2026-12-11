"""Collect only synthetic Files callback stages from one disposable simulator."""

import argparse
from datetime import datetime
import json
import os
from pathlib import Path
import select
import signal
import subprocess
from time import monotonic
from uuid import UUID


SUBSYSTEM = "local.raiun.rehearsal.files.dec09"
RUN = "83efc813-88af-412c-be90-798e0bcb8109"
BEGIN = f"FILES_ACTIVATION_BEGIN_V1 {RUN}"
END = f"FILES_ACTIVATION_END_V1 {RUN}"
HOST_EVENTS = {BEGIN, END}
HOST_SENTINEL_EVENTS = {
    f"FILES_ROOT_SENTINEL_HOST_V1 {stage}": f"root-sentinel-{stage}"
    for stage in (
        "add-entered", "add-returned", "exact-domain-readback",
        "domain-enabled", "domain-disabled",
    )
}
HOST_GROUP_EVENTS = {
    "FILES_DOCUMENT_GROUP_HOST_V1 available": "document-group-host-available",
    "FILES_ROOT_HYDRATION_HOST_V1 request-dispatched": "root-hydration-request-dispatched",
    "FILES_CHILD_URL_METADATA_V1 lookup-start": "child-url-lookup-start",
    "FILES_CHILD_URL_METADATA_V1 lookup-finished": "child-url-lookup-finished",
    "FILES_DOCUMENT_GROUP_HOST_V1 unavailable": "document-group-host-unavailable",
}
PREFIX = "FILES_ACTIVATION_PROVIDER_V1 "
SCOPES = ("root", "sample-folder", "working-set", "trash", "other")
PROVIDER_EVENTS = {
    PREFIX + stage for stage in (
        "init-fixture-domain", "init-other-domain", "invalidated", "root-item-requested",
        "root-item-returned", "root-item-rejected",
        "document-group-provider-available", "document-group-provider-unavailable",
        "root-sentinel-and-sample-folder-submitted",
    )
} | {
    f"{PREFIX}{stage}-{scope}"
    for scope in SCOPES
    for stage in (
        "enumerator-requested", "enumerator-returned", "enumerator-rejected", "items-entered",
        "items-inactive", "items-page-rejected", "items-finished",
        "enumerator-invalidated", "changes-entered", "changes-inactive",
        "changes-anchor-rejected", "changes-finished", "anchor-returned", "anchor-unavailable",
    )
} | {
    f"{PREFIX}items-batch-{scope}-{count}"
    for scope, count in (
        ("root", 1), ("root", 2), ("sample-folder", 1), ("working-set", 2),
        ("working-set", 3), ("trash", 0),
    )
}
ROOT_HYDRATION_EVENTS = (
    "root-hydration-addressability-exact",
    "root-hydration-request-dispatched",
    "FILES_ROOT_HYDRATION_PROVIDER_V1 fetch-entered",
    "FILES_ROOT_HYDRATION_PROVIDER_V1 staged-exact-bytes",
)
HYDRATION_EVENTS = {
    "FIXTURE_FETCH_ENTERED_V1", "FIXTURE_STAGED_BYTES_MATCHED_V1", *ROOT_HYDRATION_EVENTS[2:],
}
MAXIMUM_BYTES = 256 * 1024
MAXIMUM_EVENTS = 256
MAXIMUM_LINE = 16 * 1024
STREAM_TIMEOUT = 11 * 60
STARTUP_GRACE = 0.5
DRAIN_GRACE = 3

HOST_DIAGNOSTICS = HOST_GROUP_EVENTS | HOST_SENTINEL_EVENTS | {
    f"FILES_ROOT_HYDRATION_HOST_V1 {stage}-{state}": f"root-hydration-{stage}-{state}"
    for stage in ("pre-add", "pre-add-recheck")
    for state in ("absent", "present", "ambiguous", "timeout", "unverified")
} | {
    f"FILES_ROOT_HYDRATION_HOST_V1 addressability-{state}":
        f"root-hydration-addressability-{state}"
    for state in (
        "exact", "forward-not-file", "forward-missing", "forward-timeout", "forward-error",
        "reverse-mismatch", "reverse-missing", "reverse-timeout", "reverse-error",
    )
}
CATEGORY_EVENTS = {
    "synthetic-activation": PROVIDER_EVENTS,
    "synthetic-hydration": HOST_EVENTS | HOST_DIAGNOSTICS.keys() | HYDRATION_EVENTS,
}
BOUNDARY_NAMES = {BEGIN: "registration-begin", END: "registration-end"}


def log_predicate():
    def match(process, category, messages):
        return (
            f'(process == "{process}" AND category == "{category}" AND eventMessage IN '
            f'{{{", ".join(json.dumps(message) for message in sorted(messages))}}})'
        )

    host = match("FilesFixture", "synthetic-hydration", HOST_EVENTS | HOST_DIAGNOSTICS.keys())
    provider = match("FilesFixtureProvider", "synthetic-activation", PROVIDER_EVENTS)
    hydration = match("FilesFixtureProvider", "synthetic-hydration", HYDRATION_EVENTS)
    return f'subsystem == "{SUBSYSTEM}" AND ({host} OR {provider} OR {hydration})'


def read_event(line):
    line = line.strip()
    # log stream emits a plain-text predicate announcement before JSON events.
    if not line.startswith(b"{"):
        return None
    record = json.loads(line)
    event = record.get("eventMessage")
    category = record.get("category")
    if (record.get("subsystem") != SUBSYSTEM
            or not isinstance(category, str)
            or not isinstance(event, str)
            or event not in CATEGORY_EVENTS.get(category, ())):
        return None
    timestamp = datetime.fromisoformat(record["timestamp"])
    if timestamp.utcoffset() is None:
        raise ValueError("missing time zone")
    return timestamp, event


def report_for(state, matches):
    starts = [at for at, event in matches if event == BEGIN]
    ends = [at for at, event in matches if event == END]
    verified = state == "drained" and len(starts) == len(ends) == 1 and starts[0] < ends[0]
    ordered = sorted(matches, key=lambda match: match[0])
    def event_name(event):
        return HOST_DIAGNOSTICS.get(event, BOUNDARY_NAMES.get(event, event.removeprefix(PREFIX)))

    observations = PROVIDER_EVENTS | HYDRATION_EVENTS | HOST_DIAGNOSTICS.keys()
    events = [
        {"elapsedSeconds": round((at - starts[0]).total_seconds(), 6), "event": event_name(event)}
        for at, event in ordered
        if verified and starts[0] < at < ends[0] and event in observations
    ]
    captured = [
        {"timestamp": at.isoformat(), "event": event_name(event)}
        for at, event in ordered
    ]
    if state == "drained":
        state = "complete" if verified else "unverified-window"
    return {"collection": state, "events": events, "captured": captured}


def stop_owned_stream(process):
    for action in (signal.SIGTERM, signal.SIGKILL):
        if process.poll() is not None:
            return True
        try:
            os.killpg(process.pid, action)
        except ProcessLookupError:
            pass
        try:
            process.wait(timeout=1)
            return True
        except subprocess.TimeoutExpired:
            continue
    return False


def read_stream(process, ready, finished, cancelled, matches):
    deadline = monotonic() + STREAM_TIMEOUT
    ready_at = monotonic() + STARTUP_GRACE
    drain_until = None
    buffer = b""
    total = 0
    while monotonic() < deadline:
        if cancelled():
            return "interrupted"
        now = monotonic()
        if ready_at is not None and now >= ready_at and process.poll() is None:
            ready.touch(exist_ok=False)
            ready_at = None
        if drain_until is None and finished.is_file():
            drain_until = now + DRAIN_GRACE
        if drain_until is not None and now >= drain_until:
            return "invalid-log" if buffer.strip() else "drained"
        readable, _, _ = select.select([process.stdout], [], [], 0.1)
        if not readable:
            continue
        chunk = os.read(process.stdout.fileno(), 8192)
        if not chunk:
            return "stream-ended"
        total += len(chunk)
        if total > MAXIMUM_BYTES:
            return "oversized-log"
        *lines, buffer = (buffer + chunk).split(b"\n")
        if len(buffer) > MAXIMUM_LINE or any(len(line) > MAXIMUM_LINE for line in lines):
            return "oversized-log"
        for line in lines:
            event = read_event(line)
            if event is not None:
                if len(matches) == MAXIMUM_EVENTS:
                    return "oversized-log"
                matches.append(event)
    return "stream-timeout"


def collect(device, evidence):
    command = [
        "xcrun", "simctl", "spawn", str(device).upper(), "log", "stream",
        "--style", "ndjson", "--predicate", log_predicate(),
    ]
    interrupted = False

    def cancel(_signum, _frame):
        nonlocal interrupted
        interrupted = True

    for signum in (signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, cancel)
    matches = []
    try:
        process = subprocess.Popen(
            command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, start_new_session=True,
        )
    except OSError:
        return report_for("command-failed", matches)
    try:
        state = read_stream(
            process, evidence / ".activation-stream-ready", evidence / ".activation-xcodebuild-finished",
            lambda: interrupted, matches,
        )
    except (TypeError, ValueError, KeyError, OverflowError):
        state = "invalid-log"
    except OSError:
        state = "stream-failed"
    finally:
        process.stdout.close()
        if not stop_owned_stream(process):
            state = "stream-stop-timeout"
    return report_for(state, matches)


def verify_root_sentinel(evidence):
    try:
        report = json.loads((evidence / "files-activation-events.json").read_text())
    except (OSError, ValueError):
        report = {}
    complete = report.get("collection") == "complete"
    events = {entry["event"] for entry in report.get("events", [])}
    checks = {
        "window-complete": complete,
        "registration-add-returned": complete and "root-sentinel-add-returned" in events,
        "registration-exact-domain": complete and "root-sentinel-exact-domain-readback" in events,
        "root-two-items-submitted": complete and {
            "items-batch-root-2", "root-sentinel-and-sample-folder-submitted",
        } <= events,
        "sample-folder-one-item-submitted": complete and {
            "items-entered-sample-folder", "items-batch-sample-folder-1", "items-finished-sample-folder",
        } <= events,
    }
    (evidence / "files-root-sentinel-callbacks.txt").write_text(
        "".join(f"{check}={str(observed).lower()}\n" for check, observed in checks.items()),
        encoding="utf-8",
    )
    return all(checks.values())


def root_hydration_checks(report):
    complete = report.get("collection") == "complete"
    events = [event["event"] for event in report.get("events", [])] if complete else []
    relevant = [event for event in events if event in ROOT_HYDRATION_EVENTS]
    addressable, dispatched, fetch, staged = ROOT_HYDRATION_EVENTS
    return {
        "window-complete": complete,
        "sentinel-addressability-verified": relevant.count(addressable) == 1,
        "one-request-dispatched": relevant.count(dispatched) == 1,
        "sentinel-fetch-observed": fetch in relevant,
        "sentinel-staging-observed": staged in relevant,
        "sentinel-fetch-then-staging-after-request": relevant == list(ROOT_HYDRATION_EVENTS),
    }


def verify_root_hydration(evidence):
    path = evidence / "files-activation-events.json"
    try:
        report = json.loads(path.read_text(encoding="utf-8"))
        checks = root_hydration_checks(report)
    except (OSError, ValueError, TypeError, AttributeError, KeyError):
        checks = root_hydration_checks({})
    (evidence / "files-root-hydration-callbacks.txt").write_text(
        "".join(f"{check}={str(observed).lower()}\n" for check, observed in checks.items()),
        encoding="utf-8",
    )
    return all(checks.values())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("device", type=UUID, nargs="?")
    parser.add_argument("evidence", type=Path, nargs="?")
    verification = parser.add_mutually_exclusive_group()
    verification.add_argument("--verify-root-sentinel", type=Path)
    verification.add_argument("--verify-root-hydration", type=Path)
    arguments = parser.parse_args()
    if arguments.verify_root_hydration is not None:
        if arguments.device is not None or arguments.evidence is not None:
            parser.error("use either DEVICE EVIDENCE or --verify-root-hydration EVIDENCE")
        raise SystemExit(not verify_root_hydration(arguments.verify_root_hydration))
    if arguments.verify_root_sentinel is not None:
        if arguments.device is not None or arguments.evidence is not None:
            parser.error("use either DEVICE EVIDENCE or --verify-root-sentinel EVIDENCE")
        raise SystemExit(not verify_root_sentinel(arguments.verify_root_sentinel))
    if arguments.device is None or arguments.evidence is None:
        parser.error("expected DEVICE EVIDENCE")
    report = collect(arguments.device, arguments.evidence)
    (arguments.evidence / "files-activation-events.json").write_text(
        json.dumps(report, indent=2) + "\n", encoding="utf-8",
    )
    print(f'Files activation log collection: {report["collection"]}')
    raise SystemExit(report["collection"] != "complete")
