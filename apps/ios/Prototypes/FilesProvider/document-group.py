"""Prepare and observe the isolated document group on the synthetic simulator."""
import json
from pathlib import Path
import plistlib
import subprocess
import sys


GROUP = "group.local.raiun.rehearsal.files.dec09.documents"
ENTITLEMENT = "com.apple.security.application-groups"
PLIST_KEY = "NSExtensionFileProviderDocumentGroup"
HOST_ID = "local.raiun.rehearsal.files.dec09"
EXPECTED_MODES = {"signed-control", "document-group"}


def prepare(build):
    with Path("Provider/Info.plist").open("rb") as source:
        info = plistlib.load(source)
    extension = info["NSExtension"]
    if extension.get("NSExtensionPointIdentifier") != "com.apple.fileprovider-nonui":
        raise ValueError("Unexpected fixture extension point")
    if PLIST_KEY in extension:
        raise ValueError("Fixture already has a document group")
    extension[PLIST_KEY] = GROUP
    with (build / "FixtureProviderGroup-Info.plist").open("wb") as output:
        plistlib.dump(info, output)
    with (build / "FixtureDocumentGroup.entitlements").open("wb") as output:
        plistlib.dump({ENTITLEMENT: [GROUP]}, output)


def plist(path):
    try:
        with path.open("rb") as source:
            return plistlib.load(source)
    except (OSError, ValueError, plistlib.InvalidFileException):
        return None


def adhoc(bundle):
    if not bundle.is_dir():
        return False
    try:
        result = subprocess.run(
            ["/usr/bin/codesign", "--display", "--verbose=4", str(bundle)],
            capture_output=True, timeout=3, check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False
    return result.returncode == 0 and b"Signature=adhoc" in result.stderr.splitlines()


def build_receipt(build, group_requested):
    products = build / "Build/Products/Debug-iphonesimulator"
    host = products / "FilesFixture.app"
    provider = host / "PlugIns/FilesFixtureProvider.appex"
    provider_info = plist(provider / "Info.plist") or {}
    host_info = plist(host / "Info.plist") or {}
    provider_group = provider_info.get("NSExtension", {}).get(PLIST_KEY)
    receipts = {
        "fixtureBundleIDsExact": host_info.get("CFBundleIdentifier") == HOST_ID
        and provider_info.get("CFBundleIdentifier") == f"{HOST_ID}.provider",
        "providerDocumentGroupMatches": provider_group == (GROUP if group_requested else None),
        "hostAdHoc": adhoc(host),
        "embeddedProviderAdHoc": adhoc(provider),
        "noEmbeddedProfile": all(
            not (bundle / profile).exists() for bundle in (host, provider)
            for profile in ("embedded.mobileprovision", "embedded.provisionprofile")
        ),
    }
    intermediates = build / "Build/Intermediates.noindex"
    for label, filename in (
        ("host", "FilesFixture.app-Simulated.xcent"),
        ("provider", "FilesFixtureProvider.appex-Simulated.xcent"),
    ):
        records = [plist(path) for path in intermediates.rglob(filename)]
        expected = [GROUP] if group_requested else []
        receipts[f"{label}SimulatorEntitlement"] = (
            "unobserved" if len(records) != 1 or records[0] is None
            else "matches" if records[0].get(ENTITLEMENT, []) == expected else "mismatch"
        )
    return receipts


def runtime_receipt(evidence):
    try:
        trace = json.loads((evidence / "files-activation-events.json").read_text())
    except (OSError, ValueError):
        trace = {}
    events = {entry["event"] for entry in trace.get("events", [])}
    result = {}
    for process in ("host", "provider"):
        matching = {
            state for state in ("available", "unavailable")
            if f"document-group-{process}-{state}" in events
        }
        result[process] = (
            next(iter(matching)) if len(matching) == 1 and trace.get("collection") == "complete"
            else "inconsistent" if len(matching) > 1 else "unverified"
        )
    return result


def report(build, evidence, mode):
    if mode not in EXPECTED_MODES:
        raise ValueError("Unexpected simulator comparison mode")
    result = {
        "mode": mode,
        "build": build_receipt(build, mode == "document-group"),
        "runtime": runtime_receipt(evidence),
    }
    (evidence / "files-document-group-observation.json").write_text(
        json.dumps(result, indent=2) + "\n"
    )


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "prepare":
        prepare(Path(sys.argv[2]))
    elif len(sys.argv) == 5 and sys.argv[1] == "report":
        report(Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4])
    else:
        raise SystemExit("Expected prepare BUILD or report BUILD EVIDENCE MODE")
