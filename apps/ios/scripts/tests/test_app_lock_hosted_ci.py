"""Focused adapter validation must not accept absent cases or shipped test hooks."""
from pathlib import Path
import json
import io
import os
import plistlib
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import app_lock_hosted_ci as runner


class AppLockHostedCITests(unittest.TestCase):
    def cover_line(self, reason="admitted", phase="ready", flags=None, stage="none"):
        flags = flags if flags is not None else ["1"] * len(runner.COVER_FACTS)
        return ("2026-12-04 00:00:00 Default Raiun[123:456] [" + runner.COVER_SUBSYSTEM + ":"
                + runner.COVER_CATEGORY + "] " + runner.COVER_MARKER + " reason=" + reason
                + " stage=" + stage + " phase=" + phase + " flags=" + ",".join(flags) + "\n")

    def test_unavailable_stages_are_distinct_bounded_and_required_only_for_that_reason(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "cover.log"
            valid = self.cover_line() + self.cover_line("modal-unavailable", stage="leaf-attachment")
            changed = self.cover_line("modal-unavailable", stage="leaf-visibility")
            path.write_text(valid + changed)
            rows = runner.validate_cover_observations(path)["events"]
            self.assertEqual([row["stage"] for row in rows], [None, "leaf-attachment", "leaf-visibility"])
            full = self.cover_line() + "".join(self.cover_line("modal-unavailable", stage=s)
                                             for s in sorted(runner.COVER_STAGES - {"none"}))
            full += "".join(self.cover_line(reason) for reason in
                            ("window-owner", "epoch-changed", "scene-inactive", "readiness", "retirement"))
            path.write_text(full)
            self.assertEqual(len(runner.validate_cover_observations(path)["events"]), 16)
            for text in (valid + changed * 2, full + self.cover_line("modal-pending"),
                         self.cover_line() + self.cover_line("modal-unavailable"),
                         self.cover_line(stage="leaf-bounds"), valid.replace("leaf-attachment", "unknown"),
                         valid.replace("-v2", "-v1")):
                path.write_text(text)
                with self.assertRaises(ValueError):
                    runner.validate_cover_observations(path)

    def test_cover_observation_uses_actual_bounded_file_and_preserves_false_facts(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "cover.log"
            flags = ["1"] * len(runner.COVER_FACTS)
            flags[runner.COVER_FACTS.index("root_full_frame")] = "0"
            path.write_text("Timestamp Ty Process Message\n" + self.cover_line()
                            + self.cover_line("partial-root", flags=flags))
            result = runner.validate_cover_observations(path)
            self.assertEqual([e["reason"] for e in result["events"]], ["admitted", "partial-root"])
            self.assertTrue(result["events"][0]["facts"]["root_full_frame"])
            self.assertFalse(result["events"][1]["facts"]["root_full_frame"])
            original = path.read_bytes()
            path.unlink()
            target = Path(temporary) / "other.log"
            target.write_bytes(original)
            path.symlink_to(target)
            with self.assertRaises(OSError):
                runner.validate_cover_observations(path)
            path.unlink()
            os.link(target, path)
            with self.assertRaises(ValueError):
                runner.validate_cover_observations(path)

    def test_cover_observation_refuses_missing_unknown_duplicate_or_unsafe_payload(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "cover.log"
            valid = self.cover_line()
            variants = ["", "no notice", self.cover_line("partial-root"), valid * 2,
                        valid + self.cover_line("unknown"), valid.replace("phase=ready", "phase=unknown"),
                        valid.replace("flags=1,", "flags=2,"), valid.replace(" flags=", " extra=data flags="),
                        valid.replace(runner.COVER_SUBSYSTEM, "other.subsystem"),
                        valid + self.cover_line("partial-root", flags=["1"]),
                        valid + ("x" * 65_536)]
            for text in variants:
                path.write_text(text)
                with self.assertRaises(ValueError):
                    runner.validate_cover_observations(path)

    def test_cover_option_refuses_non_ui_before_runner_effects_and_keeps_evidence_reserve(self):
        for mode in ("adapters", "services", "release"):
            with patch.object(sys, "argv", ["runner", "--mode", mode, "--observe-cover"]), patch("sys.stderr", io.StringIO()):
                with self.assertRaises(SystemExit) as error:
                    runner.main()
                self.assertEqual(error.exception.code, 2)
        self.assertEqual(runner.phase_budget("export-cover-observation", 90, 30)["timeout_seconds"], 30)
        self.assertIsNone(runner.phase_budget("export-cover-observation", 60, 30)["timeout_seconds"])

    def test_ui_selection_refuses_drift_and_requires_exact_ui_target(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "UITests").mkdir()
            file = root / "UITests/AppLockJourneyTests.swift"
            original = "final class AppLockJourneyTests: XCTestCase {\n" + "".join(
                "  func " + method + "() throws {}\n" for method in runner.UI_STAGES) + "}\n"
            file.write_text(original)
            selectors, expected = runner.selected_cases(root, "ui")
            self.assertEqual(selectors, ["RaiunUITests/AppLockJourneyTests/" + m for m in runner.UI_STAGES])
            log = "".join("Test Case '-[" + case + "]' started.\nTest Case '-[" + case + "]' passed (1.0 seconds).\n"
                          for case in expected)
            self.assertTrue(runner.summarize_records(log, expected)["accepted"])
            for changed in (log.replace("passed", "skipped", 1), log + "Restarting after unexpected exit, crash, or test timeout",
                            log + log, log.replace("passed", "failed", 1)):
                self.assertFalse(runner.summarize_records(changed, expected)["accepted"])
            first = next(iter(runner.UI_STAGES))
            for changed in (original.replace(first, "testRenamed"), original.replace("XCTestCase", "OtherBase"),
                            original + "  func testUnexpected() {}\n", original + "  func " + first + "() {}\n"):
                file.write_text(changed)
                with self.assertRaises(ValueError):
                    runner.selected_cases(root, "ui")

    def test_ui_platform_admission_keeps_hosted_modes_on_their_original_runtime(self):
        developer = "/Applications/Xcode_27.2.app/Contents/Developer"
        self.assertEqual(runner.validation_target("ui", "Xcode 27.2\nBuild", "arm64", runner.UI_REF, developer),
                         {"runtime": "27.2", "device": "iPhone SE (3rd generation)"})
        for xcode, arch, ref, directory in [("Xcode 16.4", "arm64", runner.UI_REF, developer),
                                           ("Xcode 27.2", "x86_64", runner.UI_REF, developer),
                                           ("Xcode 27.2", "arm64", runner.HOSTED_REF, developer),
                                           ("Xcode 27.2", "arm64", runner.UI_REF, "/wrong")]:
            with self.assertRaises(ValueError):
                runner.validation_target("ui", xcode, arch, ref, directory)
        for mode in ("adapters", "services", "release"):
            for ref in (runner.HOSTED_REF, runner.UI_REF):
                self.assertEqual(runner.validation_target(mode, "Xcode 16.4", "x86_64", ref, "/unused"),
                                 {"runtime": "18.5", "device": "iPhone 16 Pro"})
            with self.assertRaises(ValueError):
                runner.validation_target(mode, "Xcode 27.2", "arm64", runner.UI_REF, developer)

    def ui_export(self, directory):
        rows, index = [], 0
        for method, stages in runner.UI_STAGES.items():
            row = {"testIdentifier": "AppLockJourneyTests/" + method + "()",
                   "testIdentifierURL": "test://com.apple.xcode/Raiun/RaiunUITests/AppLockJourneyTests/" + method,
                   "attachments": []}
            for stage in stages:
                for suffix, extension, content in [("synthetic", "png", b"\x89PNG\r\n\x1a\nfixture"),
                                                    ("hierarchy-synthetic", "txt", b"Application synthetic hierarchy")]:
                    index += 1
                    name = str(index) + "." + extension
                    (directory / name).write_bytes(content)
                    row["attachments"].append({"exportedFileName": name, "suggestedHumanReadableName":
                        "app-lock-" + stage + "-" + suffix + "_0_00000000-0000-0000-0000-000000000000." + extension})
            rows.append(row)
        (directory / "manifest.json").write_text(json.dumps(rows))
        return rows

    def test_ui_capture_pairs_must_belong_to_the_exact_case_and_target(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            rows = self.ui_export(directory)
            self.assertEqual(runner.validate_ui_captures(directory)["required_pairs"], 13)
            original = json.dumps(rows)
            variants = []
            changed = json.loads(original)
            changed[0]["testIdentifierURL"] = changed[0]["testIdentifierURL"].replace("RaiunUITests", "RaiunAppTests")
            variants.append(changed)
            changed = json.loads(original)
            changed[0]["attachments"], changed[1]["attachments"] = changed[1]["attachments"], changed[0]["attachments"]
            variants.append(changed)
            changed = json.loads(original)
            changed[0]["attachments"].pop()
            variants.append(changed)
            changed = json.loads(original)
            changed[0]["attachments"].append(changed[0]["attachments"][0])
            variants.append(changed)
            changed = json.loads(original)
            changed[0]["testIdentifier"] = 5
            variants.append(changed)
            variants.extend([rows + [rows[0]], [rows[0]] * 5])
            for changed in variants:
                (directory / "manifest.json").write_text(json.dumps(changed))
                with self.assertRaises(ValueError):
                    runner.validate_ui_captures(directory)

    def test_ui_evidence_refuses_escape_empty_nonregular_and_oversized_files(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            rows = self.ui_export(directory)
            first = directory / rows[0]["attachments"][0]["exportedFileName"]
            original = first.read_bytes()
            for content in (b"", b"not a native PNG"):
                first.write_bytes(content)
                with self.assertRaises(ValueError):
                    runner.validate_ui_captures(directory)
            with first.open("wb") as file:
                file.truncate(16_777_217)
            with self.assertRaises(ValueError):
                runner.validate_ui_captures(directory)
            first.unlink()
            target = directory / "other.png"
            target.write_bytes(original)
            first.symlink_to(target)
            with self.assertRaises((OSError, ValueError)):
                runner.validate_ui_captures(directory)
            first.unlink()
            os.link(target, first)
            with self.assertRaises(ValueError):
                runner.validate_ui_captures(directory)
            first.unlink()
            os.mkfifo(first)
            with self.assertRaises(ValueError):
                runner.validate_ui_captures(directory)
            first.unlink()
            first.write_bytes(original)
            rows[0]["attachments"][0]["exportedFileName"] = "../other.png"
            (directory / "manifest.json").write_text(json.dumps(rows))
            with self.assertRaises(ValueError):
                runner.validate_ui_captures(directory)

    def test_ui_fixture_tokens_are_positive_in_debug_and_absent_from_release(self):
        with tempfile.TemporaryDirectory() as temporary:
            bundle = Path(temporary)
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"NSFaceIDUsageDescription": runner.FACE_ID_REASON}))
            tokens = runner.ADAPTER_MARKERS + (runner.CONTROLLER_MARKER,) + runner.UI_MARKERS
            for missing in tokens:
                (bundle / "Raiun").write_bytes(b"\n".join(token for token in tokens if token != missing))
                with self.assertRaises(ValueError):
                    runner.inspect_adapters(bundle, debug=True, mode="ui")
            (bundle / "Raiun").write_bytes(b"\n".join(tokens))
            runner.inspect_adapters(bundle, debug=True, mode="ui")
            for token in runner.UI_MARKERS:
                (bundle / "Raiun").write_bytes(token)
                with self.assertRaises(ValueError):
                    runner.inspect_adapters(bundle, debug=False, mode="release")

    def test_missing_duplicate_skipped_failed_and_recovered_cases_are_refused(self):
        expected = ["RaiunAppTests.AppLockPreferencesTests testRoundTrip"]
        start = "Test Case '-[" + expected[0] + "]' started.\n"
        passed = start + "Test Case '-[" + expected[0] + "]' passed (0.001 seconds).\n"
        self.assertTrue(runner.summarize_records(passed, expected)["accepted"])
        for text in ["", start, passed * 2, passed.replace("passed", "failed"), passed.replace("passed", "skipped"),
                     passed + "exceeded execution time allowance",
                     passed + "Restarting after unexpected exit, crash, or test timeout"]:
            self.assertFalse(runner.summarize_records(text, expected)["accepted"])
        self.assertFalse(runner.summarize_records(passed, expected * 2)["accepted"])

    def test_budget_refuses_work_at_reserve_but_keeps_owned_cleanup(self):
        self.assertIsNone(runner.phase_budget("hosted-tests", 90)["timeout_seconds"])
        self.assertEqual(runner.phase_budget("hosted-tests", 100)["timeout_seconds"], 10)
        self.assertEqual(runner.phase_budget("export-hosted", 90)["timeout_seconds"], 30)
        self.assertEqual(runner.phase_budget("simulator-delete", 30, 30)["timeout_seconds"], 30)
        self.assertIsNone(runner.phase_budget("simulator-delete", -1)["timeout_seconds"])

    def test_ui_appearance_allows_measured_se_setup_without_using_cleanup_reserve(self):
        limit = runner.UI_APPEARANCE_MAXIMUM_SECONDS
        self.assertEqual(limit, 180)
        self.assertEqual(runner.phase_budget("ui-appearance", 300, limit)["timeout_seconds"], limit)
        self.assertEqual(runner.phase_budget("ui-appearance", 200, limit)["timeout_seconds"], 110)

    def test_selection_requires_both_real_suites_and_unique_methods(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "AppTests").mkdir()
            for suite in runner.SUITES:
                (root / "AppTests" / (suite + ".swift")).write_text("  func testBoundary() throws {}\n")
            selectors, expected = runner.selected_cases(root)
            self.assertEqual(len(selectors), 2)
            self.assertEqual(len(expected), 2)
            file = root / "AppTests" / (runner.SUITES[0] + ".swift")
            file.write_text(file.read_text() * 2)
            with self.assertRaises(ValueError):
                runner.selected_cases(root)
            file.write_text("// no tests\n")
            with self.assertRaises(ValueError):
                runner.selected_cases(root)

    def test_debug_controls_and_release_absence_and_purpose_are_required(self):
        with tempfile.TemporaryDirectory() as temporary:
            bundle = Path(temporary)
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"NSFaceIDUsageDescription": runner.FACE_ID_REASON}))
            binary = bundle / "Raiun"
            binary.write_bytes(b"executable")
            runner.inspect_adapters(bundle, debug=False)
            with self.assertRaises(ValueError):
                runner.inspect_adapters(bundle, debug=True)

            companion = bundle / "Raiun.debug.dylib"
            companion.write_bytes(b"\n".join(runner.ADAPTER_MARKERS))
            runner.inspect_adapters(bundle, debug=True)
            with self.assertRaises(ValueError):
                runner.inspect_adapters(bundle, debug=False)
            companion.unlink()
            binary.write_bytes(b"\n".join(runner.ADAPTER_MARKERS))
            with self.assertRaises(ValueError):
                runner.inspect_adapters(bundle, debug=False)
            (bundle / "Info.plist").write_bytes(plistlib.dumps({}))
            with self.assertRaises(ValueError):
                runner.inspect_adapters(bundle, debug=True)

    def test_services_selects_all_hosted_suites_and_refuses_missing_or_misnamed_lock_suites(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "AppTests").mkdir()
            suites = runner.SUITES + runner.SERVICE_SUITES + ("ExistingRegressionTests",)
            for suite in suites:
                (root / "AppTests" / (suite + ".swift")).write_text(
                    "final class " + suite + ": XCTestCase {\n  func testBoundary() throws {}\n}\n")
            selectors, expected = runner.selected_cases(root, "services")
            self.assertEqual(set(selectors), {"RaiunAppTests/" + suite + "/testBoundary" for suite in suites})
            self.assertEqual(len(expected), len(suites))
            required = root / "AppTests" / (runner.SERVICE_SUITES[0] + ".swift")
            original = required.read_text()
            required.write_text(original.replace(runner.SERVICE_SUITES[0], "WrongSuite"))
            with self.assertRaises(ValueError):
                runner.selected_cases(root, "services")
            required.unlink()
            with self.assertRaises(ValueError):
                runner.selected_cases(root, "services")

    def test_only_named_physical_protection_skips_can_be_recorded_without_a_pass(self):
        physical = runner.PHYSICAL_PROTECTION_CASES[0]
        ordinary = "RaiunAppTests.AppStoreAppLockTests testBoundary"
        def event(case, state):
            return "Test Case '-[" + case + "]' started.\nTest Case '-[" + case + "]' " + state + " (0.001 seconds).\n"
        log = event(physical, "skipped") + event(ordinary, "passed")
        accepted = runner.summarize_records(log, [physical, ordinary], allowed_skips=runner.PHYSICAL_PROTECTION_CASES)
        self.assertTrue(accepted["accepted"])
        self.assertEqual(accepted["counts"]["passed"], 1)
        self.assertEqual(accepted["counts"]["skipped"], 1)
        for changed in [log.replace("passed", "skipped"), log.replace("passed", "failed"), event(ordinary, "passed"), log + event(physical, "skipped")]:
            self.assertFalse(runner.summarize_records(changed, [physical, ordinary], allowed_skips=runner.PHYSICAL_PROTECTION_CASES)["accepted"])
        self.assertFalse(runner.summarize_records(log, [physical, ordinary])["accepted"])

    def test_services_requires_positive_debug_controller_control_and_release_absence(self):
        with tempfile.TemporaryDirectory() as temporary:
            bundle = Path(temporary)
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"NSFaceIDUsageDescription": runner.FACE_ID_REASON}))
            binary = bundle / "Raiun"
            binary.write_bytes(b"\n".join(runner.ADAPTER_MARKERS))
            with self.assertRaises(ValueError):
                runner.inspect_adapters(bundle, debug=True, mode="services")
            binary.write_bytes(binary.read_bytes() + runner.CONTROLLER_MARKER)
            runner.inspect_adapters(bundle, debug=True, mode="services")
            with self.assertRaises(ValueError):
                runner.inspect_adapters(bundle, debug=False, mode="release")
            binary.write_bytes(runner.CONTROLLER_MARKER)
            with self.assertRaises(ValueError):
                runner.inspect_adapters(bundle, debug=False, mode="release")
            binary.write_bytes(b"ordinary Release code")
            runner.inspect_adapters(bundle, debug=False, mode="release")


if __name__ == "__main__":
    unittest.main()
