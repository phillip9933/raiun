"""Filesystem regressions for the actual native geometry evidence collector."""
import os
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ci


class GeometryExportTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="raiun-geometry-export-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def fixture(self, label):
        directory = self.root / label
        directory.mkdir()
        for name in ci.SETTINGS_GEOMETRY_FILES + ["searchFull.json"]:
            path = directory / name
            path.write_text('{"phase":"ordinary"}')
            os.utime(path, ns=(1_000_000_000, 1_000_000_000))
        return directory

    def test_stale_phases_are_refused_and_fresh_snapshots_remain_separate(self):
        for label, required, fresh in [
            ("settings", ci.SETTINGS_GEOMETRY_FILES, "settingsFull.json"),
            ("search", ["searchFull.json"], "searchFull.json"),
        ]:
            with self.subTest(phase=label):
                directory = self.fixture(label)
                ordinary = self.root / (label + "-ordinary")
                ci.collect_geometry_files(directory, ordinary, required)
                destination = self.root / (label + "-fresh")
                threshold = {fresh: 2_000_000_000}
                with self.assertRaisesRegex(ValueError, "Stale synthetic geometry trace " + fresh):
                    ci.collect_geometry_files(directory, destination, required, threshold)
                self.assertFalse(destination.exists())
                (directory / fresh).write_text('{"phase":"fresh"}')
                os.utime(directory / fresh, ns=(2_000_000_000, 2_000_000_000))
                evidence = ci.collect_geometry_files(directory, destination, required, threshold)
                self.assertEqual(evidence["required_after_ns"], threshold)
                self.assertEqual(evidence["observed_mtime_ns"][fresh], threshold[fresh])
                self.assertEqual(evidence["prior_phase_controls"], [n for n in required if n != fresh])
                self.assertEqual(sorted(p.name for p in destination.iterdir()), required)
                self.assertEqual((ordinary / fresh).read_text(), '{"phase":"ordinary"}')
                self.assertEqual((destination / fresh).read_text(), '{"phase":"fresh"}')

    def test_invalid_file_admission_is_refused_before_copy(self):
        for defect in ["missing", "unexpected", "directory", "symlink", "oversized"]:
            with self.subTest(defect=defect):
                directory = self.fixture(defect)
                path = directory / "searchFull.json"
                path.unlink()
                if defect == "unexpected":
                    path.write_text("{}")
                    (directory / "unknown.json").write_text("{}")
                elif defect == "directory":
                    path.mkdir()
                elif defect == "symlink":
                    path.symlink_to(directory / "settingsFull.json")
                elif defect == "oversized":
                    path.write_bytes(b"x" * (256 * 1024 + 1))
                destination = self.root / (defect + "-export")
                with self.assertRaises(ValueError):
                    ci.collect_geometry_files(directory, destination, ["searchFull.json"])
                self.assertFalse(destination.exists())

    def test_size_bound_is_inclusive_and_settings_survive_missing_search(self):
        directory = self.fixture("boundary")
        (directory / "searchFull.json").write_bytes(b"x" * (256 * 1024))
        ci.collect_geometry_files(directory, self.root / "maximum-bytes", ["searchFull.json"])
        (directory / "searchFull.json").unlink()
        destination = self.root / "available-settings"
        ci.collect_geometry_files(directory, destination, ci.SETTINGS_GEOMETRY_FILES)
        self.assertEqual(sorted(p.name for p in destination.iterdir()), ci.SETTINGS_GEOMETRY_FILES)


if __name__ == "__main__":
    unittest.main()
