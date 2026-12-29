#!/usr/bin/env python3
"""Run unsigned native validation on a disposable GitHub-hosted macOS runner."""

import difflib
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time

APP_ROOT = Path(__file__).resolve().parents[1]
# Unsigned local and CI archives use the source build number. Xcode Cloud
# assigns its own monotonically increasing number when distributing a build.
APP_VERSION = "2.0.0"
SOURCE_BUILD = "1"
SWIFT_DIRECTORIES = ("App", "Sources", "Tests", "UITests", "AppTests", "QuickActionsWidget")
RESOLVED_PACKAGES = APP_ROOT / "Raiun.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
SETTINGS_GEOMETRY_FILES = ["settingsAbout.json", "settingsAccounts.json", "settingsAppearance.json", "settingsFull.json"]
OCNOTE_SOURCE = "feature/files/ocnote/editor.js sha256:6700cdfb8ba3c3fb4b3766b9cf83a82d9d89fc9bbbac698d4136ed03994fe1b3"
OCNOTE_ASSETS = {
    "index.html": (435, "1722e82d698d34948514ac68bcf40888b803be0baef75b5b9ef5d0a2f8668488"),
    "editor.css": (1103, "be8887a85f0a439970d0b43ee339da8d3a9530ee6a75603ac632b40f67e45cfa"),
    "editor.js": (458900, "9e46e95c2e5caa4788be34ca1f9e64f1b0ca7a8bd5a3785acda70b98df2ff61f"),
    "NOTICE.txt": (8235, "0d9f3d897cc1f57ad7f3aca48a270d79cee515e4c2c3cf7105b049d5f217e6f7"),
}


def output(*arguments):
    return subprocess.check_output(arguments, text=True, cwd=APP_ROOT).strip()


def select_runtime(runtimes, version):
    # A runner can list a model-specific runtime before the general runtime
    # with the same version. Do not let inventory order select another device's OS.
    identifier = "com.apple.CoreSimulator.SimRuntime.iOS-" + version.replace(".", "-")
    candidates = [runtime for runtime in runtimes
                  if runtime.get("identifier") == identifier
                  and runtime.get("isAvailable") is True and runtime.get("version") == version]
    if len(candidates) != 1:
        raise RuntimeError(f"Validation requires exactly one available general iOS {version} runtime")
    return candidates[0]


def collect_geometry_files(directory, destination, required, fresh_after=None):
    names = {path.name for path in directory.iterdir()}
    if not names.issubset(set(SETTINGS_GEOMETRY_FILES + ["searchFull.json"])) or not set(required).issubset(names):
        raise ValueError("Missing or unexpected synthetic geometry traces")
    sources = [directory / name for name in required]
    if any(path.is_symlink() or not path.is_file() or path.stat().st_size > 256 * 1024 for path in sources):
        raise ValueError("Missing or oversized synthetic geometry trace")
    observed_mtimes = {source.name: source.stat().st_mtime_ns for source in sources}
    for name, threshold in (fresh_after or {}).items():
        if observed_mtimes[name] < threshold:
            raise ValueError(f"Stale synthetic geometry trace {name}: modified_ns={observed_mtimes[name]}, "
                             f"required_after_ns={threshold}")
    destination.mkdir()
    for source in sources:
        shutil.copyfile(source, destination / source.name)
    return {"files": required, "mode": "DEBUG-only named layout geometry with synthetic fixture accounts",
            "observed_mtime_ns": observed_mtimes, "required_after_ns": fresh_after or {},
            "prior_phase_controls": [name for name in required if fresh_after and name not in fresh_after]}


