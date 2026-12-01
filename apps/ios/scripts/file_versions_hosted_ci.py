#!/usr/bin/env python3
"""Unsigned validation of only the two version-history hosted suites."""
from collections import Counter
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

WORKFLOW = "../../.github/workflows/ios-version-history-hosted.yml"
SUITES = ("AccountFileVersionsTests", "FileVersionsControllerTests")


def main():
    if (os.environ.get("GITHUB_ACTIONS") != "true"
            or os.environ.get("GITHUB_REF") != "refs/heads/work/ios-version-history-core-20261201"):
        raise SystemExit("Use the isolated version-history branch's disposable macOS runner.")
    artifacts = Path(os.environ["IOS_FILE_VERSIONS_HOSTED_ARTIFACTS"]).resolve()
    artifacts.mkdir(parents=True, exist_ok=True)
    deadline = time.monotonic() + 23 * 60
    metadata = {"schema": 1, "scope": "only AccountFileVersionsTests and FileVersionsControllerTests",
                "not_selected": ["core package tests", "other hosted suites", "UI tests", "Release/device/archive"],
                "acceptance_limit": "synthetic hosted Simulator evidence only; no UI/live-server/physical acceptance",
                "individual_test_allowance_seconds": 120, "script_budget_seconds": 1380,
                "work_reserve_seconds": 90, "export_cleanup_reserve_seconds": 60,
                "requested_model": "iPhone 16 Pro", "requested_runtime": "18.5",
                "requested_xcode": "16.4", "requested_architecture": "x86_64",
                "runner": os.environ.get("ImageVersion", "unknown"), "architecture": platform.machine(),
                "disk_free_bytes_before": shutil.disk_usage(artifacts).free,
                "scratch_cleanup": "owned Simulator and temporary build/formatter directories removed; no build caches uploaded",
                "phases": [], "failures": [], "signing": "disabled; Debug Simulator only"}

    def save():
        (artifacts / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")

    def allocation(name, maximum):
        cleanup = name in {"simulator-shutdown", "simulator-delete"}
        reserve = 0 if cleanup else 60 if name.startswith("export-") else 90
        remaining = deadline - time.monotonic()
        available = remaining - reserve
        return {"remaining_seconds": round(remaining, 2), "reserve_seconds": reserve,
                "timeout_seconds": min(maximum, available) if available > 0 else None}

    def phase(name, arguments, *, cwd=ci.APP_ROOT, maximum_seconds=600):
        started = time.monotonic()
        budget = allocation(name, maximum_seconds)
        allowance = budget["timeout_seconds"]
        with (artifacts / (name + ".log")).open("w") as log:
            if allowance is None:
                code = None
                log.write("Phase not started: reserved budget exhausted.\n")
            else:
                try:
                    process = subprocess.Popen(arguments, cwd=cwd, stdout=log, stderr=subprocess.STDOUT,
                                               text=True, start_new_session=True)
                    try:
                        code = process.wait(timeout=allowance)
                    except subprocess.TimeoutExpired:
                        log.write("Hosted validation phase reached its bounded allowance.\n")
                        log.flush()
                        os.killpg(process.pid, signal.SIGTERM)
                        try:
                            process.wait(timeout=10)
                        except subprocess.TimeoutExpired:
                            os.killpg(process.pid, signal.SIGKILL)
                            process.wait(timeout=10)
                        code = 124
                except OSError as error:
                    log.write(type(error).__name__ + "\n")
                    code = 1
        metadata["phases"].append({"name": name, "seconds": round(time.monotonic() - started, 2),
                                   **budget, "exit_code": code,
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
        budget = allocation("export-observation" if evidence else "observation", 30)
        if budget["timeout_seconds"] is None:
            raise RuntimeError("Observation refused: reserved budget exhausted")
        return subprocess.check_output(arguments, cwd=ci.APP_ROOT, text=True,
                                       timeout=budget["timeout_seconds"]).strip()

    def formatting():
        linted = phase("format-lint", ["swift", "format", "lint", "--strict", "--recursive", *ci.SWIFT_DIRECTORIES])
        with tempfile.TemporaryDirectory(prefix="raiun-versions-format-") as directory:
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
            metadata["formatter_configuration"] = ".swift-format" if config.is_file() else "Swift formatter defaults"
            if config.is_file():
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

    def expected_methods():
        selected = []
        for suite in SUITES:
            text = (ci.APP_ROOT / "AppTests" / (suite + ".swift")).read_text()
            methods = re.findall(r"^\s+func (test\w+)\(", text, re.M)
            if not methods or len(methods) != len(set(methods)):
                raise ValueError("Missing or duplicate hosted methods: " + suite)
            selected.extend("RaiunAppTests." + suite + " " + method for method in methods)
        return selected

    def records(expected):
        text = (artifacts / "hosted-tests.log").read_text()
        starts = re.findall(r"Test Case '-\[([^\]]+)\]' started\.", text)
        terminal = re.findall(r"Test Case '-\[([^\]]+)\]' (passed|failed|skipped) \([\d.]+ seconds\)", text)
        counts = {state: sum(result == state for _, result in terminal) for state in ("passed", "failed", "skipped")}
        begun, ended = Counter(starts), Counter(case for case, _ in terminal)
        counts["incomplete"] = sum((begun - ended).values())
        exceeded = "exceeded execution time allowance" in text
        recoveries = text.count("Restarting after unexpected exit, crash, or test timeout")
        metadata["test_records"] = {"starts": starts, "terminal": terminal, "counts": counts,
                                    "unexpected_terminals": sum((ended - begun).values()),
                                    "allowance_exceeded": exceeded, "runner_recoveries": recoveries}
        if (sorted(starts) != sorted(expected) or sorted(case for case, _ in terminal) != sorted(expected)
                or counts["passed"] != len(expected) or counts["skipped"] or exceeded or recoveries):
            metadata["failures"].append("incomplete-or-unexpected-hosted-results")
        save()

    result = artifacts / "FileVersionsHosted.xcresult"
    device = None
    build = tempfile.TemporaryDirectory(prefix="raiun-versions-hosted-build-")
    packages = Path(build.name) / "SourcePackages"
    lock = ci.RESOLVED_PACKAGES.read_bytes()
    save()
    try:
        metadata["source_commit"] = observed("git", "rev-parse", "HEAD")
        metadata["source_changes"] = observed("git", "status", "--short", "--", ".", WORKFLOW)
        metadata["xcode"] = observed("xcodebuild", "-version")
        metadata["swift"] = observed("swift", "--version")
        if (metadata["source_changes"] or metadata["source_commit"] != os.environ["GITHUB_SHA"]
                or metadata["xcode"].splitlines()[0] != "Xcode 16.4" or metadata["architecture"] != "x86_64"):
            raise ValueError("Require exact clean committed source, Intel and Xcode16.4.")
        metadata["expected_cases"] = expected_methods()
        metadata["selectors"] = ["RaiunAppTests/" + suite for suite in SUITES]
        save()
        if not formatting():
            raise RuntimeError("Strict formatting failed; checkout source was not changed.")
        common = ["xcodebuild", "-project", "Raiun.xcodeproj", "-scheme", "Raiun",
                  "-derivedDataPath", str(Path(build.name) / "DerivedData"),
                  "-clonedSourcePackagesDirPath", str(packages), "-disableAutomaticPackageResolution",
                  "CODE_SIGNING_ALLOWED=NO"]
        require("resolve-packages", common + ["-resolvePackageDependencies"])
        metadata["packages"] = ci.inspect_packages(packages, lock)
        require("simulator-runtime-inventory", ["xcrun", "simctl", "list", "runtimes", "--json"], maximum_seconds=120)
        runtime = ci.select_runtime(json.loads((artifacts / "simulator-runtime-inventory.log").read_text())["runtimes"], "18.5")
        types = json.loads(observed("xcrun", "simctl", "list", "devicetypes", "--json"))["devicetypes"]
        model = next((item for item in types if item["name"] == "iPhone 16 Pro"), None)
        if model is None:
            raise ValueError("Exact iPhone16 Pro model is unavailable.")
        device = observed("xcrun", "simctl", "create", "Raiun-Versions-Hosted-" + str(os.getpid()),
                          model["identifier"], runtime["identifier"])
        metadata["simulator"] = {"udid": device, "model": model, "runtime": runtime}
        save()
        require("simulator-boot", ["xcrun", "simctl", "bootstatus", device, "-b"], maximum_seconds=300)
        testing = ["-configuration", "Debug", "-destination", "platform=iOS Simulator,id=" + device,
                   "-parallel-testing-enabled", "NO"]
        selected = ["-only-testing:" + selector for selector in metadata["selectors"]]
        metadata["build_arguments"] = common + ["build-for-testing"] + testing + selected + [
            "-resultBundlePath", str(artifacts / "FileVersionsBuild.xcresult")]
        require("build-for-testing", metadata["build_arguments"])
        metadata["debug_bundle"] = ci.inspect_bundle(Path(build.name) / "DerivedData/Build/Products/Debug-iphonesimulator/Raiun.app",
                                                     packages / "checkouts/AppAuth-iOS")
        metadata["test_arguments"] = common + ["test-without-building"] + testing + selected + [
            "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "120",
            "-maximum-test-execution-time-allowance", "120", "-resultBundlePath", str(result)]
        save()
        phase("hosted-tests", metadata["test_arguments"])
        records(metadata["expected_cases"])
    except Exception as error:
        metadata["interrupted_stage"] = {"type": type(error).__name__, "description": str(error)}
        metadata["failures"].append("setup-or-inspection")
    finally:
        try:
            if result.exists():
                phase("export-hosted", ["xcrun", "xcresulttool", "export", "attachments", "--path", str(result),
                      "--output-path", str(artifacts / "attachments")], maximum_seconds=90)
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
