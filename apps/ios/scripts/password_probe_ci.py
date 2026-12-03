#!/usr/bin/env python3
"""One options, observe or original protected-create case; synthetic native evidence only."""
import difflib
from collections import Counter
import json
import math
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

TESTS = {
    "observe": "RaiunUITests/PasswordFieldProbeTests/testProtectedPasswordNativeTapAndLongPress",
    "create": "RaiunUITests/PublicLinksJourneyTests/testProtectedCreateAndCopyPreserveUnrelatedShare",
    "options": "RaiunUITests/PasswordFieldProbeTests/testEmptyPasswordAutoFillMenuOptionsWithoutEntry",
    "populated-options": "RaiunUITests/PasswordFieldProbeTests/testPopulatedPasswordNativeOptionsWithoutSubmission",
    "create-observe": "RaiunUITests/PublicLinksJourneyTests/testProtectedCreateAndCopyPreserveUnrelatedShare",
    "autofill-comparison": "RaiunUITests/PublicLinksJourneyTests/testProtectedCreateAndCopyPreserveUnrelatedShare",
}
RESULT_STEMS = {"observe": "PasswordFieldProbe", "create": "ProtectedCreate", "options": "PasswordOptions",
                "create-observe": "ProtectedCreateObserved", "autofill-comparison": "ProtectedCreateAutoFillOff",
                "populated-options": "PopulatedPasswordOptions"}
CREATE_MODES = {"create", "create-observe", "autofill-comparison"}
AUTOFILL_SETUP = "RaiunUITests/PasswordAutoFillSetupTests/testDisableAutoFillOnOwnedDisposableSimulator"


def comparison_capacity(remaining, *, before_setup=False):
    # Per command:120s case +60s finalization floor +20s termination +30s evidence.
    return remaining >= 90 + (2 if before_setup else 1) * 230


def strict_test_records(text, expected):
    starts = re.findall(r"Test Case '-\[([^\]]+)\]' started\.", text)
    terminal = re.findall(r"Test Case '-\[([^\]]+)\]' (passed|failed|skipped) \([\d.]+ seconds\)", text)
    begun, ended = Counter(starts), Counter(case for case, _ in terminal)
    exceeded = "exceeded execution time allowance" in text
    recoveries = text.count("Restarting after unexpected exit, crash, or test timeout")
    return {"starts": starts, "terminal": terminal, "incomplete": sum((begun - ended).values()),
            "missing_selected": list((Counter(expected) - begun).elements()),
            "allowance_exceeded": exceeded, "runner_recoveries": recoveries,
            "accepted": bool(expected) and sorted(starts) == sorted(expected)
                        and sorted(case for case, _ in terminal) == sorted(expected)
                        and all(outcome == "passed" for _, outcome in terminal)
                        and not exceeded and not recoveries}


def comparison_ready(remaining, phase_passed, records, captures):
    states = captures.get("states", {})
    return (phase_passed and records.get("accepted") is True and captures.get("missing") == []
            and states.get("before") in {"0", "1"} and states.get("after") == "0"
            and comparison_capacity(remaining))


def validate_draft_trace(payload):
    stages = {"appeared", "bindingComparisonChanged", "nameSubmitted", "passwordSubmitted",
              "createRequested", "draftPrepared"}
    if (type(payload) is not dict
            or set(payload) != {"schema", "marker", "synthetic", "maximumEvents", "atEventLimit", "events"}
            or type(payload["schema"]) is not int or payload["schema"] != 2
            or payload["marker"] != "RaiunPublicLinkDraftProbe-v1" or payload["synthetic"] is not True
            or type(payload["maximumEvents"]) is not int or payload["maximumEvents"] != 32
            or type(payload["events"]) is not list or not 1 <= len(payload["events"]) <= 32
            or type(payload["atEventLimit"]) is not bool
            or payload["atEventLimit"] != (len(payload["events"]) == 32)):
        raise ValueError("Unexpected fixed-Boolean draft probe schema")
    previous = {}
    for event in payload["events"]:
        if type(event) is not dict or set(event) != {"stage", "comparison"} or event["stage"] not in stages:
            raise ValueError("Unexpected draft probe stage")
        comparison = event["comparison"]
        if (type(comparison) is not dict
                or set(comparison) != {"nameMatchesExpected", "passwordMatchesExpected", "passwordIsEmpty"}
                or any(type(value) is not bool for value in comparison.values())
                or previous.get(event["stage"]) == comparison):
            raise ValueError("Unexpected or undeduplicated draft comparison")
        previous[event["stage"]] = comparison
    return payload


