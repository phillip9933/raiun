#!/usr/bin/env python3
"""Check isolated app-lock hosted contracts, UI journeys or unsigned Release."""
import argparse
from collections import Counter
import difflib
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import signal
import stat
import subprocess
import tempfile
import time

import ci

WORKFLOWS = ("../../.github/workflows/ios-app-lock-hosted.yml", "../../.github/workflows/ios-app-lock-ui.yml")
HOSTED_REF = "refs/heads/work/ios-app-lock-20261201"
UI_REF = "refs/heads/work/ios-app-lock-ui-20261201"
SUITES = ("AppLockPreferencesTests", "DeviceAuthenticationTests")
ADAPTER_MARKERS = (b"RaiunAppLockPreferencesTestRoot-v1", b"RaiunAppLockAuthenticationTestDriver-v1")
CONTROLLER_MARKER = b"RaiunAppLockControllerHostedFixture-v1"
UI_MARKERS = (b"--ui-app-lock", b"RaiunAppLockUITestFixture-v1",
              b"--ui-observe-app-lock-cover", b"RaiunAppLockCoverObservation-v2")
COVER_MARKER = "RaiunAppLockCoverObservation-v2"
COVER_SUBSYSTEM = "app.raiun.AppLockCoverObservation"
COVER_CATEGORY = "synthetic"
COVER_REASONS = {"admitted", "disposed", "window-owner", "epoch-changed", "scene-inactive", "readiness",
                 "retirement", "presentation-current", "final-current", "modal-root-missing", "modal-unavailable",
                 "modal-pending", "modal-transition", "modal-completion", "partial-root", "no-modal-root"}
COVER_PHASES = {"bootstrapping", "locked", "authenticating", "draining", "preparing", "ready", "blocked"}
COVER_STAGES = {"none", "initial-containment", "presentation-parent-cycle", "reciprocal-owner", "presentation-graph",
                "uncoordinated-transition", "ambiguous-transitions", "leaf-attachment", "leaf-geometry",
                "leaf-bounds", "leaf-visibility"}
COVER_FACTS = ("epoch_current", "local_active", "native_active", "registered", "controller_ready", "store_ready",
               "window_owner", "admitted_current_host", "root_appeared", "root_attached", "root_full_frame",
               "root_visible_ancestry", "transition_present", "transition_completed", "root_size_current",
               "root_contained", "privacy_visible")
SERVICE_SUITES = ("AppLockControllerTests", "AppStoreAppLockTests", "FileLibraryAppLockTests")
PHYSICAL_PROTECTION_CASES = (
    "RaiunAppTests.UploadStagingNativeTests testImportedCopyReportsCompleteProtectionOnPhysicalDevice",
    "RaiunAppTests.UploadPickerCopyTests testAcceptedCopyAndReceiptReportCompleteProtectionOnPhysicalDevice",
)
FACE_ID_REASON = "Use Face ID to unlock protected app data."
UI_APPEARANCE_MAXIMUM_SECONDS = 180
UI_STAGES = {
    "testColdEnabledLaunchKeepsSampleContentClosed": ("cold-locked",),
    "testExplicitUnlockReachesSampleFiles": ("unlock-locked", "unlock-ready"),
    "testCancelledUnlockRequiresManualRetry": ("cancel-locked", "cancelled-locked", "retry-ready"),
    "testBackgroundFromDetailsRequiresFreshUnlockWithoutRevivingModal": (
        "details-initial-locked", "details-ready", "details-open", "details-locked-return", "details-ready-return"),
    "testDisabledLaunchAndBackgroundPreserveSampleFiles": ("disabled-ready", "disabled-return"),
}


def validation_target(mode, xcode, architecture, ref, developer_dir):
    if mode not in {"adapters", "services", "release", "ui"}:
        raise ValueError("Unknown app-lock validation mode")
    ui = mode == "ui"
    if ref not in ({UI_REF} if ui else {HOSTED_REF, UI_REF}):
        raise ValueError("Use the exact isolated app-lock branch for this mode")
    version, machine = ("27.2", "arm64") if ui else ("16.4", "x86_64")
    if (xcode.splitlines()[:1] != ["Xcode " + version] or architecture != machine
            or (ui and developer_dir != "/Applications/Xcode_27.2.app/Contents/Developer")):
        raise ValueError("Unexpected app-lock validation toolchain or architecture")
    return {"runtime": "27.2" if ui else "18.5",
            "device": "iPhone SE (3rd generation)" if ui else "iPhone 16 Pro"}


