#!/usr/bin/env python3
"""Check app-lock adapters or complete hosted services on an unsigned Simulator."""
import argparse
from collections import Counter
import difflib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import signal
import subprocess
import tempfile
import time

import ci

WORKFLOW = "../../.github/workflows/ios-app-lock-hosted.yml"
SUITES = ("AppLockPreferencesTests", "DeviceAuthenticationTests")
ADAPTER_MARKERS = (b"RaiunAppLockPreferencesTestRoot-v1", b"RaiunAppLockAuthenticationTestDriver-v1")
CONTROLLER_MARKER = b"RaiunAppLockControllerHostedFixture-v1"
SERVICE_SUITES = ("AppLockControllerTests", "AppStoreAppLockTests", "FileLibraryAppLockTests")
PHYSICAL_PROTECTION_CASES = (
    "RaiunAppTests.UploadStagingNativeTests testImportedCopyReportsCompleteProtectionOnPhysicalDevice",
    "RaiunAppTests.UploadPickerCopyTests testAcceptedCopyAndReceiptReportCompleteProtectionOnPhysicalDevice",
)
FACE_ID_REASON = "Use Face ID to unlock protected app data."


def inspect_adapters(bundle, *, debug, mode="adapters"):
    binaries = [bundle / "Raiun"]
    companion = bundle / "Raiun.debug.dylib"
    if companion.exists():
        if not debug:
            raise ValueError("Release contains a Debug companion library")
        binaries.append(companion)
    contents = [path.read_bytes() for path in binaries]
    markers = ADAPTER_MARKERS + ((CONTROLLER_MARKER,) if mode != "adapters" else ())
    for marker in markers:
        if any(marker in content for content in contents) != debug:
            raise ValueError("App-lock test driver boundary differs from configuration")
    with (bundle / "Info.plist").open("rb") as source:
        if plistlib.load(source).get("NSFaceIDUsageDescription") != FACE_ID_REASON:
            raise ValueError("Missing or unexpected Face ID purpose string")
    return {"binaries": [path.name for path in binaries], "markers": [marker.decode() for marker in markers],
            "expected": "present in Debug" if debug else "absent from Release", "face_id_purpose": FACE_ID_REASON,
            "limitation": "literal controls supplement source review; no lock UI, scene coverage or physical authentication acceptance"}


def selected_cases(root, mode="adapters"):
    if mode not in {"adapters", "services"}:
        raise ValueError("Unknown app-lock validation mode")
    suites = SUITES
    if mode == "services":
        suites = tuple(path.stem for path in sorted((root / "AppTests").glob("*Tests.swift")))
        if not set(SUITES + SERVICE_SUITES).issubset(suites):
            raise ValueError("Missing required app-lock hosted suites")
    selectors, expected = [], []
    for suite in suites:
        source = (root / "AppTests" / (suite + ".swift")).read_text()
        classes = re.findall(r"\bclass\s+(\w+)\s*:\s*XCTestCase\b", source)
        if mode == "services" and classes != [suite]:
            raise ValueError("Hosted suite name does not match its source: " + suite)
        methods = re.findall(r"^\s+func (test\w+)\(", source, re.M)
        if not methods or len(methods) != len(set(methods)):
            raise ValueError("Missing or duplicate adapter methods: " + suite)
        selectors.extend("RaiunAppTests/" + suite + "/" + method for method in methods)
        expected.extend("RaiunAppTests." + suite + " " + method for method in methods)
    return selectors, expected


def summarize_records(text, expected, *, allowed_skips=()):
    starts = re.findall(r"Test Case '-\[([^\]]+)\]' started\.", text)
    terminal = re.findall(r"Test Case '-\[([^\]]+)\]' (passed|failed|skipped) \([\d.]+ seconds\)", text)
    begun, ended = Counter(starts), Counter(case for case, _ in terminal)
    counts = {state: sum(result == state for _, result in terminal) for state in ("passed", "failed", "skipped")}
    counts["incomplete"] = sum((begun - ended).values())
    allowance = "exceeded execution time allowance" in text
    recoveries = text.count("Restarting after unexpected exit, crash, or test timeout")
    skipped = [case for case, state in terminal if state == "skipped"]
    return {"starts": starts, "terminal": terminal, "counts": counts,
            "allowance_exceeded": allowance, "runner_recoveries": recoveries,
            "accepted": bool(expected) and len(expected) == len(set(expected))
            and sorted(starts) == sorted(expected) and sorted(case for case, _ in terminal) == sorted(expected)
            and set(skipped).issubset(allowed_skips)
            and counts["passed"] + counts["skipped"] == len(expected) and not allowance and not recoveries}


