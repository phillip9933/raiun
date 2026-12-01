"""Refuse a new native case after hard interruption without inventing a test failure."""
import copy
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from copy_feedback_ci import refuse_after_native_timeout


class CopyFeedbackPolicyTests(unittest.TestCase):
    def test_hard_native_timeout_records_unstarted_case_and_does_not_replace_prior_failure(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "native-created-audit.log"
            prior = {"name": "native-create-copy", "status": "timed-out", "exit_code": 124}
            metadata = {"phases": [prior, {"name": "export-CopySE", "status": "completed", "exit_code": 64}],
                        "failures": ["native-create-copy", "export-CopySE"]}
            self.assertTrue(refuse_after_native_timeout(metadata, "native-created-audit", "OriginalAudit", log))
            record = metadata["native-created-audit_records"]
            self.assertEqual(record["starts"], [])
            self.assertEqual(record["terminal"], [])
            self.assertEqual(record["counts"], {"passed": 0, "failed": 0, "skipped": 0, "incomplete": 0, "not_run": 1})
            self.assertEqual(metadata["phases"][0], prior)
            self.assertIsNone(metadata["phases"][-1]["exit_code"])
            self.assertEqual(metadata["phases"][-1]["blocked_by"], "native-create-copy")
            self.assertEqual(metadata["failures"][:2], ["native-create-copy", "export-CopySE"])
            self.assertIn("not-run-prior-native-timeout", metadata["failures"][-1])
            self.assertIn("lifecycle is unverified", log.read_text())

    def test_completed_test_failure_and_non_native_timeout_do_not_refuse_next_independent_case(self):
        for phases in ([], [{"name": "native-create-copy", "status": "completed", "exit_code": 65}],
                       [{"name": "export-CopySE", "status": "timed-out", "exit_code": 124}]):
            with self.subTest(phases=phases), tempfile.TemporaryDirectory() as directory:
                metadata = {"phases": phases, "failures": []}
                before = copy.deepcopy(metadata)
                log = Path(directory) / "next.log"
                self.assertFalse(refuse_after_native_timeout(metadata, "native-created-audit", "OriginalAudit", log))
                self.assertEqual(metadata, before)
                self.assertFalse(log.exists())


if __name__ == "__main__":
    unittest.main()
