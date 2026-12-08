#!/usr/bin/env python3
"""Capture only a synthetic disposable simulator after a flushed exact-action marker."""
import json
import os
import pathlib
import re
import subprocess
import sys
import time


def main():
    device, directory = sys.argv[1:]
    if not re.fullmatch(r"[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", device):
        raise SystemExit("Invalid simulator UUID")
    evidence = pathlib.Path(directory)
    log = evidence / "opt-in-xcodebuild.log"
    marker = b"FILES_POST_EDIT_ACTION_V1 exact-edit-tap-returned"
    offset = 0
    fragment = b""
    discard_fragment = False
    deadline = time.monotonic() + 900
    receipt = {"schema": 1, "source": "public-simctl", "mode": "synthetic-fixture",
               "actionMarkerObserved": False, "locationEnabledProved": False,
               "foregroundAppIndependentlyVerified": False}
    while time.monotonic() < deadline:
        lines = []
        if log.is_file():
            with log.open("rb") as stream:
                stream.seek(offset)
                data = stream.read(128 * 1024)
                offset = stream.tell()
            if data:
                lines = (fragment + data).split(b"\n")
                fragment = lines.pop()
                if discard_fragment and lines:
                    lines.pop(0)
                    discard_fragment = False
                if discard_fragment or len(fragment) > 256:
                    fragment = b""
                    discard_fragment = True
        if any(line.rstrip(b"\r") == marker for line in lines):
            receipt["actionMarkerObserved"] = True
            receipt["markerObservedAtUnix"] = time.time()
            output = evidence / "FilesPostEdit-public-simctl.png"
            try:
                result = subprocess.run(
                    ["xcrun", "simctl", "io", device, "screenshot", "--type=png",
                     str(output)],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20)
                receipt["captureExitCode"] = result.returncode
                valid = False
                if result.returncode == 0 and output.is_file() and output.stat().st_size <= 16 << 20:
                    with output.open("rb") as image:
                        valid = image.read(8) == b"\x89PNG\r\n\x1a\n"
                receipt["captureCompleted"] = valid
            except subprocess.TimeoutExpired:
                receipt["captureCompleted"] = False
                receipt["captureTimedOut"] = True
            except OSError:
                receipt["captureCompleted"] = False
                receipt["captureLaunchFailed"] = True
            if not receipt["captureCompleted"]:
                output.unlink(missing_ok=True)
            break
        if (evidence / "post-edit-xcodebuild-finished").exists() and (
            not log.is_file() or offset >= log.stat().st_size
        ):
            receipt["outcome"] = "xcodebuild-finished-without-marker"
            break
        time.sleep(0.2)
    else:
        receipt["outcome"] = "marker-deadline-expired"
    with (evidence / "FilesPostEdit-public-receipt.json").open("x") as output:
        json.dump(receipt, output, indent=2)
        output.write("\n")
        output.flush()
        os.fsync(output.fileno())


if __name__ == "__main__":
    main()
