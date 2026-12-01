#!/usr/bin/env python3
"""Explicit controller or read-only screen validation on the isolated trash branch."""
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

SOURCE_PATHS = (".", "../../.github/workflows/ios-trash-ui-validation.yml")
SCREEN_METHODS = (
    "testDeletedFilesListRefreshAndCloseAreReadOnly",
    "testDeletedFileLiteralDetailsAndCloseAreReadOnly",
    "testDeletedFilesEmptyIsSuccessfulInventoryAndKeepsCloseAvailable",
    "testDeletedFilesUnsupportedIsNotAnEmptySuccess",
    "testDeletedFilesLoadingCancelCloseAndReopenDiscardState",
    "testDeletedFilesByteDistinctUnicodeRowsAreBothPresented",
)
LANES = {"controller": ("16.4", "18.5", "iPhone 16 Pro", "x86_64"),
         "phone18": ("16.4", "18.5", "iPhone 16 Pro", "x86_64"),
         "se27": ("27.2", "27.2", "iPhone SE (3rd generation)", "arm64")}


def phase_budget(name, maximum_seconds, remaining_seconds):
    cleanup = name in {"simulator-shutdown", "simulator-delete"}
    evidence = name.startswith("export-")
    reserve = 0 if cleanup else 60 if evidence else 90
    capacity = remaining_seconds - reserve
    return {"budget_class": "cleanup" if cleanup else "evidence" if evidence else "work",
            "remaining_seconds_at_start": round(remaining_seconds, 2), "reserve_seconds": reserve,
            "timeout_seconds": min(30 if cleanup else maximum_seconds, capacity) if capacity > 0 else None}


