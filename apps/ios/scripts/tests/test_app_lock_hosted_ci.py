"""Focused adapter validation must not accept absent cases or shipped test hooks."""
from pathlib import Path
import plistlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import app_lock_hosted_ci as runner


class AppLockHostedCITests(unittest.TestCase):
    def test_missing_duplicate_skipped_failed_and_recovered_cases_are_refused(self):
        expected = ["RaiunAppTests.AppLockPreferencesTests testRoundTrip"]
        start = "Test Case '-[" + expected[0] + "]' started.\n"
        passed = start + "Test Case '-[" + expected[0] + "]' passed (0.001 seconds).\n"
        self.assertTrue(runner.summarize_records(passed, expected)["accepted"])
        for text in ["", start, passed * 2, passed.replace("passed", "failed"), passed.replace("passed", "skipped"),
                     passed + "exceeded execution time allowance",
                     passed + "Restarting after unexpected exit, crash, or test timeout"]:
            self.assertFalse(runner.summarize_records(text, expected)["accepted"])
        self.assertFalse(runner.summarize_records(passed, expected * 2)["accepted"])

    def test_budget_refuses_work_at_reserve_but_keeps_owned_cleanup(self):
        self.assertIsNone(runner.phase_budget("hosted-tests", 90)["timeout_seconds"])
        self.assertEqual(runner.phase_budget("hosted-tests", 100)["timeout_seconds"], 10)
        self.assertEqual(runner.phase_budget("export-hosted", 90)["timeout_seconds"], 30)
        self.assertEqual(runner.phase_budget("simulator-delete", 30, 30)["timeout_seconds"], 30)
        self.assertIsNone(runner.phase_budget("simulator-delete", -1)["timeout_seconds"])

    def test_selection_requires_both_real_suites_and_unique_methods(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "AppTests").mkdir()
            for suite in runner.SUITES:
                (root / "AppTests" / (suite + ".swift")).write_text("  func testBoundary() throws {}\n")
            selectors, expected = runner.selected_cases(root)
            self.assertEqual(len(selectors), 2)
            self.assertEqual(len(expected), 2)
            file = root / "AppTests" / (runner.SUITES[0] + ".swift")
            file.write_text(file.read_text() * 2)
            with self.assertRaises(ValueError):
                runner.selected_cases(root)
            file.write_text("// no tests\n")
            with self.assertRaises(ValueError):
                runner.selected_cases(root)

    def test_debug_controls_and_release_absence_and_purpose_are_required(self):
        with tempfile.TemporaryDirectory() as temporary:
            bundle = Path(temporary)
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"NSFaceIDUsageDescription": runner.FACE_ID_REASON}))
            binary = bundle / "Raiun"
            binary.write_bytes(b"executable")
            runner.inspect_adapters(bundle, debug=False)
            with self.assertRaises(ValueError):
                runner.inspect_adapters(bundle, debug=True)
            companion = bundle / "Raiun.debug.dylib"
            companion.write_bytes(b"\n".join(runner.ADAPTER_MARKERS))
            runner.inspect_adapters(bundle, debug=True)
            with self.assertRaises(ValueError):
                runner.inspect_adapters(bundle, debug=False)
            companion.unlink()
            binary.write_bytes(b"\n".join(runner.ADAPTER_MARKERS))
            with self.assertRaises(ValueError):
                runner.inspect_adapters(bundle, debug=False)
            (bundle / "Info.plist").write_bytes(plistlib.dumps({}))
            with self.assertRaises(ValueError):
                runner.inspect_adapters(bundle, debug=True)


if __name__ == "__main__":
    unittest.main()
