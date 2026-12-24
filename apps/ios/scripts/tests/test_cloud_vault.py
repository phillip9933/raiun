"""Exercise Cloud staging using a small synthetic checked SDK."""

import json
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "ci_scripts"))
from stage_vault import stage, tree_hashes


class CloudVaultTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="Raiun Cloud ")
        self.addCleanup(tmp.cleanup)
        self.sdk = Path(tmp.name) / "sdk"
        self.output = Path(tmp.name) / "Generated"
        self.framework = self.sdk / "RaiunVaultBridge.xcframework"
        self.lib = "libraiun_ios_vault_bridge.a"
        entries = []
        for platform in ("device", "simulator"):
            path = self.framework / platform / self.lib
            path.parent.mkdir(parents=True)
            path.write_bytes(platform.encode())
            entry = dict(LibraryIdentifier=platform, LibraryPath=self.lib,
                         SupportedArchitectures=["arm64"], SupportedPlatform="ios")
            if platform == "simulator":
                entry.update(SupportedPlatformVariant="simulator", SupportedArchitectures=["arm64", "x86_64"])
            entries.append(entry)
        (self.framework / "Info.plist").write_bytes(plistlib.dumps(dict(AvailableLibraries=entries)))
        (self.sdk / "Notices-v1").mkdir()
        self.inventory = self.sdk / "Notices-v1/inventory.json"
        self.inventory.write_text("{}")
        self.write_manifest()

    def write_manifest(self):
        files = tree_hashes(self.sdk)
        files.pop("manifest.json", None)
        hashes = {key: {"archive_sha256": files[f"{self.framework.name}/{key}/{self.lib}"]}
                  for key in ("device", "simulator")}
        (self.sdk / "manifest.json").write_text(json.dumps(dict(
            files=files, xcframework=hashes, macos_verified_session_smoke="passed")))

    def test_separate_archives_and_notices(self):
        stage(self.sdk, self.output)
        settings = (self.output / "Cloud.xcconfig").read_text()
        for key in ("device", "simulator"):
            self.assertIn(f"RAIUN_VAULT_{key.upper()}_LIBRARY = $(SRCROOT)/VaultBridge/Generated/{key}.a", settings)
            self.assertEqual((self.output / f"{key}.a").read_bytes(), key.encode())
        self.assertEqual((self.output / "VaultBridgeNotices/inventory.json").read_text(), "{}")

    def test_refuse_modified_archive(self):
        (self.framework / "device" / self.lib).write_bytes(b"damage")
        with self.assertRaises(ValueError):
            stage(self.sdk, self.output)
        self.assertFalse(self.output.exists())

    def test_refuse_missing_inventory_even_if_manifest_matches(self):
        self.inventory.unlink()
        self.write_manifest()
        with self.assertRaisesRegex(ValueError, "inventory"):
            stage(self.sdk, self.output)

    def test_refuse_reuse(self):
        self.output.mkdir()
        with self.assertRaises(FileExistsError):
            stage(self.sdk, self.output)
