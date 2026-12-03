"""Persist completed attachment evidence before a later native phase can fail."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ci


class ResultExportTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="raiun-result-export-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.metadata = {"screenshots": [], "failures": []}
        self.attempted = set()

    def save(self):
        (self.root / "metadata.json").write_text(json.dumps(self.metadata))

    def export_png(self, name, arguments):
        destination = Path(arguments[-1])
        destination.mkdir(parents=True)
        (destination / "capture.png").write_bytes(b"synthetic attachment")
        return True

    def export(self, result, exporter=None):
        ci.export_result_attachments(
            result, self.root, self.metadata, self.attempted, exporter or self.export_png, self.save)

    def test_early_evidence_survives_later_failure_and_fallback_adds_only_new_results(self):
        ordinary = self.root / "Ordinary.xcresult"
        ordinary.mkdir()
        self.export(ordinary)
        saved = json.loads((self.root / "metadata.json").read_text())
        self.assertEqual(saved["screenshots"], ["screenshots/Ordinary/capture.png"])
        self.assertEqual((self.root / saved["screenshots"][0]).read_bytes(), b"synthetic attachment")
        partial = self.root / "Partial.xcresult"
        try:
            partial.mkdir()
            raise RuntimeError("synthetic later native failure")
        except RuntimeError:
            self.metadata["failures"].append("later-native-phase")
        finally:
            for result in [ordinary, partial]:
                self.export(result)
        saved = json.loads((self.root / "metadata.json").read_text())
        self.assertEqual(saved["screenshots"], ["screenshots/Ordinary/capture.png", "screenshots/Partial/capture.png"])
        self.assertEqual(saved["failures"], ["later-native-phase"])

    def test_failed_or_empty_export_is_not_retried_or_counted_twice(self):
        for outcome in ["failed", "empty"]:
            with self.subTest(outcome=outcome):
                result = self.root / (outcome + ".xcresult")
                result.mkdir()
                self.metadata = {"screenshots": [], "failures": []}

                def exporter(name, arguments):
                    destination = Path(arguments[-1])
                    destination.mkdir(parents=True)
                    (destination / "manifest.txt").write_text("synthetic partial export")
                    if outcome == "failed":
                        self.metadata["failures"].append(name)
                        return False
                    return True

                self.export(result, exporter)
                self.export(result, exporter)
                saved = json.loads((self.root / "metadata.json").read_text())
                expected = "export-" if outcome == "failed" else "missing-native-screenshots-"
                self.assertEqual(saved["failures"], [expected + result.stem])
                self.assertEqual(saved["screenshots"], [])
                manifest = self.root / "screenshots" / result.stem / "manifest.txt"
                self.assertEqual(manifest.read_text(), "synthetic partial export")

    def test_uncreated_result_does_not_prevent_a_later_existing_result_export(self):
        result = self.root / "Later.xcresult"
        self.export(result)
        self.assertFalse((self.root / "screenshots").exists())
        result.mkdir()
        self.export(result)
        saved = json.loads((self.root / "metadata.json").read_text())
        self.assertEqual(saved["screenshots"], ["screenshots/Later/capture.png"])
        self.assertEqual(saved["failures"], [])


if __name__ == "__main__":
    unittest.main()
