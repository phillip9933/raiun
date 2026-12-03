"""Build the locked C bridge and link a Swift ABI smoke library for each iOS target."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import subprocess
import tempfile


BRIDGE = Path(__file__).resolve().parents[1] / "VaultBridge"
LIBRARY = "libraiun_ios_vault_bridge.a"
HEADER = BRIDGE / "include" / "raiun_vault_bridge.h"
SMOKE = BRIDGE / "tests" / "AppleImportSmoke.swift"
OWNER = BRIDGE / "Swift" / "VaultCodecOwner.swift"
HOST_SMOKE = BRIDGE / "tests" / "AppleOwnerSmoke.swift"
PROOF = BRIDGE.parent.parent / "desktop/crates/raiun-vault/tests/fixtures/web-integrity-token.b64"
TARGETS = (
    ("aarch64-apple-ios", "iphoneos", "arm64-apple-ios18.0"),
    ("aarch64-apple-ios-sim", "iphonesimulator", "arm64-apple-ios18.0-simulator"),
    ("x86_64-apple-ios", "iphonesimulator", "x86_64-apple-ios18.0-simulator"),
)


def output(*command):
    return subprocess.check_output(command, text=True, cwd=BRIDGE).strip()


def run(*command, env=None):
    subprocess.run(command, check=True, cwd=BRIDGE, env=env)


def verify_slices(framework):
    with (framework / "Info.plist").open("rb") as file:
        library_entries = plistlib.load(file)["AvailableLibraries"]
    expected = {"device": {"arm64"}, "simulator": {"arm64", "x86_64"}}
    actual = {}
    for item in library_entries:
        variant = item.get("SupportedPlatformVariant", "device")
        if item["SupportedPlatform"] != "ios" or variant not in expected or variant in actual:
            raise ValueError("Unexpected XCFramework platform or duplicate variant")
        library = framework / item["LibraryIdentifier"] / item["LibraryPath"]
        headers = framework / item["LibraryIdentifier"] / item["HeadersPath"]
        architectures = set(output("xcrun", "lipo", "-archs", str(library)).split())
        if architectures != expected[variant] or architectures != set(item["SupportedArchitectures"]):
            raise ValueError("XCFramework architecture list differs from the archived library")
        if (headers / HEADER.name).read_bytes() != HEADER.read_bytes():
            raise ValueError("Packaged vault bridge header differs from source")
        with library.open("rb") as file:
            digest = hashlib.file_digest(file, "sha256").hexdigest()
        actual[variant] = {"architectures": sorted(architectures), "archive_sha256": digest}
    if set(actual) != set(expected):
        raise ValueError("XCFramework requires both device and Simulator slices")
    return actual


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--metadata", required=True, type=Path)
    args = parser.parse_args()
    if platform.system() != "Darwin":
        raise SystemExit("The Apple vault bridge check requires Xcode and the iOS SDKs on macOS.")
    destination = args.metadata.resolve()
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="raiun-vault-apple-") as directory:
        scratch = Path(directory)
        cargo_target = scratch / "cargo"
        libraries = []
        for rust_target, sdk, swift_target in TARGETS:
            sdk_path = output("xcrun", "--sdk", sdk, "--show-sdk-path")
            env = os.environ | {
                "CARGO_TARGET_DIR": str(cargo_target),
                "SDKROOT": sdk_path,
                "IPHONEOS_DEPLOYMENT_TARGET": "18.0",
            }
            run("cargo", "build", "--locked", "--offline", "--release", "--target", rust_target, env=env)
            library = cargo_target / rust_target / "release" / LIBRARY
            run(
                "xcrun", "--sdk", sdk, "swiftc", "-swift-version", "6", "-emit-library",
                "-target", swift_target, "-sdk", sdk_path, "-import-objc-header", str(HEADER),
                str(SMOKE), str(OWNER), str(library), "-framework", "Security",
                "-o", str(scratch / (rust_target + ".dylib")),
            )
            libraries.append(library)

        run(
            "cargo", "build", "--locked", "--offline", "--release",
            env=os.environ | {"CARGO_TARGET_DIR": str(cargo_target)},
        )
        host_executable = scratch / "vault-owner-smoke"
        run(
            "xcrun", "--sdk", "macosx", "swiftc", "-swift-version", "6", "-parse-as-library",
            "-import-objc-header", str(HEADER), str(OWNER), str(HOST_SMOKE),
            str(cargo_target / "release" / LIBRARY), "-framework", "Security",
            "-o", str(host_executable),
        )
        run(str(host_executable), str(PROOF))

        device, arm_simulator, intel_simulator = libraries
        simulator = scratch / LIBRARY
        run("xcrun", "lipo", "-create", str(arm_simulator), str(intel_simulator), "-output", str(simulator))
        framework = scratch / "RaiunVaultBridge.xcframework"
        run(
            "xcodebuild", "-create-xcframework",
            "-library", str(device), "-headers", str(HEADER.parent),
            "-library", str(simulator), "-headers", str(HEADER.parent), "-output", str(framework),
        )
        metadata = {
            "source": output("git", "rev-parse", "HEAD"),
            "xcode": output("xcodebuild", "-version"),
            "rustc": output("rustc", "--version"),
            "swift": output("xcrun", "swiftc", "--version"),
            "deployment_target": "18.0",
            "swift_link_targets": [target[2] for target in TARGETS],
            "macos_verified_session_smoke": "passed",
            "xcframework": verify_slices(framework),
        }
        destination.write_text(json.dumps(metadata, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