def inspect_adapters(bundle, *, debug, mode="adapters"):
    binaries = [bundle / "Raiun"]
    companion = bundle / "Raiun.debug.dylib"
    if companion.exists():
        if not debug:
            raise ValueError("Release contains a Debug companion library")
        binaries.append(companion)
    contents = [path.read_bytes() for path in binaries]
    markers = ADAPTER_MARKERS + ((CONTROLLER_MARKER,) if mode != "adapters" else ())
    if mode == "ui" or not debug:
        markers += UI_MARKERS
    for marker in markers:
        if any(marker in content for content in contents) != debug:
            raise ValueError("App-lock test driver boundary differs from configuration")
    with (bundle / "Info.plist").open("rb") as source:
        if plistlib.load(source).get("NSFaceIDUsageDescription") != FACE_ID_REASON:
            raise ValueError("Missing or unexpected Face ID purpose string")
    return {"binaries": [path.name for path in binaries], "markers": [marker.decode() for marker in markers],
            "expected": "present in Debug" if debug else "absent from Release", "face_id_purpose": FACE_ID_REASON,
            "limitation": "literal controls supplement source review; no physical authentication or snapshot acceptance"}


def selected_cases(root, mode="adapters"):
    if mode == "ui":
        source = (root / "UITests/AppLockJourneyTests.swift").read_text()
        classes = re.findall(r"\bclass\s+(\w+)\s*:\s*XCTestCase\b", source)
        methods = re.findall(r"^\s+func (test\w+)\(", source, re.M)
        if classes != ["AppLockJourneyTests"] or Counter(methods) != Counter(UI_STAGES.keys()):
            raise ValueError("Require exactly the five frozen app-lock UI methods")
        return (["RaiunUITests/AppLockJourneyTests/" + method for method in UI_STAGES],
                ["RaiunUITests.AppLockJourneyTests " + method for method in UI_STAGES])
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


def bounded_capture(path, maximum):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or not 0 < info.st_size <= maximum:
            raise ValueError("Missing, linked, nonregular or oversized UI evidence: " + path.name)
        data = source.read(maximum + 1)
        if len(data) != info.st_size:
            raise ValueError("UI evidence changed while reading: " + path.name)
        return data


def validate_ui_captures(directory):
    if not stat.S_ISDIR(directory.lstat().st_mode):
        raise ValueError("UI capture directory must be a real directory")
    manifest = json.loads(bounded_capture(directory / "manifest.json", 1_048_576))
    if not isinstance(manifest, list) or len(manifest) != len(UI_STAGES):
        raise ValueError("UI manifest must associate exactly the five selected cases")
    evidence, used, cases = {}, set(), set()
    for row in manifest:
        if not isinstance(row, dict):
            raise ValueError("Malformed UI manifest case")
        case = row.get("testIdentifier", "")
        if not isinstance(case, str):
            raise ValueError("Malformed UI manifest case identifier")
        method = case.removeprefix("AppLockJourneyTests/").removesuffix("()")
        if (method not in UI_STAGES or case != "AppLockJourneyTests/" + method + "()" or case in cases
                or row.get("testIdentifierURL") != "test://com.apple.xcode/Raiun/RaiunUITests/AppLockJourneyTests/" + method):
            raise ValueError("Unexpected, duplicate or wrong-target UI capture case")
        cases.add(case)
        attachments = row.get("attachments")
        if (not isinstance(attachments, list) or len(attachments) > 256
                or not all(isinstance(item, dict) for item in attachments)):
            raise ValueError("Malformed or oversized UI attachment list")
        evidence[method] = []
        for stage in UI_STAGES[method]:
            pair = {"stage": stage}
            for kind, suffix, extension, maximum in (("png", "synthetic", "png", 16_777_216),
                                                     ("hierarchy", "hierarchy-synthetic", "txt", 2_097_152)):
                name = "app-lock-" + stage + "-" + suffix
                matches = [item for item in attachments if isinstance(item.get("suggestedHumanReadableName"), str)
                           and re.fullmatch(re.escape(name) + r"_\d+_[0-9A-Fa-f-]{36}\." + extension,
                                            item["suggestedHumanReadableName"])]
                if len(matches) != 1:
                    raise ValueError("Require unique named UI capture: " + method + "/" + name)
                filename = matches[0].get("exportedFileName")
                if (not isinstance(filename, str) or Path(filename).name != filename or "\\" in filename
                        or filename in {".", ".."} or filename in used or not filename.endswith("." + extension)):
                    raise ValueError("Unsafe or reused UI capture filename")
                used.add(filename)
                data = bounded_capture(directory / filename, maximum)
                if (kind == "png" and not data.startswith(b"\x89PNG\r\n\x1a\n")) or (
                        kind == "hierarchy" and not data.decode("utf-8").strip()):
                    raise ValueError("Invalid native UI capture content")
                pair[kind] = {"file": filename, "sha256": hashlib.sha256(data).hexdigest()}
            evidence[method].append(pair)
    return {"cases": evidence, "required_pairs": sum(map(len, UI_STAGES.values())),
            "mode": "paired IOS-017 synthetic light/default-large native UI; no physical/snapshot acceptance"}


