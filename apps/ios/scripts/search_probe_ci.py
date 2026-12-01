#!/usr/bin/env python3
"""One existing maximum-text Search journey; navigation experiment, not product acceptance."""
import difflib
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import tempfile
import time

import ci

TEST = "RaiunUITests/SearchJourneyTests/testSearchResultsAtSettledMaximumTextSize"
MODELS = {"phone": "iPhone 16 Pro", "tablet": "iPad Pro 11-inch (M4)"}
SOURCE_PATHS = (".", "../../.github/workflows/ios-search-diagnostic.yml")


def diagnostic_launch_arguments(mode, family):
    if mode not in {"observe", "uninstrumented", "native-field", "fixed-size-comparison", "short-prompt-comparison"} or family not in MODELS:
        raise ValueError("Select a known Search diagnostic mode and device family")
    if mode in {"fixed-size-comparison", "short-prompt-comparison"} and family != "phone":
        raise ValueError("Search query comparisons are admitted only on the phone lane")
    arguments = ["--ui-testing", "--ui-theme", "light", "--ui-search-results"]
    if mode == "observe":
        arguments.append("--ui-search-geometry-probe")
    if mode in {"native-field", "fixed-size-comparison", "short-prompt-comparison"}:
        arguments.append("--ui-search-native-field-probe")
    if mode == "fixed-size-comparison":
        arguments.append("--ui-search-query-fixed-size-comparison")
    if mode == "short-prompt-comparison":
        arguments.append("--ui-search-query-short-prompt-comparison")
    return arguments


def collect_native_field_geometry(directory, destination, started_ns):
    source = directory / "searchNativeField.json"
    if (directory.is_symlink() or {path.name for path in directory.iterdir()} != {source.name}
            or source.is_symlink() or not source.is_file() or source.stat().st_size > 128 * 1024):
        raise ValueError("Missing, unexpected or oversized native field trace")
    modified_ns = source.stat().st_mtime_ns
    if modified_ns < started_ns:
        raise ValueError(f"Stale native field trace: modified_ns={modified_ns}, required_after_ns={started_ns}")
    payload = json.loads(source.read_text())
    reasons = {"attached", "layout", "swiftUIUpdate", "contentSizeNotification", "keyboardHidden", "disappeared"}
    categories = {"extraSmall", "small", "medium", "large", "extraLarge", "extraExtraLarge", "extraExtraExtraLarge",
                  "accessibilityMedium", "accessibilityLarge", "accessibilityExtraLarge",
                  "accessibilityExtraExtraLarge", "accessibilityExtraExtraExtraLarge", "unavailable"}
    swiftui = {"xSmall", "small", "medium", "large", "xLarge", "xxLarge", "xxxLarge", "unavailable"}
    swiftui.update("accessibility" + str(value) for value in range(1, 6))
    fixed = {"schema": 1, "synthetic": True, "mode": "searchNativeField", "maximumEvents": 128,
             "maximumWrites": 32, "trailingLayoutMayBeMissing": True}
    if (type(payload) is not dict
            or set(payload) != set(fixed) | {"atEventLimit", "atWriteLimit", "checkpoint", "events"}
            or any(type(payload[key]) is not type(value) or payload[key] != value for key, value in fixed.items())
            or any(type(payload[key]) is not bool for key in ("atEventLimit", "atWriteLimit"))
            or payload["checkpoint"] not in reasons - {"layout", "swiftUIUpdate"}
            or type(payload["events"]) is not list
            or not 1 <= len(payload["events"]) <= 128):
        raise ValueError("Invalid native field trace envelope")
    matched = font_samples = 0
    for sequence, event in enumerate(payload["events"]):
        if (type(event) is not dict or set(event) != {"sequence", "uptime", "reason", "sample"}
                or type(event["sequence"]) is not int
                or event["sequence"] != sequence or event["reason"] not in reasons
                or type(event["uptime"]) not in (int, float) or not math.isfinite(event["uptime"])):
            raise ValueError("Invalid native field event")
        sample = event["sample"]
        if type(sample) is not dict or not {"status", "swiftUICategory"}.issubset(sample):
            raise ValueError("Invalid native field sample")
        keys = {"status", "swiftUICategory"}
        if sample["status"] == "matched":
            keys |= {"fieldCategory", "windowCategory", "bounds", "windowFrame", "intrinsicSize", "adjustsFont"}
            if "fontMetrics" in sample:
                keys.add("fontMetrics")
                font_samples += 1
            matched += 1
            for key, count in (("bounds", 4), ("windowFrame", 4), ("intrinsicSize", 2), ("fontMetrics", 5)):
                if key not in sample and key == "fontMetrics":
                    continue
                if (type(sample[key]) is not list or len(sample[key]) != count
                        or any(type(value) not in (int, float) or not math.isfinite(value) for value in sample[key])):
                    raise ValueError("Invalid native field numeric metrics")
            if (sample["fieldCategory"] not in categories or sample["windowCategory"] not in categories
                    or type(sample["adjustsFont"]) is not bool):
                raise ValueError("Invalid native field category or adjustment flag")
        elif sample["status"] not in {"unavailable", "ambiguous", "scan-limit", "nonfinite-metrics"}:
            raise ValueError("Invalid native field association status")
        if set(sample) != keys or sample["swiftUICategory"] not in swiftui:
            raise ValueError("Unexpected native field sample data")
    destination.mkdir()
    shutil.copyfile(source, destination / source.name)
    return {"file": source.name, "observed_mtime_ns": modified_ns, "required_after_ns": started_ns,
            "events": len(payload["events"]), "matched_samples": matched, "font_samples": font_samples,
            "at_event_limit": payload["atEventLimit"], "at_write_limit": payload["atWriteLimit"],
            "trailing_layout_may_be_missing": True}


