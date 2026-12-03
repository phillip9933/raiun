#!/usr/bin/env python3
"""Isolated, strict Search observer comparison; no product acceptance inference."""
import difflib
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import stat
import subprocess
import tempfile
import time
import uuid

import ci

BRANCH = "refs/heads/work/ios-search-probe-compare-20261201"
CASES = {mode: "RaiunUITests/SearchJourneyTests/testMaximumSearchWithGeometryProbe" + mode.title()
         for mode in ("on", "off")}
STAGES = ("settled-maximum-empty-before-audit", "settled-maximum-query-restored-before-audit",
          "settled-maximum-positive-before-audit")
AX5 = "accessibility-extra-extra-extra-large"
SOURCE_PATHS = (".", "../../.github/workflows/ios-search-probe-compare.yml")
SCRIPT_SECONDS = 1440
CLEANUP_SECONDS = 90
# Reserve the full case allowance plus one minute for command and evidence work.
# Each independent lane builds and runs exactly one unchanged native case.
CASE_FLOOR_SECONDS = 180
OFF_CONTROL_BYTES = b'{"kind":"RaiunSearchProbeOffControl-v1","measurement":false}\n'


def selected_cases(mode):
    if mode not in CASES:
        raise ValueError("Select exactly on or off for the isolated Search lane")
    return {mode: CASES[mode]}


def require_capacity(remaining, cases_left):
    if remaining < CLEANUP_SECONDS + CASE_FLOOR_SECONDS * cases_left:
        raise ValueError("Insufficient remaining comparison/evidence/cleanup budget")


def test_records(log, selector):
    target, suite, method = selector.split("/")
    expected = target + "." + suite + " " + method
    starts = re.findall(r"Test Case '-\[([^\]]+)\]' started\.", log)
    terminal = re.findall(r"Test Case '-\[([^\]]+)\]' (passed|failed|skipped) \(([\d.]+) seconds\)", log)
    record = {"expected": expected, "starts": starts, "terminals": terminal,
              "allowances": log.count("exceeded execution time allowance"),
              "recoveries": log.count("Restarting after unexpected exit, crash, or test timeout"),
              "error_lines": [line for line in log.splitlines() if ": error:" in line]}
    valid = (starts == [expected] and len(terminal) == 1 and terminal[0][0] == expected
             and terminal[0][1] in {"passed", "failed"}
             and not record["allowances"] and not record["recoveries"])
    return record, valid


def trace_identity(directory):
    source = directory / "searchFull.json"
    if (directory.is_symlink() or source.is_symlink() or not source.is_file()
            or source.stat().st_size > 256 * 1024):
        raise ValueError("Missing, linked or oversized Search geometry trace")
    status = source.stat()
    if not stat.S_ISREG(status.st_mode) or status.st_nlink != 1:
        raise ValueError("Search geometry must be one regular unshared file")
    return {"device": status.st_dev, "inode": status.st_ino, "mtime_ns": status.st_mtime_ns,
            "size": status.st_size, "sha256": hashlib.sha256(source.read_bytes()).hexdigest()}


def require_unchanged_trace(before, after):
    if before != after:
        raise ValueError("Probe-off changed or replaced its helper-owned negative control")


