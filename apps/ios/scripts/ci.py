#!/usr/bin/env python3
"""Run unsigned native validation on a disposable GitHub-hosted macOS runner."""

import difflib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

APP_ROOT = Path(__file__).resolve().parents[1]
SWIFT_DIRECTORIES = ("App", "Sources", "Tests", "UITests")


def output(*arguments):
    return subprocess.check_output(arguments, text=True, cwd=APP_ROOT).strip()


def main():
    if os.environ.get("GITHUB_ACTIONS") != "true":
        raise SystemExit("Use a disposable GitHub macOS runner; see README for local Xcode commands.")
    family = os.environ.get("IOS_DEVICE_FAMILY", "phone")
    if family not in {"phone", "tablet"}:
        raise SystemExit("IOS_DEVICE_FAMILY must be phone or tablet")
    artifacts = Path(os.environ["IOS_CI_ARTIFACTS"]).resolve()
    artifacts.mkdir(parents=True, exist_ok=True)
    metadata = {
        "schema": 1,
        "source_commit": output("git", "rev-parse", "HEAD"),
        "source_changes": output("git", "status", "--short", "--", ".", "../../.github/workflows/ios.yml"),
        "xcode": output("xcodebuild", "-version"),
        "swift": output("swift", "--version"),
        "runner": os.environ.get("ImageVersion", "unknown"),
        "device_family": family,
        "application": {"bundle_id": "app.raiun.ios", "version": "0.1.0", "build": "1"},
        "data_mode": "DEBUG-only synthetic fixtures (--ui-testing); default-launch capture has no account",
        "capture_variants": ["light", "dark", "light with accessibility text"],
        "capture_names": "Attachment names identify theme, screen, text size and synthetic/default mode.",
        "capture_origin": "XCTAttachment from XCUIApplication.screenshot(); native iOS Simulator",
        "signing": "disabled; simulator only",
        "phases": [],
        "failures": [],
    }

    def save_metadata():
        (artifacts / "metadata.json").write_text(json.dumps(metadata, indent=2) + "\n")

    def phase(name, arguments, *, cwd=APP_ROOT):
        start = time.monotonic()
        try:
            with (artifacts / f"{name}.log").open("w") as log:
                process = subprocess.Popen(arguments, cwd=cwd, stdout=subprocess.PIPE,
                                           stderr=subprocess.STDOUT, text=True)
                for line in process.stdout:
                    sys.stdout.write(line)
                    log.write(line)
                code = process.wait()
        except OSError as error:
            code = 1
            print(f"{name}: tool invocation failed ({type(error).__name__})", file=sys.stderr)
        metadata["phases"].append({"name": name, "seconds": round(time.monotonic() - start, 2), "exit_code": code})
        if code:
            metadata["failures"].append(name)
        save_metadata()
        return code == 0

    def require_phase(name, arguments):
        if not phase(name, arguments):
            raise RuntimeError(f"Required setup phase failed: {name}")

    def formatting_evidence():
        # Format only a temporary copy. The files built and tested stay unchanged.
        with tempfile.TemporaryDirectory(prefix="raiun-ios-format-") as temporary:
            copy_root = Path(temporary)
            source_files = []
            for directory in SWIFT_DIRECTORIES:
                for original in (APP_ROOT / directory).rglob("*.swift"):
                    relative = original.relative_to(APP_ROOT)
                    copy = copy_root / relative
                    copy.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(original, copy)
                    source_files.append((relative, original, copy))
            config = APP_ROOT / ".swift-format"
            if config.exists():
                shutil.copy2(config, copy_root / config.name)
            formatted = phase("format-suggestion", ["swift", "format", "format", "--in-place", "--recursive",
                                                    *SWIFT_DIRECTORIES], cwd=copy_root)
            patch = []
            if formatted:
                for relative, original, copy in sorted(source_files):
                    patch.extend(difflib.unified_diff(original.read_text().splitlines(keepends=True),
                                 copy.read_text().splitlines(keepends=True), fromfile=f"a/{relative}",
                                 tofile=f"b/{relative}"))
            (artifacts / "format.patch").write_text("".join(patch))
        phase("format-lint", ["swift", "format", "lint", "--strict", "--recursive", *SWIFT_DIRECTORIES])

    device_id = None
    result = artifacts / "RaiunUITests.xcresult"
    try:
        # Build/test evidence is collected before formatting, even when lint will fail.
        phase("core-tests", ["swift", "test", "--parallel"])
        runtimes = json.loads(output("xcrun", "simctl", "list", "runtimes", "--json"))["runtimes"]
        runtime = next((r for r in runtimes if r.get("isAvailable") and r.get("version") == "18.5"
                        and "iOS" in r["name"]), None)
        if runtime is None:
            raise RuntimeError("Xcode 16.4 validation requires installed iOS 18.5 Simulator runtime")
        types = json.loads(output("xcrun", "simctl", "list", "devicetypes", "--json"))["devicetypes"]
        prefix = "iPhone 16 Pro" if family == "phone" else "iPad Pro 11-inch (M4)"
        device_type = next((d for d in types if d["name"].startswith(prefix)), None)
        if device_type is None:
            raise RuntimeError(f"Required simulator device is unavailable: {prefix}")
        device_id = output("xcrun", "simctl", "create", f"Raiun-CI-{family}-{os.getpid()}",
                           device_type["identifier"], runtime["identifier"])
        metadata["simulator"] = {"udid": device_id, "device": device_type, "runtime": runtime}
        require_phase("simulator-boot", ["xcrun", "simctl", "bootstatus", device_id, "-b"])
        require_phase("appearance", ["xcrun", "simctl", "ui", device_id, "appearance", "light"])
        require_phase("status-bar", ["xcrun", "simctl", "status_bar", device_id, "override", "--time", "9:41",
                                    "--dataNetwork", "wifi", "--wifiMode", "active", "--wifiBars", "3",
                                    "--batteryState", "charged", "--batteryLevel", "100"])
        common = ["xcodebuild", "-project", "Raiun.xcodeproj", "-scheme", "Raiun",
                  "-derivedDataPath", str(artifacts / "DerivedData"), "CODE_SIGNING_ALLOWED=NO"]
        phase("native-ui-tests", common + ["test", "-configuration", "Debug", "-destination",
              f"platform=iOS Simulator,id={device_id}", "-parallel-testing-enabled", "NO",
              "-resultBundlePath", str(result)])
        phase("release-compile", common + ["build", "-configuration", "Release", "-destination",
              "generic/platform=iOS Simulator"])
    except Exception as error:
        metadata["failures"].append(f"native-setup ({type(error).__name__})")
        print(str(error), file=sys.stderr)
    finally:
        try:
            if result.exists():
                if phase("export-screenshots", ["xcrun", "xcresulttool", "export", "attachments", "--path",
                         str(result), "--output-path", str(artifacts / "screenshots")]):
                    screenshots = sorted(str(p.relative_to(artifacts)) for p in (artifacts / "screenshots").rglob("*.png"))
                    metadata["screenshots"] = screenshots
                    if not screenshots:
                        metadata["failures"].append("missing-native-screenshots")
            formatting_evidence()
        except Exception as error:
            metadata["failures"].append(f"evidence ({type(error).__name__})")
            print(str(error), file=sys.stderr)
        finally:
            if device_id:
                subprocess.run(["xcrun", "simctl", "shutdown", device_id], check=False)
                subprocess.run(["xcrun", "simctl", "delete", device_id], check=False)
            save_metadata()
    if metadata["failures"]:
        print("Failed checks: " + ", ".join(metadata["failures"]), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