def export_result_attachments(result, artifacts, metadata, attempted, run_export, save_metadata):
    if result in attempted or not result.exists():
        return
    attempted.add(result)
    try:
        capture_directory = artifacts / "screenshots" / result.stem
        if run_export(f"export-{result.stem}", ["xcrun", "xcresulttool", "export", "attachments", "--path",
                      str(result), "--output-path", str(capture_directory)]):
            screenshots = sorted(str(p.relative_to(artifacts)) for p in capture_directory.rglob("*.png"))
            metadata["screenshots"].extend(screenshots)
            if not screenshots:
                metadata["failures"].append(f"missing-native-screenshots-{result.stem}")
    except Exception as error:
        metadata["failures"].append(f"evidence ({type(error).__name__})")
        print(str(error), file=sys.stderr)
    finally:
        save_metadata()


def inspect_packages(packages, original_lock):
    if RESOLVED_PACKAGES.read_bytes() != original_lock:
        raise ValueError("Package.resolved changed during validation")
    pins = json.loads(original_lock)["pins"]
    if len(pins) != 1 or pins[0]["identity"] != "appauth-ios" or pins[0]["state"]["version"] != "3.0.0":
        raise ValueError("Expected the committed AppAuth 3.0.0 dependency pin")
    checkout = packages / "checkouts/AppAuth-iOS"
    revision = output("git", "-C", str(checkout), "rev-parse", "HEAD")
    if revision != pins[0]["state"]["revision"]:
        raise ValueError("AppAuth checkout does not match Package.resolved")
    return {"pins": pins, "lock_sha256": hashlib.sha256(original_lock).hexdigest(), "checkout_revision": revision}


def inspect_ocnote_assets(bundle):
    directory = bundle / "OCNoteVendor"
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError("The built app is missing its OpenCloud Notes resources")
    if {path.name for path in directory.iterdir()} != OCNOTE_ASSETS.keys():
        raise ValueError("The built OpenCloud Notes resource contents differ from the pin")
    files = []
    for name, (size, digest) in OCNOTE_ASSETS.items():
        file = directory / name
        if (file.is_symlink() or not file.is_file() or file.stat().st_size != size
                or hashlib.sha256(file.read_bytes()).hexdigest() != digest):
            raise ValueError(f"The built OpenCloud Notes resource differs from the pin: {name}")
        files.append({"name": name, "bytes": size, "sha256": digest})
    return {"android_source": OCNOTE_SOURCE, "files": files}


