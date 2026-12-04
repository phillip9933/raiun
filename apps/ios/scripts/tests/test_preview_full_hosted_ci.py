import copy
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import preview_full_hosted_ci as runner

ROOT = Path(__file__).resolve().parents[2]
IMMEDIATE = "testRealImmediateDismissalWaitsForPendingPresentationAndNeverRecordsReceipt"


def trace(method=IMMEDIATE):
    reasons = ["mounted", "presentRequested", "completionEntered", "finished", "dismissalWaitEnded"]
    if method != IMMEDIATE:
        reasons.insert(3, "validationAccepted")
        reasons.insert(4, "appearanceWaitEnded")
    facts = {key: False for key in runner.BOOL_FACTS}
    facts.update(app=0, scene=0)
    events = []
    for i, reason in enumerate(reasons):
        sampled = dict(facts)
        if reason in {"mounted", "appearanceWaitEnded", "dismissalWaitEnded"}:
            sampled.update(waitKnown=True, waitCompleted=True)
        events.append({"sequence": i, "uptime": 100 + i, "reason": reason, "facts": sampled})
    return {"schema": 1, "marker": runner.MARKER, "maximumEvents": 64,
            "maximumBytes": runner.MAXIMUM_BYTES, "laterEventsMayBeMissing": True,
            "finalized": True, "atEventLimit": False, "atByteLimit": False,
            "encodingFailed": False, "events": events}


