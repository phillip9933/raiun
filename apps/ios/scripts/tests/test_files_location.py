"""Simulator target wiring, kept separate from release identity and permissions."""
from pathlib import Path
import importlib.util
import plistlib
import re
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
PROJECT = Path("Raiun.xcodeproj/project.pbxproj")
GROUP = "group.app.raiun.ios.files"
GROUPS = "com.apple.security.application-groups"
spec = importlib.util.spec_from_file_location("rehearse", ROOT / "FilesLocation/rehearse.py")
rehearse = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rehearse)


class FilesLocationTests(unittest.TestCase):
    def test_no_release_target_or_app_group(self):
        self.assertNotIn("RaiunFiles", (ROOT / PROJECT).read_text())
        self.assertNotIn(GROUP, (ROOT / "Config/App.entitlements").read_text())
        self.assertFalse((ROOT / "App/FilesProjectionShared.swift").exists())
        self.assertIn("#if !DEBUG || !targetEnvironment(simulator)",
                      (ROOT / "FilesLocation/Shared/FilesDomain.swift").read_text())

    def test_refuses_replacement_or_project_drift(self):
        with self.assertRaises(ValueError):
            rehearse.stage(ROOT, ROOT / "App")
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(FileExistsError):
                rehearse.stage(ROOT, Path(tmp))
        for text in ["", "A900000000000000000000", (ROOT / PROJECT).read_text().replace(
                "A80000000000000000000012,", "missing,")]:
            with self.assertRaises(ValueError):
                rehearse.add_provider(text)

    def test_isolated_files_target(self):
        with tempfile.TemporaryDirectory() as tmp:
            staged = Path(tmp) / "staged"
            rehearse.stage(ROOT, staged)
            project = (staged / PROJECT).read_text()
            ids = re.findall(r"\bA9[A-F0-9]{22}\b", project)
            self.assertEqual(len(set(ids)), 20)
            for identifier in set(ids):
                pattern = rf"^\s*{identifier}(?: /\*.*?\*/)? = \{{isa = |^\s*{identifier}(?: /\*.*?\*/)? = \{{$"
                self.assertEqual(len(re.findall(pattern, project, re.M)), 1, identifier)
                self.assertGreater(ids.count(identifier), 1)
            self.assertIn("RaiunFiles.appex in Embed App Extensions", project)
            self.assertIn("App/FilesProjectionShared.swift", project)
            self.assertIn("SUPPORTED_PLATFORMS = iphonesimulator",
                          (staged / "Config/FilesLocation.xcconfig").read_text())
            path = staged / "FilesLocation/Provider"
            info = plistlib.loads((path / "Info.plist").read_bytes())["NSExtension"]
            self.assertEqual(info["NSExtensionFileProviderDocumentGroup"], GROUP)
            permissions = plistlib.loads((path / "Files.entitlements").read_bytes())
            self.assertEqual(permissions, {GROUPS: [GROUP]})
            app = plistlib.loads((staged / "Config/App.entitlements").read_bytes())
            self.assertIn(GROUP, app[GROUPS])
            self.assertIn("FilesLocationFixture.enabled", (staged / "App/RaiunApp.swift").read_text())
            host = (staged / "App/FilesLocationPanel.swift").read_text()
            for key in ["--ui-testing", "--ui-files-location", "Empty.txt", "Demo.txt", "Guide.md"]:
                self.assertIn(key, host)
            self.assertNotIn("AppStore", (path / "FilesProvider.swift").read_text())