def validate_populated_draft_trace(payload):
    payload = validate_draft_trace(payload)
    if any(event["stage"] in {"passwordSubmitted", "createRequested", "draftPrepared"}
           for event in payload["events"]):
        raise ValueError("Populated observation unexpectedly submitted the password or draft")
    if not any(event["stage"] == "nameSubmitted" and event["comparison"]["nameMatchesExpected"]
               for event in payload["events"]):
        raise ValueError("Populated observation did not submit the fixed synthetic name")
    return payload


def validate_native_scroll(sample):
    fields = {"scrollBounds": 4, "scrollWindowFrame": 4, "contentSize": 2, "contentOffset": 2,
              "contentInset": 4, "adjustedContentInset": 4, "fieldWindowFrame": 4,
              "keyboardGuideWindowFrame": 4}
    if (not isinstance(sample, dict) or type(sample.get("status")) is not int
            or sample["status"] not in {0, 1, 2, 3}):
        raise ValueError("Invalid native scroll status")
    expected = {"status"} | (set(fields) if sample["status"] == 0 else set())
    if set(sample) != expected:
        raise ValueError("Unexpected native scroll fields")
    for name in expected - {"status"}:
        values = sample[name]
        if (not isinstance(values, list) or len(values) != fields[name]
                or not all(type(v) in {int, float} and math.isfinite(v) for v in values)):
            raise ValueError("Invalid numeric native scroll measurement")
        if name.endswith("Frame") or name == "scrollBounds":
            if values[2] < 0 or values[3] < 0:
                raise ValueError("Invalid native scroll rectangle")
        if name == "contentSize" and any(v < 0 for v in values):
            raise ValueError("Invalid native scroll content size")


def validate_layout_trace(payload):
    parts = {"form", "reader", "labelRow", "passwordRow", "passwordField", "keyboardDone"}
    reasons = {"appeared", "disappeared", "layoutChanged", "focusChanged", "scrollRequested",
               "viewportScrollRequested",
               "scrollReturned", "keyboardWillChange", "keyboardDidChange", "keyboardWillHide",
               "keyboardDidHide"}
    def number(value):
        return type(value) in {int, float} and math.isfinite(value)
    def rectangle(value):
        return isinstance(value, list) and len(value) == 4 and all(number(v) for v in value)
    if (not isinstance(payload, dict)
            or set(payload) != {"marker", "schema", "synthetic", "maximumEvents", "atEventLimit", "events",
                                "checkpoint", "persistedAtUptime", "trailingLayoutMayBeMissing",
                                "layoutDeliveryLimitReached"}
            or type(payload["marker"]) is not str or type(payload["schema"]) is not int
            or (payload["marker"], payload["schema"]) not in {
                ("RaiunPasswordLayoutProbe-v1", 1), ("RaiunPasswordLayoutProbe-v2", 2)}
            or payload["synthetic"] is not True or payload["maximumEvents"] != 256
            or type(payload["atEventLimit"]) is not bool
            or type(payload["layoutDeliveryLimitReached"]) is not bool
            or payload["checkpoint"] not in reasons - {"layoutChanged"}
            or not number(payload["persistedAtUptime"]) or payload["trailingLayoutMayBeMissing"] is not True
            or not isinstance(payload["events"], list)
            or not 1 <= len(payload["events"]) <= 256):
        raise ValueError("Unexpected fixed-schema password layout trace")
    for index, event in enumerate(payload["events"]):
        native_fields = {"nativeScroll"} if payload["schema"] == 2 else set()
        if (not isinstance(event, dict)
                or set(event) - {"sequence", "observedUptime", "recordedUptime", "reason", "focus",
                                 "viewport", "frames", "safeAreas", "keyboard"} - native_fields
                or not ({"sequence", "observedUptime", "recordedUptime", "reason", "focus",
                         "frames", "safeAreas"} | native_fields).issubset(event)
                or event["sequence"] != index or event["reason"] not in reasons
                or type(event["focus"]) is not int or event["focus"] not in {0, 1, 2}
                or not number(event["observedUptime"]) or not number(event["recordedUptime"])):
            raise ValueError("Unexpected password layout event")
        if native_fields:
            validate_native_scroll(event["nativeScroll"])
        if "viewport" in event and not rectangle(event["viewport"]):
            raise ValueError("Invalid viewport geometry")
        for key in ["frames", "safeAreas"]:
            if (not isinstance(event[key], dict) or not set(event[key]).issubset(parts)
                    or not all(rectangle(value) for value in event[key].values())):
                raise ValueError("Unexpected named password layout measurement")
        if "keyboard" in event:
            keyboard = event["keyboard"]
            if not isinstance(keyboard, dict) or set(keyboard) - {
                    "beginScreen", "endScreen", "endScene", "duration", "curve", "local"}:
                raise ValueError("Unexpected keyboard measurements")
            for key in ["beginScreen", "endScreen", "endScene"]:
                if key in keyboard and not rectangle(keyboard[key]):
                    raise ValueError("Invalid keyboard frame")
            if "duration" in keyboard and not number(keyboard["duration"]):
                raise ValueError("Invalid keyboard duration")
            if "curve" in keyboard and type(keyboard["curve"]) is not int:
                raise ValueError("Invalid keyboard curve")
            if "local" in keyboard and type(keyboard["local"]) is not bool:
                raise ValueError("Invalid keyboard locality")
    return payload


