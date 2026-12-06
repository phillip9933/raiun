"""Regression for model-specific runtimes preceding the general iOS runtime."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ci


class SimulatorSelectionTests(unittest.TestCase):
    def runtime(self, version="27.2", suffix="", available=True):
        return {"name": "iOS " + version, "version": version, "isAvailable": available,
                "identifier": "com.apple.CoreSimulator.SimRuntime.iOS-"
                              + version.replace(".", "-") + suffix}

    def test_model_specific_first_does_not_replace_general_runtime(self):
        # These identifiers and order match the failed Xcode 27.2 runner log.
        specialized = self.runtime(suffix="-iPhone19-4")
        general = self.runtime()
        for inventory in [[specialized, general], [general, specialized]]:
            self.assertEqual(ci.select_runtime(inventory, "27.2"), general)

    def test_missing_or_unavailable_general_runtime_never_falls_back(self):
        for inventory in [[], [self.runtime(suffix="-iPhone19-4")],
                          [self.runtime(available=False), self.runtime(suffix="-iPhone19-4")],
                          [self.runtime("27.1")]]:
            with self.subTest(inventory=inventory), self.assertRaises(RuntimeError):
                ci.select_runtime(inventory, "27.2")

    def test_duplicate_general_runtime_is_not_silently_selected(self):
        with self.assertRaises(RuntimeError):
            ci.select_runtime([self.runtime(), self.runtime()], "27.2")

    def test_existing_supported_versions_stay_exact(self):
        inventory = [self.runtime(version) for version in ["18.5", "26.5", "27.2"]]
        for version in ["18.5", "26.5", "27.2"]:
            self.assertEqual(ci.select_runtime(inventory, version), self.runtime(version))


if __name__ == "__main__":
    unittest.main()