def create_off_control(container, device):
    # The container is returned for this just-created Simulator and fixed app ID.
    if (not container.is_absolute() or not container.is_dir()
            or tuple(container.parts[-7:-1]) != ("Devices", device, "data", "Containers", "Data", "Application")):
        raise ValueError("Off control requires the fresh owned Simulator app container")
    uuid.UUID(device)
    uuid.UUID(container.name)
    if any(path.is_symlink() for path in [container, *list(container.parents)[:6]]):
        raise ValueError("Off control container ancestry must not be linked")
    directory = container
    for name in ("Library", "Caches", "SettingsSectionGeometry"):
        directory = directory / name
        if directory.is_symlink():
            raise ValueError("Off control parent must not be linked")
        if directory.exists():
            if not directory.is_dir():
                raise ValueError("Off control parent must be a directory")
        else:
            directory.mkdir(mode=0o700)
    source = directory / "searchFull.json"
    descriptor = os.open(source, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "wb") as stream:
        status = os.fstat(stream.fileno())
        if not stat.S_ISREG(status.st_mode) or status.st_nlink != 1 or status.st_uid != os.getuid():
            raise ValueError("Off control must be a fresh regular file owned by this helper")
        stream.write(OFF_CONTROL_BYTES)
        stream.flush()
        os.fsync(stream.fileno())
    identity = trace_identity(directory)
    if identity["sha256"] != hashlib.sha256(OFF_CONTROL_BYTES).hexdigest():
        raise ValueError("Off control bytes changed during exclusive creation")
    return directory, identity


def capture_pairs(directory, selector, mode):
    manifest = json.loads((directory / "manifest.json").read_text())
    _, suite, method = selector.split("/")
    groups = [group for group in manifest if group.get("testIdentifier") == suite + "/" + method + "()"]
    if len(groups) != 1:
        raise ValueError("Missing or ambiguous case-associated native attachment group")
    attachments = groups[0]["attachments"]
    observed = {}
    arguments = "--ui-testing --ui-theme light --ui-search-results --ui-search-probe-comparison " + mode
    for stage in STAGES:
        prefixes = {
            "PNG": "light-account-search-" + stage + "-in-memory-synthetic_",
            "AX": "light-account-search-" + stage + "-hierarchy-in-memory-synthetic_",
            "provenance": "account-search-" + stage + "-synthetic-provenance_",
        }
        observed[stage] = {}
        for kind, prefix in prefixes.items():
            matches = [a for a in attachments if a.get("suggestedHumanReadableName", "").startswith(prefix)]
            if len(matches) != 1:
                raise ValueError("Missing or ambiguous native " + kind + " for " + stage)
            name = matches[0]["exportedFileName"]
            if Path(name).name != name or "\\" in name:
                raise ValueError("Invalid exported attachment filename")
            path = directory / name
            if path.is_symlink() or not path.is_file() or not 0 < path.stat().st_size <= 32 * 1024 * 1024:
                raise ValueError("Missing, linked or oversized native attachment")
            payload = path.read_bytes()
            if kind == "PNG" and not payload.startswith(b"\x89PNG\r\n\x1a\n"):
                raise ValueError("Native screenshot is not PNG")
            if kind == "AX" and "Attributes: Application" not in payload.decode("utf-8"):
                raise ValueError("Native hierarchy attachment is invalid")
            if kind == "provenance" and ("launch arguments=" + arguments not in payload.decode("utf-8")
                                         or "stage=" + stage not in payload.decode("utf-8")):
                raise ValueError("Native capture launch provenance differs from selected comparison")
            observed[stage][kind] = {"file": name, "bytes": len(payload),
                                     "sha256": hashlib.sha256(payload).hexdigest()}
    return observed


