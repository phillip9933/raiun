"""Admission regressions for numeric-only password diagnostic evidence."""
import copy
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import password_probe_ci


class PasswordLayoutTraceTests(unittest.TestCase):
    def fixture(self, version=2):
        event = {"sequence": 0, "observedUptime": 1.0, "recordedUptime": 1.1,
                 "reason": "keyboardDidChange", "focus": 2, "frames": {}, "safeAreas": {}}
        if version == 2:
            event["nativeScroll"] = {"status": 1}
        return {"marker": "RaiunPasswordLayoutProbe-v" + str(version), "schema": version,
                "synthetic": True, "maximumEvents": 256, "atEventLimit": False,
                "layoutDeliveryLimitReached": False, "checkpoint": "keyboardDidChange",
                "persistedAtUptime": 1.1, "trailingLayoutMayBeMissing": True, "events": [event]}

    def measured(self):
        return {"status": 0, "scrollBounds": [0, -56, 402, 802],
                "scrollWindowFrame": [0, 72, 402, 802], "contentSize": [402, 950],
                "contentOffset": [0, -56], "contentInset": [0, 0, 0, 0],
                "adjustedContentInset": [56, 0, 335, 0],
                "fieldWindowFrame": [40, 554, 322, 21],
                "keyboardGuideWindowFrame": [0, 539, 402, 335]}

    def test_legacy_and_complete_native_samples_are_admitted(self):
        password_probe_ci.validate_layout_trace(self.fixture(version=1))
        for status in [1, 2, 3]:
            payload = self.fixture()
            payload["events"][0]["nativeScroll"] = {"status": status}
            password_probe_ci.validate_layout_trace(payload)
        payload = self.fixture()
        payload["events"][0]["nativeScroll"] = self.measured()
        self.assertIs(password_probe_ci.validate_layout_trace(payload), payload)

    def test_native_text_unknown_fields_and_partial_samples_are_rejected(self):
        cases = []
        for forbidden in ["text", "password", "placeholder", "selection", "className"]:
            sample = self.measured()
            sample[forbidden] = "not admitted"
            cases.append(sample)
        missing = self.measured()
        del missing["contentOffset"]
        cases.extend([missing, {"status": 0}, {"status": 1, "contentOffset": [0, 0]},
                      {"status": True}, {"status": 4}])
        for sample in cases:
            with self.subTest(sample=sample):
                payload = self.fixture()
                payload["events"][0]["nativeScroll"] = sample
                with self.assertRaises(ValueError):
                    password_probe_ci.validate_layout_trace(payload)

    def test_nonfinite_boolean_wrong_shape_and_negative_extents_are_rejected(self):
        for key, values in [("contentOffset", [float("nan"), 0]),
                            ("contentInset", [0, 0, float("inf"), 0]),
                            ("contentSize", [True, 10]), ("contentOffset", [0]),
                            ("scrollBounds", [0, 0, 402, -1]),
                            ("contentSize", [402, -1])]:
            with self.subTest(key=key, values=values):
                payload = self.fixture()
                sample = self.measured()
                sample[key] = values
                payload["events"][0]["nativeScroll"] = sample
                with self.assertRaises(ValueError):
                    password_probe_ci.validate_layout_trace(payload)

    def test_schema_pair_and_required_native_observation_are_strict(self):
        missing = self.fixture()
        del missing["events"][0]["nativeScroll"]
        mixed = self.fixture(version=1)
        mixed["events"][0]["nativeScroll"] = {"status": 1}
        wrong_marker = self.fixture()
        wrong_marker["marker"] = "RaiunPasswordLayoutProbe-v1"
        wrong_schema = self.fixture()
        wrong_schema["schema"] = True
        for payload in [missing, mixed, wrong_marker, wrong_schema]:
            with self.subTest(payload=copy.deepcopy(payload)):
                with self.assertRaises(ValueError):
                    password_probe_ci.validate_layout_trace(payload)


if __name__ == "__main__":
    unittest.main()