def native_capture_inventory(artifacts, mode, *, setup=False):
    directory = artifacts / "screenshots" / ("AutoFillSettingsSetup" if setup else RESULT_STEMS[mode])
    manifest = directory / "manifest.json"
    required = {
        "password-field-before-password-tap-native-synthetic": ".png",
        "password-field-before-password-tap-hierarchy-synthetic": ".txt",
        "password-field-after-password-tap-native-synthetic": ".png",
        "password-field-after-password-tap-hierarchy-synthetic": ".txt",
    }
    if setup:
        required = {"autofill-settings-" + stage + suffix: extension
                    for stage in ("before", "after")
                    for suffix, extension in (("-native-synthetic", ".png"),
                                              ("-hierarchy-synthetic", ".txt"), ("-provenance", ".txt"))}
    elif mode in CREATE_MODES:
        required = {prefix: suffix for stage in ("created-and-refreshed", "explicit-copy-acknowledged",
                                                "create-copy-transfers-empty")
                    for prefix, suffix in [("light-public-links-" + stage + "-in-memory-synthetic", ".png"),
                                           ("light-public-links-" + stage + "-hierarchy-in-memory-synthetic", ".txt")]}
    elif mode == "populated-options":
        required = {"password-field-" + stage + suffix: extension
                    for stage in ("populated-before-field-tap", "populated-after-field-tap")
                    for suffix, extension in (("-native-synthetic", ".png"), ("-hierarchy-synthetic", ".txt"))}
    elif mode == "options":
        required.update({prefix: suffix for stage in ("before-autofill-selection", "after-autofill-selection")
                         for prefix, suffix in [("password-field-" + stage + "-native-synthetic", ".png"),
                                                ("password-field-" + stage + "-hierarchy-synthetic", ".txt")]})
    observed = set()
    states = {}
    if manifest.is_file() and not manifest.is_symlink() and manifest.stat().st_size <= 256 * 1024:
        for test in json.loads(manifest.read_text()):
            if test.get("testIdentifier") != (AUTOFILL_SETUP if setup else TESTS[mode]).split("/", 1)[1] + "()":
                continue
            for attachment in test.get("attachments", []):
                name = attachment.get("suggestedHumanReadableName", "")
                filename = attachment.get("exportedFileName", "")
                if not filename or Path(filename).name != filename:
                    continue
                path = directory / filename
                if path.is_symlink() or not path.is_file():
                    continue
                for prefix, suffix in required.items():
                    if name.startswith(prefix + "_") and path.suffix == suffix:
                        if setup and prefix.endswith("-provenance"):
                            if prefix in observed or path.stat().st_size > 4096:
                                raise ValueError("Ambiguous Settings state provenance")
                            match = re.search(
                                r"Exact named AutoFill Passwords and Passkeys switch; stage=(before|after); state=([01])\.",
                                path.read_text())
                            if not match or prefix != "autofill-settings-" + match[1] + "-provenance":
                                raise ValueError("Unknown Settings switch state")
                            states[match[1]] = match[2]
                        observed.add(prefix)
    return {"required": sorted(required), "observed": sorted(observed),
            "missing": sorted(set(required) - observed), **({"states": states} if setup else {})}


