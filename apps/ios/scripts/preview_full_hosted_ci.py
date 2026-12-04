#!/usr/bin/env python3
"""Observe real QuickLook callbacks within the complete synthetic hosted suite."""
from collections import Counter
import difflib
import hashlib
import json
import math
import os
from pathlib import Path, PurePosixPath
import platform
import re
import shutil
import signal
import subprocess
import tempfile
import time

import ci

BRANCH = "refs/heads/work/ios-preview-full-hosted-20261204"
WORKFLOW = "../../.github/workflows/ios-preview-full-hosted.yml"
EXPECTED_COUNT = 201
TEST_PHASE = "native-full-hosted-tests"
TARGET = ("RaiunAppTests.LocalPreviewNativeTests "
          "testRealDismissalLifetimeSettlesBeforeCallerRemovesBackingFile")
BASELINE_FULL_ORDER = "b275b009144ebaa5cb1ed36403c55290b11ca8ef84628af1ead24b2d4f99802c"
BASELINE_PRIOR_ORDER = "8e660c971635367cdf160fb0a6847b4166bd2ce5bb855c6095dc345c7a8734f3"
PHYSICAL_SKIPS = {
    "RaiunAppTests.UploadPickerCopyTests testAcceptedCopyAndReceiptReportCompleteProtectionOnPhysicalDevice",
    "RaiunAppTests.UploadStagingNativeTests testImportedCopyReportsCompleteProtectionOnPhysicalDevice",
}
MARKER = "RaiunPreviewNativeObservation-v1"
TRACE_NAME = "native-preview-observations-synthetic"
MAXIMUM_BYTES = 32768
REASONS = {"attach", "hostAttached", "detach", "presentRequested", "completionEntered",
           "validationAccepted", "validationRejected", "invalidate", "dismissRequested",
           "finished", "mounted", "appearanceWaitEnded", "dismissalWaitEnded"}
BOOL_FACTS = {"key", "hidden", "hostWindow", "controllerWindow", "presenting", "beingPresented",
              "beingDismissed", "dataSource", "protectedData", "knownSession", "active",
              "retiring", "pending", "dismissing", "finished", "waitKnown", "waitCompleted"}


def admitted_environment(actions, ref, developer, architecture):
    return (actions == "true" and ref == BRANCH
            and developer == "/Applications/Xcode_27.2.app/Contents/Developer" and architecture == "arm64")


def selected_cases(root):
    expected = []
    for path in sorted((root / "AppTests").glob("*.swift")):
        source = path.read_text()
        classes = list(re.finditer(r"\bclass\s+(\w+)\s*:\s*XCTestCase\b", source))
        for method in re.finditer(r"^\s+func (test\w+)\(", source, re.M):
            owners = [entry for entry in classes if entry.start() < method.start()]
            if not owners:
                raise ValueError("Unassociated hosted test method")
            expected.append("RaiunAppTests." + owners[-1][1] + " " + method[1])
    if (len(expected) != EXPECTED_COUNT or len(set(expected)) != EXPECTED_COUNT
            or TARGET not in expected or not PHYSICAL_SKIPS.issubset(expected)
            or sum(case.startswith("RaiunAppTests.LocalPreviewNativeTests ") for case in expected) != 3):
        raise ValueError("Unexpected full hosted inventory")
    # Select the complete target once, retaining XCTest's normal suite order.
    return ["RaiunAppTests"], expected


def order_evidence(starts):
    digest = lambda values: hashlib.sha256(("\n".join(values) + "\n").encode()).hexdigest()
    indices = [index for index, case in enumerate(starts) if case == TARGET]
    index = indices[0] if len(indices) == 1 else None
    full_hash = digest(starts)
    prior_hash = digest(starts[:index]) if index is not None else None
    matches = (index == 112 and full_hash == BASELINE_FULL_ORDER and prior_hash == BASELINE_PRIOR_ORDER)
    return {"target_index_zero_based": index, "target_index_one_based": index + 1 if index is not None else None,
            "full_order_sha256": full_hash, "prior_order_sha256": prior_hash,
            "baseline_full_order_sha256": BASELINE_FULL_ORDER, "baseline_prior_order_sha256": BASELINE_PRIOR_ORDER,
            "matches_observed_baseline_order": matches,
            "limitation": None if matches else "Hosted order differs or is incomplete; historical context is not reproduced."}