def main():
    if (os.environ.get("GITHUB_ACTIONS") != "true"
            or os.environ.get("GITHUB_REF") != "refs/heads/work/ios-search-diagnostic-20261201"):
        raise SystemExit("Use the isolated Search branch's disposable macOS runner.")
    family = os.environ["IOS_SEARCH_DEVICE"]
    if family not in MODELS:
        raise SystemExit("The diagnostic requires its fixed phone or tablet lane.")
    mode = os.environ.get("IOS_SEARCH_MODE", "uninstrumented")
    launch_arguments = diagnostic_launch_arguments(mode, family)
    artifacts = Path(os.environ["IOS_SEARCH_ARTIFACTS"]).resolve()
    artifacts.mkdir(parents=True, exist_ok=True)
    metadata = {"schema": 1, "mode": mode, "experiment": ("phone displayed query prompt comparison; no product acceptance"
                               if mode == "short-prompt-comparison" else
                               "phone query fixedSize comparison; no product acceptance"
                               if mode == "fixed-size-comparison" else
                               "maximum Search observer isolation; no product acceptance"),
                "source_commit": ci.output("git", "rev-parse", "HEAD"),
                "source_changes": ci.output("git", "status", "--short", "--", *SOURCE_PATHS),
                "runner": os.environ.get("ImageVersion", "unknown"),
                "device_family": family, "requested_model": MODELS[family], "requested_runtime": "18.5",
                "test": TEST, "individual_test_allowance_seconds": 120,
                "script_budget_seconds": 1080, "phase_maximum_seconds": 600, "cleanup_reserve_seconds": 90,
                "signing": "disabled; Debug Simulator only",
                "launch_arguments": launch_arguments,
                "requested_query_fixed_size_vertical": mode != "fixed-size-comparison",
                "requested_short_query_prompt": mode == "short-prompt-comparison",
                "test_runner_environment": {"IOS_SEARCH_GEOMETRY_MODE": mode},
                "data_mode": "existing paired in-memory Search fixture; strict all-category audit unchanged",
                "disk_free_bytes_before": shutil.disk_usage(artifacts).free,
                "scratch_cleanup": "owned Simulator and temporary formatting/build directories removed",
                "phases": [], "failures": [], "screenshots": []}

    def save():
        (artifacts / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")

    deadline = time.monotonic() + 18 * 60

    def phase(name, arguments, *, cwd=ci.APP_ROOT, maximum_seconds=600, environment=None):
        start = time.monotonic()
        timeout = (30 if name in {"simulator-shutdown", "simulator-delete"}
                   else min(maximum_seconds, max(1, deadline - start - 90)))
        try:
            with (artifacts / (name + ".log")).open("w") as log:
                process = subprocess.Popen(arguments, cwd=cwd, stdout=log, stderr=subprocess.STDOUT,
                                           text=True, start_new_session=True, env=environment)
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
            print(f"{name}: {type(error).__name__}", flush=True)
            code = 1
        metadata["phases"].append({"name": name, "seconds": round(time.monotonic() - start, 2),
                                   "timeout_seconds": round(timeout, 2), "exit_code": code})
        if code:
            metadata["failures"].append(name)
        save()
        return code == 0

    def require(name, arguments):
        if not phase(name, arguments):
            raise RuntimeError("Required phase failed: " + name)

    def observed(*arguments):
        return subprocess.check_output(arguments, cwd=ci.APP_ROOT, text=True, timeout=30).strip()

    def formatting():
        linted = phase("format-lint", ["swift", "format", "lint", "--strict", "--recursive", *ci.SWIFT_DIRECTORIES])
        with tempfile.TemporaryDirectory(prefix="raiun-search-format-") as temporary:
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

    result = artifacts / "SearchMaximum.xcresult"
    attempted = set()
    device = None
    build = tempfile.TemporaryDirectory(prefix="raiun-search-build-")
    save()
    try:
        metadata["xcode"] = observed("xcodebuild", "-version")
        metadata["swift"] = observed("swift", "--version")
        if metadata["xcode"].splitlines()[0] != "Xcode 16.4":
            raise ValueError("The experiment requires Xcode 16.4 exactly.")
        if metadata["source_changes"] or metadata["source_commit"] != os.environ["GITHUB_SHA"]:
            raise ValueError("The experiment requires the exact unchanged committed checkout.")
        save()
        if not formatting():
            raise RuntimeError("Strict source formatting failed; source was not changed.")
        packages = Path(build.name) / "SourcePackages"
        lock = ci.RESOLVED_PACKAGES.read_bytes()
        common = ["xcodebuild", "-project", "Raiun.xcodeproj", "-scheme", "Raiun",
                  "-derivedDataPath", str(Path(build.name) / "DerivedData"),
                  "-clonedSourcePackagesDirPath", str(packages), "-disableAutomaticPackageResolution",
                  "CODE_SIGNING_ALLOWED=NO"]
        require("resolve-packages", common + ["-resolvePackageDependencies"])
        metadata["packages"] = ci.inspect_packages(packages, lock)
        inventory = ["xcrun", "simctl", "list", "runtimes", "--json"]
        metadata["runtime_inventory_command"] = inventory
        save()
        # Bound the first Simulator inventory separately from short observations;
        # preserve its actual output/timing without retrying a slow setup request.
        if not phase("simulator-runtime-inventory", inventory, maximum_seconds=120):
            raise RuntimeError("Required Simulator runtime inventory failed.")
        runtimes = json.loads((artifacts / "simulator-runtime-inventory.log").read_text())["runtimes"]
        runtime = ci.select_runtime(runtimes, "18.5")
        types = json.loads(observed("xcrun", "simctl", "list", "devicetypes", "--json"))["devicetypes"]
        model = next((item for item in types if item["name"] == MODELS[family]), None)
        if model is None:
            raise ValueError("The exact requested Simulator model is unavailable.")
        device = observed("xcrun", "simctl", "create", "Raiun-Search-Diagnostic-" + str(os.getpid()),
                          model["identifier"], runtime["identifier"])
        metadata["simulator"] = {"udid": device, "model": model, "runtime": runtime}
        save()
        require("simulator-boot", ["xcrun", "simctl", "bootstatus", device, "-b"])
        require("appearance", ["xcrun", "simctl", "ui", device, "appearance", "light"])
        require("maximum-text-size", ["xcrun", "simctl", "ui", device, "content_size", "accessibility-extra-extra-extra-large"])
        if not phase("maximum-text-size-observation", ["xcrun", "simctl", "ui", device, "content_size"],
                     maximum_seconds=120):
            raise RuntimeError("Required maximum text-size observation failed.")
        metadata["observed_content_size"] = (artifacts / "maximum-text-size-observation.log").read_text().strip()
        if metadata["observed_content_size"] != "accessibility-extra-extra-extra-large":
            raise ValueError("The Simulator did not enter AX5.")
        arguments = common + ["test", "-configuration", "Debug", "-destination", "platform=iOS Simulator,id=" + device,
                    "-parallel-testing-enabled", "NO", "-test-timeouts-enabled", "YES",
                    "-default-test-execution-time-allowance", "120", "-maximum-test-execution-time-allowance", "120",
                    "-only-testing:" + TEST, "-resultBundlePath", str(result)]
        expected_cases = {"RaiunUITests.SearchJourneyTests testSearchResultsAtSettledMaximumTextSize"}
        if mode in {"native-field", "fixed-size-comparison", "short-prompt-comparison"}:
            arguments += ["-only-testing:RaiunAppTests/SearchNativeFieldProbeTests"]
            expected_cases.update({
                "RaiunAppTests.SearchNativeFieldProbeTests testIdentifierAssociationRejectsMissingAmbiguousAndOversizedBoundaries",
                "RaiunAppTests.SearchNativeFieldProbeTests testLayoutsStayInMemoryUntilBoundedCheckpointAndPreserveNumericMetrics",
            })
        metadata["expected_native_cases"] = sorted(expected_cases)
        metadata["native_test_arguments"] = arguments
        geometry_started_ns = time.time_ns()
        save()
        environment = dict(os.environ, TEST_RUNNER_IOS_SEARCH_GEOMETRY_MODE=mode)
        passed = phase("native-maximum-search", arguments, environment=environment)
        native_log = (artifacts / "native-maximum-search.log").read_text()
        starts = re.findall(r"Test Case '-\[([^\]]+)\]' started\.", native_log)
        terminals = re.findall(r"Test Case '-\[([^\]]+)\]' (passed|failed|skipped) \([\d.]+ seconds\)", native_log)
        exceeded = "exceeded execution time allowance" in native_log
        recoveries = native_log.count("Restarting after unexpected exit, crash, or test timeout")
        metadata["test_records"] = {"starts": starts, "terminal": terminals,
                                    "allowance_exceeded": exceeded, "runner_recoveries": recoveries}
        metadata["observed_capture_stages"] = sorted(set(re.findall(r"Added attachment named 'account-search-([^']+)-synthetic-provenance'", native_log)))
        if exceeded or recoveries:
            metadata["failures"].append("test-timeout-or-runner-recovery")
        if (len(starts) != len(expected_cases) or set(starts) != expected_cases
                or len(terminals) != len(expected_cases)
                or {case for case, _ in terminals} != expected_cases
                or any(result == "skipped" for _, result in terminals)
                or (passed and any(result != "passed" for _, result in terminals))):
            metadata["failures"].append("unexpected-or-incomplete-native-results")
        save()
        ci.export_result_attachments(result, artifacts, metadata, attempted, phase, save)
        metadata["content_size_after"] = observed("xcrun", "simctl", "ui", device, "content_size")
        container = Path(observed("xcrun", "simctl", "get_app_container", device, "app.raiun.ios", "data"))
        directory = container / "Library/Caches/SettingsSectionGeometry"
        if mode == "observe":
            metadata["geometry"] = ci.collect_geometry_files(
                directory, artifacts / "search-geometry-maximum-text",
                ["searchFull.json"], {"searchFull.json": geometry_started_ns})
        else:
            trace = directory / "searchFull.json"
            metadata["geometry"] = {"expected": "absent when full Search geometry is not selected",
                                    "observed": trace.exists() or trace.is_symlink()}
            save()
            if metadata["geometry"]["observed"]:
                raise ValueError("Uninstrumented Search unexpectedly produced a full geometry trace")
        native_directory = container / "Library/Caches/SearchNativeFieldGeometry"
        if mode in {"native-field", "fixed-size-comparison", "short-prompt-comparison"}:
            metadata["native_field_geometry"] = collect_native_field_geometry(
                native_directory, artifacts / "search-native-field-maximum-text", geometry_started_ns)
            if not metadata["native_field_geometry"]["matched_samples"] or not metadata["native_field_geometry"]["font_samples"]:
                metadata["failures"].append("native-field-association-or-font-unavailable")
        else:
            trace = native_directory / "searchNativeField.json"
            metadata["native_field_geometry"] = {"expected": "absent unless explicitly requested",
                                                  "observed": trace.exists() or trace.is_symlink()}
            if metadata["native_field_geometry"]["observed"]:
                raise ValueError("Search unexpectedly produced an unrequested native field trace")
        save()
        metadata["packages_after"] = ci.inspect_packages(packages, lock)
    except Exception as error:
        metadata["interrupted_stage"] = {"type": type(error).__name__, "description": str(error)}
        metadata["failures"].append("diagnostic-setup-or-evidence")
    finally:
        try:
            ci.export_result_attachments(result, artifacts, metadata, attempted, phase, save)
            try:
                metadata["source_changes_after"] = observed("git", "status", "--short", "--", *SOURCE_PATHS)
                if metadata["source_changes_after"]:
                    metadata["failures"].append("source-changed")
            except Exception as error:
                metadata["failures"].append("source-inspection-after")
                metadata["source_inspection_after_error"] = type(error).__name__
        finally:
            try:
                if device:
                    try:
                        phase("simulator-shutdown", ["xcrun", "simctl", "shutdown", device])
                    finally:
                        phase("simulator-delete", ["xcrun", "simctl", "delete", device])
            finally:
                build.cleanup()
                save()
    return 1 if metadata["failures"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