def main():
    if (os.environ.get("GITHUB_ACTIONS") != "true"
            or os.environ.get("GITHUB_REF") != "refs/heads/work/ios-trash-ui-20261201"):
        raise SystemExit("Use the isolated trash branch's disposable macOS runner.")
    mode = os.environ.get("IOS_TRASH_VALIDATION_MODE", "controller")
    if mode not in {"controller", "screen", "screen-boundaries"}:
        raise SystemExit("Select explicit controller, screen or screen-boundaries validation.")
    screen = mode != "controller"
    light_methods = SCREEN_METHODS[:3] if mode == "screen-boundaries" else SCREEN_METHODS
    settings = [("light", "large", light_methods), ("dark", "large", SCREEN_METHODS[:2]),
                ("light", "accessibility-extra-extra-extra-large", SCREEN_METHODS[:2])]
    lane = os.environ.get("IOS_TRASH_SCREEN_LANE") if screen else "controller"
    if lane not in LANES or (screen and lane == "controller"):
        raise SystemExit("Screen validation requires its fixed phone18 or se27 lane.")
    xcode, runtime_version, model_name, architecture = LANES[lane]
    budget = 28 * 60 if screen else 23 * 60
    artifacts = Path(os.environ["IOS_TRASH_ARTIFACTS"]).resolve()
    artifacts.mkdir(parents=True, exist_ok=True)
    metadata = {"schema": 1, "mode": mode, "lane": lane,
                "scope": ("affected cases only: separate populated list/detail and empty light/default; list/detail dark/default and light/AX5; Debug/Release bundle inspection"
                          if mode == "screen-boundaries" else
                          "six read-only Trash UI journeys light/default; separate list/detail dark/default and light/AX5; Debug/Release bundle inspection"
                          if screen else "complete core package and RaiunAppTests; no UI or live-server acceptance"),
                "not_selected": ["core package", "RaiunAppTests"] if screen else ["UI journeys"],
                "acceptance_limit": "synthetic native validation only; no live-server or physical-device acceptance",
                "source_commit": ci.output("git", "rev-parse", "HEAD"),
                "source_changes": ci.output("git", "status", "--short", "--", *SOURCE_PATHS),
                "runner": os.environ.get("ImageVersion", "unknown"), "architecture": platform.machine(),
                "requested_model": model_name, "requested_runtime": runtime_version,
                "selected_target": "RaiunUITests/TrashJourneyTests" if screen else "RaiunAppTests",
                "individual_test_allowance_seconds": 120,
                "script_budget_seconds": budget, "phase_maximum_seconds": 900,
                "work_reserve_seconds": 90, "evidence_cleanup_reserve_seconds": 60,
                "cleanup_command_maximum_seconds": 30,
                "budget_exhaustion_policy": "refuse unstarted phases; export once from its separate reserve; cleanup remains deadline-bounded",
                "package_inspection_budget_scope": "ci.inspect_packages remains outside phase-local timing; bounded by the outer job limit",
                "signing": "disabled; Debug and Release Simulator" if screen else "disabled; Debug Simulator only",
                "phases": [], "failures": [],
                "disk_free_bytes_before": shutil.disk_usage(artifacts).free,
                "scratch_cleanup": "owned Simulator and temporary build/format directories removed"}
    if not screen:
        metadata["hosted_target"] = "RaiunAppTests"
    else:
        metadata["planned_screen_phases"] = [
            {"name": name, "theme": theme, "system_text_category": category,
             "selectors": ["RaiunUITests/TrashJourneyTests/" + method for method in methods]}
            for name, (theme, category, methods) in zip(("TrashLight", "TrashDark", "TrashMaximum"), settings)]
        metadata["full_integration_matrix"] = "pending; this focused scope does not replace full integration validation"
        metadata["unselected_light_methods"] = [method for method in SCREEN_METHODS if method not in light_methods]

    def save():
        (artifacts / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")

    deadline = time.monotonic() + budget

    def phase(name, arguments, *, cwd=ci.APP_ROOT, maximum_seconds=900, environment=None):
        start = time.monotonic()
        allocation = phase_budget(name, maximum_seconds, deadline - start)
        timeout = allocation["timeout_seconds"]
        if timeout is None:
            (artifacts / (name + ".log")).write_text("Phase not started: no time remains in its budget class.\n")
            metadata["phases"].append({"name": name, "seconds": 0, **allocation,
                                       "status": "refused-budget", "exit_code": None})
            metadata["failures"].append(name + "-not-started-budget")
            print(f"{name}: not started (budget exhausted)", flush=True)
            save()
            return False
        try:
            with (artifacts / (name + ".log")).open("w") as log:
                process = subprocess.Popen(arguments, cwd=cwd, stdout=log, stderr=subprocess.STDOUT,
                                           text=True, start_new_session=True, env=environment)
                try:
                    code = process.wait(timeout=timeout)
                except subprocess.TimeoutExpired:
                    log.write("Focused validation phase reached its bounded time allowance.\n")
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
                                   **allocation, "timeout_seconds": round(timeout, 2),
                                   "status": "timed-out" if code == 124 else "completed", "exit_code": code})
        if code:
            metadata["failures"].append(name)
        save()
        return code == 0

    def require(name, arguments):
        if not phase(name, arguments):
            raise RuntimeError("Required phase failed: " + name)

    def observed(*arguments, evidence=False, required=True):
        start = time.monotonic()
        allocation = phase_budget("export-observation" if evidence else "observation", 30, deadline - start)
        record = {"command": list(arguments), **allocation}
        metadata.setdefault("observations", []).append(record)
        if allocation["timeout_seconds"] is None:
            record["status"] = "not-observed-budget"
            save()
            if required:
                raise RuntimeError("Required observation not started: budget exhausted")
            return None
        try:
            value = subprocess.check_output(arguments, cwd=ci.APP_ROOT, text=True,
                                            timeout=allocation["timeout_seconds"]).strip()
            record["status"] = "completed"
            return value
        except (OSError, subprocess.SubprocessError):
            record["status"] = "failed"
            raise
        finally:
            record["seconds"] = round(time.monotonic() - start, 2)
            save()

    def formatting():
        linted = phase("format-lint", ["swift", "format", "lint", "--strict", "--recursive", *ci.SWIFT_DIRECTORIES])
        with tempfile.TemporaryDirectory(prefix="raiun-trash-format-") as temporary:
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

    def records(name, *, hosted, expected=None):
        text = (artifacts / (name + ".log")).read_text()
        identity = r"-\[([^\]]+)\]" if hosted or expected is not None else r"([^'\n]+)"
        starts = re.findall(r"Test Case '" + identity + r"' started\.", text)
        terminals = re.findall(r"Test Case '" + identity + r"' (passed|failed|skipped) \([\d.]+ seconds\)", text)
        counts = {state: sum(result == state for _, result in terminals) for state in ("passed", "failed", "skipped")}
        counts["incomplete"] = len(starts) - len(terminals)
        exceeded = "exceeded execution time allowance" in text
        recoveries = text.count("Restarting after unexpected exit, crash, or test timeout")
        metadata[name + "_records"] = {"starts": starts, "terminal": terminals, "counts": counts,
                                      "allowance_exceeded": exceeded, "runner_recoveries": recoveries}
        if (not starts or sorted(starts) != sorted(case for case, _ in terminals)
                or exceeded or recoveries or counts["failed"]
                or (expected is not None and (sorted(starts) != sorted(expected) or counts["skipped"]))
                or (hosted and (any(not case.startswith("RaiunAppTests.") for case in starts)
                    or not all(any(case.startswith("RaiunAppTests." + suite + " ") for case in starts)
                               for suite in ("AccountTrashTests", "TrashControllerTests"))))):
            metadata["failures"].append(name + "-incomplete-or-unexpected-results")
        save()

    result = artifacts / "HostedTests.xcresult"
    screen_results = [artifacts / (name + ".xcresult") for name in ("TrashLight", "TrashDark", "TrashMaximum")]
    attempted = set()

    def export_screen(native_result):
        if native_result in attempted or not native_result.exists():
            return
        ci.export_result_attachments(native_result, artifacts, metadata, attempted, phase, save)
        manifest = artifacts / "screenshots" / native_result.stem / "manifest.json"
        try:
            groups = json.loads(manifest.read_text())
            if not any("hierarchy-synthetic" in item.get("suggestedHumanReadableName", "")
                       and (manifest.parent / item["exportedFileName"]).is_file()
                       for group in groups for item in group.get("attachments", [])):
                raise ValueError("No native Trash AX hierarchy exported")
            for method, stage in zip(SCREEN_METHODS[:2], ("populated", "literal-details")):
                attachments = [item for group in groups
                               if group.get("testIdentifier") == "TrashJourneyTests/" + method + "()"
                               for item in group.get("attachments", [])]
                for kind, suffix in (("native", ".png"), ("hierarchy", ".txt")):
                    prefix = "trash-" + stage + "-" + kind + "-synthetic_"
                    if not any(item.get("suggestedHumanReadableName", "").startswith(prefix)
                               and Path(item["exportedFileName"]).suffix == suffix
                               and (manifest.parent / item["exportedFileName"]).is_file()
                               for item in attachments):
                        raise ValueError("Missing split-journey native capture: " + stage + "-" + kind)
        except Exception as error:
            metadata["failures"].append(native_result.stem + "-missing-AX-evidence")
            metadata[native_result.stem + "_AX_error"] = type(error).__name__
        save()

    device = None
    build = tempfile.TemporaryDirectory(prefix="raiun-trash-build-")
    packages = Path(build.name) / "SourcePackages"
    lock = ci.RESOLVED_PACKAGES.read_bytes()
    save()
    try:
        metadata["xcode"] = observed("xcodebuild", "-version")
        metadata["swift"] = observed("swift", "--version")
        if metadata["architecture"] != architecture or metadata["xcode"].splitlines()[0] != "Xcode " + xcode:
            raise ValueError("Validation requires the exact selected architecture and Xcode.")
        if metadata["source_changes"] or metadata["source_commit"] != os.environ["GITHUB_SHA"]:
            raise ValueError("Validation requires the exact unchanged committed checkout.")
        save()
        if not formatting():
            raise RuntimeError("Strict formatting failed; checkout source was not changed.")
        if not screen:
            phase("core-tests", ["swift", "test", "--scratch-path", str(Path(build.name) / "CoreBuild")])
            records("core-tests", hosted=False)
        common = ["xcodebuild", "-project", "Raiun.xcodeproj", "-scheme", "Raiun",
                  "-derivedDataPath", str(Path(build.name) / "DerivedData"),
                  "-clonedSourcePackagesDirPath", str(packages), "-disableAutomaticPackageResolution",
                  "CODE_SIGNING_ALLOWED=NO"]
        require("resolve-packages", common + ["-resolvePackageDependencies"])
        metadata["packages"] = ci.inspect_packages(packages, lock)
        inventory = ["xcrun", "simctl", "list", "runtimes", "--json"]
        metadata["runtime_inventory_command"] = inventory
        save()
        # First Simulator inventory may initialize its service; keep a setup-only
        # cap within the existing job budget and preserve its actual output/timing.
        if not phase("simulator-runtime-inventory", inventory, maximum_seconds=120):
            raise RuntimeError("Required Simulator runtime inventory failed.")
        runtimes = json.loads((artifacts / "simulator-runtime-inventory.log").read_text())["runtimes"]
        runtime = ci.select_runtime(runtimes, runtime_version)
        types = json.loads(observed("xcrun", "simctl", "list", "devicetypes", "--json"))["devicetypes"]
        model = next((item for item in types if item["name"] == model_name), None)
        if model is None:
            raise ValueError("The exact selected Simulator model is unavailable.")
        device = observed("xcrun", "simctl", "create", "Raiun-Trash-Validation-" + str(os.getpid()),
                          model["identifier"], runtime["identifier"])
        metadata["simulator"] = {"udid": device, "model": model, "runtime": runtime}
        save()
        require("simulator-boot", ["xcrun", "simctl", "bootstatus", device, "-b"])
        testing = ["-configuration", "Debug", "-destination", "platform=iOS Simulator,id=" + device,
                   "-parallel-testing-enabled", "NO", "-only-testing:" + metadata["selected_target"]]
        metadata["build_arguments"] = common + ["build-for-testing"] + testing + [
            "-resultBundlePath", str(artifacts / ("ScreenBuild.xcresult" if screen else "HostedBuild.xcresult"))]
        require("screen-build-for-testing" if screen else "hosted-build-for-testing", metadata["build_arguments"])
        allowances = [
            "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "120",
            "-maximum-test-execution-time-allowance", "120"]
        if not screen:
            metadata["test_arguments"] = common + ["test-without-building"] + testing + allowances + ["-resultBundlePath", str(result)]
            save()
            phase("hosted-tests", metadata["test_arguments"])
            records("hosted-tests", hosted=True)
        else:
            metadata["screenshots"] = []
            products = Path(build.name) / "DerivedData/Build/Products"
            metadata["debug_bundle"] = ci.inspect_bundle(products / "Debug-iphonesimulator/Raiun.app", packages / "checkouts/AppAuth-iOS")
            metadata["screen_phases"] = []
            for native_result, (theme, category, methods) in zip(screen_results, settings):
                name = native_result.stem
                require(name + "-appearance", ["xcrun", "simctl", "ui", device, "appearance", theme])
                require(name + "-text-size", ["xcrun", "simctl", "ui", device, "content_size", category])
                observed_size = observed("xcrun", "simctl", "ui", device, "content_size")
                if observed_size != category:
                    raise ValueError("Simulator did not enter the selected screen text category")
                selectors = ["RaiunUITests/TrashJourneyTests/" + method for method in methods]
                arguments = common + ["test-without-building"] + testing[:-1] + allowances + [
                    "-only-testing:" + selector for selector in selectors] + ["-resultBundlePath", str(native_result)]
                # Apple documents TEST_RUNNER_ prefix stripping for xcodebuild test actions.
                environment = dict(os.environ, TEST_RUNNER_IOS_TRASH_TEST_THEME=theme)
                evidence = {"name": name, "theme": theme, "system_text_category": observed_size,
                            "test_runner_environment": {"IOS_TRASH_TEST_THEME": theme},
                            "selectors": selectors, "arguments": arguments}
                metadata["screen_phases"].append(evidence)
                save()
                phase(name, arguments, environment=environment)
                records(name, hosted=False, expected=["RaiunUITests.TrashJourneyTests " + method for method in methods])
                export_screen(native_result)
                after = observed("xcrun", "simctl", "ui", device, "content_size", required=False)
                evidence["system_text_category_after"] = after if after is not None else {"status": "not-observed-budget"}
                save()
            require("release-simulator-build", common + ["build", "-configuration", "Release", "-sdk", "iphonesimulator",
                    "-destination", "generic/platform=iOS Simulator", "-resultBundlePath", str(artifacts / "ReleaseBuild.xcresult")])
            metadata["release_bundle"] = ci.inspect_bundle(products / "Release-iphonesimulator/Raiun.app", packages / "checkouts/AppAuth-iOS")
            save()
    except Exception as error:
        metadata["interrupted_stage"] = {"type": type(error).__name__, "description": str(error)}
        metadata["failures"].append("validation-setup-or-evidence")
    finally:
        try:
            if screen:
                for native_result in screen_results:
                    export_screen(native_result)
            # Hosted suites need no PNG; retain any failure attachments plus the raw bundle.
            if result.exists():
                phase("export-hosted-attachments", ["xcrun", "xcresulttool", "export", "attachments",
                      "--path", str(result), "--output-path", str(artifacts / "attachments")])
            try:
                metadata["source_changes_after"] = observed("git", "status", "--short", "--", *SOURCE_PATHS, evidence=True)
                if metadata["source_changes_after"]:
                    metadata["failures"].append("source-changed")
                if ci.RESOLVED_PACKAGES.read_bytes() != lock:
                    raise ValueError("Package.resolved changed during validation")
                if (packages / "checkouts/AppAuth-iOS").exists():
                    metadata["packages_after"] = ci.inspect_packages(packages, lock)
            except Exception as error:
                metadata["failures"].append("source-or-packages-after")
                metadata["inspection_after_error"] = {"type": type(error).__name__, "description": str(error)}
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
