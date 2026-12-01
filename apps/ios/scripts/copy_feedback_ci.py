#!/usr/bin/env python3
"""Focused unsigned copy-feedback validation on the isolated disposable SE runner."""
import difflib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import subprocess
import tempfile
import time

import ci

WORKFLOW = "../../.github/workflows/ios-copy-feedback.yml"
HOSTED = "RaiunAppTests/PublicLinksControllerTests"
UI = "RaiunUITests/PublicLinksJourneyTests/testProtectedCreateAndCopyPreserveUnrelatedShare"
AUDIT = "RaiunUITests/PublicLinksJourneyTests/testCreatedProtectedLinkAccessibilityPreservesUnrelatedShareFilesAndTransfers"


NATIVE_COMMAND_CAP_SECONDS = 200


def refuse_after_native_timeout(metadata, name, selector, log):
    blocker = next((entry["name"] for entry in reversed(metadata["phases"])
                    if entry["name"].startswith("native-") and entry["status"] == "timed-out"), None)
    if blocker is None:
        return False
    reason = "Not run: prior native command timed out; Simulator lifecycle is unverified."
    log.write_text(reason + "\n")
    metadata["phases"].append({"name": name, "seconds": 0.0, "timeout_seconds": None,
                               "exit_code": None, "status": "not-started-prior-native-timeout", "blocked_by": blocker})
    metadata[name + "_records"] = {"starts": [], "terminal": [],
                                    "counts": {"passed": 0, "failed": 0, "skipped": 0, "incomplete": 0, "not_run": 1},
                                    "expected": selector, "not_run_reason": reason,
                                    "allowance_exceeded": False, "runner_recoveries": 0}
    metadata["failures"].append(name + "-not-run-prior-native-timeout")
    return True


