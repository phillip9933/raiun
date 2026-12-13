"""Check the application source manifest independently of archive byte parity."""

from pathlib import Path
import plistlib
import unittest


class AppPrivacyManifestTests(unittest.TestCase):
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
