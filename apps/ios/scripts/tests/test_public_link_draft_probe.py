"""Only fixed comparison booleans and semantic stages may leave the fixture."""
import copy
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from password_probe_ci import CREATE_MODES, TESTS, validate_draft_trace


class PublicLinkDraftProbeTests(unittest.TestCase):
    def fixture(self):
        return {"schema": 1, "marker": "RaiunPublicLinkDraftProbe-v1", "synthetic": True,
                "maximumEvents": 32, "atEventLimit": False, "events": [
                    {"stage": "appeared", "comparison": {"nameMatchesExpected": False, "passwordMatchesExpected": False}},
                    {"stage": "createRequested", "comparison": {"nameMatchesExpected": True, "passwordMatchesExpected": False}}]}

    def test_mismatch_is_retained_and_observed_mode_selects_the_original_case(self):
        payload = self.fixture()
        self.assertIs(validate_draft_trace(payload), payload)
        self.assertFalse(payload["events"][-1]["comparison"]["passwordMatchesExpected"])
        self.assertEqual(TESTS["create-observe"], TESTS["create"])
        self.assertTrue({"create", "create-observe"}.issubset(CREATE_MODES))

    def test_text_lengths_unknown_stages_nonbooleans_duplicates_and_bounds_are_refused(self):
        for key, value in (("password", "not admitted"), ("length", 17), ("prefix", "not admitted"),
                           ("hash", "not admitted"), ("clipboard", "not admitted")):
            payload = self.fixture()
            payload["events"][0]["comparison"][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                validate_draft_trace(payload)
        mutations = []
        payload = self.fixture()
        payload["events"][0]["comparison"]["nameMatchesExpected"] = 1
        mutations.append(payload)
        payload = self.fixture()
        payload["events"][0]["stage"] = "arbitrary"
        mutations.append(payload)
        payload = self.fixture()
        payload["events"].append(copy.deepcopy(payload["events"][0]))
        mutations.append(payload)
        payload = self.fixture()
        payload["events"] *= 17
        mutations.append(payload)
        for payload in mutations:
            with self.subTest(payload=payload), self.assertRaises(ValueError):
                validate_draft_trace(payload)


if __name__ == "__main__":
    unittest.main()