def main():
    if (os.environ.get("GITHUB_ACTIONS") != "true"
            or os.environ.get("GITHUB_REF") != "refs/heads/work/ios-copy-feedback-20261201"):
        raise SystemExit("Use the isolated copy-feedback branch's disposable macOS runner.")
    artifacts = Path(os.environ["IOS_COPY_FEEDBACK_ARTIFACTS"]).resolve()
    artifacts.mkdir(parents=True, exist_ok=True)
    deadline = time.monotonic() + 18 * 60
    metadata = {"schema": 2, "scope": "PublicLinksControllerTests, functional SE create/copy and real-created strict audit",
                "not_selected": ["core package", "other hosted/UI suites", "Release/device/archive", "dark/AX5"],
                "acceptance_limit": "synthetic Simulator evidence only; no live-server/physical acceptance",
                "individual_test_allowance_seconds": 120, "script_budget_seconds": 1080,
                "native_command_caps_seconds": {"native-create-copy": NATIVE_COMMAND_CAP_SECONDS,
                                                "native-created-audit": NATIVE_COMMAND_CAP_SECONDS},
                "native_budget_seconds": 2 * (NATIVE_COMMAND_CAP_SECONDS + 20),
                "command_headroom_reason": "Approximately 41s of command overhead preempted the 120s case at command 160s; test allowance unchanged",
                "termination_grace_per_phase_seconds": 20,
                "work_reserve_seconds": 90, "export_cleanup_reserve_seconds": 60,
                "runner": os.environ.get("ImageVersion", "unknown"), "architecture": platform.machine(),
                "phases": [], "failures": [], "screenshots": [], "signing": "disabled; Debug Simulator only"}

    def save():
        (artifacts / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")

    def capacity(name, maximum):
        cleanup = name in {"simulator-shutdown", "simulator-delete"}
        reserve = 0 if cleanup else 60 if name.startswith("export-") else 90
        available = deadline - time.monotonic() - reserve
        return min(maximum, available) if available > 0 else None

    def phase(name, arguments, *, cwd=ci.APP_ROOT, maximum_seconds=600):
        started = time.monotonic()
        allowance = capacity(name, maximum_seconds)
        if allowance is None:
            code = None
            (artifacts / (name + ".log")).write_text("Phase not started: reserved budget exhausted.\n")
        else:
            with (artifacts / (name + ".log")).open("w") as log:
                process = subprocess.Popen(arguments, cwd=cwd, stdout=log, stderr=subprocess.STDOUT,
                                           text=True, start_new_session=True)
                try:
                    code = process.wait(timeout=allowance)
                except subprocess.TimeoutExpired:
                    log.write("Focused phase reached its bounded time allowance.\n")
                    log.flush()
                    os.killpg(process.pid, signal.SIGTERM)
                    try:
                        process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        os.killpg(process.pid, signal.SIGKILL)
                        process.wait(timeout=10)
                    code = 124
        metadata["phases"].append({"name": name, "seconds": round(time.monotonic() - started, 2),
                                   "timeout_seconds": allowance, "exit_code": code,
                                   "status": "not-started-budget" if code is None else "timed-out" if code == 124 else "completed"})
        if code != 0:
            metadata["failures"].append(name)
        save()
        print(name + ": " + str(code), flush=True)
        return code == 0

    def require(name, arguments, **options):
        if not phase(name, arguments, **options):
            raise RuntimeError("Required phase failed: " + name)

    def observed(*arguments, evidence=False):
        allowance = capacity("export-observation" if evidence else "observation", 30)
        if allowance is None:
            raise RuntimeError("Observation refused: reserved budget exhausted")
        return subprocess.check_output(arguments, cwd=ci.APP_ROOT, text=True, timeout=allowance).strip()

    def formatting():
        linted = phase("format-lint", ["swift", "format", "lint", "--strict", "--recursive", *ci.SWIFT_DIRECTORIES])
        with tempfile.TemporaryDirectory(prefix="raiun-copy-format-") as directory:
            scratch = Path(directory)
            files = []
            for group in ci.SWIFT_DIRECTORIES:
                for source in (ci.APP_ROOT / group).rglob("*.swift"):
                    relative = source.relative_to(ci.APP_ROOT)
                    target = scratch / relative
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(source, target)
                    files.append((relative, source, target))
            config = ci.APP_ROOT / ".swift-format"
            if config.exists():
                shutil.copy2(config, scratch / config.name)
            formatted = phase("format-suggestion", ["swift", "format", "format", "--in-place", "--recursive",
                                                   *ci.SWIFT_DIRECTORIES], cwd=scratch)
            patch = []
            if formatted:
                for relative, source, target in sorted(files):
                    patch.extend(difflib.unified_diff(source.read_text().splitlines(keepends=True),
                                 target.read_text().splitlines(keepends=True),
                                 fromfile="a/apps/ios/" + str(relative), tofile="b/apps/ios/" + str(relative)))
            (artifacts / "format.patch").write_text("".join(patch))
        if patch:
            metadata["failures"].append("format-correction-required")
        return linted and formatted and not patch

    def records(name, expected):
        text = (artifacts / (name + ".log")).read_text()
        starts = re.findall(r"Test Case '-\[([^\]]+)\]' started\.", text)
        terminal = re.findall(r"Test Case '-\[([^\]]+)\]' (passed|failed|skipped) \([\d.]+ seconds\)", text)
        counts = {state: sum(result == state for _, result in terminal) for state in ("passed", "failed", "skipped")}
        counts["incomplete"] = len(starts) - len(terminal)
        exceeded = "exceeded execution time allowance" in text
        recoveries = text.count("Restarting after unexpected exit, crash, or test timeout")
        metadata[name + "_records"] = {"starts": starts, "terminal": terminal, "counts": counts,
                                      "allowance_exceeded": exceeded, "runner_recoveries": recoveries}
        if (sorted(starts) != sorted(expected) or sorted(case for case, _ in terminal) != sorted(expected)
                or counts["passed"] != len(expected) or exceeded or recoveries):
            metadata["failures"].append(name + "-incomplete-or-unexpected-results")
        save()

    hosted_result = artifacts / "CopyHosted.xcresult"
    native_results = [
        ("native-create-copy", UI, artifacts / "CopySE.xcresult"),
        ("native-created-audit", AUDIT, artifacts / "CreatedAuditSE.xcresult"),
    ]
    attempted = set()
    device = None
    build = tempfile.TemporaryDirectory(prefix="raiun-copy-build-")
    packages = Path(build.name) / "SourcePackages"
    lock = ci.RESOLVED_PACKAGES.read_bytes()
    save()
    try:
        metadata["source_commit"] = observed("git", "rev-parse", "HEAD")
        metadata["source_changes"] = observed("git", "status", "--short", "--", ".", WORKFLOW)
        metadata["xcode"] = observed("xcodebuild", "-version")
        metadata["swift"] = observed("swift", "--version")
        if (metadata["source_changes"] or metadata["source_commit"] != os.environ["GITHUB_SHA"]
                or metadata["xcode"].splitlines()[0] != "Xcode 27.2" or metadata["architecture"] != "arm64"):
            raise ValueError("Require the exact clean committed checkout, arm64 and Xcode27.2.")
        save()
        if not formatting():
            raise RuntimeError("Strict formatting failed; source was not changed.")
        common = ["xcodebuild", "-project", "Raiun.xcodeproj", "-scheme", "Raiun",
                  "-derivedDataPath", str(Path(build.name) / "DerivedData"),
                  "-clonedSourcePackagesDirPath", str(packages), "-disableAutomaticPackageResolution",
                  "CODE_SIGNING_ALLOWED=NO"]
        require("resolve-packages", common + ["-resolvePackageDependencies"])
        metadata["packages"] = ci.inspect_packages(packages, lock)
        require("simulator-runtime-inventory", ["xcrun", "simctl", "list", "runtimes", "--json"], maximum_seconds=120)
        runtime = ci.select_runtime(json.loads((artifacts / "simulator-runtime-inventory.log").read_text())["runtimes"], "27.2")
        types = json.loads(observed("xcrun", "simctl", "list", "devicetypes", "--json"))["devicetypes"]
        model = next((item for item in types if item["name"] == "iPhone SE (3rd generation)"), None)
        if model is None:
            raise ValueError("Exact iPhone SE (3rd generation) is unavailable.")
        device = observed("xcrun", "simctl", "create", "Raiun-Copy-Feedback-" + str(os.getpid()),
                          model["identifier"], runtime["identifier"])
        metadata["simulator"] = {"udid": device, "model": model, "runtime": runtime}
        save()
        require("simulator-boot", ["xcrun", "simctl", "bootstatus", device, "-b"], maximum_seconds=300)
        testing = ["-configuration", "Debug", "-destination", "platform=iOS Simulator,id=" + device,
                   "-parallel-testing-enabled", "NO"]
        selectors = ["-only-testing:" + selector for selector in (HOSTED, UI, AUDIT)]
        metadata["build_arguments"] = common + ["build-for-testing"] + testing + selectors + [
            "-resultBundlePath", str(artifacts / "CopyBuild.xcresult")]
        require("build-for-testing", metadata["build_arguments"])
        metadata["debug_bundle"] = ci.inspect_bundle(Path(build.name) / "DerivedData/Build/Products/Debug-iphonesimulator/Raiun.app",
                                                     packages / "checkouts/AppAuth-iOS")
        allowances = ["-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "120",
                      "-maximum-test-execution-time-allowance", "120"]
        methods = re.findall(r"^\s+func (test\w+)\(", (ci.APP_ROOT / "AppTests/PublicLinksControllerTests.swift").read_text(), re.M)
        metadata["hosted_selectors"] = [HOSTED + "/" + method for method in methods]
        metadata["ui_selectors"] = [UI, AUDIT]
        arguments = common + ["test-without-building"] + testing + allowances
        metadata["hosted_arguments"] = arguments + ["-only-testing:" + HOSTED, "-resultBundlePath", str(hosted_result)]
        phase("hosted-tests", metadata["hosted_arguments"], maximum_seconds=240)
        records("hosted-tests", ["RaiunAppTests.PublicLinksControllerTests " + method for method in methods])
        require("appearance", ["xcrun", "simctl", "ui", device, "appearance", "light"])
        require("text-size", ["xcrun", "simctl", "ui", device, "content_size", "large"])
        metadata["observed_text_size"] = observed("xcrun", "simctl", "ui", device, "content_size")
        if metadata["observed_text_size"] != "large":
            raise ValueError("Simulator did not enter default text size.")
        for name, selector, result in native_results:
            metadata[name + "_arguments"] = arguments + ["-only-testing:" + selector, "-resultBundlePath", str(result)]
            save()
            if refuse_after_native_timeout(metadata, name, selector, artifacts / (name + ".log")):
                save()
                continue
            # Command headroom includes measured launch/finalization overhead.
            # The shared deadline/reserves can still shorten or refuse work.
            phase(name, metadata[name + "_arguments"], maximum_seconds=NATIVE_COMMAND_CAP_SECONDS)
            records(name, ["RaiunUITests.PublicLinksJourneyTests " + selector.rsplit("/", 1)[1]])
            ci.export_result_attachments(result, artifacts, metadata, attempted, phase, save)
        container = Path(observed("xcrun", "simctl", "get_app_container", device, "app.raiun.ios", "data", evidence=True))
        trace = container / "Library/Caches/PublicLinksUITestTrace.json"
        if trace.is_symlink() or not trace.is_file() or trace.stat().st_size > 64 * 1024:
            raise ValueError("Missing or oversized synthetic public-link trace.")
        payload = json.loads(trace.read_text())
        allowed = {"sessionStarted", "createReceived", "createRejectedRepeated", "createRejectedContentType",
                   "createRejectedMalformedForm", "createRejectedFields", "createRejectedPassword", "createAccepted",
                   "revokeReceived", "revokeRejected", "revokeAccepted"}
        if (not isinstance(payload, dict) or set(payload) != {"marker", "events"}
                or payload["marker"] != "RaiunPublicLinksUITestTransport-v1"
                or not isinstance(payload["events"], list) or not 1 <= len(payload["events"]) <= 256
                or any(not isinstance(event, str) or event not in allowed for event in payload["events"])):
            raise ValueError("Unexpected synthetic trace schema.")
        (artifacts / "public-links-trace.json").write_text(json.dumps(payload, indent=2) + "\n")
    except Exception as error:
        metadata["interrupted_stage"] = {"type": type(error).__name__, "description": str(error)}
        metadata["failures"].append("setup-or-evidence")
    finally:
        try:
            for _, _, result in native_results:
                ci.export_result_attachments(result, artifacts, metadata, attempted, phase, save)
                if not result.exists():
                    metadata["failures"].append("missing-native-result-" + result.stem)
                    continue
                manifest = artifacts / "screenshots" / result.stem / "manifest.json"
                try:
                    groups = json.loads(manifest.read_text())
                    if not any("hierarchy" in entry.get("suggestedHumanReadableName", "").lower()
                               for group in groups for entry in group.get("attachments", [])):
                        raise ValueError("No native AX hierarchy exported.")
                except Exception as error:
                    metadata["failures"].append("native-hierarchy-" + result.stem + "-" + type(error).__name__)
            if hosted_result.exists():
                phase("export-hosted", ["xcrun", "xcresulttool", "export", "attachments", "--path", str(hosted_result),
                      "--output-path", str(artifacts / "hosted-attachments")], maximum_seconds=60)
            metadata["source_changes_after"] = observed("git", "status", "--short", "--", ".", WORKFLOW, evidence=True)
            if metadata["source_changes_after"] or ci.RESOLVED_PACKAGES.read_bytes() != lock:
                raise ValueError("Source or package lock changed during validation.")
            if (packages / "checkouts/AppAuth-iOS").exists():
                metadata["packages_after"] = ci.inspect_packages(packages, lock)
        except Exception as error:
            metadata["export_or_inspection_error"] = {"type": type(error).__name__, "description": str(error)}
            metadata["failures"].append("export-or-final-inspection")
        finally:
            try:
                if device:
                    try:
                        phase("simulator-shutdown", ["xcrun", "simctl", "shutdown", device], maximum_seconds=30)
                    finally:
                        phase("simulator-delete", ["xcrun", "simctl", "delete", device], maximum_seconds=30)
            finally:
                build.cleanup()
                save()
    return 1 if metadata["failures"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
