"""Admit only fresh, bounded numeric native-field evidence from the fixed file."""
import copy
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from search_probe_ci import collect_native_field_geometry, diagnostic_launch_arguments


class SearchNativeFieldGeometryTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.source = self.root / "source"
        self.source.mkdir()
        self.file = self.source / "searchNativeField.json"
        self.payload = {"schema": 1, "synthetic": True, "mode": "searchNativeField", "maximumEvents": 128,
                        "maximumWrites": 32, "trailingLayoutMayBeMissing": True,
                        "atEventLimit": False, "atWriteLimit": False, "checkpoint": "keyboardHidden",
                        "events": [{"sequence": 0, "uptime": 1.0, "reason": "keyboardHidden", "sample": {
                            "status": "matched", "swiftUICategory": "accessibility5", "fieldCategory": "large",
                            "windowCategory": "large", "bounds": [0, 0, 300, 80], "windowFrame": [10, 20, 300, 80],
                            "intrinsicSize": [-1, 60], "fontMetrics": [53, 63, 50, -12, 1], "adjustsFont": False}}]}

    def collect(self, payload=None, threshold=0):
        self.file.write_text(json.dumps(payload if payload is not None else self.payload))
        return collect_native_field_geometry(self.source, self.root / "retained", threshold)

    def test_short_prompt_is_phone_only_and_excludes_the_sizing_control(self):
        baseline = diagnostic_launch_arguments("native-field", "phone")
        short = diagnostic_launch_arguments("short-prompt-comparison", "phone")
        self.assertEqual(short, baseline + ["--ui-search-query-short-prompt-comparison"])
        self.assertNotIn("--ui-search-query-fixed-size-comparison", short)
        with self.assertRaises(ValueError):
            diagnostic_launch_arguments("short-prompt-comparison", "tablet")
        for mode in ("observe", "uninstrumented", "native-field", "fixed-size-comparison"):
            self.assertNotIn("--ui-search-query-short-prompt-comparison",
                             diagnostic_launch_arguments(mode, "phone"))

    def test_comparison_is_phone_only_and_adds_only_its_explicit_flag_to_native_control(self):
        baseline = diagnostic_launch_arguments("native-field", "phone")
        self.assertEqual(diagnostic_launch_arguments("fixed-size-comparison", "phone"),
                         baseline + ["--ui-search-query-fixed-size-comparison"])
        self.assertEqual(diagnostic_launch_arguments("native-field", "tablet"), baseline)
        for mode, family in (("fixed-size-comparison", "tablet"), ("unknown", "phone"),
                             ("native-field", "unknown")):
            with self.subTest(mode=mode, family=family), self.assertRaises(ValueError):
                diagnostic_launch_arguments(mode, family)
        for mode in ("observe", "uninstrumented"):
            arguments = diagnostic_launch_arguments(mode, "phone")
            self.assertNotIn("--ui-search-query-fixed-size-comparison", arguments)
            self.assertNotIn("--ui-search-native-field-probe", arguments)

    def test_fresh_metrics_and_unavailable_association_are_retained_without_fabricated_match(self):
        evidence = self.collect()
        self.assertEqual(evidence["matched_samples"], 1)
        self.assertEqual(json.loads((self.root / "retained/searchNativeField.json").read_text()), self.payload)
        (self.root / "retained/searchNativeField.json").unlink()
        (self.root / "retained").rmdir()
        self.payload["events"][0]["sample"] = {"status": "ambiguous", "swiftUICategory": "large"}
        evidence = self.collect()
        self.assertEqual(evidence["matched_samples"], 0)
        self.assertEqual(evidence["font_samples"], 0)

    def test_stale_symlink_oversized_and_unexpected_content_are_refused(self):
        self.file.write_text(json.dumps(self.payload))
        os.utime(self.file, ns=(100, 100))
        with self.assertRaises(ValueError):
            collect_native_field_geometry(self.source, self.root / "retained", 101)
        for key, value in (("queryText", "forbidden"), ("bounds", [0, 0, float("nan"), 80])):
            payload = copy.deepcopy(self.payload)
            payload["events"][0]["sample"][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.collect(payload)
        for key, value in (("status", "guessed"), ("fieldCategory", "unrecognized")):
            payload = copy.deepcopy(self.payload)
            payload["events"][0]["sample"][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.collect(payload)
        payload = copy.deepcopy(self.payload)
        payload["mode"] = "other"
        with self.assertRaises(ValueError):
            self.collect(payload)
        for checkpoint in ("layout", "swiftUIUpdate"):
            payload = copy.deepcopy(self.payload)
            payload["checkpoint"] = checkpoint
            with self.subTest(checkpoint=checkpoint), self.assertRaises(ValueError):
                self.collect(payload)
        self.file.write_bytes(b" " * (128 * 1024 + 1))
        with self.assertRaises(ValueError):
            collect_native_field_geometry(self.source, self.root / "retained", 0)
        self.file.unlink()
        self.file.symlink_to(self.root / "other")
        with self.assertRaises(ValueError):
            collect_native_field_geometry(self.source, self.root / "retained", 0)
        self.assertFalse((self.root / "retained").exists())


if __name__ == "__main__":
    unittest.main()
