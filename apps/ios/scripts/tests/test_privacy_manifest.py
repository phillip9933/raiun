"""Check the application source manifest independently of archive byte parity."""

from pathlib import Path
import plistlib
import unittest


class AppPrivacyManifestTests(unittest.TestCase):
    def test_only_notes_are_imported_and_documents_directory_stays_private(self):
        root = Path(__file__).resolve().parents[2]
        info = plistlib.loads((root / "Config/Info.plist").read_bytes())
        self.assertIs(info["UIFileSharingEnabled"], False)
        self.assertIs(info["LSSupportsOpeningDocumentsInPlace"], True)
        document, = info["CFBundleDocumentTypes"]
        imported, = info["UTImportedTypeDeclarations"]
        self.assertEqual(document["LSItemContentTypes"], ["app.raiun.ios.ocnote"])
        self.assertEqual(document["LSHandlerRank"], "Alternate")
        self.assertEqual(imported["UTTypeIdentifier"], "app.raiun.ios.ocnote")
        self.assertEqual(imported["UTTypeTagSpecification"], {"public.filename-extension": ["ocnote"]})

    def test_app_lock_elapsed_time_has_a_required_reason(self):
        app = Path(__file__).resolve().parents[2] / "App"
        manifest = plistlib.loads((app / "PrivacyInfo.xcprivacy").read_bytes())
        boot_time = [
            entry["NSPrivacyAccessedAPITypeReasons"]
            for entry in manifest["NSPrivacyAccessedAPITypes"]
            if entry["NSPrivacyAccessedAPIType"] == "NSPrivacyAccessedAPICategorySystemBootTime"
        ]
        self.assertEqual(boot_time, [["35F9.1"]])
        self.assertIs(manifest["NSPrivacyTracking"], False)
        self.assertEqual(manifest["NSPrivacyTrackingDomains"], [])

    def test_sync_checks_space_before_writing_a_private_stage(self):
        app = Path(__file__).resolve().parents[2] / "App"
        manifest = plistlib.loads((app / "PrivacyInfo.xcprivacy").read_bytes())
        reasons = [
            entry["NSPrivacyAccessedAPITypeReasons"]
            for entry in manifest["NSPrivacyAccessedAPITypes"]
            if entry["NSPrivacyAccessedAPIType"] == "NSPrivacyAccessedAPICategoryDiskSpace"
        ]
        self.assertEqual(reasons, [["E174.1"]])
        self.assertEqual(manifest["NSPrivacyCollectedDataTypes"], [])

    def test_selected_wifi_is_app_only_and_has_no_background_location_access(self):
        root = Path(__file__).resolve().parents[2]
        app = plistlib.loads((root / "Config/App.entitlements").read_bytes())
        share = plistlib.loads((root / "ShareExtension/ShareExtension.entitlements").read_bytes())
        key = "com.apple.developer.networking.wifi-info"
        self.assertIs(app.get(key), True)
        self.assertNotIn(key, share)
        info = plistlib.loads((root / "Config/Info.plist").read_bytes())
        self.assertNotIn("location", info.get("UIBackgroundModes", []))
        self.assertNotIn("NSLocationAlwaysAndWhenInUseUsageDescription", info)
        self.assertNotIn("NSLocationAlwaysUsageDescription", info)
        self.assertTrue(info["NSLocationWhenInUseUsageDescription"].strip())
        self.assertTrue(info["NSLocalNetworkUsageDescription"].strip())

    def test_background_work_uses_only_the_declared_refresh_tasks(self):
        root = Path(__file__).resolve().parents[2]
        info = plistlib.loads((root / "Config/Info.plist").read_bytes())
        self.assertEqual(info["UIBackgroundModes"], ["fetch"])
        self.assertCountEqual(
            info["BGTaskSchedulerPermittedIdentifiers"],
            ["app.raiun.ios.backup-check", "app.raiun.ios.folder-sync"],
        )