def main():
    if os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("GITHUB_REF") != BRANCH:
        raise SystemExit("Use this isolated branch's disposable GitHub macOS runner")
    selected = selected_cases(os.environ.get("IOS_SEARCH_COMPARE_MODE"))
    artifacts = Path(os.environ["IOS_SEARCH_COMPARE_ARTIFACTS"]).resolve()
    artifacts.mkdir(parents=True, exist_ok=False)
    deadline = time.monotonic() + SCRIPT_SECONDS
    metadata = {"schema": 1, "experiment": "Search observer on/off; no product acceptance",
                "mode": next(iter(selected)),
                "source_commit": ci.output("git", "rev-parse", "HEAD"),
                "ios_source_tree": ci.output("git", "rev-parse", "HEAD:apps/ios"),
                "source_changes": ci.output("git", "status", "--short", "--", *SOURCE_PATHS),
                "runner": os.environ.get("ImageVersion", "unknown"),
                "model": "iPhone 16 Pro", "runtime": "18.5", "signing": "disabled; Debug Simulator only",
                "release_validation": "not selected; actual Release seam absence remains pending",
                "script_budget_seconds": SCRIPT_SECONDS, "phase_maximum_seconds": 600,
                "cleanup_reserve_seconds": CLEANUP_SECONDS, "case_admission_floor_seconds": CASE_FLOOR_SECONDS,
                "individual_test_allowance_seconds": 120, "expected_cases": selected,
                "pair_case_selectors": CASES,
                "required_cases": {mode: {"status": "not-started"} for mode in selected},
                "data_mode": "paired fixed synthetic Search transport; original strict all audit",
                "phases": [], "failures": [], "screenshots": []}

    def save():
        (artifacts / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")

    def phase(name, arguments, *, cwd=ci.APP_ROOT, maximum_seconds=600):
        started = time.monotonic()
        cleanup = name in {"simulator-shutdown", "simulator-delete"}
        available = deadline - started - (0 if cleanup else CLEANUP_SECONDS)
        if available <= 0:
            metadata["failures"].append(name + "-budget-refused")
            save()
            return False
        # Leave the same bounded termination grace inside the cleanup deadline.
        if cleanup and available <= 20:
            metadata["failures"].append(name + "-cleanup-budget-refused")
            save()
            return False
        timeout = min(30 if cleanup else maximum_seconds, available - (20 if cleanup else 0))
        try:
            with (artifacts / (name + ".log")).open("w") as log:
                process = subprocess.Popen(arguments, cwd=cwd, stdout=log, stderr=subprocess.STDOUT,
                                           text=True, start_new_session=True)
                try:
                    code = process.wait(timeout=timeout)
                except subprocess.TimeoutExpired:
                    log.write("Comparison phase exceeded bounded deadline.\n")
                    log.flush()
                    os.killpg(process.pid, signal.SIGTERM)
                    try:
                        process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        os.killpg(process.pid, signal.SIGKILL)
                        process.wait(timeout=10)
                    code = 124
        except OSError as error:
            code = 1
            metadata.setdefault("phase_errors", {})[name] = type(error).__name__
        metadata["phases"].append({"name": name, "seconds": round(time.monotonic() - started, 2),
                                   "timeout_seconds": round(timeout, 2), "exit_code": code})
        if code:
            metadata["failures"].append(name)
        print(name + ": exit " + str(code), flush=True)
        save()
        return code == 0

    def require(name, arguments, **options):
        if not phase(name, arguments, **options):
            raise RuntimeError("Required phase failed: " + name)

    def observed(name, arguments, maximum_seconds=30):
        require(name, arguments, maximum_seconds=maximum_seconds)
        return (artifacts / (name + ".log")).read_text().strip()

    def formatting():
        linted = phase("format-lint", ["swift", "format", "lint", "--strict", "--recursive", *ci.SWIFT_DIRECTORIES])
        with tempfile.TemporaryDirectory(prefix="raiun-search-compare-format-") as temporary:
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
        if not linted or not formatted or patch:
            raise RuntimeError("Strict formatting failed; correction preserved without changing checkout")

    device = None
    build = tempfile.TemporaryDirectory(prefix="raiun-search-compare-build-")
    results = {mode: artifacts / ("SearchProbe" + mode.title() + ".xcresult") for mode in selected}
    attempted = set()
    packages = Path(build.name) / "SourcePackages"
    lock = ci.RESOLVED_PACKAGES.read_bytes()
    save()
    try:
        metadata["xcode"] = observed("xcode-version", ["xcodebuild", "-version"])
        metadata["swift"] = observed("swift-version", ["swift", "--version"])
        if metadata["xcode"].splitlines()[0] != "Xcode 16.4" or platform.machine() != "x86_64":
            raise ValueError("Comparison requires Intel Xcode 16.4 exactly")
        if metadata["source_changes"] or metadata["source_commit"] != os.environ["GITHUB_SHA"]:
            raise ValueError("Comparison requires exact clean committed source")
        formatting()
        common = ["xcodebuild", "-project", "Raiun.xcodeproj", "-scheme", "Raiun",
                  "-derivedDataPath", str(Path(build.name) / "DerivedData"),
                  "-clonedSourcePackagesDirPath", str(packages), "-disableAutomaticPackageResolution",
                  "CODE_SIGNING_ALLOWED=NO",
                  "SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG SEARCH_PROBE_COMPARISON_DIAGNOSTIC"]
        require("resolve-packages", common + ["-resolvePackageDependencies"])
        metadata["packages"] = ci.inspect_packages(packages, lock)
        runtimes = json.loads(observed("runtime-inventory", ["xcrun", "simctl", "list", "runtimes", "--json"], 120))["runtimes"]
        runtime = ci.select_runtime(runtimes, "18.5")
        types = json.loads(observed("device-types", ["xcrun", "simctl", "list", "devicetypes", "--json"]))["devicetypes"]
        models = [item for item in types if item["name"] == "iPhone 16 Pro"]
        if len(models) != 1:
            raise ValueError("Exactly one iPhone 16 Pro device type is required")
        device = observed("simulator-create", ["xcrun", "simctl", "create", "Raiun-Search-Compare-" + str(os.getpid()),
                                               models[0]["identifier"], runtime["identifier"]])
        metadata["simulator"] = {"udid": device, "model": models[0], "runtime": runtime, "fresh_owned": True}
        require("simulator-boot", ["xcrun", "simctl", "bootstatus", device, "-b"])
        require("appearance", ["xcrun", "simctl", "ui", device, "appearance", "light"])
        testing = ["-configuration", "Debug", "-destination", "platform=iOS Simulator,id=" + device,
                   "-parallel-testing-enabled", "NO", "-test-timeouts-enabled", "YES",
                   "-default-test-execution-time-allowance", "120", "-maximum-test-execution-time-allowance", "120"]
        require("build-for-testing", common + ["build-for-testing"] + testing
                + ["-only-testing:" + case for case in selected.values()])
        bundle = Path(build.name) / "DerivedData/Build/Products/Debug-iphonesimulator/Raiun.app"
        metadata["debug_bundle"] = ci.inspect_bundle(bundle, packages / "checkouts/AppAuth-iOS")
        binaries = [bundle / "Raiun"] + ([bundle / "Raiun.debug.dylib"] if (bundle / "Raiun.debug.dylib").exists() else [])
        if not any(b"--ui-search-probe-comparison" in path.read_bytes() for path in binaries):
            raise ValueError("Debug comparison launch flag is absent from actual app code")
        metadata["comparison_debug_marker_present"] = True
        require("install-debug-app", ["xcrun", "simctl", "install", device, str(bundle)])
        container = Path(observed("initial-container", ["xcrun", "simctl", "get_app_container", device, "app.raiun.ios", "data"]))
        directory = container / "Library/Caches/SettingsSectionGeometry"
        if (directory / "searchFull.json").exists() or (directory / "searchFull.json").is_symlink():
            raise ValueError("Fresh owned Simulator unexpectedly contains a prior Search trace")
        for mode, selector in selected.items():
            require_capacity(deadline - time.monotonic(), 1)
            case = metadata["required_cases"][mode]
            before = None
            if mode == "off":
                directory, before = create_off_control(container, device)
                control = artifacts / "off-control"
                control.mkdir()
                (control / "helper-control.json").write_bytes(OFF_CONTROL_BYTES)
                case["off_control"] = {
                    "origin": "exclusive helper negative control; not an on trace or native measurement",
                    "owned_container": str(container), "artifact": "off-control/helper-control.json",
                    "identity": before,
                }
            case["trace_before"] = before
            require(mode + "-set-AX5", ["xcrun", "simctl", "ui", device, "content_size", AX5])
            case["content_size_before"] = observed(mode + "-observe-AX5-before", ["xcrun", "simctl", "ui", device, "content_size"])
            if case["content_size_before"] != AX5:
                raise ValueError("Case did not begin at observed AX5")
            case["started_ns"] = time.time_ns()
            case["status"] = "started"
            save()
            passed = phase("native-" + mode, common + ["test-without-building"] + testing
                           + ["-only-testing:" + selector, "-resultBundlePath", str(results[mode])])
            log = artifacts / ("native-" + mode + ".log")
            record, valid = test_records(log.read_text() if log.exists() else "", selector)
            case["records"] = record
            case["status"] = record["terminals"][0][1] if valid else "invalid-or-incomplete"
            case["audit_outcome"] = ("passed with complete case" if case["status"] == "passed"
                                     else "failed or not established; inspect retained error lines and attachments")
            if not valid or passed != (case["status"] == "passed"):
                metadata["failures"].append(mode + "-case-reconciliation")
            save()
            case["content_size_after"] = observed(mode + "-observe-AX5-after", ["xcrun", "simctl", "ui", device, "content_size"])
            if case["content_size_after"] != AX5:
                raise ValueError("Case did not finish at observed AX5")
            ci.export_result_attachments(results[mode], artifacts, metadata, attempted, phase, save)
            # Preserve available trace/control evidence even if the native case
            # timed out before producing every required positive-state capture.
            try:
                container = Path(observed(mode + "-container", ["xcrun", "simctl", "get_app_container", device, "app.raiun.ios", "data"]))
                directory = container / "Library/Caches/SettingsSectionGeometry"
                after = trace_identity(directory)
                case["trace_after"] = after
                if mode == "on":
                    case["geometry"] = ci.collect_geometry_files(directory, artifacts / "probe-on", ["searchFull.json"],
                                                                 {"searchFull.json": case["started_ns"]})
                else:
                    require_unchanged_trace(before, after)
                    case["geometry"] = "Unchanged helper negative control; no native off measurements"
            except Exception as error:
                case["geometry_error"] = {"type": type(error).__name__, "description": str(error)}
                metadata["failures"].append(mode + "-geometry-evidence")
            save()
            try:
                case["captures"] = capture_pairs(artifacts / "screenshots" / results[mode].stem, selector, mode)
            except Exception as error:
                case["capture_error"] = {"type": type(error).__name__, "description": str(error)}
                metadata["failures"].append(mode + "-required-captures")
            save()
    except Exception as error:
        metadata["interrupted_stage"] = {"type": type(error).__name__, "description": str(error)}
        metadata["failures"].append("comparison-setup-or-evidence")
    finally:
        for result in results.values():
            ci.export_result_attachments(result, artifacts, metadata, attempted, phase, save)
        try:
            metadata["packages_after"] = ci.inspect_packages(packages, lock)
            metadata["source_commit_after"] = observed("source-commit-after", ["git", "rev-parse", "HEAD"])
            if metadata["source_commit_after"] != metadata["source_commit"]:
                raise ValueError("Committed source changed during the selected comparison lane")
            metadata["source_changes_after"] = observed("source-after", ["git", "status", "--short", "--", *SOURCE_PATHS])
            if metadata["source_changes_after"]:
                metadata["failures"].append("source-changed")
        except Exception as error:
            metadata["final_inspection_error"] = type(error).__name__
            metadata["failures"].append("final-source-or-package-inspection")
        try:
            if device:
                phase("simulator-shutdown", ["xcrun", "simctl", "shutdown", device])
                phase("simulator-delete", ["xcrun", "simctl", "delete", device])
        finally:
            build.cleanup()
            if any(case["status"] != "passed" for case in metadata["required_cases"].values()):
                metadata["failures"].append("required-comparison-cases-not-all-passed")
            save()
    return 1 if metadata["failures"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