class PreviewFullHostedPolicyTests(unittest.TestCase):
    def test_only_the_exact_disposable_se_environment_is_admitted(self):
        valid = ["true", runner.BRANCH, "/Applications/Xcode_27.2.app/Contents/Developer", "arm64"]
        self.assertTrue(runner.admitted_environment(*valid))
        for i, value in enumerate(["false", "refs/heads/main", "/wrong/Xcode", "x86_64"]):
            bad = list(valid)
            bad[i] = value
            self.assertFalse(runner.admitted_environment(*bad))

    def test_complete_target_inventory_retains_native_and_physical_cases(self):
        selectors, expected = runner.selected_cases(ROOT)
        self.assertEqual(selectors, ["RaiunAppTests"])
        self.assertEqual(len(set(expected)), 201)
        self.assertEqual(sum(".LocalPreviewNativeTests " in case for case in expected), 3)
        self.assertTrue(runner.PHYSICAL_SKIPS.issubset(expected))

    def test_missing_or_duplicate_inventory_is_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "AppTests").mkdir()
            (root / "AppTests/Test.swift").write_text(
                "class Example: XCTestCase {\n func testOnly() {}\n}")
            with self.assertRaises(ValueError):
                runner.selected_cases(root)

    def test_order_comparison_preserves_changed_or_missing_preceding_context(self):
        import hashlib
        starts = ["prior" + str(i) for i in range(112)] + [runner.TARGET, "tail"]
        full = hashlib.sha256(("\n".join(starts) + "\n").encode()).hexdigest()
        prior = hashlib.sha256(("\n".join(starts[:112]) + "\n").encode()).hexdigest()
        with mock.patch.object(runner, "BASELINE_FULL_ORDER", full), mock.patch.object(
                runner, "BASELINE_PRIOR_ORDER", prior):
            evidence = runner.order_evidence(starts)
            self.assertTrue(evidence["matches_observed_baseline_order"])
            self.assertEqual(evidence["target_index_zero_based"], 112)
            self.assertEqual(evidence["target_index_one_based"], 113)
            for changed in [starts[1:], list(reversed(starts)), starts + [runner.TARGET]]:
                self.assertFalse(runner.order_evidence(changed)["matches_observed_baseline_order"])
                self.assertIsNotNone(runner.order_evidence(changed)["limitation"])

    def test_exact_complete_records_pass_and_every_failure_remains_failure(self):
        _, expected = runner.selected_cases(ROOT)
        lines = []
        for case in expected:
            lines += ["Test Case '-[" + case + "]' started.",
                      "Test Case '-[" + case + "]' " + ("skipped" if case in runner.PHYSICAL_SKIPS else "passed") + " (0.1 seconds)."]
        valid = "\n".join(lines)
        self.assertTrue(runner.summarize_records(valid, expected)["accepted"])
        for bad in ["\n".join(lines[:-1]), valid + "\n" + lines[0],
                    valid.replace("passed", "failed", 1), valid.replace("passed", "skipped", 1),
                    valid + "\nexceeded execution time allowance",
                    valid + "\nRestarting after unexpected exit, crash, or test timeout"]:
            self.assertFalse(runner.summarize_records(bad, expected)["accepted"])

    def test_budget_reserves_evidence_without_extending_case_or_phase_limits(self):
        self.assertIsNone(runner.phase_budget("build", 89)["timeout_seconds"])
        self.assertEqual(runner.phase_budget("build", 1000, 900)["timeout_seconds"], 600)
        self.assertEqual(runner.phase_budget("export-preview", 100, 90)["timeout_seconds"], 40)
        self.assertEqual(runner.phase_budget("simulator-delete", 100, 30)["timeout_seconds"], 30)

    def test_trace_preserves_repeated_callback_order(self):
        data = trace()
        repeated = copy.deepcopy(data["events"][0])
        data["events"].insert(1, repeated)
        for i, event in enumerate(data["events"]):
            event["sequence"] = i
            event["uptime"] = 100 + i
        result = runner.validate_trace(json.dumps(data).encode(), IMMEDIATE)
        self.assertEqual(result["reasons"][:2], ["mounted", "mounted"])

    def test_missing_callback_can_be_truthful_evidence_for_an_original_failure(self):
        data = trace()
        data["events"] = [e for e in data["events"] if e["reason"] not in {"completionEntered", "finished"}]
        for i, event in enumerate(data["events"]):
            event["sequence"] = i
        result = runner.validate_trace(json.dumps(data).encode(), IMMEDIATE)
        self.assertFalse(result["completion_observed"])
        self.assertFalse(result["finished_observed"])

    def test_caps_finalization_privacy_fields_and_bad_values_are_refused(self):
        for key in ["atEventLimit", "atByteLimit", "encodingFailed"]:
            data = trace()
            data[key] = True
            with self.assertRaises(ValueError):
                runner.validate_trace(json.dumps(data).encode(), IMMEDIATE)
        data = trace()
        variants = []
        for change in [lambda d: d.update(finalized=False),
                       lambda d: d.update(schema=True),
                       lambda d: d["events"][0]["facts"].update(filename="forbidden"),
                       lambda d: d["events"][0].update(uptime=float("nan")),
                       lambda d: d["events"][0]["facts"].update(key="true"),
                       lambda d: d["events"][0].update(sequence=9)]:
            value = copy.deepcopy(data)
            change(value)
            variants.append(json.dumps(value).encode())
        variants.extend([b"x" * (runner.MAXIMUM_BYTES + 1), b'{"schema":1,"schema":1}'])
        for value in variants:
            with self.assertRaises((ValueError, UnicodeError)):
                runner.validate_trace(value, IMMEDIATE)

    def test_manifest_requires_each_exact_native_case_and_safe_regular_trace(self):
        _, expected = runner.selected_cases(ROOT)
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            groups = []
            for i, case in enumerate(c for c in expected if ".LocalPreviewNativeTests " in c):
                identity = case.split(".", 1)[1].replace(" ", "/")
                method = case.split(" ")[1]
                filename = str(i) + ".txt"
                (root / filename).write_text(json.dumps(trace(method)))
                groups.append({"testIdentifier": identity + "()",
                               "testIdentifierURL": "test://com.apple.xcode/Raiun/RaiunAppTests/" + identity,
                               "attachments": [{"suggestedHumanReadableName": runner.TRACE_NAME + "_0.txt",
                                                "exportedFileName": filename}]})
            manifest = root / "manifest.json"
            manifest.write_text(json.dumps(groups))
            self.assertEqual(len(runner.validate_attachments(root, expected, passed_cases=expected)), 3)
            missing = json.loads((root / "0.txt").read_text())
            missing["events"] = [e for e in missing["events"] if e["reason"] != "completionEntered"]
            for i, event in enumerate(missing["events"]):
                event["sequence"] = i
            original = (root / "0.txt").read_text()
            (root / "0.txt").write_text(json.dumps(missing))
            with self.assertRaises(ValueError):
                runner.validate_attachments(root, expected, passed_cases=expected)
            (root / "0.txt").write_text(original)
            for bad in [groups[:-1], groups + groups[:1]]:
                manifest.write_text(json.dumps(bad))
                with self.assertRaises(ValueError):
                    runner.validate_attachments(root, expected)
            wrong = copy.deepcopy(groups)
            wrong[0]["testIdentifierURL"] = "test://wrong-target"
            manifest.write_text(json.dumps(wrong))
            with self.assertRaises(ValueError):
                runner.validate_attachments(root, expected)
            manifest.write_text(json.dumps(groups))
            first = root / "0.txt"
            first.unlink()
            first.symlink_to(root / "1.txt")
            with self.assertRaises(ValueError):
                runner.validate_attachments(root, expected)
            first.unlink()
            first.write_text(json.dumps(trace()))
            groups[0]["attachments"][0]["exportedFileName"] = "../0.txt"
            manifest.write_text(json.dumps(groups))
            with self.assertRaises(ValueError):
                runner.validate_attachments(root, expected)


if __name__ == "__main__":
    unittest.main()
