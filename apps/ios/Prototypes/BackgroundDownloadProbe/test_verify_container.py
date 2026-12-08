import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("verify_container", Path(__file__).with_name("verify_container.py"))
verifier = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verifier)


class VerificationTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.root = Path(self.scratch.name)
        self.current = "11111111-1111-4111-8111-111111111111"
        self.old = "22222222-2222-4222-8222-222222222222"
        self.task = "33333333-3333-4333-8333-333333333333"

    def write_state(self, route, outcome, retired=False):
        state = {"epoch": self.current, "gate": "retired" if retired else "admitted",
                 "receipt": {"token": self.task, "epoch": self.old if retired else self.current,
                             "taskID": 1, "route": route, "outcome": outcome}}
        (self.root / "state.json").write_text(json.dumps(state))

    def test_normal_requires_exact_bytes_and_no_other_stage(self):
        self.write_state("normal", "staged")
        stage = self.root / (self.task + ".staged")
        stage.write_bytes(verifier.BODY)
        self.assertTrue(verifier.verify(self.root, "normal"))
        stage.write_bytes(verifier.BODY[:-1])
        with self.assertRaises(ValueError):
            verifier.verify(self.root, "normal")

    def test_retired_denial_rejects_any_stage(self):
        self.write_state("slow", "denied", retired=True)
        self.assertTrue(verifier.verify(self.root, "slow"))
        (self.root / "unexpected.staged").write_bytes(b"unexpected")
        with self.assertRaises(ValueError):
            verifier.verify(self.root, "slow")

    def test_transport_failure_is_not_denial(self):
        self.write_state("slow", "failed", retired=True)
        with self.assertRaises(ValueError):
            verifier.verify(self.root, "slow")

    def test_pending_is_not_success(self):
        self.write_state("slow", "pending", retired=True)
        self.assertFalse(verifier.verify(self.root, "slow"))


if __name__ == "__main__":
    unittest.main()
