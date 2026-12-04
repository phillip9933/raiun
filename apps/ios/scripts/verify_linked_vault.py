"""Verify a prepared VaultBridge SDK and the notices copied into a linked app."""

import argparse
import json
from pathlib import Path
import plistlib
import re

from vault_bridge_notices import tree_hashes


def libraries(sdk, manifest):
    if any(character in str(sdk) for character in "\r\n"):
        raise ValueError("SDK directory must fit on one build-setting line")
    actual = tree_hashes(sdk)
    actual.pop("manifest.json", None)
    if actual != manifest["files"] or manifest["macos_verified_session_smoke"] != "passed":
        raise ValueError("VaultBridge SDK files or prerequisite checks differ from the manifest")
    framework = sdk / "RaiunVaultBridge.xcframework"
    entries = plistlib.loads((framework / "Info.plist").read_bytes())["AvailableLibraries"]
    expected = {"device": ["arm64"], "simulator": ["arm64", "x86_64"]}
    result = {}
    for item in entries:
        platform = item.get("SupportedPlatformVariant", "device")
        identifier = item["LibraryIdentifier"]
        if (item["SupportedPlatform"] != "ios" or platform not in expected
                or platform in result or re.fullmatch(r"[a-z0-9_-]+", identifier) is None
                or sorted(item["SupportedArchitectures"]) != expected[platform]
                or item["LibraryPath"] != "libraiun_ios_vault_bridge.a"):
            raise ValueError("Unexpected Apple platform or archive in the VaultBridge SDK")
        result[platform] = framework / identifier / item["LibraryPath"]
        relative = str(result[platform].relative_to(sdk))
        if manifest["files"].get(relative) != manifest["xcframework"][platform]["archive_sha256"]:
            raise ValueError("VaultBridge archive differs from its platform receipt")
    if set(result) != set(expected):
        raise ValueError("The SDK must contain both device and Simulator libraries")
    return result


def inspect_bundle(bundle, sdk, manifest, link_map, platform):
    selected = libraries(sdk, manifest)[platform]
    expected = {
        path.removeprefix("Notices-v1/"): digest for path, digest in manifest["files"].items()
        if path.startswith("Notices-v1/")
    }
    if not expected or tree_hashes(bundle / "VaultBridgeNotices") != expected:
        raise ValueError("The linked app is missing approved VaultBridge notice bytes")
    mapping = link_map.read_text(encoding="utf-8", errors="strict")
    symbols = [
        "_raiun_vault_unlock", "_raiun_vault_decode_name", "_raiun_vault_decode_content",
        "_raiun_vault_close",
    ]
    if str(selected) not in mapping or not all(symbol in mapping for symbol in symbols):
        raise ValueError("The linked app does not identify the chosen SDK and vault entry points")
    return {"platform": platform, "archive": str(selected.relative_to(sdk)),
            "notices": len(expected), "vault_symbols": symbols}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sdk", required=True, type=Path)
    parser.add_argument("--bundle", type=Path)
    parser.add_argument("--link-map", type=Path)
    parser.add_argument("--platform", choices=("device", "simulator"))
    args = parser.parse_args()
    sdk = args.sdk.resolve(strict=True)
    manifest = json.loads((sdk / "manifest.json").read_bytes())
    if not any((args.bundle, args.link_map, args.platform)):
        result = libraries(sdk, manifest)
        print(result["device"])
        print(result["simulator"])
        return
    if not all((args.bundle, args.link_map, args.platform)):
        parser.error("--bundle, --link-map and --platform must be provided together")
    result = inspect_bundle(args.bundle, sdk, manifest, args.link_map, args.platform)
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
