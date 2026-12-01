"""Keep export and cleanup capacity when native work exhausts its allowance."""
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from trash_validation_ci import phase_budget


class TrashValidationBudgetTests(unittest.TestCase):
    def test_work_exhaustion_preserves_export_and_two_cleanup_commands(self):
        remaining = 90
        self.assertIsNone(phase_budget("TrashDark-appearance", 900, remaining)["timeout_seconds"])
        export = phase_budget("export-TrashLight", 900, remaining)
        self.assertEqual(export["timeout_seconds"], 30)
        remaining -= export["timeout_seconds"]
        for command in ("simulator-shutdown", "simulator-delete"):
            cleanup = phase_budget(command, 900, remaining)
            self.assertEqual(cleanup["timeout_seconds"], 30)
            remaining -= cleanup["timeout_seconds"]
        self.assertEqual(remaining, 0)

    def test_exhausted_classes_refuse_instead_of_starting_one_second_commands(self):
        for name, boundary in (("TrashLight", 90), ("export-TrashLight", 60), ("simulator-delete", 0)):
            for remaining in (boundary, boundary - 1):
                with self.subTest(name=name, remaining=remaining):
                    self.assertIsNone(phase_budget(name, 900, remaining)["timeout_seconds"])
        self.assertEqual(phase_budget("TrashLight", 120, 1000)["timeout_seconds"], 120)
        self.assertEqual(phase_budget("simulator-delete", 900, 2.5)["timeout_seconds"], 2.5)


if __name__ == "__main__":
    unittest.main()
