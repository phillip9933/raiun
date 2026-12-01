#!/usr/bin/env python3
"""One unsigned native password-field observation; no create request or product acceptance."""
import difflib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

import ci

TEST = "RaiunUITests/PasswordFieldProbeTests/testProtectedPasswordNativeTapAndLongPress"


def main():
    if (os.environ.get("GITHUB_ACTIONS") != "true"
            or os.environ.get("GITHUB_REF") != "refs/heads/work/ios-password-diagnostic-20261201"):
        raise SystemExit("Use the isolated diagnostic branch's disposable macOS runner.")
    artifacts = Path(os.environ["IOS_PASSWORD_ARTIFACTS"]).resolve()
    artifacts.mkdir(parents=True, exist_ok=True)
    metadata = {"schema": 1, "experiment": "native SecureField tap/long-press; no submitted draft or product acceptance",
                "source_commit": ci.output("git", "rev-parse", "HEAD"),
                "source_changes": ci.output("git", "status", "--short", "--", ".",
                                            "../../.github/workflows/ios-password-diagnostic.yml"),
                "runner": os.environ.get("ImageVersion", "unknown"),
                "requested_model": "iPhone 16 Pro", "requested_runtime": "18.5",
                "test": TEST, "individual_test_allowance_seconds": 120,
                "signing": "disabled; Debug Simulator only",
                "script_budget_seconds": 1080, "phase_maximum_seconds": 600,
                "cleanup_reserve_seconds": 90,
                "data_mode": "paired Debug public-link fixture; no typing or submit",
                "launch_arguments": ["--ui-testing", "--ui-theme", "light", "--ui-public-links"],
                "scratch_cleanup": "owned Simulator deleted; formatting copy removed; build caches remain only on disposable runner and are not uploaded",
                "disk_free_bytes_before": shutil.disk_usage(artifacts).free,
                "phases": [], "failures": [], "screenshots": []}

    def save():
        (artifacts / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")

    deadline = time.monotonic() + 18 * 60

    def phase(name, arguments, *, cwd=ci.APP_ROOT):
        start = time.monotonic()
        try:
            timeout = (30 if name.startswith("simulator-shutdown") or name.startswith("simulator-delete")
                       else min(600, max(1, deadline - time.monotonic() - 90)))
            with (artifacts / (name + ".log")).open("w") as log:
                process = subprocess.Popen(arguments, cwd=cwd, stdout=log,
                                           stderr=subprocess.STDOUT, text=True, start_new_session=True)
                try:
                    code = process.wait(timeout=timeout)
                except subprocess.TimeoutExpired:
                    log.write("Diagnostic phase reached its bounded time allowance.\n")
                    log.flush()
                    os.killpg(process.pid, signal.SIGTERM)
                    try:
                        process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        os.killpg(process.pid, signal.SIGKILL)
                        process.wait(timeout=10)
                    code = 124
            print(f"{name}: exit {code}", flush=True)
        except OSError as error:
            print(f"{name}: {type(error).__name__}", file=sys.stderr)
            code = 1
        metadata["phases"].append({"name": name, "seconds": round(time.monotonic() - start, 2), "exit_code": code})
        if code:
            metadata["failures"].append(name)
        save()
        return code == 0

    def require(name, arguments):
        if not phase(name, arguments):
            raise RuntimeError("Required phase failed: " + name)

    def formatting():
        linted = phase("format-lint", ["swift", "format", "lint", "--strict", "--recursive", *ci.SWIFT_DIRECTORIES])
        with tempfile.TemporaryDirectory(prefix="raiun-password-format-") as temporary:
            scratch = Path(temporary)
            files = []
            for directory in ci.SWIFT_DIRECTORIES:
                for source in (ci.APP_ROOT / directory).rglob("*.swift"):
                    relative = source.relative_to(ci.APP_ROOT)
                    copied = scratch / relative
                    copied.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(source, copied)
                    files.append((relative, source, copied))
            config = ci.APP_ROOT / ".swift-format"
            if config.exists():
                shutil.copy2(config, scratch / config.name)
            formatted = phase("format-suggestion", ["swift", "format", "format", "--in-place", "--recursive",
                                                   *ci.SWIFT_DIRECTORIES], cwd=scratch)
            patch = []
            if formatted:
                for relative, source, copied in sorted(files):
                    patch.extend(difflib.unified_diff(source.read_text().splitlines(keepends=True),
                                 copied.read_text().splitlines(keepends=True),
                                 fromfile="a/apps/ios/" + str(relative), tofile="b/apps/ios/" + str(relative)))
            (artifacts / "format.patch").write_text("".join(patch))
        if patch:
            metadata["failures"].append("format-correction-required")
        return linted and formatted and not patch

    result = artifacts / "PasswordFieldProbe.xcresult"
    attempted = set()
    device = None
    save()
    try:
        metadata["xcode"] = ci.output("xcodebuild", "-version")
        metadata["swift"] = ci.output("swift", "--version")
        if metadata["xcode"].splitlines()[0] != "Xcode 16.4":
            raise ValueError("The experiment requires Xcode 16.4 exactly.")
        if metadata["source_changes"]:
            raise ValueError("The experiment requires an unchanged committed checkout.")
        save()
        if not formatting():
            raise RuntimeError("Strict source formatting failed; source was not changed.")
        packages = artifacts / "SourcePackages"
        lock = ci.RESOLVED_PACKAGES.read_bytes()
        common = ["xcodebuild", "-project", "Raiun.xcodeproj", "-scheme", "Raiun",
                  "-derivedDataPath", str(artifacts / "DerivedData"),
                  "-clonedSourcePackagesDirPath", str(packages), "-disableAutomaticPackageResolution",
                  "CODE_SIGNING_ALLOWED=NO"]
        require("resolve-packages", common + ["-resolvePackageDependencies"])
        metadata["packages"] = ci.inspect_packages(packages, lock)
        runtime = ci.select_runtime(json.loads(ci.output("xcrun", "simctl", "list", "runtimes", "--json"))["runtimes"], "18.5")
        types = json.loads(ci.output("xcrun", "simctl", "list", "devicetypes", "--json"))["devicetypes"]
        model = next((t for t in types if t["name"] == metadata["requested_model"]), None)
        if model is None:
            raise ValueError("The exact iPhone 16 Pro model is unavailable.")
        device = ci.output("xcrun", "simctl", "create", "Raiun-Password-Diagnostic-" + str(os.getpid()),
                           model["identifier"], runtime["identifier"])
        metadata["simulator"] = {"udid": device, "model": model, "runtime": runtime}
        save()
        require("simulator-boot", ["xcrun", "simctl", "bootstatus", device, "-b"])
        require("appearance", ["xcrun", "simctl", "ui", device, "appearance", "light"])
        require("content-size", ["xcrun", "simctl", "ui", device, "content_size", "large"])
        observed = ci.output("xcrun", "simctl", "ui", device, "content_size")
        metadata["observed_content_size"] = observed
        if observed != "large":
            raise ValueError("The Simulator did not enter the requested large text category.")
        arguments = common + ["test", "-configuration", "Debug", "-destination", "platform=iOS Simulator,id=" + device,
                    "-parallel-testing-enabled", "NO", "-test-timeouts-enabled", "YES",
                    "-default-test-execution-time-allowance", "120", "-maximum-test-execution-time-allowance", "120",
                    "-only-testing:" + TEST, "-resultBundlePath", str(result)]
        metadata["native_test_arguments"] = arguments
        passed = phase("native-password-field", arguments)
        ci.export_result_attachments(result, artifacts, metadata, attempted, phase, save)
        native_log = (artifacts / "native-password-field.log").read_text()
        starts = re.findall(r"Test Case '-\[([^\]]+)\]' started\.", native_log)
        terminals = re.findall(r"Test Case '-\[([^\]]+)\]' (passed|failed|skipped) \([\d.]+ seconds\)", native_log)
        expected = "RaiunUITests.PasswordFieldProbeTests testProtectedPasswordNativeTapAndLongPress"
        allowance_exceeded = "exceeded execution time allowance" in native_log
        recoveries = native_log.count("Restarting after unexpected exit, crash, or test timeout")
        metadata["test_records"] = {"starts": starts, "terminal": terminals,
                                    "allowance_exceeded": allowance_exceeded, "runner_recoveries": recoveries}
        if allowance_exceeded or recoveries:
            metadata["failures"].append("test-timeout-or-runner-recovery")
        if passed and (starts != [expected] or terminals != [(expected, "passed")]):
            metadata["failures"].append("expected-single-test-result")
        container = Path(ci.output("xcrun", "simctl", "get_app_container", device, "app.raiun.ios", "data"))
        trace = container / "Library/Caches/PublicLinksUITestTrace.json"
        if trace.is_symlink() or not trace.is_file() or trace.stat().st_size > 16_384:
            raise ValueError("Missing or oversized fixed-stage public-link trace.")
        payload = json.loads(trace.read_text())
        if (set(payload) != {"marker", "events"}
                or payload["marker"] != "RaiunPublicLinksUITestTransport-v1"
                or not isinstance(payload["events"], list)
                or not 1 <= len(payload["events"]) <= 256
                or not all(event in {
                    "sessionStarted", "createReceived", "createRejectedRepeated",
                    "createRejectedContentType", "createRejectedMalformedForm", "createRejectedFields",
                    "createRejectedPassword", "createAccepted", "revokeReceived", "revokeRejected",
                    "revokeAccepted"} for event in payload["events"])):
            raise ValueError("Unexpected fixed-stage public-link trace schema.")
        shutil.copyfile(trace, artifacts / "public-links-trace.json")
        if payload["events"] != ["sessionStarted"]:
            raise ValueError("The observation must not submit a create or revoke request.")
        metadata["packages_after"] = ci.inspect_packages(packages, lock)
        metadata["source_changes_after"] = ci.output("git", "status", "--short", "--", ".",
                                                      "../../.github/workflows/ios-password-diagnostic.yml")
        if metadata["source_changes_after"]:
            metadata["failures"].append("source-changed")
    except Exception as error:
        metadata["interrupted_stage"] = {"type": type(error).__name__, "description": str(error)}
        if not metadata["failures"]:
            metadata["failures"].append("diagnostic-setup-or-evidence")
    finally:
        try:
            ci.export_result_attachments(result, artifacts, metadata, attempted, phase, save)
        finally:
            if device:
                try:
                    phase("simulator-shutdown", ["xcrun", "simctl", "shutdown", device])
                finally:
                    phase("simulator-delete", ["xcrun", "simctl", "delete", device])
            save()
    return 1 if metadata["failures"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