def summarize_records(text, expected):
    starts = re.findall(r"Test Case '-\[([^\]]+)\]' started\.", text)
    terminal = re.findall(r"Test Case '-\[([^\]]+)\]' (passed|failed|skipped) \([\d.]+ seconds\)", text)
    begun, ended = Counter(starts), Counter(case for case, _ in terminal)
    counts = {state: sum(result == state for _, result in terminal) for state in ("passed", "failed", "skipped")}
    counts["incomplete"] = sum((begun - ended).values())
    allowance = "exceeded execution time allowance" in text
    recoveries = text.count("Restarting after unexpected exit, crash, or test timeout")
    return {"starts": starts, "terminal": terminal, "counts": counts,
            "allowance_exceeded": allowance, "runner_recoveries": recoveries,
            "accepted": len(expected) == EXPECTED_COUNT and len(set(expected)) == EXPECTED_COUNT
            and sorted(starts) == sorted(expected) and sorted(case for case, _ in terminal) == sorted(expected)
            and counts["passed"] == EXPECTED_COUNT - len(PHYSICAL_SKIPS)
            and {case for case, state in terminal if state == "skipped"} == PHYSICAL_SKIPS
            and counts["skipped"] == len(PHYSICAL_SKIPS) and not allowance and not recoveries}


def phase_budget(name, remaining, maximum=600):
    reserve = 0 if name in {"simulator-shutdown", "simulator-delete"} else 60 if name.startswith("export-") else 90
    available = remaining - reserve
    return {"remaining_seconds": round(remaining, 2), "reserve_seconds": reserve,
            "timeout_seconds": min(maximum, 600, available) if available > 0 and maximum > 0 else None}


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("Duplicate observation key")
        result[key] = value
    return result


def validate_trace(data, method):
    if not data or len(data) > MAXIMUM_BYTES:
        raise ValueError("Missing or oversized observation")
    trace = json.loads(data, object_pairs_hook=unique_object)
    fields = {"schema", "marker", "maximumEvents", "maximumBytes", "laterEventsMayBeMissing",
              "finalized", "atEventLimit", "atByteLimit", "encodingFailed", "events"}
    if not isinstance(trace, dict) or set(trace) != fields:
        raise ValueError("Unexpected observation fields")
    if (any(type(trace[k]) is not int for k in ("schema", "maximumEvents", "maximumBytes"))
            or (trace["schema"], trace["maximumEvents"], trace["maximumBytes"]) != (1, 64, MAXIMUM_BYTES)
            or trace["marker"] != MARKER or trace["finalized"] is not True
            or trace["laterEventsMayBeMissing"] is not True
            or any(trace[k] is not False for k in ("atEventLimit", "atByteLimit", "encodingFailed"))):
        raise ValueError("Incomplete or invalid observation header")
    events = trace["events"]
    if not isinstance(events, list) or not 1 <= len(events) < 64:
        raise ValueError("Missing or capped events")
    previous = -1
    reasons = []
    waits = []
    for sequence, event in enumerate(events):
        if not isinstance(event, dict) or set(event) != {"sequence", "uptime", "reason", "facts"}:
            raise ValueError("Unexpected event fields")
        if (type(event["sequence"]) is not int or event["sequence"] != sequence
                or type(event["uptime"]) not in (int, float) or not math.isfinite(event["uptime"])
                or event["uptime"] < 0 or event["uptime"] < previous
                or type(event["reason"]) is not str or event["reason"] not in REASONS):
            raise ValueError("Invalid event sequence/time/reason")
        facts = event["facts"]
        if (not isinstance(facts, dict) or set(facts) != BOOL_FACTS | {"app", "scene"}
                or any(type(facts[k]) is not bool for k in BOOL_FACTS)
                or type(facts["app"]) is not int or facts["app"] not in {0, 1, 2}
                or type(facts["scene"]) is not int or facts["scene"] not in {-2, -1, 0, 1, 2}):
            raise ValueError("Invalid numeric/boolean facts")
        previous = event["uptime"]
        reasons.append(event["reason"])
        if event["reason"] in {"mounted", "appearanceWaitEnded", "dismissalWaitEnded"}:
            if not facts["waitKnown"]:
                raise ValueError("Test stage lacks its wait result")
            waits.append({"stage": event["reason"], "completed": facts["waitCompleted"]})
    required = {"mounted", "presentRequested", "dismissalWaitEnded"}
    if method != "testRealImmediateDismissalWaitsForPendingPresentationAndNeverRecordsReceipt":
        required.add("appearanceWaitEnded")
    if not required.issubset(reasons):
        raise ValueError("Missing required native test-stage evidence")
    # Absence of completion/accepted validation can explain an original failed test.
    # Do not manufacture a callback requirement or hide that failure as bad JSON.
    return {"events": len(events), "reasons": reasons,
            "completion_observed": "completionEntered" in reasons,
            "accepted_validation_observed": "validationAccepted" in reasons,
            "finished_observed": "finished" in reasons,
            "waits": waits,
            "later_events_may_be_missing": True}