def main():
    if (os.environ.get("GITHUB_ACTIONS") != "true"
            or os.environ.get("GITHUB_REF") != "refs/heads/work/ios-password-diagnostic-20261201"):
        raise SystemExit("Use the isolated diagnostic branch's disposable macOS runner.")
    mode = os.environ.get("IOS_PASSWORD_MODE", "options")
    if mode not in TESTS:
        raise SystemExit("Select explicit options, populated-options, observe, create, create-observe or autofill-comparison validation.")
    selected_test = TESTS[mode]
    passive = mode not in CREATE_MODES
    layout_observation = mode in {"observe", "options"}
    comparison = mode == "autofill-comparison"
    draft_observation = mode in {"create-observe", "autofill-comparison", "populated-options"}
    artifacts = Path(os.environ["IOS_PASSWORD_ARTIFACTS"]).resolve()
    artifacts.mkdir(parents=True, exist_ok=True)
    metadata = {"schema": 1, "mode": mode,
                "experiment": {"observe": "native SecureField tap/long-press; no submitted draft",
                               "options": "one observed AutoFill MenuItem selection; no input or submitted draft",
                               "populated-options": "fixed synthetic input then one populated native secure-field tap; no submission",
                               "create": "original protected create/copy journey; in-memory fixture only",
                               "create-observe": "original protected create/copy with fixed synthetic draft-comparison bits",
                               "autofill-comparison": "disposable Simulator AutoFill-off environment comparison; original input unchanged"}[mode],
                "acceptance_limit": "synthetic native case only; no live-server, cross-app clipboard or full-product acceptance",
                "source_commit": ci.output("git", "rev-parse", "HEAD"),
                "source_changes": ci.output("git", "status", "--short", "--", ".",
                                            "../../.github/workflows/ios-password-diagnostic.yml"),
                "runner": os.environ.get("ImageVersion", "unknown"),
                "requested_model": "iPhone 16 Pro", "requested_runtime": "18.5",
                "test": selected_test, "individual_test_allowance_seconds": 120,
                "signing": "disabled; Debug Simulator only",
                "script_budget_seconds": 1080, "phase_maximum_seconds": 600,
                "cleanup_reserve_seconds": 90,
                "data_mode": ("paired Debug public-link fixture; fixed synthetic input, no submit" if mode == "populated-options"
                              else "paired Debug public-link fixture; no typing or submit" if passive
                              else "original paired Debug public-link fixture; synthetic protected create and copy acknowledgement"),
                "launch_arguments": ["--ui-testing", "--ui-theme", "light", "--ui-public-links"]
                                    + (["--ui-password-layout-probe"] if layout_observation else [])
                                    + (["--ui-public-link-draft-probe"] if draft_observation else []),
                "test_runner_environment": {"IOS_PUBLIC_LINK_DRAFT_PROBE": "1" if draft_observation else "0"},
                "scratch_cleanup": "owned Simulator deleted; formatting copy removed; build caches remain only on disposable runner and are not uploaded",
                "disk_free_bytes_before": shutil.disk_usage(artifacts).free,
                "phases": [], "failures": [], "screenshots": []}
    if mode == "populated-options":
        metadata["acceptance_limit"] = "native populated-field observation only; cover presence and resulting choices require PNG/AX review"
        metadata["autofill_environment"] = "ordinary fresh Simulator; Settings untouched and switch state unmeasured"
    if comparison:
        metadata["acceptance_limit"] = "AutoFill-off environment comparison only; no product fix or default-environment acceptance"
        metadata["settings_setup"] = {"required": True, "original_case_started": False,
                                      "scope": "new workflow-created iOS18.5 Simulator only; no account/password-store access"}

    def save():
        (artifacts / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")

    deadline = time.monotonic() + 18 * 60

    def phase(name, arguments, *, cwd=ci.APP_ROOT, environment=None, maximum_seconds=600):
        start = time.monotonic()
        try:
            cleanup = name.startswith("simulator-shutdown") or name.startswith("simulator-delete")
            remaining = deadline - time.monotonic()
            reserve = 0 if cleanup else 90 if name.startswith("export-") else 120
            timeout = (min(30 if cleanup else 600, maximum_seconds, remaining - reserve) if comparison
                       else 30 if cleanup else min(600, max(1, remaining - 90)))
            with (artifacts / (name + ".log")).open("w") as log:
                if timeout <= 0:
                    log.write("Comparison phase not started: reserved budget exhausted.\n")
                    metadata["failures"].append(name + "-not-started-budget")
                    metadata["phases"].append({"name": name, "seconds": 0, "exit_code": None})
                    save()
                    return False
                process = subprocess.Popen(arguments, cwd=cwd, stdout=log,
                                           stderr=subprocess.STDOUT, text=True, start_new_session=True, env=environment)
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

    result = artifacts / (RESULT_STEMS[mode] + ".xcresult")
    setup_result = artifacts / "AutoFillSettingsSetup.xcresult"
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
        if comparison:
            common.append("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) RAIUN_AUTOFILL_ENVIRONMENT_COMPARISON")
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
        selected = ["-configuration", "Debug", "-destination", "platform=iOS Simulator,id=" + device,
                    "-only-testing:" + selected_test]
        target, suite, method = selected_test.split("/")
        expected_cases = [target + "." + suite + " " + method]
        if draft_observation:
            selected.append("-only-testing:RaiunAppTests/PublicLinkDraftProbeTests")
            expected_cases.extend([
                "RaiunAppTests.PublicLinkDraftProbeTests testEveryFlagAndExactSyntheticContextAreRequired",
                "RaiunAppTests.PublicLinkDraftProbeTests testRepeatedComparisonBitsDoNotRecordCharacterCountsAndEventLimitStopsWrites",
            ])
        setup_case = AUTOFILL_SETUP.replace("/", ".", 1).replace("/", " ", 1)
        metadata["expected_native_cases"] = expected_cases + ([setup_case] if comparison else [])
        build_result = artifacts / ("PasswordFieldBuild.xcresult" if mode == "observe" else RESULT_STEMS[mode] + "Build.xcresult")
        build_selected = selected + (["-only-testing:" + AUTOFILL_SETUP] if comparison else [])
        build_arguments = common + ["build-for-testing", *build_selected, "-resultBundlePath", str(build_result)]
        metadata["native_build_arguments"] = build_arguments
        metadata["native_build_source"] = ci.output("git", "rev-parse", "HEAD")
        if metadata["native_build_source"] != metadata["source_commit"]:
            raise ValueError("Source changed before native build")
        save()
        require({"observe": "build-password-field", "create": "build-protected-create",
                 "create-observe": "build-protected-create-input",
                 "autofill-comparison": "build-autofill-comparison",
                 "options": "build-password-options",
                 "populated-options": "build-populated-password-options"}[mode], build_arguments)
        if comparison:
            if not comparison_capacity(deadline - time.monotonic(), before_setup=True):
                raise RuntimeError("Comparison setup refused: insufficient setup/create/evidence/cleanup budget")
            setup_arguments = common + ["test-without-building", "-configuration", "Debug",
                "-destination", "platform=iOS Simulator,id=" + device, "-only-testing:" + AUTOFILL_SETUP,
                "-parallel-testing-enabled", "NO", "-test-timeouts-enabled", "YES",
                "-default-test-execution-time-allowance", "120", "-maximum-test-execution-time-allowance", "120",
                "-resultBundlePath", str(setup_result)]
            metadata["settings_setup_arguments"] = setup_arguments
            setup_environment = dict(os.environ, TEST_RUNNER_IOS_PASSWORD_AUTOFILL_SETUP="1",
                                     TEST_RUNNER_IOS_PASSWORD_OWNED_SIMULATOR_UDID=device)
            setup_passed = phase("native-autofill-settings-setup", setup_arguments,
                                 environment=setup_environment)
            setup_log = (artifacts / "native-autofill-settings-setup.log").read_text()
            setup_records = strict_test_records(setup_log, [setup_case])
            metadata["settings_setup_records"] = setup_records
            failures_before_export = len(metadata["failures"])
            ci.export_result_attachments(
                setup_result, artifacts, metadata, attempted,
                lambda name, args: phase(name, args, maximum_seconds=30), save)
            setup_passed = setup_passed and len(metadata["failures"]) == failures_before_export
            setup_captures = native_capture_inventory(artifacts, mode, setup=True)
            metadata["settings_setup_captures"] = setup_captures
            metadata["all_test_records"] = strict_test_records(setup_log, metadata["expected_native_cases"])
            save()
            if not setup_result.exists() or not comparison_ready(
                    deadline - time.monotonic(), setup_passed, setup_records, setup_captures):
                metadata["failures"].append("settings-setup-or-budget-not-verified")
                raise RuntimeError("Settings setup/evidence/budget failed; original case not started")
        arguments = common + ["test-without-building", *selected,
                    "-parallel-testing-enabled", "NO", "-test-timeouts-enabled", "YES",
                    "-default-test-execution-time-allowance", "120", "-maximum-test-execution-time-allowance", "120",
                    "-resultBundlePath", str(result)]
        metadata["native_test_arguments"] = arguments
        metadata["native_test_source"] = ci.output("git", "rev-parse", "HEAD")
        if metadata["native_test_source"] != metadata["source_commit"]:
            raise ValueError("Source changed before native test")
        native_phase = {"observe": "native-password-field", "create": "native-protected-create",
                        "create-observe": "native-protected-create-input",
                        "autofill-comparison": "native-autofill-comparison-create",
                        "options": "native-password-options",
                        "populated-options": "native-populated-password-options"}[mode]
        draft_started_ns = time.time_ns()
        environment = dict(os.environ, TEST_RUNNER_IOS_PUBLIC_LINK_DRAFT_PROBE="1" if draft_observation else "0")
        if comparison:
            if not comparison_ready(deadline - time.monotonic(), setup_passed, setup_records, setup_captures):
                raise RuntimeError("Original case refused: comparison setup or remaining budget changed")
            metadata["settings_setup"]["original_case_started"] = True
            save()
        passed = phase(native_phase, arguments, environment=environment)
        native_log = (artifacts / (native_phase + ".log")).read_text()
        starts = re.findall(r"Test Case '-\[([^\]]+)\]' started\.", native_log)
        terminals = re.findall(r"Test Case '-\[([^\]]+)\]' (passed|failed|skipped) \([\d.]+ seconds\)", native_log)
        allowance_exceeded = "exceeded execution time allowance" in native_log
        recoveries = native_log.count("Restarting after unexpected exit, crash, or test timeout")
        metadata["test_records"] = {"starts": starts, "terminal": terminals,
                                    "counts": {state: sum(outcome == state for _, outcome in terminals)
                                               for state in ("passed", "failed", "skipped")},
                                    "incomplete": len(starts) - len(terminals),
                                    "allowance_exceeded": allowance_exceeded, "runner_recoveries": recoveries}
        if comparison:
            metadata["all_test_records"] = strict_test_records(setup_log + "\n" + native_log, metadata["expected_native_cases"])
            if not metadata["all_test_records"]["accepted"]:
                metadata["failures"].append("expected-four-comparison-case-results")
        if allowance_exceeded or recoveries:
            metadata["failures"].append("test-timeout-or-runner-recovery")
        if (sorted(starts) != sorted(expected_cases) or sorted(starts) != sorted(case for case, _ in terminals)
                or any(outcome == "skipped" for _, outcome in terminals)
                or (passed and any(outcome != "passed" for _, outcome in terminals))):
            metadata["failures"].append("expected-selected-test-results")
        save()
        container = Path(ci.output("xcrun", "simctl", "get_app_container", device, "app.raiun.ios", "data"))
        layout = container / "Library/Caches/PasswordLayoutProbe.json"
        if layout_observation:
            if layout.is_symlink() or not layout.is_file() or layout.stat().st_size > 256 * 1024:
                raise ValueError("Missing or oversized passive password layout trace")
            layout_payload = validate_layout_trace(json.loads(layout.read_text()))
            shutil.copyfile(layout, artifacts / "password-layout-trace.json")
            metadata["layout_trace"] = {"events": len(layout_payload["events"]),
                                        "at_event_limit": layout_payload["atEventLimit"],
                                        "checkpoint": layout_payload["checkpoint"],
                                        "layout_delivery_limit_reached": layout_payload["layoutDeliveryLimitReached"],
                                        "trailing_layout_may_be_missing": True,
                                        "mode": "passive numeric geometry; no text or input lengths"}
        else:
            metadata["layout_trace"] = {"expected": "absent; selected test has no layout-probe flag",
                                        "observed": layout.exists() or layout.is_symlink()}
            if metadata["layout_trace"]["observed"]:
                raise ValueError("Selected test unexpectedly enabled passive password tracing")
        save()
        draft_trace = container / "Library/Caches/PublicLinkDraftProbe.json"
        if draft_observation:
            if (draft_trace.is_symlink() or not draft_trace.is_file() or draft_trace.stat().st_size > 16_384
                    or draft_trace.stat().st_mtime_ns < draft_started_ns):
                raise ValueError("Missing, stale or oversized fixed-Boolean draft trace")
            draft_payload = validate_draft_trace(json.loads(draft_trace.read_text()))
            if mode == "populated-options":
                validate_populated_draft_trace(draft_payload)
            shutil.copyfile(draft_trace, artifacts / "public-link-draft-trace.json")
            metadata["draft_trace"] = {"events": len(draft_payload["events"]),
                                       "at_event_limit": draft_payload["atEventLimit"],
                                       "observed_mtime_ns": draft_trace.stat().st_mtime_ns,
                                       "required_after_ns": draft_started_ns,
                                       "mode": "fixed expected synthetic name/password equality booleans only"}
        else:
            metadata["draft_trace"] = {"expected": "absent unless create observation is explicitly requested",
                                       "observed": draft_trace.exists() or draft_trace.is_symlink()}
            if metadata["draft_trace"]["observed"]:
                raise ValueError("Unrequested draft observation trace")
        save()
        trace = container / "Library/Caches/PublicLinksUITestTrace.json"
        if trace.is_symlink() or not trace.is_file() or trace.stat().st_size > 16_384:
            raise ValueError("Missing or oversized fixed-stage public-link trace.")
        payload = json.loads(trace.read_text())
        if (not isinstance(payload, dict) or set(payload) != {"marker", "events"}
                or payload["marker"] != "RaiunPublicLinksUITestTransport-v1"
                or not isinstance(payload["events"], list)
                or not 1 <= len(payload["events"]) <= 256
                or not all(isinstance(event, str) and event in {
                    "sessionStarted", "createReceived", "createRejectedRepeated",
                    "createRejectedContentType", "createRejectedMalformedForm", "createRejectedFields",
                    "createRejectedPassword", "createAccepted", "revokeReceived", "revokeRejected",
                    "revokeAccepted"} for event in payload["events"])):
            raise ValueError("Unexpected fixed-stage public-link trace schema.")
        shutil.copyfile(trace, artifacts / "public-links-trace.json")
        metadata["public_link_outcome"] = {
            "create_accepted": "createAccepted" in payload["events"],
            "create_rejections": [event for event in payload["events"] if event.startswith("createRejected")],
            "revoke_stages_observed": any(event.startswith("revoke") for event in payload["events"]),
        }
        if passive and payload["events"] != ["sessionStarted"]:
            raise ValueError("The observation must not submit a create or revoke request.")
        if mode in CREATE_MODES and payload["events"] != ["sessionStarted", "createReceived", "createAccepted"]:
            metadata["failures"].append("unexpected-protected-create-stage-outcome")
        # Keep numeric/request evidence even if native result finalization/export fails.
        ci.export_result_attachments(result, artifacts, metadata, attempted, phase, save)
        metadata["native_captures"] = native_capture_inventory(artifacts, mode)
        if mode in CREATE_MODES:
            metadata["public_link_outcome"]["copy_acknowledgement_captured"] = all(
                "explicit-copy-acknowledged" not in name for name in metadata["native_captures"]["missing"])
        if metadata["native_captures"]["missing"]:
            metadata["failures"].append("missing-required-native-screenshot-or-hierarchy")
        save()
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
            if comparison:
                ci.export_result_attachments(
                    setup_result, artifacts, metadata, attempted,
                    lambda name, args: phase(name, args, maximum_seconds=30), save)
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
