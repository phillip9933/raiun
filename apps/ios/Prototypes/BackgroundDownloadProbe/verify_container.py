#!/usr/bin/env python3
"""Read-only terminal check for the isolated Simulator fixture, never Raiun data."""
import argparse
import json
from pathlib import Path
import time
import uuid

BODY = (b"Raiun background lifecycle fixture.\n" * 200)[:4096]


def token(value):
    return isinstance(value, str) and str(uuid.UUID(value)) == value


def verify(root, case):
    if root.is_symlink() or not root.is_dir():
        raise ValueError("Missing or unsafe fixture directory")
    state_file = root / "state.json"
    if state_file.is_symlink() or not state_file.is_file():
        raise ValueError("Missing or unsafe state file")
    with state_file.open("rb") as source:
        encoded = source.read(4097)
    if len(encoded) > 4096:
        raise ValueError("Oversize fixture state")
    state = json.loads(encoded)
    receipt = state.get("receipt")
    if not isinstance(receipt, dict):
        raise ValueError("Missing receipt")
    if not all(token(value) for value in (state.get("epoch"), receipt.get("epoch"), receipt.get("token"))):
        raise ValueError("Noncanonical receipt identity")
    if type(receipt.get("taskID")) is not int or receipt["taskID"] <= 0:
        raise ValueError("Invalid task identity")
    if receipt.get("route") != case:
        raise ValueError("Wrong route")
    if receipt.get("outcome") == "pending":
        return False
    leaves = list(root.glob("*.staged"))
    if case in ("normal", "held", "tlsNormal"):
        target = root / (receipt["token"] + ".staged")
        if (state.get("gate") != "admitted" or receipt.get("epoch") != state["epoch"]
                or receipt.get("outcome") != "staged" or leaves != [target]
                or target.is_symlink() or not target.is_file()):
            raise ValueError("Normal receipt or stage mismatch")
        with target.open("rb") as source:
            if source.read(4097) != BODY:
                raise ValueError("Stage bytes mismatch")
    elif case == "slow":
        if (state.get("gate") != "retired" or receipt["epoch"] == state["epoch"]
                or receipt.get("outcome") != "denied" or leaves):
            raise ValueError("Retired task was not denied without stage")
    else:
        raise ValueError("Unsupported case")
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("container", type=Path, help="Task-owned simctl get_app_container data path")
    parser.add_argument("case", choices=("normal", "slow", "held"))
    args = parser.parse_args()
    root = args.container / "Library/Application Support/IsolatedBackgroundDownloadProbe"
    deadline = time.monotonic() + 60
    while True:
        try:
            if verify(root, args.case):
                print(json.dumps({"case": args.case, "terminal_verified": True,
                                  "physical_protection_verified": False}))
                return
        except (OSError, ValueError, TypeError, AttributeError) as error:
            raise SystemExit("Fixture verification failed: " + type(error).__name__)
        if time.monotonic() >= deadline:
            raise SystemExit("Fixture terminal result timed out; native acceptance failed")
        time.sleep(1)


if __name__ == "__main__":
    main()
