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

    def test_services_selects_all_hosted_suites_and_refuses_missing_or_misnamed_lock_suites(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "AppTests").mkdir()
            suites = runner.SUITES + runner.SERVICE_SUITES + ("ExistingRegressionTests",)
            for suite in suites:
                (root / "AppTests" / (suite + ".swift")).write_text(
                    "final class " + suite + ": XCTestCase {\n  func testBoundary() throws {}\n}\n")
            selectors, expected = runner.selected_cases(root, "services")
            self.assertEqual(set(selectors), {"RaiunAppTests/" + suite + "/testBoundary" for suite in suites})
            self.assertEqual(len(expected), len(suites))
            required = root / "AppTests" / (runner.SERVICE_SUITES[0] + ".swift")
            original = required.read_text()
            required.write_text(original.replace(runner.SERVICE_SUITES[0], "WrongSuite"))
            with self.assertRaises(ValueError):
                runner.selected_cases(root, "services")
            required.unlink()
            with self.assertRaises(ValueError):
                runner.selected_cases(root, "services")

    def test_only_named_physical_protection_skips_can_be_recorded_without_a_pass(self):
        physical = runner.PHYSICAL_PROTECTION_CASES[0]
        ordinary = "RaiunAppTests.AppStoreAppLockTests testBoundary"
        def event(case, state):
            return "Test Case '-[" + case + "]' started.\nTest Case '-[" + case + "]' " + state + " (0.001 seconds).\n"
        log = event(physical, "skipped") + event(ordinary, "passed")
        accepted = runner.summarize_records(log, [physical, ordinary], allowed_skips=runner.PHYSICAL_PROTECTION_CASES)
        self.assertTrue(accepted["accepted"])
        self.assertEqual(accepted["counts"]["passed"], 1)
        self.assertEqual(accepted["counts"]["skipped"], 1)
        for changed in [log.replace("passed", "skipped"), log.replace("passed", "failed"), event(ordinary, "passed"), log + event(physical, "skipped")]:
            self.assertFalse(runner.summarize_records(changed, [physical, ordinary], allowed_skips=runner.PHYSICAL_PROTECTION_CASES)["accepted"])
        self.assertFalse(runner.summarize_records(log, [physical, ordinary])["accepted"])

    def test_services_requires_positive_debug_controller_control_and_release_absence(self):
        with tempfile.TemporaryDirectory() as temporary:
            bundle = Path(temporary)
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"NSFaceIDUsageDescription": runner.FACE_ID_REASON}))
            binary = bundle / "Raiun"
            binary.write_bytes(b"\n".join(runner.ADAPTER_MARKERS))
            with self.assertRaises(ValueError):
                runner.inspect_adapters(bundle, debug=True, mode="services")
            binary.write_bytes(binary.read_bytes() + runner.CONTROLLER_MARKER)
            runner.inspect_adapters(bundle, debug=True, mode="services")
            with self.assertRaises(ValueError):
                runner.inspect_adapters(bundle, debug=False, mode="release")
            binary.write_bytes(runner.CONTROLLER_MARKER)
            with self.assertRaises(ValueError):
                runner.inspect_adapters(bundle, debug=False, mode="release")
            binary.write_bytes(b"ordinary Release code")
            runner.inspect_adapters(bundle, debug=False, mode="release")


if __name__ == "__main__":
    unittest.main()
