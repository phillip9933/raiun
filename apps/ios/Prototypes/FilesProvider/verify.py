#!/usr/bin/env python3
"""Check standalone source wiring and, optionally, the compiled simulator bundle."""

import argparse
from pathlib import Path
import plistlib
import re
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parent
HOST_ID = "local.raiun.rehearsal.files.dec09"
PROVIDER_ID = HOST_ID + ".provider"
EXTENSION_POINT = "com.apple.fileprovider-nonui"
ERROR = "The Files rehearsal only builds for a Debug iOS Simulator."


def check(condition, detail):
    if not condition:
        raise SystemExit(detail)


def plist(path):
    with path.open("rb") as source:
        return plistlib.load(source)


def verify_extension_info(info, principal):
    extension = info["NSExtension"]
    check(extension["NSExtensionPointIdentifier"] == EXTENSION_POINT, "Wrong extension point")
    check(extension["NSExtensionPrincipalClass"] == principal, "Wrong principal class")
    check(extension["NSExtensionFileProviderSupportsEnumeration"], "Missing enumeration declaration")
    check("NSExtensionFileProviderDocumentGroup" not in extension, "Unexpected shared container")


def verify_source():
    project = (ROOT / "FilesFixture.xcodeproj/project.pbxproj").read_text()
    declaration = re.compile(r"^\s*(F[0-9A-F]{23}) = \{", re.M)
    references = re.compile(r"\bF[0-9A-F]{23}\b")
    objects = declaration.findall(project)
    check(len(objects) == len(set(objects)), "Duplicate project object IDs")
    check(set(references.findall(project)) == set(objects), "Unresolved project object IDs")
    for path in (ROOT / "FilesFixture.xcodeproj/xcshareddata/xcschemes").glob("*.xcscheme"):
        scheme = ET.parse(path)
        for target in scheme.findall(".//BuildableReference"):
            check(target.attrib["BlueprintIdentifier"] in objects, "Unknown scheme target")
    code = re.findall(r"path = ([A-Za-z/]+\.swift);", project)
    actual = {
        path.relative_to(ROOT).as_posix()
        for part in ("Host", "Provider", "Shared", "UITests")
        for path in (ROOT / part).glob("*.swift")
    }
    check(set(code) == actual, "Unexpected Swift source wiring")
    swift = "\n".join((ROOT / path).read_text() for path in sorted(actual))
    check(ERROR in swift and "targetEnvironment(simulator)" in swift, "Missing source build gate")
    prohibited = (
        r"\bURLSession\b|\bNWConnection\b|\bSecItem\w+\b|\bAppAuth\b|"
        r"\bcontainerURL\(forSecurityApplicationGroupIdentifier:|\bUIApplication\.shared\b"
    )
    check(not re.search(prohibited, swift), "Unexpected runtime channel in fixture")
    check("CODE_SIGN_ENTITLEMENTS" not in project, "Unexpected entitlement file")
    check(not list(ROOT.rglob("*.entitlements")), "Unexpected entitlement file on disk")
    check("CODE_SIGNING_ALLOWED = NO" in project, "Signing must be disabled")
    check("SUPPORTED_PLATFORMS = iphonesimulator" in project, "Simulator-only project required")
    check("app.raiun.ios" not in project, "Production app identifier found")
    check(HOST_ID in project and PROVIDER_ID in project, "Synthetic bundle IDs missing")
    verify_extension_info(plist(ROOT / "Provider/Info.plist"), "$(PRODUCT_MODULE_NAME).FixtureExtension")
    print(f"Checked {len(objects)} project objects, {len(actual)} Swift sources, and extension plist.")


def verify_built(app):
    info = plist(app / "Info.plist")
    check(info["CFBundleIdentifier"] == HOST_ID, "Wrong host bundle identity")
    plug_ins = list((app / "PlugIns").glob("*.appex"))
    check([path.name for path in plug_ins] == ["FilesFixtureProvider.appex"], "Unexpected app extensions")
    provider = plist(plug_ins[0] / "Info.plist")
    check(provider["CFBundleIdentifier"] == PROVIDER_ID, "Wrong extension bundle identity")
    verify_extension_info(provider, "FilesFixtureProvider.FixtureExtension")
    for bundle, metadata in ((app, info), (plug_ins[0], provider)):
        check(metadata.get("CFBundleSupportedPlatforms") == ["iPhoneSimulator"], "Unexpected platform")
        check((bundle / metadata["CFBundleExecutable"]).is_file(), "Missing bundle executable")
        check(not (bundle / "embedded.mobileprovision").exists(), "Unexpected provisioning profile")
    print("Checked simulator bundle identity, embedded extension, executable files and extension plist.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, help="Optional path to a compiled FilesFixture.app")
    options = parser.parse_args()
    verify_source()
    if options.app:
        verify_built(options.app)
