"""Settings setup and evidence must succeed before the original journey starts."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import password_probe_ci as probe


class AutoFillComparisonTests(unittest.TestCase):
    case = "RaiunUITests.PasswordAutoFillSetupTests testDisableAutoFillOnOwnedDisposableSimulator"

    def complete(self, outcome="passed"):
        return ("Test Case '-[" + self.case + "]' started.\n"
                + "Test Case '-[" + self.case + "]' " + outcome + " (1.000 seconds).\n")

    def captures(self, before="1"):
        return {"missing": [], "states": {"before": before, "after": "0"}}

    def test_only_comparison_adds_setup_and_original_selector_is_unchanged(self):
        self.assertEqual(probe.TESTS["autofill-comparison"], probe.TESTS["create-observe"])
        self.assertEqual(probe.TESTS["create-observe"], probe.TESTS["create"])
        self.assertIn("autofill-comparison", probe.CREATE_MODES)
        records = probe.strict_test_records(self.complete(), [self.case])
        for before in ["0", "1"]:
            self.assertTrue(probe.comparison_ready(1000, True, records, self.captures(before)))

    def test_failed_skipped_missing_duplicate_or_recovered_setup_cannot_start_original(self):
        for text in ["", self.complete("failed"), self.complete("skipped"), self.complete() * 2,
                     self.complete() + "exceeded execution time allowance",
                     self.complete() + "Restarting after unexpected exit, crash, or test timeout"]:
            records = probe.strict_test_records(text, [self.case])
            self.assertFalse(probe.comparison_ready(1000, True, records, self.captures()))
        records = probe.strict_test_records(self.complete(), [self.case])
        self.assertFalse(probe.comparison_ready(1000, False, records, self.captures()))
        self.assertFalse(probe.comparison_ready(1000, True, records, {"missing": ["before-AX"]}))
        self.assertFalse(probe.comparison_ready(1000, True, records, self.captures("unknown")))
        self.assertFalse(probe.comparison_ready(1000, True, records, {"missing": [], "states": {"before": "1", "after": "1"}}))

    def test_budget_retains_two_command_finalization_evidence_floors_and_cleanup(self):
        self.assertTrue(probe.comparison_capacity(550, before_setup=True))
        self.assertFalse(probe.comparison_capacity(549, before_setup=True))
        self.assertTrue(probe.comparison_capacity(320))
        self.assertFalse(probe.comparison_capacity(319))
        self.assertFalse(probe.comparison_capacity(-1))

    def test_setup_alone_does_not_satisfy_four_expected_cases(self):
        expected = [self.case, "RaiunAppTests.Probe testGate", "RaiunAppTests.Probe testBound",
                    "RaiunUITests.PublicLinksJourneyTests testProtectedCreateAndCopyPreserveUnrelatedShare"]
        summary = probe.strict_test_records(self.complete(), expected)
        self.assertFalse(summary["accepted"])
        self.assertEqual(summary["missing_selected"], expected[1:])

    def test_setup_requires_before_after_native_images_hierarchies_and_numeric_states(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            directory = root / "screenshots/AutoFillSettingsSetup"
            directory.mkdir(parents=True)
            attachments = []
            for stage, state in [("before", "1"), ("after", "0")]:
                for suffix, extension in [("native-synthetic", ".png"), ("hierarchy-synthetic", ".txt"), ("provenance", ".txt")]:
                    prefix = "autofill-settings-" + stage + "-" + suffix
                    name = prefix + extension
                    (directory / name).write_text(
                        "Exact named AutoFill Passwords and Passkeys switch; stage=" + stage + "; state=" + state + ".")
                    attachments.append({"suggestedHumanReadableName": prefix + "_0" + extension, "exportedFileName": name})
            manifest = [{"testIdentifier": probe.AUTOFILL_SETUP.split("/", 1)[1] + "()", "attachments": attachments}]
            (directory / "manifest.json").write_text(json.dumps(manifest))
            inventory = probe.native_capture_inventory(root, "autofill-comparison", setup=True)
            self.assertEqual(inventory["missing"], [])
            self.assertEqual(inventory["states"], {"before": "1", "after": "0"})
            (directory / "autofill-settings-after-hierarchy-synthetic.txt").unlink()
            self.assertTrue(probe.native_capture_inventory(root, "autofill-comparison", setup=True)["missing"])
            (directory / "autofill-settings-after-provenance.txt").write_text("state=unknown")
            with self.assertRaises(ValueError):
                probe.native_capture_inventory(root, "autofill-comparison", setup=True)


if __name__ == "__main__":
    unittest.main()
