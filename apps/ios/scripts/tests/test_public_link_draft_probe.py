"""Only fixed comparison booleans and semantic stages may leave the fixture."""
import copy
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from password_probe_ci import CREATE_MODES, TESTS, validate_draft_trace


class PublicLinkDraftProbeTests(unittest.TestCase):
    def fixture(self):
        return {"schema": 2, "marker": "RaiunPublicLinkDraftProbe-v1", "synthetic": True,
                "maximumEvents": 32, "atEventLimit": False, "events": [
                    {"stage": "appeared", "comparison": {"nameMatchesExpected": False, "passwordMatchesExpected": False, "passwordIsEmpty": True}},
                    {"stage": "createRequested", "comparison": {"nameMatchesExpected": True, "passwordMatchesExpected": False, "passwordIsEmpty": False}}]}

    def test_mismatch_is_retained_and_observed_mode_selects_the_original_case(self):
        payload = self.fixture()
        self.assertIs(validate_draft_trace(payload), payload)
        self.assertFalse(payload["events"][-1]["comparison"]["passwordMatchesExpected"])
        self.assertFalse(payload["events"][-1]["comparison"]["passwordIsEmpty"])
        self.assertEqual(TESTS["create-observe"], TESTS["create"])
        self.assertTrue({"create", "create-observe"}.issubset(CREATE_MODES))

    def test_empty_to_nonempty_mismatch_is_retained_and_only_identical_triples_deduplicate(self):
        payload = self.fixture()
        bits = {"nameMatchesExpected": True, "passwordMatchesExpected": False, "passwordIsEmpty": True}
        payload["events"] = [{"stage": "bindingComparisonChanged", "comparison": bits},
                             {"stage": "bindingComparisonChanged", "comparison": {**bits, "passwordIsEmpty": False}}]
        self.assertIs(validate_draft_trace(payload), payload)
        payload["events"].append(copy.deepcopy(payload["events"][-1]))
        with self.assertRaises(ValueError):
            validate_draft_trace(payload)

    def test_emptiness_is_required_boolean_and_old_two_bit_schema_is_refused(self):
        for invalid in [None, 0, 1, "false", [], {}]:
            payload = self.fixture()
            payload["events"][0]["comparison"]["passwordIsEmpty"] = invalid
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                validate_draft_trace(payload)
        payload = self.fixture()
        del payload["events"][0]["comparison"]["passwordIsEmpty"]
        with self.assertRaises(ValueError):
            validate_draft_trace(payload)
        payload = self.fixture()
        payload["schema"] = 1
        with self.assertRaises(ValueError):
            validate_draft_trace(payload)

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
