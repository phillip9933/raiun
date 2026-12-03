#!/usr/bin/env python3
"""Unsigned hosted or focused screen validation of read-only version history."""
import argparse
from collections import Counter
import difflib
import json
import math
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
ACTION_SUITE = "FileActionsPresentationTests"
SUITES = ("AccountFileVersionsTests", "FileVersionsControllerTests", ACTION_SUITE)
SCREEN_SUITE = "FileVersionsJourneyTests"
FOLLOWUP_METHODS = (
    "testEmptyStrictAccessibility",
    "testPopulatedStrictAccessibility",
    "testSceneInactivityClearsAndDismissesHistory",
    "testUnavailableHistoryIsNotEmptySuccess",
)
ACTIONS_MENU_METHODS = (
    "testEmptyStrictAccessibility",
    "testPopulatedStrictAccessibility",
    "testListRefreshAndClosePreserveFiles",
    "testGridContextMenuOpensSameReadOnlyHistory",
    "testGridActionsCancelThenHistoryPreservesFiles",
)
OBSERVATION_METHOD = "testObserveActionsInListAndGridWithoutOpeningMenu"
ACTIONS_LAYOUT_METHODS = (OBSERVATION_METHOD, "testGridContextMenuOpensSameReadOnlyHistory")
MAXIMUM_TEXT_MODE = "actions-maximum-text"
MAXIMUM_TEXT_SIZE = "accessibility-extra-extra-extra-large"
MAXIMUM_TEXT_METHODS = ("testEmptyStrictAccessibility", "testPopulatedStrictAccessibility")
FOCUSED_METHODS = {"screen-followup": FOLLOWUP_METHODS, "actions-menu": ACTIONS_MENU_METHODS,
                   "actions-layout-observe": ACTIONS_LAYOUT_METHODS,
                   MAXIMUM_TEXT_MODE: MAXIMUM_TEXT_METHODS}


def validate_screen_text_size(mode, observed):
    expected = MAXIMUM_TEXT_SIZE if mode == MAXIMUM_TEXT_MODE else "large"
    if observed != expected:
        raise ValueError("Simulator did not enter the required text size: " + expected)


def validate_runner(mode, actions, ref):
    if actions != "true" or not (
        ref == "refs/heads/work/ios-version-history-core-20261201"
        or (mode == MAXIMUM_TEXT_MODE and ref == "refs/heads/work/ios-file-actions-maximum-text-20261203")
    ):
        raise SystemExit("Use the approved isolated version-history macOS runner.")


def phase_budget(name, remaining, maximum=600):
    cleanup = name in {"simulator-shutdown", "simulator-delete"}
    reserve = 0 if cleanup else 60 if name.startswith("export-") else 90
    available = remaining - reserve
    return {"remaining_seconds": round(remaining, 2), "reserve_seconds": reserve,
            "timeout_seconds": min(maximum, 600, available) if available > 0 and maximum > 0 else None}


def selected_cases(app_root, mode):
    if mode not in {"hosted", "screen", *FOCUSED_METHODS}:
        raise ValueError("Unknown version-history validation mode.")
    phases = {}
    focused_methods = FOCUSED_METHODS.get(mode)
    hosted = SUITES if focused_methods is None else (ACTION_SUITE,) if mode == "actions-menu" else ()
    suites = [("AppTests", "RaiunAppTests", name) for name in hosted]
    if mode != "hosted":
        suites.append(("UITests", "RaiunUITests", SCREEN_SUITE))
    for directory, module, suite in suites:
        text = (app_root / directory / (suite + ".swift")).read_text()
        methods = re.findall(r"^\s+func (test\w+)\(", text, re.M)
        if not methods or len(methods) != len(set(methods)):
            raise ValueError("Missing or duplicate methods: " + suite)
        if focused_methods is not None and directory == "UITests":
            if not set(focused_methods).issubset(methods):
                raise ValueError("Missing required follow-up methods: " + suite)
            methods = focused_methods
        else:
            methods = [method for method in methods if method != OBSERVATION_METHOD]
        if not methods:
            raise ValueError("No required methods selected: " + suite)
        name = "screen-tests" if directory == "UITests" else "hosted-tests"
        entry = phases.setdefault(name, {"selectors": [], "expected": []})
        entry["selectors"].extend(module + "/" + suite + "/" + method for method in methods)
        entry["expected"].extend(module + "." + suite + " " + method for method in methods)
    return phases