def inspect_bundle(bundle, checkout):
    # Compare parsed manifests because Xcode can convert XML plists to binary.
    manifests = {
        "PrivacyInfo.xcprivacy": APP_ROOT / "App/PrivacyInfo.xcprivacy",
        "AppAuth_AppAuth.bundle/PrivacyInfo.xcprivacy": checkout / "Sources/AppAuth/Resources/PrivacyInfo.xcprivacy",
        "AppAuth_AppAuthCore.bundle/PrivacyInfo.xcprivacy": checkout / "Sources/AppAuthCore/Resources/PrivacyInfo.xcprivacy",
        "PlugIns/RaiunQuickActions.appex/PrivacyInfo.xcprivacy": APP_ROOT / "QuickActionsWidget/PrivacyInfo.xcprivacy",
        "PlugIns/RaiunShareExtension.appex/PrivacyInfo.xcprivacy": APP_ROOT / "ShareExtension/PrivacyInfo.xcprivacy",
    }
    evidence = {"bundle": str(bundle), "privacy_manifests": [], "notices": []}
    for relative, source in manifests.items():
        with (bundle / relative).open("rb") as built, source.open("rb") as original:
            if plistlib.load(built) != plistlib.load(original):
                raise ValueError(f"Compiled privacy manifest differs from source: {relative}")
        evidence["privacy_manifests"].append(relative)
    for relative, source in {
        "AppAuth-LICENSE.txt": APP_ROOT / "Config/ThirdParty/AppAuth-LICENSE.txt",
        "THIRD_PARTY_NOTICES.md": APP_ROOT / "THIRD_PARTY_NOTICES.md",
    }.items():
        content = (bundle / relative).read_bytes()
        if content != source.read_bytes():
            raise ValueError(f"Compiled notice differs from source: {relative}")
        evidence["notices"].append({"path": relative, "sha256": hashlib.sha256(content).hexdigest()})
    if (bundle / "AppAuth-LICENSE.txt").read_bytes() != (checkout / "LICENSE").read_bytes():
        raise ValueError("Bundled AppAuth license differs from the resolved dependency")
    evidence["ocnote_assets"] = inspect_ocnote_assets(bundle)
    debug = bundle.parent.name.startswith("Debug-")
    # Xcode 16+ can put Debug app code in a companion dylib and leave a stub
    # executable. Inspect both, retaining a positive Debug control for each flag.
    # https://developer.apple.com/documentation/xcode/understanding-build-product-layout-changes
    binaries = [bundle / "Raiun"]
    companion = bundle / "Raiun.debug.dylib"
    if companion.exists():
        if not debug:
            raise ValueError("Release app unexpectedly contains a Debug companion library")
        binaries.append(companion)
    code = [path.read_bytes() for path in binaries]
    markers = (b"--ui-accessibility-probe", b"--ui-upload-picker-test", b"--ui-search-results",
               b"RaiunSearchUITestTransport-v1", b"RaiunSettingsProbe: geometry-write-failed",
               b"--ui-text-copy-review-test", b"--ui-file-opening-choice-test",
               b"--ui-storm-transfers-test", b"--ui-offline-actions", b"--ui-favorites-layout-test",
               b"--ui-details-file-display-test",
               b"--ui-public-links", b"RaiunPublicLinksUITestTransport-v1",
               b"--ui-file-versions", b"RaiunFileVersionsUITestTransport-v1",
               b"--ui-trash-inventory", b"RaiunTrashUITestTransport-v1",
               b"RaiunTrashViewHostedTest-v1",
               b"--ui-app-lock", b"RaiunAppLockUITestFixture-v1",
               b"--ui-observe-app-lock-cover", b"RaiunAppLockCoverObservation-v2")
    if bundle.parent.name.endswith("-iphonesimulator") or not debug:
        markers += (b"--ui-fresh-compact-settings", b"--ui-keep-pins", b"--ui-keep-home-layout")
    for marker in markers:
        if any(marker in content for content in code) != debug:
            raise ValueError(f"Synthetic test boundary differs from build configuration: {marker.decode()}")
    evidence["synthetic_markers"] = {
        "binaries": [path.name for path in binaries],
        "markers": [marker.decode() for marker in markers],
        "expected": "present in Debug" if debug else "absent from Release",
    }
    with (bundle / "Info.plist").open("rb") as info_file:
        info = plistlib.load(info_file)
    with (APP_ROOT / "Config/Info.plist").open("rb") as source_file:
        source_info = plistlib.load(source_file)
    for key, label, receipt in (
        ("NSCameraUsageDescription", "camera", "camera_usage_description"),
        ("NSPhotoLibraryUsageDescription", "photo library", "photos_usage_description"),
        ("NSLocationWhenInUseUsageDescription", "Wi-Fi name", "wifi_name_usage_description"),
        ("NSLocalNetworkUsageDescription", "local network", "local_network_usage_description"),
    ):
        purpose = source_info.get(key)
        if not isinstance(purpose, str) or not purpose.strip():
            raise ValueError(f"Missing {label} usage description in source")
        if info.get(key) != purpose:
            raise ValueError(f"Compiled {label} usage description differs from source")
        evidence[receipt] = purpose
    for key in ("NSLocationAlwaysAndWhenInUseUsageDescription", "NSLocationAlwaysUsageDescription"):
        if key in source_info or key in info:
            raise ValueError("Wi-Fi routing does not use background location access")
    evidence["share_extension"] = inspect_share_extension(bundle, info)
    evidence["quick_actions"] = inspect_actions_widget(bundle, info)
    document_keys = ("UIFileSharingEnabled", "LSSupportsOpeningDocumentsInPlace")
    if info.get("UIFileSharingEnabled", False) is not False:
        raise ValueError("Normal app builds must not expose their Documents directory")
    for key in ("LSSupportsOpeningDocumentsInPlace", "CFBundleDocumentTypes", "UTImportedTypeDeclarations"):
        if info.get(key) != source_info.get(key):
            raise ValueError("Compiled document handling differs from source")
    evidence["documents_visibility"] = {key: info.get(key, False) for key in document_keys}
    primary_icon = info.get("CFBundleIcons", {}).get("CFBundlePrimaryIcon", {})
    if primary_icon.get("CFBundleIconName") != "AppIcon" or not primary_icon.get("CFBundleIconFiles"):
        raise ValueError("Compiled app is missing the Raiun AppIcon configuration")
    evidence["app_icon"] = primary_icon
    return evidence