def phase_budget(name, remaining, maximum=600):
    reserve = 0 if name in {"simulator-shutdown", "simulator-delete"} else 60 if name.startswith("export-") else 90
    available = remaining - reserve
    return {"remaining_seconds": round(remaining, 2), "reserve_seconds": reserve,
            "timeout_seconds": min(maximum, 600, available) if available > 0 and maximum > 0 else None}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("adapters", "services", "release"), default="adapters")
    mode = parser.parse_args().mode
    if (os.environ.get("GITHUB_ACTIONS") != "true"
            or os.environ.get("GITHUB_REF") != "refs/heads/work/ios-app-lock-20261201"):
        raise SystemExit("Use the isolated app-lock branch's disposable macOS runner.")
    artifacts = Path(os.environ["IOS_APP_LOCK_ARTIFACTS"]).resolve()
    artifacts.mkdir(parents=True, exist_ok=True)
    deadline = time.monotonic() + 23 * 60
    metadata = {"schema": 2, "mode": mode,
                "scope": {"services": "complete hosted app regression suites and Debug inspection",
                          "release": "unsigned Release Simulator compilation and exclusion inspection",
                          "adapters": "two app-lock adapter suites and Release Simulator compilation"}[mode],
                "acceptance_limit": "synthetic hosted contracts only; no lock UI, scene coverage or physical authentication acceptance",
                "not_selected": ["package tests", "UI tests", "device/archive/signing"] + ({"adapters": ["other hosted suites"], "services": ["Release compilation (separate required job)"], "release": ["hosted tests (separate required job)", "Debug compilation"]}[mode]),
                "budget_provenance": "same 25-minute job/23-minute script/600-second phases; services and Release split after measured 62897 Release timeout",
                "individual_test_allowance_seconds": 120, "script_budget_seconds": 1380,
                "runner": os.environ.get("ImageVersion", "unknown"), "architecture": platform.machine(),
                "disk_free_bytes_before": shutil.disk_usage(artifacts).free,
                "scratch_cleanup": "owned Simulator and temporary formatter/build trees removed; no build caches uploaded",
                "phases": [], "failures": [], "signing": "disabled"}

    def save():
        (artifacts / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")

    def phase(name, arguments, *, cwd=ci.APP_ROOT, maximum_seconds=600):
        started = time.monotonic()
        budget = phase_budget(name, deadline - started, maximum_seconds)
        with (artifacts / (name + ".log")).open("w") as log:
            if budget["timeout_seconds"] is None:
                code = None
                log.write("Phase not started: reserved budget exhausted.\n")
            else:
                try:
                    process = subprocess.Popen(arguments, cwd=cwd, stdout=log, stderr=subprocess.STDOUT,
                                               text=True, start_new_session=True)
                    try:
                        code = process.wait(timeout=budget["timeout_seconds"])
                    except subprocess.TimeoutExpired:
                        log.write("App-lock validation phase reached its bounded allowance.\n")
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
                                   **budget, "exit_code": code})
        if code != 0:
            metadata["failures"].append(name)
        save()
        print(name + ": " + str(code), flush=True)
        return code == 0

    def require(name, arguments, **options):
        if not phase(name, arguments, **options):
            raise RuntimeError("Required phase failed: " + name)

    def observed(*arguments, evidence=False):
        allowance = phase_budget("export-observation" if evidence else "observation", deadline - time.monotonic(), 30)["timeout_seconds"]
        if allowance is None:
            raise RuntimeError("Observation refused: reserved budget exhausted")
        return subprocess.check_output(arguments, cwd=ci.APP_ROOT, text=True, timeout=allowance).strip()

    def formatting():
        linted = phase("format-lint", ["swift", "format", "lint", "--strict", "--recursive", *ci.SWIFT_DIRECTORIES])
        with tempfile.TemporaryDirectory(prefix="raiun-lock-format-") as directory:
            scratch, files = Path(directory), []
            for group in ci.SWIFT_DIRECTORIES:
                for source in (ci.APP_ROOT / group).rglob("*.swift"):
                    relative = source.relative_to(ci.APP_ROOT)
                    target = scratch / relative
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(source, target)
                    files.append((relative, source, target))
            config = ci.APP_ROOT / ".swift-format"
            if config.is_file():
                shutil.copy2(config, scratch / config.name)
            formatted = phase("format-suggestion", ["swift", "format", "format", "--in-place", "--recursive", *ci.SWIFT_DIRECTORIES], cwd=scratch)
            patch = []
            if formatted:
                for relative, source, target in sorted(files):
                    patch.extend(difflib.unified_diff(source.read_text().splitlines(keepends=True),
                                 target.read_text().splitlines(keepends=True),
                                 fromfile="a/apps/ios/" + str(relative), tofile="b/apps/ios/" + str(relative)))
            (artifacts / "format.patch").write_text("".join(patch))
        return linted and formatted and not patch

    device = None
    result = artifacts / "AppLockHosted.xcresult"
    build = tempfile.TemporaryDirectory(prefix="raiun-lock-build-")
    products = Path(build.name) / "DerivedData/Build/Products"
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
        selectors, expected = selected_cases(ci.APP_ROOT, mode) if mode != "release" else ([], [])
        metadata.update(selectors=selectors, expected_cases=expected)
        save()
        if not formatting():
            raise RuntimeError("Strict formatting failed; checkout source was not changed.")
        common = ["xcodebuild", "-project", "Raiun.xcodeproj", "-scheme", "Raiun",
                  "-derivedDataPath", str(Path(build.name) / "DerivedData"),
                  "-clonedSourcePackagesDirPath", str(packages), "-disableAutomaticPackageResolution", "CODE_SIGNING_ALLOWED=NO"]
        require("resolve-packages", common + ["-resolvePackageDependencies"])
        metadata["packages"] = ci.inspect_packages(packages, lock)
        if mode != "release":
            require("simulator-runtime-inventory", ["xcrun", "simctl", "list", "runtimes", "--json"], maximum_seconds=120)
            runtime = ci.select_runtime(json.loads((artifacts / "simulator-runtime-inventory.log").read_text())["runtimes"], "18.5")
            types = json.loads(observed("xcrun", "simctl", "list", "devicetypes", "--json"))["devicetypes"]
            model = next((item for item in types if item["name"] == "iPhone 16 Pro"), None)
            if model is None:
                raise ValueError("Exact iPhone16 Pro model is unavailable.")
            device = observed("xcrun", "simctl", "create", "Raiun-App-Lock-" + str(os.getpid()), model["identifier"], runtime["identifier"])
            metadata["simulator"] = {"udid": device, "model": model, "runtime": runtime}
            save()
            require("simulator-boot", ["xcrun", "simctl", "bootstatus", device, "-b"], maximum_seconds=300)
            testing = ["-configuration", "Debug", "-destination", "platform=iOS Simulator,id=" + device, "-parallel-testing-enabled", "NO"]
            selected = ["-only-testing:" + selector for selector in selectors]
            require("build-for-testing", common + ["build-for-testing", *testing, *selected, "-resultBundlePath", str(artifacts / "AppLockBuild.xcresult")])
            metadata["debug_bundle"] = ci.inspect_bundle(products / "Debug-iphonesimulator/Raiun.app", packages / "checkouts/AppAuth-iOS")
            metadata["debug_adapters"] = inspect_adapters(products / "Debug-iphonesimulator/Raiun.app", debug=True, mode=mode)
            arguments = common + ["test-without-building", *testing, *selected, "-test-timeouts-enabled", "YES",
                                  "-default-test-execution-time-allowance", "120", "-maximum-test-execution-time-allowance", "120",
                                  "-resultBundlePath", str(result)]
            metadata["test_arguments"] = arguments
            phase("hosted-tests", arguments)
            allowed_skips = PHYSICAL_PROTECTION_CASES if mode == "services" else ()
            metadata["allowed_physical_protection_skips"] = list(allowed_skips)
            records = summarize_records((artifacts / "hosted-tests.log").read_text(), expected, allowed_skips=allowed_skips)
            metadata["test_records"] = records
            if not records["accepted"]:
                metadata["failures"].append("incomplete-or-unexpected-hosted-results")
        if mode != "services":
            require("release-compile", common + ["build", "-configuration", "Release", "-destination", "generic/platform=iOS Simulator"])
            metadata["release_bundle"] = ci.inspect_bundle(products / "Release-iphonesimulator/Raiun.app", packages / "checkouts/AppAuth-iOS")
            metadata["release_adapters"] = inspect_adapters(products / "Release-iphonesimulator/Raiun.app", debug=False, mode=mode)
    except Exception as error:
        metadata["interrupted_stage"] = {"type": type(error).__name__, "description": str(error)}
        metadata["failures"].append("setup-or-inspection")
    finally:
        try:
            if result.exists():
                phase("export-hosted", ["xcrun", "xcresulttool", "export", "attachments", "--path", str(result),
                      "--output-path", str(artifacts / "attachments")], maximum_seconds=90)
            elif mode != "release":
                metadata["failures"].append("missing-hosted-result")
            metadata["source_changes_after"] = observed("git", "status", "--short", "--", ".", WORKFLOW, evidence=True)
            if metadata["source_changes_after"] or ci.RESOLVED_PACKAGES.read_bytes() != lock:
                raise ValueError("Source or package lock changed during validation.")
            if (packages / "checkouts/AppAuth-iOS").exists():
                metadata["packages_after"] = ci.inspect_packages(packages, lock)
        except Exception as error:
            metadata["final_inspection_error"] = type(error).__name__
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
