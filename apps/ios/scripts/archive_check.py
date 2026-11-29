#!/usr/bin/env python3
"""Unsigned archive preflight on a disposable GitHub-hosted macOS/Xcode 26+ runner.

Call after ci.py's package and device Release phases with --artifacts pointing at
that same lane's IOS_CI_ARTIFACTS. This never signs, exports or uploads an app.
"""

import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys

import ci

APP_ROOT = ci.APP_ROOT
EXPECTED = {
    "CFBundleIdentifier": "app.raiun.ios",
    "CFBundleName": "Raiun",
    "CFBundleDisplayName": "Raiun",
    "CFBundleExecutable": "Raiun",
    "CFBundleShortVersionString": "0.1.0",
    "CFBundleVersion": "1",
    "CFBundlePackageType": "APPL",
    "MinimumOSVersion": "18.0",
    "DTPlatformName": "iphoneos",
}


def require_runner():
    if (sys.platform != "darwin" or os.environ.get("GITHUB_ACTIONS") != "true"
            or os.environ.get("RUNNER_OS") != "macOS"
            or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted"):
        raise ValueError("Use only a disposable GitHub-hosted macOS runner with Xcode 26 or newer")


def directory(path):
    if path.is_symlink() or not path.is_dir():
        raise ValueError("Expected a real archive/build directory")
    return path


def read_plist(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError("Missing or aliased archive property list")
    with path.open("rb") as handle:
        result = plistlib.load(handle)
    if not isinstance(result, dict):
        raise ValueError("Expected archive property-list dictionary")
    return result


def inspect_identity(bundle):
    directory(bundle)
    for path in bundle.rglob("*"):
        if path.is_symlink() or path.suffix == ".xctest":
            raise ValueError("An archive app must not contain aliased files or test bundles")
    if (bundle / "embedded.mobileprovision").exists() or (bundle / "_CodeSignature").exists():
        raise ValueError("Unexpected signing material in the requested unsigned app")
    info = read_plist(bundle / "Info.plist")
    if any(info.get(key) != value for key, value in EXPECTED.items()):
        raise ValueError("The bundle differs from the expected provisional device app")
    if (info.get("CFBundleSupportedPlatforms") != ["iPhoneOS"]
            or info.get("UIDeviceFamily") != [1, 2]
            or any(type(value) is not int for value in info.get("UIDeviceFamily", []))):
        raise ValueError("Expected the universal iPhone/iPad device app, not a Simulator app")
    source = read_plist(APP_ROOT / "Config/Info.plist")
    if info.get("CFBundleURLTypes") != source.get("CFBundleURLTypes"):
        raise ValueError("Compiled OAuth URL registration differs from source")
    binary = bundle / "Raiun"
    if not binary.is_file() or binary.stat().st_size == 0:
        raise ValueError("The archived application executable is missing or empty")
    return {key: info[key] for key in EXPECTED} | {
        "CFBundleSupportedPlatforms": info["CFBundleSupportedPlatforms"],
        "UIDeviceFamily": info["UIDeviceFamily"],
    }


def inspect_archive(archive, checkout, reference):
    directory(archive)
    metadata = read_plist(archive / "Info.plist")
    properties = metadata.get("ApplicationProperties")
    if (type(metadata.get("ArchiveVersion")) is not int or metadata["ArchiveVersion"] != 2
            or metadata.get("Name") != "Raiun" or metadata.get("SchemeName") != "Raiun"
            or not isinstance(metadata.get("CreationDate"), datetime.datetime)
            or not isinstance(properties, dict)
            or properties.get("ApplicationPath") != "Applications/Raiun.app"):
        raise ValueError("Missing or malformed application archive metadata")
    for key in ("CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion"):
        if properties.get(key) != EXPECTED[key]:
            raise ValueError("Archive metadata does not identify the expected provisional app")
    if any(properties.get(key) not in (None, "") for key in ("SigningIdentity", "Team")):
        raise ValueError("The archive unexpectedly identifies a signing identity or team")
    applications = directory(directory(archive / "Products") / "Applications")
    if sorted(path.name for path in applications.iterdir()) != ["Raiun.app"]:
        raise ValueError("The archive contains missing or unexpected application products")
    bundle = applications / "Raiun.app"
    identity = inspect_identity(bundle)
    if inspect_identity(reference) != identity:
        raise ValueError("The archived app identity differs from the prior device Release build")
    # The existing inspector checks exact app/dependency privacy plists, licenses,
    # notices, document visibility, AppIcon and Release synthetic-marker exclusion.
    reference_checks = ci.inspect_bundle(reference, checkout)
    checks = ci.inspect_bundle(bundle, checkout)
    return {
        "archive": str(archive), "creation_date": metadata["CreationDate"].isoformat(),
        "application_path": properties["ApplicationPath"], "identity": identity,
        "bundle_checks": checks, "reference_bundle_checks": reference_checks,
    }


def archive_command(artifacts, output):
    return [
        "xcodebuild", "-project", "Raiun.xcodeproj", "-scheme", "Raiun", "archive",
        "-configuration", "Release", "-destination", "generic/platform=iOS",
        "-derivedDataPath", str(artifacts / "DerivedData"),
        "-clonedSourcePackagesDirPath", str(artifacts / "SourcePackages"),
        "-disableAutomaticPackageResolution", "-onlyUsePackageVersionsFromResolvedFile",
        "-skipPackageUpdates", "-archivePath", str(output / "Raiun.xcarchive"),
        "-resultBundlePath", str(output / "archive-result.xcresult"),
        "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "CODE_SIGN_IDENTITY=",
        "DEVELOPMENT_TEAM=",
    ]


def run_logged(arguments, log, timeout=1200):
    with log.open("wb") as handle:
        result = subprocess.run(arguments, cwd=APP_ROOT, stdout=handle,
                                stderr=subprocess.STDOUT, timeout=timeout, check=False)
    if result.returncode:
        raise RuntimeError(f"Archive preflight command failed; inspect {log.name}")


def validate_platform(architectures_text, build_text):
    architectures = architectures_text.split()
    if not architectures or not set(architectures).issubset({"arm64", "arm64e"}):
        raise ValueError("Expected an ARM64 device executable")
    platforms = re.findall(r"^\s*platform\s+(\S+)\s*$", build_text, re.MULTILINE)
    if not platforms or any(platform != "IOS" for platform in platforms):
        raise ValueError("The archived executable does not identify the iOS device platform")
    return {"architectures": architectures, "platforms": platforms}


def inspect_platform(binary, output):
    run_logged(["xcrun", "lipo", "-archs", str(binary)], output / "archive-architectures.log", 60)
    run_logged(["xcrun", "vtool", "-show-build", str(binary)], output / "archive-platform.log", 60)
    return validate_platform((output / "archive-architectures.log").read_text(),
                             (output / "archive-platform.log").read_text())


def source_snapshot():
    names = subprocess.check_output(["git", "ls-files", "-z", "--", "."], cwd=APP_ROOT)
    result = {}
    for name in names.decode("utf-8").split("\0"):
        if not name:
            continue
        path = APP_ROOT / name
        if path.is_symlink() or not path.is_file():
            raise ValueError("Tracked app source must be a regular file")
        result[name] = hashlib.sha256(path.read_bytes()).hexdigest()
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", required=True, type=Path)
    arguments = parser.parse_args()
    require_runner()
    artifacts = directory(arguments.artifacts).resolve()
    if artifacts == APP_ROOT or APP_ROOT in artifacts.parents:
        raise ValueError("Archive outputs must stay outside the app source directory")
    output = artifacts / "archive-preflight"
    output.mkdir()  # Never replace a previous archive or its failure evidence.
    metadata = {"schema": 1, "success": False, "signing": "disabled", "exported": False,
                "uploaded": False, "source_commit": ci.output("git", "rev-parse", "HEAD")}
    original_lock = ci.RESOLVED_PACKAGES.read_bytes()
    original_sources = source_snapshot()
    packages = artifacts / "SourcePackages"
    checkout = packages / "checkouts/AppAuth-iOS"
    try:
        version = ci.output("xcodebuild", "-version")
        (output / "archive-xcode-version.log").write_text(version + "\n")
        match = re.match(r"Xcode (\d+)(?:\.|\s|$)", version)
        if not match or int(match.group(1)) < 26:
            raise ValueError("Archive preflight requires Xcode 26 or newer")
        run_logged(["xcodebuild", "-help"], output / "archive-xcodebuild-help.log", 60)
        if ci.output("git", "status", "--porcelain", "--", "."):
            raise ValueError("Archive preflight requires unchanged checked-out app source")
        directory(artifacts / "DerivedData")
        metadata["source_changes_before"] = ci.output(
            "git", "status", "--porcelain", "--untracked-files=all", "--", ".")
        if metadata["source_changes_before"]:
            raise ValueError("Archive preflight requires unchanged committed app source")
        metadata["packages_before"] = ci.inspect_packages(packages, original_lock)
        if ci.output("git", "-C", str(checkout), "status", "--porcelain", "--untracked-files=no"):
            raise ValueError("The resolved dependency checkout contains source changes")
        reference = artifacts / "DerivedData/Build/Products/Release-iphoneos/Raiun.app"
        inspect_identity(reference)
        command = archive_command(artifacts, output)
        metadata["archive_command"] = command
        run_logged(command, output / "archive-build.log")
        metadata["inspection"] = inspect_archive(output / "Raiun.xcarchive", checkout, reference)
        metadata["platform"] = inspect_platform(
            output / "Raiun.xcarchive/Products/Applications/Raiun.app/Raiun", output)
        metadata["success"] = True
    except Exception as error:
        metadata["failure"] = f"{type(error).__name__}: {error}"
    finally:
        try:
            metadata["packages_after"] = ci.inspect_packages(packages, original_lock)
            if ci.output("git", "-C", str(checkout), "status", "--porcelain", "--untracked-files=no"):
                raise ValueError("The resolved dependency checkout changed")
            if ci.output("git", "status", "--porcelain", "--", "."):
                raise ValueError("App source status changed during archive preflight")
            if source_snapshot() != original_sources or ci.output(
                    "git", "status", "--porcelain", "--untracked-files=all", "--", "."):
                raise ValueError("App source files changed during archive preflight")
            metadata["source_files_sha256"] = original_sources
            metadata["source_and_pins_unchanged"] = True
        except Exception as error:
            metadata["success"] = False
            metadata["preservation_failure"] = f"{type(error).__name__}: {error}"
        (output / "archive-check.json").write_text(json.dumps(metadata, indent=2) + "\n")
    if not metadata["success"]:
        print("Unsigned archive preflight failed; inspect archive-preflight/archive-check.json", file=sys.stderr)
        return 1
    print("Unsigned archive inspected; not exported, signed, installable or distribution-accepted.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