def inspect_actions_widget(bundle, app_info):
    path = bundle / "PlugIns/RaiunQuickActions.appex"
    executable = path / "RaiunQuickActions"
    if path.is_symlink() or not path.is_dir() or executable.is_symlink() or not executable.is_file() or not executable.stat().st_size:
        raise ValueError("The built app is missing the Quick Actions widget")
    with (path / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if (info.get("CFBundleIdentifier") != "app.raiun.ios.actions"
            or info.get("CFBundlePackageType") != "XPC!"
            or info.get("NSExtension") != {"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"}
            or any(info.get(key) != app_info.get(key) for key in (
                "CFBundleShortVersionString", "CFBundleVersion", "CFBundleSupportedPlatforms"))):
        raise ValueError("The Quick Actions widget has the wrong identity or version")
    return {"bundle_identifier": info["CFBundleIdentifier"]}


def inspect_share_extension(bundle, app_info):
    path = bundle / "PlugIns/RaiunShareExtension.appex"
    if path.is_symlink() or not path.is_dir():
        raise ValueError("The built app is missing the Share extension")
    with (APP_ROOT / "ShareExtension/Info.plist").open("rb") as original:
        expected = plistlib.load(original)["NSExtension"]
    expected["NSExtensionPrincipalClass"] = "RaiunShareExtension.ShareFileViewController"
    with (path / "Info.plist").open("rb") as built:
        info = plistlib.load(built)
    if (info.get("CFBundleIdentifier") != "app.raiun.ios.share"
            or info.get("CFBundlePackageType") != "XPC!"
            or info.get("NSExtension") != expected
            or any(info.get(key) != app_info.get(key) for key in (
                "CFBundleShortVersionString", "CFBundleVersion", "CFBundleSupportedPlatforms"))):
        raise ValueError("The built Share extension identity or activation differs from source")
    executable = path / "RaiunShareExtension"
    if executable.is_symlink() or not executable.is_file() or not executable.stat().st_size:
        raise ValueError("The built Share extension is missing its executable")
    return {"bundle_identifier": info["CFBundleIdentifier"],
            "extension_point": expected["NSExtensionPointIdentifier"]}


def main():
    if os.environ.get("GITHUB_ACTIONS") != "true":
        raise SystemExit("Use a disposable GitHub macOS runner; see README for local Xcode commands.")
    family = os.environ.get("IOS_DEVICE_FAMILY", "phone")
    if family not in {"phone", "tablet"}:
        raise SystemExit("IOS_DEVICE_FAMILY must be phone or tablet")
    runtime_version = os.environ["IOS_SIMULATOR_RUNTIME"]
    model = os.environ["IOS_SIMULATOR_MODEL"]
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
        "requested_runtime": runtime_version,
        "requested_model": model,
        "application": {"bundle_id": "app.raiun.ios", "version": APP_VERSION, "build": SOURCE_BUILD},
        "data_mode": "Debug UI fixtures use --ui-testing; hosted tests use isolated synthetic services/files; default-launch capture has no account",
        "capture_variants": ["light", "dark", "light with system accessibility-extra-large text",
                             "Files and Search with system accessibility-extra-extra-extra-large text"],
        "system_content_sizes": {"normal": "large", "accessibility": "accessibility-extra-large",
                                 "maximum": "accessibility-extra-extra-extra-large"},
        "per_test_timeout_seconds": 120,
        "capture_names": "Attachment names identify theme, screen, text size and synthetic/default mode.",
        "capture_origin": "Native iOS Simulator: XCUIApplication screenshots and named UIKit-hosted library/preview windows",
        "signing": "disabled; simulator execution and unsigned device compilation only",
        "screenshots": [],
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
                    log.flush()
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

    def inspection(name, verify):
        start = time.monotonic()
        try:
            metadata[name] = verify()
            code = 0
        except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
            code = 1
            metadata["failures"].append(name)
            print(f"{name}: {error}", file=sys.stderr)
        metadata["phases"].append({"name": name, "seconds": round(time.monotonic() - start, 2), "exit_code": code})
        save_metadata()
        return code == 0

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
    original_lock = RESOLVED_PACKAGES.read_bytes()
    packages = artifacts / "SourcePackages"
    checkout = packages / "checkouts/AppAuth-iOS"
    common = ["xcodebuild", "-project", "Raiun.xcodeproj", "-scheme", "Raiun",
              "-derivedDataPath", str(artifacts / "DerivedData"),
              "-clonedSourcePackagesDirPath", str(packages), "-disableAutomaticPackageResolution",
              "CODE_SIGNING_ALLOWED=NO"]
    results = [artifacts / "RaiunUITests.xcresult", artifacts / "RaiunLargeText.xcresult",
               artifacts / "RaiunMaximumText.xcresult"]
    attempted_exports = set()

    def export_native_result(result):
        export_result_attachments(result, artifacts, metadata, attempted_exports, phase, save_metadata)

    try:
        # Build/test evidence is collected before formatting, even when lint will fail.
        phase("core-tests", ["swift", "test", "--parallel"])
        require_phase("resolve-packages", common + ["-resolvePackageDependencies"])
        if not inspection("resolved-packages", lambda: inspect_packages(packages, original_lock)):
            raise RuntimeError("Resolved dependency validation failed")
        runtimes = json.loads(output("xcrun", "simctl", "list", "runtimes", "--json"))["runtimes"]
        metadata["available_runtimes"] = runtimes
        save_metadata()
        runtime = select_runtime(runtimes, runtime_version)
        types = json.loads(output("xcrun", "simctl", "list", "devicetypes", "--json"))["devicetypes"]
        device_type = next((d for d in types if d["name"] == model), None)
        if device_type is None:
            raise RuntimeError(f"Required simulator device is unavailable: {model}")
        device_id = output("xcrun", "simctl", "create", f"Raiun-CI-{family}-{os.getpid()}",
                           device_type["identifier"], runtime["identifier"])
        metadata["simulator"] = {"udid": device_id, "device": device_type, "runtime": runtime}
        require_phase("simulator-boot", ["xcrun", "simctl", "bootstatus", device_id, "-b"])
        require_phase("appearance", ["xcrun", "simctl", "ui", device_id, "appearance", "light"])
        require_phase("status-bar", ["xcrun", "simctl", "status_bar", device_id, "override", "--time", "9:41",
                                    "--dataNetwork", "wifi", "--wifiMode", "active", "--wifiBars", "3",
                                    "--batteryState", "charged", "--batteryLevel", "100"])
        require_phase("simctl-ui-help", ["xcrun", "simctl", "help", "ui"])
        require_phase("default-text-size", ["xcrun", "simctl", "ui", device_id, "content_size", "large"])
        require_phase("default-text-size-observed", ["xcrun", "simctl", "ui", device_id, "content_size"])
        testing = ["test", "-configuration", "Debug", "-destination",
                   f"platform=iOS Simulator,id={device_id}", "-parallel-testing-enabled", "NO",
                   "-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "120",
                   "-maximum-test-execution-time-allowance", "120"]
        large_text_test = "RaiunUITests/RaiunUITests/testAccessibilityTextRemainsNavigable"
        settings_large_text_tests = [
            "RaiunUITests/SettingsJourneyTests/testScrolledAboutUpperAtAccessibilityTextSize",
            "RaiunUITests/SettingsJourneyTests/testScrolledAboutLowerAtAccessibilityTextSize",
            "RaiunUITests/SettingsJourneyTests/testAppearanceLanguageAtAccessibilityTextSize",
        ]
        search_maximum_text_test = "RaiunUITests/SearchJourneyTests/testSearchResultsAtSettledMaximumTextSize"
        files_maximum_text_test = "RaiunUITests/FileMaximumTextTests/testAllFiveFilesRemainReadableAtSettledMaximumTextSize"
        phase("native-ui-tests", common + testing + [f"-skip-testing:{large_text_test}",
              *[f"-skip-testing:{name}" for name in settings_large_text_tests],
              f"-skip-testing:{search_maximum_text_test}",
              f"-skip-testing:{files_maximum_text_test}",
              "-resultBundlePath", str(results[0])])
        export_native_result(results[0])
        phase("post-ui-text-size-observed", ["xcrun", "simctl", "ui", device_id, "content_size"])
        def collect_probes():
            container = Path(output("xcrun", "simctl", "get_app_container", device_id, "app.raiun.ios", "data"))
            directory = container / "Library/Caches/AccessibilityProbes"
            shutil.copytree(directory, artifacts / "accessibility-probes")
            names = sorted(path.name for path in directory.glob("*.json"))
            expected = ["browserShell", "browserStandalone", "list", "navigation", "plain", "rows",
                        "rowsFiveIdentified", "rowsFivePlain", "rowsOneDynamic", "rowsOneNotes", "search", "settingsAbout",
                        "settingsAccounts", "settingsAppearance", "tabs"]
            if names != sorted(name + ".json" for name in expected):
                raise ValueError("All fifteen synthetic accessibility traces are required")
            return {"files": names, "mode": "DEBUG-only synthetic references"}
        inspection("accessibility-probes", collect_probes)
        settings_geometry = SETTINGS_GEOMETRY_FILES
        def collect_geometry(destination, required, fresh_after=None):
            container = Path(output("xcrun", "simctl", "get_app_container", device_id, "app.raiun.ios", "data"))
            directory = container / "Library/Caches/SettingsSectionGeometry"
            return collect_geometry_files(directory, artifacts / destination, required, fresh_after)
        inspection("settings-section-geometry",
                   lambda: collect_geometry("settings-section-geometry", settings_geometry))
        inspection("search-geometry", lambda: collect_geometry("search-geometry", ["searchFull.json"]))
        def collect_public_link_trace():
            container = Path(output("xcrun", "simctl", "get_app_container", device_id, "app.raiun.ios", "data"))
            trace = container / "Library/Caches/PublicLinksUITestTrace.json"
            if trace.is_symlink() or not trace.is_file() or trace.stat().st_size > 64 * 1024:
                raise ValueError("Missing or oversized synthetic public-link trace")
            payload = json.loads(trace.read_text())
            allowed = {"sessionStarted", "createReceived", "createRejectedRepeated", "createRejectedContentType",
                       "createRejectedMalformedForm", "createRejectedFields", "createRejectedPassword", "createAccepted",
                       "revokeReceived", "revokeRejected", "revokeAccepted"}
            if (not isinstance(payload, dict) or set(payload) != {"marker", "events"}
                    or payload["marker"] != "RaiunPublicLinksUITestTransport-v1"
                    or not isinstance(payload["events"], list) or not 1 <= len(payload["events"]) <= 256
                    or any(not isinstance(value, str) or value not in allowed for value in payload["events"])):
                raise ValueError("Unexpected synthetic public-link trace fields")
            (artifacts / "public-links-trace.json").write_text(json.dumps(payload, indent=2) + "\n")
            return {"events": len(payload["events"]), "mode": "DEBUG-only fixed stage names; no submitted values"}
        inspection("public-links-trace", collect_public_link_trace)
        products = artifacts / "DerivedData/Build/Products"
        inspection("debug-bundle", lambda: inspect_bundle(products / "Debug-iphonesimulator/Raiun.app", checkout))
        phase("release-compile", common + ["build", "-configuration", "Release", "-destination",
              "generic/platform=iOS Simulator"])
        inspection("release-bundle", lambda: inspect_bundle(products / "Release-iphonesimulator/Raiun.app", checkout))
        phase("device-release-compile", common + ["build", "-configuration", "Release", "-destination",
              "generic/platform=iOS"])
        inspection("device-release-bundle", lambda: inspect_bundle(products / "Release-iphoneos/Raiun.app", checkout))
        if os.environ.get("IOS_ARCHIVE_PREFLIGHT") == "true":
            phase("unsigned-archive-preflight", [sys.executable, str(APP_ROOT / "scripts/archive_check.py"),
                  "--artifacts", str(artifacts)])
        require_phase("accessibility-text-size", ["xcrun", "simctl", "ui", device_id,
                                                "content_size", "accessibility-extra-large"])
        require_phase("accessibility-text-size-observed", ["xcrun", "simctl", "ui", device_id, "content_size"])
        large_geometry_started_ns = time.time_ns()
        phase("native-large-text-tests", common + testing + [f"-only-testing:{large_text_test}",
              *[f"-only-testing:{name}" for name in settings_large_text_tests],
              "-resultBundlePath", str(results[1])])
        export_native_result(results[1])
        phase("post-large-text-size-observed", ["xcrun", "simctl", "ui", device_id, "content_size"])
        inspection("large-text-settings-section-geometry",
                   lambda: collect_geometry("settings-section-geometry-large-text", settings_geometry,
                                            {"settingsFull.json": large_geometry_started_ns}))
        require_phase("maximum-text-size", ["xcrun", "simctl", "ui", device_id,
                                           "content_size", "accessibility-extra-extra-extra-large"])
        require_phase("maximum-text-size-observed", ["xcrun", "simctl", "ui", device_id, "content_size"])
        if (artifacts / "maximum-text-size-observed.log").read_text().strip() != "accessibility-extra-extra-extra-large":
            raise ValueError("The Simulator did not enter the required maximum text size")
        maximum_geometry_started_ns = time.time_ns()
        phase("native-maximum-text-tests", common + testing + [f"-only-testing:{search_maximum_text_test}",
              f"-only-testing:{files_maximum_text_test}", "-resultBundlePath", str(results[2])])
        export_native_result(results[2])
        phase("post-maximum-text-size-observed", ["xcrun", "simctl", "ui", device_id, "content_size"])
        inspection("maximum-text-search-geometry",
                   lambda: collect_geometry("search-geometry-maximum-text", ["searchFull.json"],
                                            {"searchFull.json": maximum_geometry_started_ns}))
        phase("restore-text-size", ["xcrun", "simctl", "ui", device_id, "content_size", "large"])
        inspection("final-resolved-packages", lambda: inspect_packages(packages, original_lock))

    except Exception as error:
        metadata["failures"].append(f"native-setup ({type(error).__name__})")
        print(str(error), file=sys.stderr)
    finally:
        try:
            for result in results:
                export_native_result(result)
            formatting_evidence()
        except Exception as error:
            metadata["failures"].append(f"evidence ({type(error).__name__})")
            print(str(error), file=sys.stderr)
        finally:
            if device_id:
                subprocess.run(["xcrun", "simctl", "ui", device_id, "content_size", "large"], check=False)
                subprocess.run(["xcrun", "simctl", "shutdown", device_id], check=False)
                subprocess.run(["xcrun", "simctl", "delete", device_id], check=False)
            save_metadata()
    if metadata["failures"]:
        print("Failed checks: " + ", ".join(metadata["failures"]), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
