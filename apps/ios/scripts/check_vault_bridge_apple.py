"""Build, validate and export the Apple VaultBridge SDK from a pinned toolchain."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import subprocess
import tempfile

from vault_bridge_notices import (
    APPLE_TARGETS, BRIDGE, ROOT, TOOLCHAIN, new_destination, notice_payload,
    publish, rustc_output, tree_hashes,
)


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


def file_digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def verify_slices(framework, inputs):
    with (framework / "Info.plist").open("rb") as file:
        library_entries = plistlib.load(file)["AvailableLibraries"]
    expected = {"device": {"arm64"}, "simulator": {"arm64", "x86_64"}}
    actual = {}
    for item in library_entries:
        variant = item.get("SupportedPlatformVariant", "device")
        if item["SupportedPlatform"] != "ios" or variant not in expected or variant in actual:
            raise ValueError("Unexpected XCFramework platform or duplicate variant")
        components = [item[key] for key in ("LibraryIdentifier", "LibraryPath", "HeadersPath")]
        if any(Path(part).name != part or part in {"", ".", ".."} for part in components):
            raise ValueError("Unsafe XCFramework library or header path")
        identifier, library_name, header_directory = components
        library = framework / identifier / library_name
        headers = framework / identifier / header_directory
        architectures = set(output("xcrun", "lipo", "-archs", str(library)).split())
        if architectures != expected[variant] or architectures != set(item["SupportedArchitectures"]):
            raise ValueError("XCFramework architecture list differs from the archived library")
        if (headers / HEADER.name).read_bytes() != HEADER.read_bytes():
            raise ValueError("Packaged vault bridge header differs from source")
        digest = file_digest(library)
        if digest != file_digest(inputs[variant]):
            raise ValueError("Packaged static archive differs from the build input")
        actual[variant] = {
            "architectures": sorted(architectures),
            "archive": library.relative_to(framework).as_posix(),
            "archive_sha256": digest,
            "header": (headers / HEADER.name).relative_to(framework).as_posix(),
            "header_sha256": file_digest(headers / HEADER.name),
        }
    if set(actual) != set(expected):
        raise ValueError("XCFramework requires both device and Simulator slices")
    return actual


SOURCE_INPUTS = (
    "LICENSE", "NOTICE", "apps/desktop/Cargo.toml", "apps/desktop/crates/raiun-vault",
    "apps/ios/VaultBridge", "apps/ios/scripts/check_vault_bridge_apple.py",
    "apps/ios/scripts/vault_bridge_notices.py",
)


def source_identity():
    command = ["git", "-C", str(ROOT)]
    raw = subprocess.check_output(
        [*command, "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *SOURCE_INPUTS])
    files = {}
    for entry in sorted(set(raw.decode().split("\0")) - {""}):
        path = ROOT / entry
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"Missing or aliased source input: {entry}")
        files[entry] = file_digest(path)
    lock_path = "apps/ios/VaultBridge/Cargo.lock"
    if lock_path not in files:
        raise ValueError("The bridge lockfile is missing from source provenance")
    return {
        "head": output("git", "rev-parse", "HEAD"),
        "local_inputs_differ": bool(output(*command, "status", "--porcelain", "--untracked-files=all", "--", *SOURCE_INPUTS)),
        "files": files,
        "lock_sha256": files[lock_path],
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", required=True, type=Path,
                        help="New artifact directory outside the source worktree")
    args = parser.parse_args()
    if platform.system() != "Darwin":
        raise SystemExit("The Apple vault bridge check requires Xcode and the iOS SDKs on macOS.")
    destination = new_destination(args.output)
    if any(os.environ.get(name) for name in (
        "RUSTC", "RUSTC_WRAPPER", "RUSTC_WORKSPACE_WRAPPER", "CARGO_BUILD_RUSTC",
        "CARGO_BUILD_RUSTC_WRAPPER", "CARGO_BUILD_RUSTC_WORKSPACE_WRAPPER",
    )):
        raise ValueError("Build the Apple bridge without Rust compiler overrides")
    if tuple(target[0] for target in TARGETS) != APPLE_TARGETS:
        raise ValueError("The Apple build and notice target sets differ")
    source = source_identity()
    with tempfile.TemporaryDirectory(prefix="raiun-vault-apple-") as directory:
        scratch = Path(directory)
        cargo_target = scratch / "cargo"
        libraries = []
        staged = scratch / "export"
        staged.mkdir()
        sdks = {}
        notice_index, notices = notice_payload(staged / "Notices-v1")
        if source["lock_sha256"] != notice_index["lock_sha256"]:
            raise ValueError("Notice inventory and Apple build use different locks")
        for rust_target, sdk, swift_target in TARGETS:
            sdk_path = output("xcrun", "--sdk", sdk, "--show-sdk-path")
            sdks[sdk] = {
                "version": output("xcrun", "--sdk", sdk, "--show-sdk-version"),
                "build": output("xcrun", "--sdk", sdk, "--show-sdk-build-version"),
            }
            env = os.environ | {
                "CARGO_TARGET_DIR": str(cargo_target),
                "SDKROOT": sdk_path,
                "IPHONEOS_DEPLOYMENT_TARGET": "18.0",
            }
            run(
                "cargo", f"+{TOOLCHAIN}", "build", "--locked", "--offline", "--release",
                "--target", rust_target, env=env,
            )
            library = cargo_target / rust_target / "release" / LIBRARY
            run(
                "xcrun", "--sdk", sdk, "swiftc", "-swift-version", "6", "-emit-library",
                "-target", swift_target, "-sdk", sdk_path, "-import-objc-header", str(HEADER),
                str(SMOKE), str(OWNER), str(library), "-framework", "Security",
                "-o", str(scratch / (rust_target + ".dylib")),
            )
            libraries.append(library)

        run(
            "cargo", f"+{TOOLCHAIN}", "build", "--locked", "--offline", "--release",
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
        framework = staged / "RaiunVaultBridge.xcframework"
        run(
            "xcodebuild", "-create-xcframework",
            "-library", str(device), "-headers", str(HEADER.parent),
            "-library", str(simulator), "-headers", str(HEADER.parent), "-output", str(framework),
        )
        metadata = {
            "schema_version": 1,
            "source": source,
            "rustc": rustc_output("--version", "--verbose").splitlines(),
            "cargo": output("cargo", f"+{TOOLCHAIN}", "--version"),
            "apple_sdks": sdks,
            "xcode": output("xcodebuild", "-version"),
            "swift": output("xcrun", "swiftc", "--version"),
            "deployment_target": "18.0",
            "swift_link_targets": [target[2] for target in TARGETS],
            "macos_verified_session_smoke": "passed",
            "xcframework": verify_slices(framework, {"device": device, "simulator": simulator}),
        }
        if source != source_identity():
            raise ValueError("Source or lock changed during Apple build")
        if metadata["rustc"] != notice_index["rustc"]:
            raise ValueError("Notice inventory and Apple build use different Rust toolchains")
        metadata["files"] = tree_hashes(staged)
        for notice in notices:
            if metadata["files"].get(f"Notices-v1/{notice['path']}") != notice["sha256"]:
                raise ValueError("Notice payload differs from its inventory")
        (staged / "manifest.json").write_text(json.dumps(metadata, indent=2) + "\n", encoding="utf-8")
        publish(staged, destination)


if __name__ == "__main__":
    main()