def validate_attachments(directory, expected, *, passed_cases=()):
    manifest = directory / "manifest.json"
    if manifest.is_symlink() or not manifest.is_file() or manifest.stat().st_size > 1024 * 1024:
        raise ValueError("Missing or oversized attachment manifest")
    groups = json.loads(manifest.read_text())
    if not isinstance(groups, list):
        raise ValueError("Invalid attachment manifest")
    native = [case for case in expected if case.startswith("RaiunAppTests.LocalPreviewNativeTests ")]
    required = {case.split(".", 1)[1].replace(" ", "/") + "()": case for case in native}
    observed = {}
    for group in groups:
        if not isinstance(group, dict) or not isinstance(group.get("attachments"), list):
            raise ValueError("Invalid attachment group")
        for attachment in group.get("attachments", []):
            if not isinstance(attachment, dict):
                raise ValueError("Invalid attachment entry")
            name = attachment.get("suggestedHumanReadableName", "")
            if not isinstance(name, str):
                raise ValueError("Invalid attachment name")
            if not name.startswith(TRACE_NAME + "_"):
                continue
            identity = group.get("testIdentifier")
            if identity not in required or identity in observed:
                raise ValueError("Unexpected or duplicate observation association")
            method = identity.split("/", 1)[1][:-2]
            if group.get("testIdentifierURL") != "test://com.apple.xcode/Raiun/RaiunAppTests/" + identity[:-2]:
                raise ValueError("Observation belongs to another test target")
            relative = PurePosixPath(attachment["exportedFileName"])
            if relative.is_absolute() or len(relative.parts) != 1 or "\\" in str(relative):
                raise ValueError("Unsafe observation path")
            path = directory / str(relative)
            if path.is_symlink() or not path.is_file() or path.stat().st_size > MAXIMUM_BYTES:
                raise ValueError("Missing or unsafe observation file")
            evidence = validate_trace(path.read_bytes(), method)
            if required[identity] in passed_cases:
                if not evidence["completion_observed"] or not evidence["finished_observed"]:
                    raise ValueError("Passing native case lacks callback evidence")
                if not all(wait["completed"] for wait in evidence["waits"]):
                    raise ValueError("Passing native case reports a failed original wait")
                immediate = method == "testRealImmediateDismissalWaitsForPendingPresentationAndNeverRecordsReceipt"
                if evidence["accepted_validation_observed"] == immediate:
                    raise ValueError("Passing native receipt evidence differs from its contract")
            observed[identity] = {"file": str(relative), **evidence,
                                  "passing_case_callback_pattern_checked": required[identity] in passed_cases}
    if set(observed) != set(required) or len(observed) != 3:
        raise ValueError("Missing per-native-case observations")
    return observed