def validate_cover_observations(path):
    data = bounded_capture(path, 65_536)
    events, keys = [], set()
    for line in data.decode("utf-8").splitlines():
        if COVER_MARKER not in line:
            if "[" + COVER_SUBSYSTEM + ":" + COVER_CATEGORY + "]" in line:
                raise ValueError("Unexpected synthetic observation message")
            continue
        payload = line[line.index(COVER_MARKER):]
        if "[" + COVER_SUBSYSTEM + ":" + COVER_CATEGORY + "]" not in line[:line.index(COVER_MARKER)]:
            raise ValueError("Unexpected synthetic observation subsystem or category")
        match = re.fullmatch(re.escape(COVER_MARKER) + r" reason=([a-z-]+) stage=([a-z-]+) phase=([a-z]+) flags=([01,]+)", payload)
        if not match:
            raise ValueError("Malformed synthetic observation payload")
        reason, stage, phase_name, flags = match.groups()
        values = flags.split(",")
        key = reason, stage
        if (reason not in COVER_REASONS or phase_name not in COVER_PHASES or stage not in COVER_STAGES or key in keys
                or ((reason == "modal-unavailable") != (stage != "none"))
                or len(events) >= 16 or len(values) != len(COVER_FACTS) or any(v not in {"0", "1"} for v in values)):
            raise ValueError("Unexpected, duplicate or oversized synthetic observation")
        keys.add(key)
        events.append({"reason": reason, "stage": None if stage == "none" else stage, "phase": phase_name,
                       "facts": dict(zip(COVER_FACTS, (v == "1" for v in values)))})
    if not events or events[0]["reason"] != "admitted":
        raise ValueError("Missing initial admitted synthetic observation")
    return {"file": path.name, "sha256": hashlib.sha256(data).hexdigest(), "events": events,
            "limit": "fixed synthetic facts only; no native acceptance from logging"}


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
    parser.add_argument("--mode", choices=("adapters", "services", "release", "ui"), default="adapters")
    parser.add_argument("--observe-cover", action="store_true", help="Opt in only the original Details case to fixed Debug notices")
    options = parser.parse_args()
    mode, observe_cover = options.mode, options.observe_cover
    if observe_cover and mode != "ui":
        parser.error("Cover observation requires the exact UI mode")
    if (os.environ.get("GITHUB_ACTIONS") != "true"
            or os.environ.get("GITHUB_REF") not in ({UI_REF} if mode == "ui" else {HOSTED_REF, UI_REF})):
        raise SystemExit("Use the isolated app-lock branch's disposable macOS runner.")
    artifacts = Path(os.environ["IOS_APP_LOCK_ARTIFACTS"]).resolve()
    artifacts.mkdir(parents=True, exist_ok=True)
    deadline = time.monotonic() + 23 * 60
    metadata = {"schema": 2, "mode": mode,
                "scope": {"services": "complete hosted app regression suites and Debug inspection",
                          "release": "unsigned Release Simulator compilation and exclusion inspection",
                          "ui": "five exact synthetic app-lock native root journeys and paired capture evidence",
                          "adapters": "two app-lock adapter suites and Release Simulator compilation"}[mode],
                "acceptance_limit": "controlled synthetic data/authentication only; no real LA, physical protection or snapshot acceptance",
                "not_selected": ["package tests", "device/archive/signing"] + ({"adapters": ["UI tests", "other hosted suites"], "services": ["UI tests", "Release compilation (separate required job)"], "release": ["UI tests", "hosted tests (separate required job)", "Debug compilation"], "ui": ["hosted services and Release (separate required jobs at same head)", "large/max/dark/physical UI"]}[mode]),
                "budget_provenance": "same 25-minute job/23-minute script/600-second phases; services and Release split after measured 62897 Release timeout",
                "individual_test_allowance_seconds": 120, "script_budget_seconds": 1380,
                "runner": os.environ.get("ImageVersion", "unknown"), "architecture": platform.machine(),
                "disk_free_bytes_before": shutil.disk_usage(artifacts).free,
                "scratch_cleanup": "owned Simulator and temporary formatter/build trees removed; no build caches uploaded",
                "phases": [], "failures": [], "screenshots": [], "signing": "disabled"}
    metadata["cover_observation"] = {"requested": observe_cover,
                                   "case": "testBackgroundFromDetailsRequiresFreshUnlockWithoutRevivingModal",
                                   "subsystem": COVER_SUBSYSTEM, "category": COVER_CATEGORY, "marker": COVER_MARKER,
                                   "status": "not-collected" if observe_cover else "disabled"}

    def save():
        (artifacts / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")

    def phase(name, arguments, *, cwd=ci.APP_ROOT, maximum_seconds=600, environment=None):
        started = time.monotonic()
        budget = phase_budget(name, deadline - started, maximum_seconds)
        with (artifacts / (name + ".log")).open("w") as log:
            if budget["timeout_seconds"] is None:
                code = None
                log.write("Phase not started: reserved budget exhausted.\n")
            else:
                try:
                    process = subprocess.Popen(arguments, cwd=cwd, stdout=log, stderr=subprocess.STDOUT,
                                               text=True, start_new_session=True, env=environment)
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
    result = artifacts / ("AppLockUI.xcresult" if mode == "ui" else "AppLockHosted.xcresult")
    attempted_exports = set()
    build = tempfile.TemporaryDirectory(prefix="raiun-lock-build-")
    products = Path(build.name) / "DerivedData/Build/Products"
    packages = Path(build.name) / "SourcePackages"
    lock = ci.RESOLVED_PACKAGES.read_bytes()
    save()
    try:
        metadata["source_commit"] = observed("git", "rev-parse", "HEAD")
        metadata["source_changes"] = observed("git", "status", "--short", "--", ".", *WORKFLOWS)
        metadata["xcode"] = observed("xcodebuild", "-version")
        metadata["swift"] = observed("swift", "--version")
        metadata["developer_dir"] = os.environ.get("DEVELOPER_DIR")
        if metadata["source_changes"] or metadata["source_commit"] != os.environ["GITHUB_SHA"]:
            raise ValueError("Require exact clean committed source")
        target = validation_target(mode, metadata["xcode"], metadata["architecture"],
                                   os.environ["GITHUB_REF"], metadata["developer_dir"])
        metadata["validation_target"] = target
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
            runtime = ci.select_runtime(json.loads((artifacts / "simulator-runtime-inventory.log").read_text())["runtimes"], target["runtime"])
            types = json.loads(observed("xcrun", "simctl", "list", "devicetypes", "--json"))["devicetypes"]
            models = [item for item in types if item["name"] == target["device"]]
            if len(models) != 1:
                raise ValueError("Exact unique app-lock Simulator model is unavailable")
            model = models[0]
            device = observed("xcrun", "simctl", "create", "Raiun-App-Lock-" + str(os.getpid()), model["identifier"], runtime["identifier"])
            metadata["simulator"] = {"udid": device, "model": model, "runtime": runtime}
            save()
            require("simulator-boot", ["xcrun", "simctl", "bootstatus", device, "-b"], maximum_seconds=300)
            if mode == "ui":
                # The full SE lane measured 151 seconds for the appearance command.
                for setting, value, set_limit in (
                    ("appearance", "light", UI_APPEARANCE_MAXIMUM_SECONDS),
                    ("content_size", "large", 120),
                ):
                    require("ui-" + setting, ["xcrun", "simctl", "ui", device, setting, value], maximum_seconds=set_limit)
                    name = "ui-" + setting + "-observed"
                    require(name, ["xcrun", "simctl", "ui", device, setting], maximum_seconds=120)
                    observed_value = (artifacts / (name + ".log")).read_text().strip()
                    metadata[name] = observed_value
                    if observed_value != value:
                        raise ValueError("Simulator UI setting readback mismatch: " + setting)
            testing = ["-configuration", "Debug", "-destination", "platform=iOS Simulator,id=" + device, "-parallel-testing-enabled", "NO"]
            selected = ["-only-testing:" + selector for selector in selectors]
            require("build-for-testing", common + ["build-for-testing", *testing, *selected, "-resultBundlePath", str(artifacts / "AppLockBuild.xcresult")])
            metadata["debug_bundle"] = ci.inspect_bundle(products / "Debug-iphonesimulator/Raiun.app", packages / "checkouts/AppAuth-iOS")
            metadata["debug_adapters"] = inspect_adapters(products / "Debug-iphonesimulator/Raiun.app", debug=True, mode=mode)
            arguments = common + ["test-without-building", *testing, *selected, "-test-timeouts-enabled", "YES",
                                  "-default-test-execution-time-allowance", "120", "-maximum-test-execution-time-allowance", "120",
                                  "-resultBundlePath", str(result)]
            metadata["test_arguments"] = arguments
            test_phase = "ui-tests" if mode == "ui" else "hosted-tests"
            # Xcode strips TEST_RUNNER_ for XCTest, whose Details launch alone appends the flag.
            environment = dict(os.environ, TEST_RUNNER_IOS_APP_LOCK_OBSERVE_COVER="1" if observe_cover else "0") if mode == "ui" else None
            phase(test_phase, arguments, environment=environment)
            allowed_skips = PHYSICAL_PROTECTION_CASES if mode == "services" else ()
            metadata["allowed_physical_protection_skips"] = list(allowed_skips)
            records = summarize_records((artifacts / (test_phase + ".log")).read_text(), expected, allowed_skips=allowed_skips)
            metadata["test_records"] = records
            if not records["accepted"]:
                metadata["failures"].append("incomplete-or-unexpected-ui-results" if mode == "ui"
                                            else "incomplete-or-unexpected-hosted-results")
        if mode in {"adapters", "release"}:
            require("release-compile", common + ["build", "-configuration", "Release", "-destination", "generic/platform=iOS Simulator"])
            metadata["release_bundle"] = ci.inspect_bundle(products / "Release-iphonesimulator/Raiun.app", packages / "checkouts/AppAuth-iOS")
            metadata["release_adapters"] = inspect_adapters(products / "Release-iphonesimulator/Raiun.app", debug=False, mode=mode)
    except Exception as error:
        metadata["interrupted_stage"] = {"type": type(error).__name__, "description": str(error)}
        metadata["failures"].append("setup-or-inspection")
    finally:
        try:
            if mode == "ui" and result.exists():
                ci.export_result_attachments(result, artifacts, metadata, attempted_exports,
                                             lambda name, args: phase(name, args, maximum_seconds=90), save)
                try:
                    metadata["ui_captures"] = validate_ui_captures(artifacts / "screenshots" / result.stem)
                except (OSError, ValueError) as error:
                    metadata["ui_capture_error"] = {"type": type(error).__name__, "description": str(error)}
                    metadata["failures"].append("missing-or-invalid-ui-captures")
            elif result.exists():
                phase("export-hosted", ["xcrun", "xcresulttool", "export", "attachments", "--path", str(result),
                      "--output-path", str(artifacts / "attachments")], maximum_seconds=90)
            elif mode != "release":
                metadata["failures"].append("missing-ui-result" if mode == "ui" else "missing-hosted-result")
            # Preserve required native attachments first; this optional observation shares
            # the existing evidence budget and cannot consume the 60-second cleanup reserve.
            if observe_cover and device and (artifacts / "ui-tests.log").exists():
                predicate = 'subsystem == "' + COVER_SUBSYSTEM + '" AND category == "' + COVER_CATEGORY + '"'
                exported = phase("export-cover-observation", ["xcrun", "simctl", "spawn", device, "log", "show",
                                 "--style", "compact", "--last", "20m", "--predicate", predicate], maximum_seconds=30)
                metadata["cover_observation"]["status"] = "exported" if exported else "export-failed"
                if exported:
                    try:
                        metadata["cover_observation"]["evidence"] = validate_cover_observations(
                            artifacts / "export-cover-observation.log")
                        metadata["cover_observation"]["status"] = "validated"
                    except (OSError, ValueError) as error:
                        metadata["cover_observation"]["status"] = "invalid"
                        metadata["cover_observation"]["error"] = type(error).__name__
                        metadata["failures"].append("missing-or-invalid-cover-observation")
                save()
            metadata["source_changes_after"] = observed("git", "status", "--short", "--", ".", *WORKFLOWS, evidence=True)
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
