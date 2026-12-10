"""Run one owned process group and record its deadline and raw exit status."""

import argparse
import json
import math
import os
from pathlib import Path
import selectors
import signal
import subprocess
import sys
from time import monotonic, sleep


def signal_owned_group(process, action):
    try:
        os.killpg(process.pid, action)
    except ProcessLookupError:
        return True
    except PermissionError:
        return False
    return True


def stop_owned_group(process):
    # Keep the leader unreaped until both signals are sent so its process-group
    # identifier cannot be reused while descendants may still hold the pipe.
    sent_term = signal_owned_group(process, signal.SIGTERM)
    sleep(1)
    sent_kill = signal_owned_group(process, signal.SIGKILL)
    try:
        return process.wait(timeout=2), sent_term and sent_kill
    except subprocess.TimeoutExpired:
        return None, False


def wait_for_output_and_exit(process, deadline, interrupted, log):
    with selectors.DefaultSelector() as selector:
        selector.register(process.stdout, selectors.EVENT_READ)
        while selector.get_map():
            remaining = deadline - monotonic()
            if interrupted() or remaining <= 0:
                return None
            for key, _ in selector.select(min(remaining, 0.25)):
                chunk = os.read(key.fd, 64 * 1024)
                if chunk:
                    log.write(chunk)
                    log.flush()
                    sys.stdout.buffer.write(chunk)
                    sys.stdout.buffer.flush()
                else:
                    selector.unregister(key.fileobj)
    while (remaining := deadline - monotonic()) > 0 and not interrupted():
        try:
            return process.wait(timeout=min(remaining, 0.25))
        except subprocess.TimeoutExpired:
            continue
    return None


def run(command, seconds, log):
    received_signal = None

    def cancel(signum, _frame):
        nonlocal received_signal
        received_signal = signum

    for signum in (signal.SIGTERM, signal.SIGINT):
        signal.signal(signum, cancel)

    deadline = monotonic() + seconds
    try:
        process = subprocess.Popen(
            command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, start_new_session=True,
        )
    except OSError:
        return {"outcome": "launch-failed", "rawReturnCode": None, "wrapperExitCode": 127}

    with process.stdout:
        try:
            status = wait_for_output_and_exit(
                process, deadline, lambda: received_signal is not None, log,
            )
        except OSError:
            status, stopped = stop_owned_group(process)
            return {"outcome": "output-failed", "rawReturnCode": status,
                    "wrapperExitCode": 125, "terminationSignalsSucceeded": stopped}
        if status is not None:
            return {"outcome": "exited", "rawReturnCode": status,
                    "wrapperExitCode": status if status >= 0 else 128 - status}
        interruption = received_signal
        status, stopped = stop_owned_group(process)
        return {
            "outcome": "interrupted" if interruption is not None else "deadline",
            "rawReturnCode": status,
            "wrapperExitCode": 128 + interruption if interruption is not None else 124,
            "terminationSignalsSucceeded": stopped,
        }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seconds", type=float, required=True)
    parser.add_argument("--receipt", type=Path, required=True)
    parser.add_argument("--log", type=Path, required=True)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not math.isfinite(args.seconds) or args.seconds <= 0 or not command:
        parser.error("expected a positive deadline and a command")
    with args.log.open("wb") as log:
        result = run(command, args.seconds, log)
    result["deadlineSeconds"] = args.seconds
    args.receipt.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    raise SystemExit(result["wrapperExitCode"])