def main():
    if not admitted_environment(os.environ.get("GITHUB_ACTIONS"), os.environ.get("GITHUB_REF"),
                                os.environ.get("DEVELOPER_DIR"), platform.machine()):
        raise SystemExit("Use the isolated SE/Xcode27.2 diagnostic branch and runner.")
    artifacts = Path(os.environ["IOS_PREVIEW_ARTIFACTS"]).resolve()
    artifacts.mkdir(parents=True, exist_ok=False)
    deadline = time.monotonic() + 23 * 60
    metadata = {"schema": 1, "source_commit": None, "phases": [], "failures": [],
                "scope": "all 201 RaiunAppTests in one scheduled hosted invocation; no UI journeys or core rerun",
                "data_mode": "existing isolated hosted synthetic account/files; real UIKit, no replacing lifecycle driver",
                "limits": "Debug observation only; no Release, renderer or physical acceptance",
                "diagnostic_only": True, "limitations": [],
                "process_policy": "one hosted invocation; parallel NO; no repetition/warmup/retry; recovery is failure",
                "baseline": "47213348623/15784308201 native-ui-tests.log; observed iOS subtree b298940",
                "case_allowance_seconds": 120, "script_budget_seconds": 1380,
                "phase_maximum_seconds": 600, "runner": os.environ.get("ImageVersion", "unknown"),
                "architecture": platform.machine(), "signing": "disabled", "disk_free_bytes": shutil.disk_usage(artifacts).free}

    def save():
        (artifacts / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")

    def phase(name, arguments, *, cwd=ci.APP_ROOT, maximum=600):
        started = time.monotonic()
        budget = phase_budget(name, deadline - started, maximum)
        with (artifacts / (name + ".log")).open("w") as log:
            code = None
            if budget["timeout_seconds"] is None:
                log.write("Phase refused: evidence/cleanup reserve exhausted.\n")
            else:
                try:
                    process = subprocess.Popen(arguments, cwd=cwd, stdout=log, stderr=subprocess.STDOUT,
                                               text=True, start_new_session=True)
                    try:
                        code = process.wait(timeout=budget["timeout_seconds"])
                    except subprocess.TimeoutExpired:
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

    def observed(*arguments):
        budget = phase_budget("observation", deadline - time.monotonic(), 30)["timeout_seconds"]
        if budget is None:
            raise RuntimeError("Observation refused: reserved budget exhausted")
        return subprocess.check_output(arguments, cwd=ci.APP_ROOT, text=True, timeout=budget).strip()

    device = None
    result = artifacts / "PreviewFullHosted.xcresult"
    build = tempfile.TemporaryDirectory(prefix="raiun-preview-full-hosted-build-")
    packages = Path(build.name) / "SourcePackages"
    lock = ci.RESOLVED_PACKAGES.read_bytes()
    save()
    try:
        metadata.update(source_commit=observed("git", "rev-parse", "HEAD"),
                        source_changes=observed("git", "status", "--short", "--", ".", WORKFLOW),
                        xcode=observed("xcodebuild", "-version"), swift=observed("swift", "--version"))
        if (metadata["source_changes"] or metadata["source_commit"] != os.environ["GITHUB_SHA"]
                or metadata["xcode"].splitlines()[0] != "Xcode 27.2"):
            raise ValueError("Require exact clean source and Xcode27.2")
        selectors, expected = selected_cases(ci.APP_ROOT)
        metadata.update(selectors=selectors, expected_cases=expected)
        save()
        linted = phase("format-lint", ["swift", "format", "lint", "--strict", "--recursive", *ci.SWIFT_DIRECTORIES])
        with tempfile.TemporaryDirectory(prefix="raiun-preview-format-") as directory:
            scratch = Path(directory)
            files = []
            for group in ci.SWIFT_DIRECTORIES:
                for source in (ci.APP_ROOT / group).rglob("*.swift"):
                    relative = source.relative_to(ci.APP_ROOT)
                    target = scratch / relative
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(source, target)
                    files.append((relative, source, target))
            if (ci.APP_ROOT / ".swift-format").is_file():
                shutil.copy2(ci.APP_ROOT / ".swift-format", scratch / ".swift-format")
            formatted = phase("format-suggestion", ["swift", "format", "format", "--in-place", "--recursive", *ci.SWIFT_DIRECTORIES], cwd=scratch)
            patch = []
            if formatted:
                for relative, source, target in sorted(files):
                    patch.extend(difflib.unified_diff(source.read_text().splitlines(keepends=True),
                                 target.read_text().splitlines(keepends=True), fromfile="a/apps/ios/" + str(relative),
                                 tofile="b/apps/ios/" + str(relative)))
            (artifacts / "format.patch").write_text("".join(patch))
        if not linted or not formatted or patch:
            raise ValueError("Strict formatting failed; original checkout unchanged")
        common = ["xcodebuild", "-project", "Raiun.xcodeproj", "-scheme", "Raiun",
                  "-derivedDataPath", str(Path(build.name) / "DerivedData"),
                  "-clonedSourcePackagesDirPath", str(packages), "-disableAutomaticPackageResolution", "CODE_SIGNING_ALLOWED=NO"]
        require("resolve-packages", common + ["-resolvePackageDependencies"])
        metadata["packages"] = ci.inspect_packages(packages, lock)
        require("runtime-inventory", ["xcrun", "simctl", "list", "runtimes", "--json"], maximum=120)
        runtime = ci.select_runtime(json.loads((artifacts / "runtime-inventory.log").read_text())["runtimes"], "27.2")
        models = json.loads(observed("xcrun", "simctl", "list", "devicetypes", "--json"))["devicetypes"]
        matches = [m for m in models if m["name"] == "iPhone SE (3rd generation)"]
        if len(matches) != 1:
            raise ValueError("Exact SE device type unavailable")
        model = matches[0]
        device = observed("xcrun", "simctl", "create", "Raiun-Preview-" + str(os.getpid()), model["identifier"], runtime["identifier"])
        metadata["simulator"] = {"udid": device, "model": model, "runtime": runtime}
        require("simulator-boot", ["xcrun", "simctl", "bootstatus", device, "-b"], maximum=300)
        require("appearance", ["xcrun", "simctl", "ui", device, "appearance", "light"])
        require("default-text-size", ["xcrun", "simctl", "ui", device, "content_size", "large"])
        metadata["observed_content_size"] = observed("xcrun", "simctl", "ui", device, "content_size")
        if metadata["observed_content_size"] != "large":
            raise ValueError("Unexpected content size")
        testing = ["-configuration", "Debug", "-destination", "platform=iOS Simulator,id=" + device,
                   "-parallel-testing-enabled", "NO"]
        selected = ["-only-testing:" + selector for selector in selectors]
        require("build-for-testing", common + ["build-for-testing", *testing, *selected,
                "-resultBundlePath", str(artifacts / "PreviewFullHostedBuild.xcresult")])
        bundle = Path(build.name) / "DerivedData/Build/Products/Debug-iphonesimulator/Raiun.app"
        metadata["debug_bundle"] = ci.inspect_bundle(bundle, packages / "checkouts/AppAuth-iOS")
        binaries = [bundle / "Raiun", bundle / "Raiun.debug.dylib"]
        if not any(MARKER.encode() in p.read_bytes() for p in binaries if p.is_file()):
            raise ValueError("Missing Debug native-observation marker")
        phase(TEST_PHASE, common + ["test-without-building", *testing, *selected,
              "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "120",
              "-maximum-test-execution-time-allowance", "120", "-resultBundlePath", str(result)])
        metadata["test_records"] = summarize_records((artifacts / (TEST_PHASE + ".log")).read_text(), expected)
        metadata["order"] = order_evidence(metadata["test_records"]["starts"])
        if metadata["order"]["limitation"]:
            metadata["limitations"].append(metadata["order"]["limitation"])
        if not metadata["test_records"]["accepted"]:
            metadata["failures"].append("incomplete-or-failed-hosted-results")
    except Exception as error:
        metadata["interrupted_stage"] = type(error).__name__
        metadata["failures"].append("setup-or-inspection")
    finally:
        try:
            if result.exists() and phase("export-preview", ["xcrun", "xcresulttool", "export", "attachments", "--path", str(result),
                                       "--output-path", str(artifacts / "attachments")], maximum=90):
                passed = [case for case, state in metadata.get("test_records", {}).get("terminal", [])
                          if state == "passed"]
                metadata["observations"] = validate_attachments(
                    artifacts / "attachments", metadata["expected_cases"], passed_cases=passed)
            else:
                metadata["failures"].append("missing-preview-result-or-export")
            metadata["source_changes_after"] = observed("git", "status", "--short", "--", ".", WORKFLOW)
            metadata["packages_after"] = ci.inspect_packages(packages, lock)
            if metadata["source_changes_after"]:
                raise ValueError("Source changed during diagnostic")
        except Exception as error:
            metadata["final_inspection_error"] = type(error).__name__
            metadata["failures"].append("observation-or-final-inspection")
        finally:
            try:
                if device:
                    try:
                        phase("simulator-shutdown", ["xcrun", "simctl", "shutdown", device], maximum=30)
                    finally:
                        phase("simulator-delete", ["xcrun", "simctl", "delete", device], maximum=30)
            finally:
                build.cleanup()
                save()
    return 1 if metadata["failures"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