def summarize_records(text, expected):
    starts = re.findall(r"Test Case '-\[([^\]]+)\]' started\.", text)
    terminal = re.findall(r"Test Case '-\[([^\]]+)\]' (passed|failed|skipped) \([\d.]+ seconds\)", text)
    counts = {state: sum(result == state for _, result in terminal) for state in ("passed", "failed", "skipped")}
    begun, ended = Counter(starts), Counter(case for case, _ in terminal)
    counts["incomplete"] = sum((begun - ended).values())
    exceeded = "exceeded execution time allowance" in text
    recoveries = text.count("Restarting after unexpected exit, crash, or test timeout")
    accepted = (bool(expected) and len(expected) == len(set(expected)) and sorted(starts) == sorted(expected)
                and sorted(case for case, _ in terminal) == sorted(expected)
                and counts["passed"] == len(expected) and not counts["skipped"]
                and not exceeded and not recoveries)
    return {"starts": starts, "terminal": terminal, "counts": counts,
            "unexpected_terminals": sum((ended - begun).values()),
            "allowance_exceeded": exceeded, "runner_recoveries": recoveries, "accepted": accepted}


def screen_evidence(directory, expected, maximum_text=False):
    groups = json.loads((directory / "manifest.json").read_text())
    captured = []
    for case in expected:
        identifier = case.removeprefix("RaiunUITests.").replace(" ", "/") + "()"
        png = hierarchy = False
        required = ({"file-versions-actions-layout-" + layout + "-" + kind + "-synthetic": suffix
                     for layout in ("list", "grid")
                     for kind, suffix in (("native", ".png"), ("hierarchy", ".txt"),
                                          ("target-state", ".txt"))}
                    if OBSERVATION_METHOD in identifier else {})
        if maximum_text:
            stages = dict(zip(MAXIMUM_TEXT_METHODS, ("empty", "populated")))
            method = case.split(" ")[-1]
            if method not in stages:
                raise ValueError("Unexpected maximum-text screen case.")
            required = {"file-versions-" + stages[method] + "-audit-" + kind + "-synthetic": suffix
                        for kind, suffix in (("native", ".png"), ("hierarchy", ".txt"))}
        paired = Counter()
        for group in groups:
            if group.get("testIdentifier") != identifier:
                continue
            for entry in group.get("attachments", []):
                name = entry.get("exportedFileName", "")
                if not name or Path(name).name != name:
                    continue
                path = directory / name
                if path.is_symlink() or not path.is_file() or not path.stat().st_size:
                    continue
                png |= path.suffix.lower() == ".png"
                hierarchy |= (path.suffix.lower() == ".txt"
                              and "hierarchy" in entry.get("suggestedHumanReadableName", "").lower())
                for prefix, suffix in required.items():
                    if (entry.get("suggestedHumanReadableName", "").startswith(prefix + "_")
                            and path.suffix.lower() == suffix):
                        paired[prefix] += 1
        if not png or not hierarchy:
            raise ValueError("Missing native PNG or AX hierarchy for " + identifier)
        if any(paired[prefix] != 1 for prefix in required):
            if maximum_text:
                raise ValueError("Missing or ambiguous maximum-text audit-state PNG/AX pair.")
            raise ValueError("Missing or ambiguous paired list/grid observation evidence.")
        captured.append(identifier)
    if not captured:
        raise ValueError("No required screen evidence selected.")
    return captured


HIT_MARKER = "RaiunFileVersionsHitOwnerProbe-v1"
HIT_MAXIMUM_BYTES = 16 * 1024


