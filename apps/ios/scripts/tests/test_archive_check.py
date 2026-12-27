"""Synthetic filesystem/command-policy checks, not native archive acceptance."""

import copy
import datetime
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import archive_check as check


class ArchiveCheckTests(unittest.TestCase):
    def test_archive_identity_matches_both_xcode_targets(self):
        config = Path(__file__).resolve().parents[2] / "Config"
        base = (config / "Base.xcconfig").read_text().splitlines()
        for key, field in (("MARKETING_VERSION", "CFBundleShortVersionString"),
                           ("CURRENT_PROJECT_VERSION", "CFBundleVersion")):
            self.assertEqual([line for line in base if line.startswith(key)],
                             [f"{key} = {check.EXPECTED[field]}"])
        for target in ("App", "ShareExtension"):
            lines = (config / f"{target}.xcconfig").read_text().splitlines()
            self.assertIn('#include "Base.xcconfig"', lines)
            self.assertFalse(any(line.startswith(("MARKETING_VERSION", "CURRENT_PROJECT_VERSION"))
                                 for line in lines))


    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="raiun-archive-check-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.source = self.root / "source"
        self.checkout = self.root / "SourcePackages/checkouts/AppAuth-iOS"
        self.archive = self.root / "Raiun.xcarchive"
        self.app = self.archive / "Products/Applications/Raiun.app"
        self.reference = self.root / "DerivedData/Build/Products/Release-iphoneos/Raiun.app"
        self.callback = {"CFBundleURLTypes": [{"CFBundleURLSchemes": ["app.raiun.ios"]}]}
        self.camera_purpose = "Use the camera to scan documents for upload."
        self.photos_purpose = "Review photos you choose to back up."
        self.app_permissions = {"NSCameraUsageDescription": self.camera_purpose,
                                "NSPhotoLibraryUsageDescription": self.photos_purpose,
                                "NSLocationWhenInUseUsageDescription": "Check Wi-Fi name.",
                                "NSLocalNetworkUsageDescription": "Test the local server."}
        self.plist(self.source / "Config/Info.plist", self.callback | self.app_permissions)
        privacy = {"NSPrivacyTracking": False, "NSPrivacyAccessedAPITypes": []}
        self.plist(self.source / "App/PrivacyInfo.xcprivacy", privacy)
        self.plist(self.source / "QuickActionsWidget/PrivacyInfo.xcprivacy", privacy)
        self.plist(self.source / "ShareExtension/PrivacyInfo.xcprivacy", privacy)
        share = {"NSExtensionPointIdentifier": "com.apple.share-services",
                 "NSExtensionPrincipalClass": "$(PRODUCT_MODULE_NAME).ShareFileViewController",
                 "NSExtensionAttributes": {"NSExtensionActivationRule": "extensionItems.@count == 1"}}
        self.plist(self.source / "ShareExtension/Info.plist", {"NSExtension": share})
        share["NSExtensionPrincipalClass"] = "RaiunShareExtension.ShareFileViewController"
        self.share = {"NSExtension": share, "CFBundleIdentifier": "app.raiun.ios.share",
                      "CFBundlePackageType": "XPC!", "CFBundleSupportedPlatforms": ["iPhoneOS"],
                      **{key: check.EXPECTED[key] for key in (
                          "CFBundleShortVersionString", "CFBundleVersion")}}
        for name in ["AppAuth", "AppAuthCore"]:
            self.plist(self.checkout / f"Sources/{name}/Resources/PrivacyInfo.xcprivacy", privacy)
        self.write(self.source / "Config/ThirdParty/AppAuth-LICENSE.txt", b"Synthetic license\n")
        self.write(self.checkout / "LICENSE", b"Synthetic license\n")
        self.write(self.source / "THIRD_PARTY_NOTICES.md", b"Synthetic notices\n")
        self.info = {**check.EXPECTED, **self.callback, **self.app_permissions,
                     "CFBundleSupportedPlatforms": ["iPhoneOS"], "UIDeviceFamily": [1, 2],
                     "CFBundleIcons": {"CFBundlePrimaryIcon": {
                         "CFBundleIconName": "AppIcon", "CFBundleIconFiles": ["AppIcon60x60"]}}}
        for bundle in [self.app, self.reference]:
            self.plist(bundle / "Info.plist", self.info)
            self.write(bundle / "Raiun", b"synthetic executable bytes, not a runnable program")
            self.plist(bundle / "PrivacyInfo.xcprivacy", privacy, binary=True)
            for name in ["AppAuth", "AppAuthCore"]:
                self.plist(bundle / f"AppAuth_{name}.bundle/PrivacyInfo.xcprivacy", privacy)
            self.write(bundle / "AppAuth-LICENSE.txt", b"Synthetic license\n")
            self.write(bundle / "THIRD_PARTY_NOTICES.md", b"Synthetic notices\n")
            shutil.copytree(check.ci.APP_ROOT / "Resources/OCNoteVendor", bundle / "OCNoteVendor")
            widget = bundle / "PlugIns/RaiunQuickActions.appex"
            self.plist(widget / "Info.plist", self.share | {
                "CFBundleIdentifier": "app.raiun.ios.actions",
                "NSExtension": {"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"}})
            self.plist(widget / "PrivacyInfo.xcprivacy", privacy)
            self.write(widget / "RaiunQuickActions", b"synthetic widget code")
            plugin = bundle / "PlugIns/RaiunShareExtension.appex"
            self.plist(plugin / "Info.plist", self.share)
            self.plist(plugin / "PrivacyInfo.xcprivacy", privacy)
            self.write(plugin / "RaiunShareExtension", b"synthetic extension code")
        self.metadata = {
            "ArchiveVersion": 2, "Name": "Raiun", "SchemeName": "Raiun",
            "CreationDate": datetime.datetime(2026, 11, 29),
            "ApplicationProperties": {"ApplicationPath": "Applications/Raiun.app",
                **{key: check.EXPECTED[key] for key in [
                    "CFBundleIdentifier", "CFBundleShortVersionString", "CFBundleVersion"]}},
        }
        self.plist(self.archive / "Info.plist", self.metadata)
        self.addCleanup(mock.patch.stopall)
        mock.patch.object(check, "APP_ROOT", self.source).start()
        mock.patch.object(check.ci, "APP_ROOT", self.source).start()

    def write(self, path, value):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(value)

    def plist(self, path, value, binary=False):
        self.write(path, plistlib.dumps(value, fmt=plistlib.FMT_BINARY if binary else plistlib.FMT_XML))

    def inspect(self):
        return check.inspect_archive(self.archive, self.checkout, self.reference)

    def test_valid_metadata_reuses_real_privacy_notice_and_release_inspector(self):
        result = self.inspect()
        self.assertEqual(result["identity"]["CFBundleIdentifier"], "app.raiun.ios")
        self.assertEqual(len(result["bundle_checks"]["privacy_manifests"]), 5)
        self.assertEqual(len(result["bundle_checks"]["notices"]), 2)
        self.assertEqual(len(result["bundle_checks"]["ocnote_assets"]["files"]), 4)
        self.assertEqual(result["bundle_checks"]["synthetic_markers"]["expected"], "absent from Release")
        self.assertEqual(result["bundle_checks"]["camera_usage_description"], self.camera_purpose)
        self.assertEqual(result["bundle_checks"]["photos_usage_description"], self.photos_purpose)

    def test_archive_rejects_replaced_ocnote_runtime_asset_of_same_length(self):
        asset = self.app / "OCNoteVendor/editor.js"
        content = bytearray(asset.read_bytes())
        content[-1] ^= 1
        asset.write_bytes(content)
        with self.assertRaisesRegex(ValueError, "OpenCloud Notes resource differs from the pin"):
            self.inspect()

    def test_archive_rejects_unexpected_widget_identity_or_missing_executable(self):
        widget = self.app / "PlugIns/RaiunQuickActions.appex"
        with (widget / "Info.plist").open("rb") as stream:
            metadata = plistlib.load(stream)
        self.plist(widget / "Info.plist", metadata | {"CFBundleIdentifier": "invalid.example"})
        with self.assertRaisesRegex(ValueError, "widget has the wrong identity"):
            self.inspect()
        self.plist(widget / "Info.plist", metadata)
        (widget / "RaiunQuickActions").unlink()
        with self.assertRaisesRegex(ValueError, "missing the Quick Actions widget"):
            self.inspect()

    def test_archive_rejects_extension_with_changed_activation(self):
        path = self.app / "PlugIns/RaiunShareExtension.appex/Info.plist"
        changed = copy.deepcopy(self.share)
        changed["NSExtension"]["NSExtensionAttributes"]["NSExtensionActivationRule"] = "TRUEPREDICATE"
        self.plist(path, changed)
        with self.assertRaisesRegex(ValueError, "Share extension identity or activation"):
            self.inspect()

    def test_archive_and_reference_require_the_source_camera_purpose(self):
        for bundle in [self.app, self.reference]:
            for value in [None, "Different camera purpose"]:
                with self.subTest(bundle=bundle, value=value):
                    info = dict(self.info)
                    if value is None:
                        info.pop("NSCameraUsageDescription")
                    else:
                        info["NSCameraUsageDescription"] = value
                    self.plist(bundle / "Info.plist", info)
                    with self.assertRaisesRegex(ValueError, "camera usage description differs"):
                        self.inspect()
                    self.plist(bundle / "Info.plist", self.info)

    def test_wifi_setup_requires_matching_purposes_and_no_background_location(self):
        for bundle in [self.app, self.reference]:
            for key, message in [
                ("NSLocationWhenInUseUsageDescription", "Wi-Fi name usage description differs"),
                ("NSLocalNetworkUsageDescription", "local network usage description differs"),
                ("NSLocationAlwaysAndWhenInUseUsageDescription", "background location"),
                ("NSLocationAlwaysUsageDescription", "background location"),
            ]:
                with self.subTest(bundle=bundle, key=key):
                    self.plist(bundle / "Info.plist", self.info | {key: "Unexpected"})
                    with self.assertRaisesRegex(ValueError, message):
                        self.inspect()
                    self.plist(bundle / "Info.plist", self.info)

    def test_absent_generic_or_malformed_archive_is_not_success(self):
        for key, value in [
            ("ArchiveVersion", 1), ("Name", "Other"), ("SchemeName", "Other"),
            ("CreationDate", "not a date"), ("ApplicationProperties", {}),
        ]:
            with self.subTest(key=key):
                changed = copy.deepcopy(self.metadata)
                changed[key] = value
                self.plist(self.archive / "Info.plist", changed)
                with self.assertRaises(ValueError): self.inspect()
        self.plist(self.archive / "Info.plist", self.metadata)
        (self.archive / "Info.plist").write_bytes(b"malformed plist")
        with self.assertRaises(Exception): self.inspect()
        shutil.rmtree(self.archive)
        with self.assertRaises(ValueError): self.inspect()

    def test_wrong_identity_signing_metadata_or_application_path_is_rejected(self):
        for key, value in [
            ("CFBundleIdentifier", "other.app"), ("CFBundleVersion", "2"),
            ("ApplicationPath", "../outside.app"), ("SigningIdentity", "Synthetic unexpected signer"),
            ("Team", "Synthetic unexpected team"),
        ]:
            with self.subTest(key=key):
                changed = copy.deepcopy(self.metadata)
                changed["ApplicationProperties"][key] = value
                self.plist(self.archive / "Info.plist", changed)
                with self.assertRaises(ValueError): self.inspect()

    def test_archive_and_prior_device_app_must_keep_provisional_identity_and_callback(self):
        for bundle in [self.app, self.reference]:
            for key, value in [
                ("CFBundleIdentifier", "other.app"), ("CFBundleVersion", "2"),
                ("DTPlatformName", "iphonesimulator"), ("CFBundleSupportedPlatforms", ["iPhoneSimulator"]),
                ("UIDeviceFamily", [1]), ("CFBundleURLTypes", []),
            ]:
                with self.subTest(bundle=bundle, key=key):
                    self.plist(bundle / "Info.plist", self.info | {key: value})
                    with self.assertRaises(ValueError): self.inspect()
                    self.plist(bundle / "Info.plist", self.info)

    def test_changed_privacy_notice_license_and_debug_marker_fail_real_inspector(self):
        for relative, replacement in [
            ("PrivacyInfo.xcprivacy", plistlib.dumps({"NSPrivacyTracking": True})),
            ("AppAuth_AppAuthCore.bundle/PrivacyInfo.xcprivacy", plistlib.dumps({})),
            ("THIRD_PARTY_NOTICES.md", b"changed"), ("AppAuth-LICENSE.txt", b"changed"),
            ("Raiun", b"synthetic --ui-accessibility-probe must not ship"),
            ("Raiun", b"synthetic --ui-text-copy-review-test must not ship"),
            ("Raiun", b"synthetic --ui-file-opening-choice-test must not ship"),
        ]:
            with self.subTest(relative=relative):
                path = self.app / relative
                original = path.read_bytes()
                path.write_bytes(replacement)
                with self.assertRaises(ValueError): self.inspect()
                path.write_bytes(original)
        self.write(self.app / "Raiun.debug.dylib", b"debug")
        with self.assertRaises(ValueError): self.inspect()

    def test_empty_executable_extra_product_test_bundle_and_signature_are_rejected(self):
        binary = self.app / "Raiun"
        original = binary.read_bytes()
        binary.write_bytes(b"")
        with self.assertRaises(ValueError): self.inspect()
        binary.write_bytes(original)
        for path in [self.app / "embedded.mobileprovision", self.app / "_CodeSignature",
                     self.app / "Tests.xctest", self.app.parent / "Other.app"]:
            with self.subTest(path=path):
                self.write(path, b"synthetic")
                with self.assertRaises(ValueError): self.inspect()
                path.unlink()

    def test_symlinked_bundle_content_is_refused_without_touching_outside_bytes(self):
        outside = self.root / "outside"
        outside.write_bytes(b"outside unchanged")
        (self.app / "alias").symlink_to(outside)
        with self.assertRaises(ValueError): self.inspect()
        self.assertEqual(outside.read_bytes(), b"outside unchanged")

    def test_device_platform_validation_rejects_simulator_and_desktop(self):
        result = check.validate_platform("arm64\n", " cmd LC_BUILD_VERSION\n platform IOS\n minos 18.0\n")
        self.assertEqual(result["architectures"], ["arm64"])
        for architectures, platform in [("x86_64", "IOS"), ("arm64", "IOSSIMULATOR"),
                                        ("arm64", "MACOS"), ("", "IOS"), ("arm64", "")]:
            with self.subTest(architectures=architectures, platform=platform):
                with self.assertRaises(ValueError):
                    check.validate_platform(architectures, f"platform {platform}\n")

    def test_command_reuses_existing_caches_without_signing_export_clean_or_resolution(self):
        artifacts = self.root / "artifacts"
        command = check.archive_command(artifacts, artifacts / "archive-preflight")
        self.assertIn("archive", command)
        self.assertEqual(command[command.index("-configuration") + 1], "Release")
        self.assertEqual(command[command.index("-destination") + 1], "generic/platform=iOS")
        self.assertEqual(command[command.index("-derivedDataPath") + 1], str(artifacts / "DerivedData"))
        self.assertEqual(command[command.index("-clonedSourcePackagesDirPath") + 1], str(artifacts / "SourcePackages"))
        self.assertIn("CODE_SIGNING_ALLOWED=NO", command)
        self.assertIn("CODE_SIGN_IDENTITY=", command)
        for prohibited in ["clean", "build", "-resolvePackageDependencies", "-allowProvisioningUpdates",
                           "-exportArchive", "-exportPath", "-authenticationKeyPath"]:
            self.assertNotIn(prohibited, command)

    def test_new_untracked_dependency_source_is_rejected(self):
        checkout = self.root / "isolated-checkout"
        subprocess.run(["git", "init", "--quiet", str(checkout)], check=True)
        check.inspect_dependency_sources(checkout)
        self.write(checkout / "Sources/AppAuth/AddedSource.swift", b"// Synthetic source\n")
        with self.assertRaises(ValueError):
            check.inspect_dependency_sources(checkout)

    def test_execution_requires_github_hosted_mac_environment(self):
        with mock.patch.object(check.sys, "platform", "linux"), mock.patch.dict(check.os.environ, {}, clear=True):
            with self.assertRaises(ValueError): check.require_runner()
        values = {"GITHUB_ACTIONS": "true", "RUNNER_OS": "macOS", "RUNNER_ENVIRONMENT": "github-hosted"}
        with mock.patch.object(check.sys, "platform", "darwin"), mock.patch.dict(check.os.environ, values, clear=True):
            check.require_runner()
            check.os.environ["RUNNER_ENVIRONMENT"] = "self-hosted"
            with self.assertRaises(ValueError): check.require_runner()


if __name__ == "__main__":
    unittest.main()
