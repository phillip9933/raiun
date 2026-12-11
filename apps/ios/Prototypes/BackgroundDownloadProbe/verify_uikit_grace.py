#!/usr/bin/env python3
"""Verify one process and one UIKit assertion from the synthetic fixture log."""

import json
from pathlib import Path
import re
import sys


def verify(log, test_exit):
    matches = re.findall(r"UIKit grace pid=([1-9][0-9]*) event=([a-zA-Z-]+)$", log, re.MULTILINE)
    events = [event for _, event in matches]
    one_process = len({pid for pid, _ in matches}) == 1
    ends = sum(event.startswith("end-") for event in events)
    passed = (test_exit == "0" and one_process
              and events == ["armed", "scene-background", "work-background", "end-completed"])
    refused = test_exit == "0" and one_process and events == ["refused"]
    return {
        "scope": "synthetic-simulator-uikit-grace-only",
        "status": "verified" if passed else "refused" if refused else "unverified",
        "events": events,
        "one_process": one_process,
        "end_count": ends,
        "suspension_verified": False,
        "relaunch_verified": False,
    }


if __name__ == "__main__":
    result = verify(Path(sys.argv[1]).read_text(), sys.argv[2])
    print(json.dumps(result))
    sys.exit(result["status"] == "unverified")
