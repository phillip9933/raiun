"""Collect only synthetic Files callback stages from one disposable simulator."""

import argparse
from datetime import datetime
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryFile
from uuid import UUID


SUBSYSTEM = "local.raiun.rehearsal.files.dec09"
RUN = "83efc813-88af-412c-be90-798e0bcb8109"
BEGIN = f"FILES_ACTIVATION_BEGIN_V1 {RUN}"
END = f"FILES_ACTIVATION_END_V1 {RUN}"
HOST_EVENTS = {BEGIN, END}
PREFIX = "FILES_ACTIVATION_PROVIDER_V1 "
SCOPES = ("root", "sample-folder", "working-set", "trash", "other")
PROVIDER_EVENTS = {
    PREFIX + stage for stage in (
        "init-fixture-domain", "init-other-domain", "invalidated", "root-item-requested",
        "root-item-returned", "root-item-rejected",
    )
} | {
    f"{PREFIX}{stage}-{scope}"
    for scope in SCOPES
    for stage in (
        "enumerator-requested", "enumerator-returned", "enumerator-rejected", "items-entered",
        "items-inactive", "items-page-rejected", "items-finished",
    )
} | {
    f"{PREFIX}items-batch-{scope}-{count}"
    for scope, count in (("root", 1), ("sample-folder", 1), ("working-set", 2), ("trash", 0))
}
HYDRATION_EVENTS = {"FIXTURE_FETCH_ENTERED_V1", "FIXTURE_STAGED_BYTES_MATCHED_V1"}
MAXIMUM_BYTES = 256 * 1024
MAXIMUM_EVENTS = 256


def log_predicate():
    def match(process, category, messages):
        return (
            f'(process == "{process}" AND category == "{category}" AND eventMessage IN '
            f'{{{", ".join(json.dumps(message) for message in sorted(messages))}}})'
        )

    host = match("FilesFixture", "synthetic-hydration", HOST_EVENTS)
    provider = match("FilesFixtureProvider", "synthetic-activation", PROVIDER_EVENTS)
    hydration = match("FilesFixtureProvider", "synthetic-hydration", HYDRATION_EVENTS)
    return f'subsystem == "{SUBSYSTEM}" AND ({host} OR {provider} OR {hydration})'


def observe(raw):
    records = json.loads(raw)
    if not isinstance(records, list) or len(records) > MAXIMUM_EVENTS:
        raise ValueError("invalid event list")
    allowed = HOST_EVENTS | PROVIDER_EVENTS | HYDRATION_EVENTS
    matches = []
    for record in records:
        if not isinstance(record, dict):
            raise ValueError("invalid event")
        event = record.get("eventMessage")
        if not isinstance(event, str) or event not in allowed:
            continue
        timestamp = datetime.fromisoformat(record["timestamp"])
        if timestamp.tzinfo is None:
            raise ValueError("missing time zone")
        matches.append((timestamp, event))

    starts = [at for at, event in matches if event == BEGIN]
    ends = [at for at, event in matches if event == END]
    if len(starts) != 1 or len(ends) != 1 or starts[0] >= ends[0]:
        return {"collection": "unverified-window", "events": []}

    events = [
        {"elapsedSeconds": round((at - starts[0]).total_seconds(), 6),
         "event": event.removeprefix(PREFIX)}
        for at, event in sorted(matches, key=lambda match: match[0])
        if starts[0] < at < ends[0] and event in PROVIDER_EVENTS | HYDRATION_EVENTS
    ]
    return {"collection": "complete", "events": events}


def collect(device):
    command = [
        "xcrun", "simctl", "spawn", str(device).upper(), "log", "show",
        "--last", "12m", "--style", "json", "--predicate", log_predicate(),
    ]
    try:
        with TemporaryFile() as output:
            subprocess.run(
                command, stdout=output, stderr=subprocess.DEVNULL, check=True, timeout=30,
            )
            output.seek(0)
            raw = output.read(MAXIMUM_BYTES + 1)
    except subprocess.TimeoutExpired:
        return {"collection": "command-timeout", "events": []}
    except (OSError, subprocess.CalledProcessError):
        return {"collection": "command-failed", "events": []}
    if len(raw) > MAXIMUM_BYTES:
        return {"collection": "oversized-log", "events": []}
    try:
        return observe(raw)
    except (TypeError, ValueError, KeyError):
        return {"collection": "invalid-log", "events": []}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("device", type=UUID)
    parser.add_argument("evidence", type=Path)
    arguments = parser.parse_args()
    report = collect(arguments.device)
    (arguments.evidence / "files-activation-events.json").write_text(
        json.dumps(report, indent=2) + "\n", encoding="utf-8",
    )
    print(f'Files activation log collection: {report["collection"]}')
    raise SystemExit(report["collection"] != "complete")