def unique_fields(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("Duplicate diagnostic field")
        result[key] = value
    return result


def hit_owner_evidence(directory, screenshots, minimum_mtime_ns):
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError("Missing or unsafe hit-owner directory")
    files = sorted(directory.iterdir())
    if [path.name for path in files] != ["grid.json", "list.json"]:
        raise ValueError("Require exactly two fixed hit-owner records")
    if (any(path.is_symlink() or not path.is_file() for path in files)
            or sum(path.stat().st_size for path in files) > HIT_MAXIMUM_BYTES
            or any(not 0 < path.stat().st_size <= HIT_MAXIMUM_BYTES
                   or not minimum_mtime_ns <= path.stat().st_mtime_ns <= time.time_ns() for path in files)):
        raise ValueError("Missing, stale, oversized or unsafe hit-owner record")
    manifest = screenshots / "manifest.json"
    if manifest.is_symlink() or not manifest.is_file() or manifest.stat().st_size > 1024 * 1024:
        raise ValueError("Missing or unsafe screen manifest")
    groups = json.loads(manifest.read_text(), object_pairs_hook=unique_fields)
    identity = "FileVersionsJourneyTests/" + OBSERVATION_METHOD
    matched = [group for group in groups if group.get("testIdentifier") == identity + "()"]
    if (len(matched) != 1 or matched[0].get("testIdentifierURL")
            != "test://com.apple.xcode/Raiun/RaiunUITests/" + identity):
        raise ValueError("Missing or ambiguous observation case association")
    result = {}
    previous = -1
    bools = {"key", "hidden", "hitPresent", "hitHidden", "hitInteraction", "controlKnown",
             "controlEnabled", "sharedAncestor", "sameCellKnown", "sameCell"}
    counts = {"hitAncestors", "anchorAncestors", "hiddenAncestors", "disabledAncestors"}
    facts_keys = bools | counts | {"app", "scene", "hitRole", "hitFrame", "hitAlpha", "sharedHitDepth"}

    def finite(value):
        return type(value) in (int, float) and math.isfinite(value)

    def rectangle(value):
        return isinstance(value, list) and len(value) == 4 and all(finite(v) for v in value)

    for layout in ("list", "grid"):
        path = directory / (layout + ".json")
        data = json.loads(path.read_bytes(), object_pairs_hook=unique_fields)
        if (not isinstance(data, dict) or set(data) != {"schema", "marker", "layout", "uptime", "status",
                                                           "queryPerformed", "frame", "screenFrame", "windowFrame", "scale", "facts"}
                or type(data["schema"]) is not int or data["schema"] != 1 or data["marker"] != HIT_MARKER
                or data["layout"] != layout or data["status"] != "observed" or data["queryPerformed"] is not True
                or not finite(data["uptime"]) or data["uptime"] < 0 or data["uptime"] < previous
                or not finite(data["scale"]) or not 0 < data["scale"] <= 4
                or not all(rectangle(data[key]) for key in ("frame", "screenFrame", "windowFrame"))):
            raise ValueError("Unavailable, capped or invalid hit-owner observation: " + layout)
        facts = data["facts"]
        if (not isinstance(facts, dict) or set(facts) != facts_keys
                or any(type(facts[key]) is not bool for key in bools)
                or any(type(facts[key]) is not int or not 0 <= facts[key] <= 16 for key in counts)
                or type(facts["app"]) is not int or facts["app"] != 0
                or type(facts["scene"]) is not int or facts["scene"] != 0
                or not facts["key"] or facts["hidden"]
                or type(facts["hitRole"]) is not str
                or facts["hitRole"] not in {"none", "window", "control", "scroll", "cell", "view"}
                or not finite(facts["hitAlpha"]) or not 0 <= facts["hitAlpha"] <= 1
                or type(facts["sharedHitDepth"]) is not int or not -1 <= facts["sharedHitDepth"] < 16
                or (facts["hitPresent"] and not rectangle(facts["hitFrame"]))
                or (not facts["hitPresent"] and (facts["hitFrame"] != [] or facts["hitRole"] != "none"))):
            raise ValueError("Invalid fixed numeric/boolean hit-owner facts")
        if (facts["sharedAncestor"] != (facts["sharedHitDepth"] >= 0)
                or (facts["controlEnabled"] and not facts["controlKnown"])
                or (facts["sameCell"] and not facts["sameCellKnown"])
                or (facts["hitPresent"] and facts["hitRole"] == "none")
                or (not facts["hitPresent"] and (facts["hitHidden"] or facts["hitInteraction"]
                    or facts["controlKnown"] or facts["hitAncestors"] or facts["sharedAncestor"]
                    or facts["hitAlpha"] or facts["hiddenAncestors"] or facts["disabledAncestors"] or facts["sameCell"]))):
            raise ValueError("Contradictory hit-owner facts")
        prefix = "file-versions-actions-layout-" + layout + "-target-state-synthetic_"
        entries = [entry for entry in matched[0]["attachments"]
                   if entry.get("suggestedHumanReadableName", "").startswith(prefix)]
        if len(entries) != 1:
            raise ValueError("Missing or ambiguous AX frame association")
        filename = entries[0]["exportedFileName"]
        target = screenshots / filename
        if (Path(filename).name != filename or target.is_symlink() or not target.is_file()
                or not 0 < target.stat().st_size <= HIT_MAXIMUM_BYTES):
            raise ValueError("Unsafe AX target-state attachment")
        state = json.loads(target.read_bytes(), object_pairs_hook=unique_fields)
        frame = state.get("outerFrame")
        viewport = state.get("viewport")
        if (state.get("synthetic") is not True or state.get("layout") != layout
                or type(state.get("outerCount")) is not int or state["outerCount"] != 1
                or state.get("outerIdentifier") != "files.actions.project-plan"
                or not rectangle(frame) or not rectangle(viewport)
                or frame[2] < 44 or frame[3] < 44
                or frame[0] < viewport[0] or frame[1] < viewport[1]
                or frame[0] + frame[2] > viewport[0] + viewport[2]
                or frame[1] + frame[3] > viewport[1] + viewport[3]
                or any(abs(a - b) > 1 / data["scale"] for a, b in zip(frame, data["screenFrame"]))):
            raise ValueError("Native hit query and independent AX frame do not associate: " + layout)
        previous = data["uptime"]
        result[layout] = {"file": path.name, "status": data["status"], "frame_associated": True,
                          "hit_role": facts["hitRole"], "hit_present": facts["hitPresent"],
                          "sequential_observation_only": True}
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("hosted", "screen", *FOCUSED_METHODS), default="hosted")
    mode = parser.parse_args().mode
    validate_runner(mode, os.environ.get("GITHUB_ACTIONS"), os.environ.get("GITHUB_REF"))
    artifacts = Path(os.environ["IOS_FILE_VERSIONS_HOSTED_ARTIFACTS"]).resolve()
    artifacts.mkdir(parents=True, exist_ok=True)
    deadline = time.monotonic() + 23 * 60
    scope = {"hosted": "version-history hosted suites only",
             "screen": "version-history hosted suites and native screen journeys",
             "screen-followup": "four version-history native screen follow-up journeys only",
             "actions-menu": "focused Actions presentation hosted guards and five native strict/context/Cancel journeys",
             MAXIMUM_TEXT_MODE: "two unchanged strict version-history screen audits at maximum system text only",
             "actions-layout-observe": "one list/grid Actions observation and existing grid context reference only"}
    metadata = {"schema": 2, "mode": mode, "scope": scope[mode],
                "not_selected": ["core package tests", "other hosted suites", "Release/device/archive"] + (["UI tests"] if mode == "hosted" else ["other UI suites", "dark/maximum text"]) + (["version-history hosted suites", "other version-history UI cases"] if mode in FOCUSED_METHODS else []),
                "screen_entry_policy": "strict audits use visible Actions; functional and lifetime journeys use existing context menus",
                "acceptance_limit": "synthetic Simulator evidence only; no live-server/physical acceptance",
                "individual_test_allowance_seconds": 120, "script_budget_seconds": 1380,
                "work_reserve_seconds": 90, "export_cleanup_reserve_seconds": 60,
                "requested_model": "iPhone 16 Pro", "requested_runtime": "18.5",
                "requested_xcode": "16.4", "requested_architecture": "x86_64",
                "runner": os.environ.get("ImageVersion", "unknown"), "architecture": platform.machine(),
                "disk_free_bytes_before": shutil.disk_usage(artifacts).free,
                "scratch_cleanup": "owned Simulator and temporary build/formatter directories removed; no build caches uploaded",
                "phases": [], "failures": [], "screenshots": [], "signing": "disabled; Debug Simulator only"}
    if mode == MAXIMUM_TEXT_MODE:
        metadata["not_selected"] = ["core package tests", "all hosted suites", "Release/device/archive",
                                    "other UI suites", "dark/default text", "other version-history UI cases"]
        metadata["required_text_size"] = MAXIMUM_TEXT_SIZE
        metadata["acceptance_limit"] = "maximum system category plus native layout/audit evidence; no inferred cause for unnamed findings or live/physical acceptance"
    if mode == "actions-layout-observe":
        metadata["acceptance_limit"] = "evidence collection only; neither Menu interaction nor strict screen audits accepted"
        metadata["not_selected"].append("strict screen audits and all other unchanged required journeys except grid context")
        metadata["observation_policy"] = "record outer plus leaf/unique-child/ambiguous representation; absent child fields null; no Actions tap/fallback; paired fixed-data UIKit hit-owner observation has residual observer effects"

    def save():
        (artifacts / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")

    def allocation(name, maximum):
        return phase_budget(name, deadline - time.monotonic(), maximum)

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
                        log.write("Version-history validation phase reached its bounded allowance.\n")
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

    def records(name, expected):
        summary = summarize_records((artifacts / (name + ".log")).read_text(), expected)
        metadata[name + "_records"] = summary
        if name == "hosted-tests":
            metadata["test_records"] = summary
        if not summary["accepted"]:
            metadata["failures"].append("incomplete-or-unexpected-" + name + "-results")
        save()

    results = {}
    if mode not in FOCUSED_METHODS or mode == "actions-menu":
        results["hosted-tests"] = artifacts / "FileVersionsHosted.xcresult"
    if mode != "hosted":
        results["screen-tests"] = artifacts / "FileVersionsScreen.xcresult"
    attempted = set()

    def export_hosted():
        result = results.get("hosted-tests")
        if result is None or result in attempted or not result.exists():
            return
        attempted.add(result)
        phase("export-hosted", ["xcrun", "xcresulttool", "export", "attachments", "--path", str(result),
              "--output-path", str(artifacts / "attachments")], maximum_seconds=90)

    def export_screen():
        ci.export_result_attachments(
            results["screen-tests"], artifacts, metadata, attempted,
            lambda name, arguments: phase(name, arguments, maximum_seconds=90), save)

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
        selection = selected_cases(ci.APP_ROOT, mode)
        metadata["selection"] = selection
        metadata["expected_cases"] = selection.get("hosted-tests", selection.get("screen-tests"))["expected"]
        if mode == "actions-menu":
            metadata["expected_cases"] = [case for entry in selection.values() for case in entry["expected"]]
        metadata["selectors"] = [selector for entry in selection.values() for selector in entry["selectors"]]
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
        test_arguments = common + ["test-without-building"] + testing + [
            "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "120",
            "-maximum-test-execution-time-allowance", "120"]
        for name, entry in selection.items():
            if name == "screen-tests":
                require("appearance-light", ["xcrun", "simctl", "ui", device, "appearance", "light"])
                text_size = MAXIMUM_TEXT_SIZE if mode == MAXIMUM_TEXT_MODE else "large"
                require("maximum-text-size" if mode == MAXIMUM_TEXT_MODE else "default-text-size",
                        ["xcrun", "simctl", "ui", device, "content_size", text_size])
                metadata["observed_appearance"] = observed("xcrun", "simctl", "ui", device, "appearance")
                metadata["observed_text_size"] = observed("xcrun", "simctl", "ui", device, "content_size")
                save()
                if metadata["observed_appearance"] != "light":
                    raise ValueError("Simulator did not enter light/default text size.")
                validate_screen_text_size(mode, metadata["observed_text_size"])
                if os.environ.get("TEST_RUNNER_IOS_FILE_VERSIONS_TEST_THEME") != "light":
                    raise ValueError("Screen mode requires explicit light test-runner theme.")
            result = results[name]
            arguments = test_arguments + ["-only-testing:" + item for item in entry["selectors"]] + [
                "-resultBundlePath", str(result)]
            metadata[name + "_arguments"] = arguments
            if name == "hosted-tests":
                metadata["test_arguments"] = arguments
            if name == "screen-tests" and mode == "actions-layout-observe":
                metadata["hit_owner_minimum_mtime_ns"] = time.time_ns()
            save()
            phase(name, arguments)
            records(name, entry["expected"])
            if name == "screen-tests" and mode == MAXIMUM_TEXT_MODE:
                metadata["observed_text_size_after"] = observed(
                    "xcrun", "simctl", "ui", device, "content_size", evidence=True)
                save()
                validate_screen_text_size(mode, metadata["observed_text_size_after"])
            if name == "hosted-tests":
                export_hosted()
            else:
                export_screen()
    except Exception as error:
        metadata["interrupted_stage"] = {"type": type(error).__name__, "description": str(error)}
        metadata["failures"].append("setup-or-inspection")
    finally:
        try:
            export_hosted()
            if "hosted-tests" in results and not results["hosted-tests"].exists():
                metadata["failures"].append("missing-hosted-result")
            if mode != "hosted":
                result = results["screen-tests"]
                export_screen()
                if not result.exists():
                    metadata["failures"].append("missing-screen-result")
                else:
                    if mode == "actions-layout-observe":
                        container = Path(observed("xcrun", "simctl", "get_app_container", device,
                                                  "app.raiun.ios", "data", evidence=True))
                        source = container / "Library/Caches/FileVersionsHitOwner"
                        if source.is_symlink() or not source.is_dir():
                            raise ValueError("Missing fixed synthetic hit-owner directory")
                        destination = artifacts / "hit-owner"
                        destination.mkdir(exist_ok=False)
                        # Preserve bounded records before association validation, including refusals.
                        entries = sorted(source.iterdir())
                        fixed = [path for path in entries if path.name in {"grid.json", "list.json"}]
                        if (any(path.is_symlink() or not path.is_file() for path in fixed)
                                or sum(path.stat().st_size for path in fixed) > HIT_MAXIMUM_BYTES):
                            raise ValueError("Unsafe or oversized hit-owner evidence")
                        for path in fixed:
                            shutil.copy2(path, destination / path.name)
                        if [path.name for path in entries] != ["grid.json", "list.json"]:
                            raise ValueError("Unexpected hit-owner record inventory")
                        metadata["hit_owner_evidence"] = hit_owner_evidence(
                            destination, artifacts / "screenshots" / result.stem,
                            metadata["hit_owner_minimum_mtime_ns"])
                    metadata["screen_evidence_cases"] = screen_evidence(
                        artifacts / "screenshots" / result.stem,
                        metadata["selection"]["screen-tests"]["expected"],
                        maximum_text=mode == MAXIMUM_TEXT_MODE)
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
                        if mode == MAXIMUM_TEXT_MODE:
                            phase("restore-default-text-size", ["xcrun", "simctl", "ui", device,
                                                               "content_size", "large"], maximum_seconds=30)
                    finally:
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
