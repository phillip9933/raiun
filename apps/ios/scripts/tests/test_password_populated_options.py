"""Populated native observation needs its own captures and must not submit a draft."""
import copy
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import password_probe_ci as probe


class PopulatedPasswordOptionsTests(unittest.TestCase):
    def test_populated_selection_requires_its_own_before_after_images_and_hierarchies(self):
        mode = "populated-options"
        self.assertNotIn(mode, probe.CREATE_MODES)
        self.assertEqual(probe.TESTS[mode],
                         "RaiunUITests/PasswordFieldProbeTests/testPopulatedPasswordNativeOptionsWithoutSubmission")
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            directory = root / "screenshots" / probe.RESULT_STEMS[mode]
            directory.mkdir(parents=True)
            attachments = []
            for stage in ["populated-before-field-tap", "populated-after-field-tap"]:
                for suffix, extension in [("native-synthetic", ".png"), ("hierarchy-synthetic", ".txt")]:
                    prefix = "password-field-" + stage + "-" + suffix
                    filename = prefix + extension
                    (directory / filename).write_bytes(b"synthetic attachment inventory fixture")
                    attachments.append({"suggestedHumanReadableName": prefix + "_0" + extension,
                                        "exportedFileName": filename})
            manifest = [{"testIdentifier": probe.TESTS[mode].split("/", 1)[1] + "()",
                         "attachments": attachments}]
            path = directory / "manifest.json"
            path.write_text(json.dumps(manifest))
            self.assertEqual(probe.native_capture_inventory(root, mode)["missing"], [])
            missing = attachments.pop()
            path.write_text(json.dumps(manifest))
            self.assertEqual(len(probe.native_capture_inventory(root, mode)["missing"]), 1)
            attachments.append(missing)
            manifest[0]["testIdentifier"] = probe.TESTS["options"].split("/", 1)[1] + "()"
            path.write_text(json.dumps(manifest))
            self.assertEqual(len(probe.native_capture_inventory(root, mode)["missing"]), 4)

    def test_matching_and_mismatching_password_bits_are_observations_but_submission_is_refused(self):
        payload = {"schema": 2, "marker": "RaiunPublicLinkDraftProbe-v1", "synthetic": True,
                   "maximumEvents": 32, "atEventLimit": False,
                   "events": [{"stage": "nameSubmitted", "comparison": {
                       "nameMatchesExpected": True, "passwordMatchesExpected": False, "passwordIsEmpty": True}}]}
        self.assertIs(probe.validate_populated_draft_trace(payload), payload)
        matching = copy.deepcopy(payload)
        matching["events"].append({"stage": "bindingComparisonChanged", "comparison": {
            "nameMatchesExpected": True, "passwordMatchesExpected": True, "passwordIsEmpty": False}})
        probe.validate_populated_draft_trace(matching)
        for stage in ["passwordSubmitted", "createRequested", "draftPrepared"]:
            forbidden = copy.deepcopy(matching)
            forbidden["events"].append({"stage": stage, "comparison": {
                "nameMatchesExpected": True, "passwordMatchesExpected": True, "passwordIsEmpty": False}})
            with self.subTest(stage=stage), self.assertRaises(ValueError):
                probe.validate_populated_draft_trace(forbidden)
        payload["events"][0]["comparison"]["nameMatchesExpected"] = False
        with self.assertRaises(ValueError):
            probe.validate_populated_draft_trace(payload)


if __name__ == "__main__":
    unittest.main()
