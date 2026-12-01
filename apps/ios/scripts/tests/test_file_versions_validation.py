"""Keep focused native validation complete without expanding modes or budgets."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import file_versions_hosted_ci as validation


class FileVersionsValidationTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="raiun-versions-validation-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        for suite in validation.SUITES:
            self.source("AppTests", suite, ["testFirst", "testSecond"])

    def source(self, folder, suite, methods):
        path = self.root / folder / (suite + ".swift")
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("\n".join("  func " + method + "() {}" for method in methods))

    def test_hosted_mode_requires_no_UI_file_and_screen_discovers_every_method(self):
        hosted = validation.selected_cases(self.root, "hosted")
        self.assertEqual(list(hosted), ["hosted-tests"])
        self.assertEqual(len(hosted["hosted-tests"]["expected"]), 4)
        methods = ["testFunctional", "testStrictAccessibility", "testLaterAddedBoundary"]
        self.source("UITests", validation.SCREEN_SUITE, methods)
        selected = validation.selected_cases(self.root, "screen")
        self.assertEqual(selected["hosted-tests"], hosted["hosted-tests"])
        self.assertEqual(selected["screen-tests"]["selectors"], [
            "RaiunUITests/FileVersionsJourneyTests/" + method for method in methods])
        self.assertEqual(selected["screen-tests"]["expected"], [
            "RaiunUITests.FileVersionsJourneyTests " + method for method in methods])

    def test_missing_duplicate_or_empty_screen_methods_and_unknown_mode_are_refused(self):
        with self.assertRaises(FileNotFoundError):
            validation.selected_cases(self.root, "screen")
        for methods in [[], ["testSame", "testSame"]]:
            self.source("UITests", validation.SCREEN_SUITE, methods)
            with self.assertRaises(ValueError):
                validation.selected_cases(self.root, "screen")
        with self.assertRaises(ValueError):
            validation.selected_cases(self.root, "all")

    def test_followup_requires_exact_four_existing_UI_cases_without_hosted_sources(self):
        methods = ["testEmptyStrictAccessibility", "testPopulatedStrictAccessibility",
                   "testSceneInactivityClearsAndDismissesHistory", "testUnavailableHistoryIsNotEmptySuccess"]
        for suite in validation.SUITES:
            (self.root / "AppTests" / (suite + ".swift")).unlink()
        self.source("UITests", validation.SCREEN_SUITE, methods + ["testEarlierFunctional"])
        selected = validation.selected_cases(self.root, "screen-followup")
        self.assertEqual(list(selected), ["screen-tests"])
        cases = ["RaiunUITests.FileVersionsJourneyTests " + method for method in methods]
        self.assertEqual(selected["screen-tests"]["expected"], cases)
        self.assertEqual(selected["screen-tests"]["selectors"], [
            "RaiunUITests/FileVersionsJourneyTests/" + method for method in methods])
        complete = "".join(self.event(case) for case in cases)
        self.assertTrue(validation.summarize_records(complete, cases)["accepted"])
        self.assertFalse(validation.summarize_records("".join(self.event(case) for case in cases[:-1]), cases)["accepted"])
        self.source("UITests", validation.SCREEN_SUITE, methods[:-1])
        with self.assertRaises(ValueError):
            validation.selected_cases(self.root, "screen-followup")

    def event(self, name, result="passed"):
        return ("Test Case '-[" + name + "]' started.\n"
                + "Test Case '-[" + name + "]' " + result + " (0.100 seconds).\n")

    def test_actions_menu_requires_both_strict_screens_and_both_existing_context_cases(self):
        methods = ["testEmptyStrictAccessibility", "testPopulatedStrictAccessibility",
                   "testListRefreshAndClosePreserveFiles", "testGridContextMenuOpensSameReadOnlyHistory"]
        for suite in validation.SUITES:
            (self.root / "AppTests" / (suite + ".swift")).unlink()
        self.source("UITests", validation.SCREEN_SUITE, methods + ["testUnselectedBoundary"])
        selected = validation.selected_cases(self.root, "actions-menu")
        self.assertEqual(list(selected), ["screen-tests"])
        cases = ["RaiunUITests.FileVersionsJourneyTests " + method for method in methods]
        self.assertEqual(selected["screen-tests"]["expected"], cases)
        complete = "".join(self.event(case) for case in cases)
        self.assertTrue(validation.summarize_records(complete, cases)["accepted"])
        for omitted in range(len(methods)):
            partial = "".join(self.event(case) for index, case in enumerate(cases) if index != omitted)
            self.assertFalse(validation.summarize_records(partial, cases)["accepted"])
            self.source("UITests", validation.SCREEN_SUITE, [method for index, method in enumerate(methods) if index != omitted])
            with self.assertRaises(ValueError):
                validation.selected_cases(self.root, "actions-menu")

    def test_missing_skipped_failed_duplicate_or_unexpected_cases_cannot_pass(self):
        cases = ["RaiunUITests.FileVersionsJourneyTests testFirst",
                 "RaiunUITests.FileVersionsJourneyTests testSecond"]
        complete = self.event(cases[0]) + self.event(cases[1])
        self.assertTrue(validation.summarize_records(complete, cases)["accepted"])
        bad = [self.event(cases[0]), complete + self.event(cases[0]),
               self.event(cases[0]) + self.event(cases[1], "skipped"),
               self.event(cases[0]) + self.event(cases[1], "failed"),
               complete + self.event("ForeignSuite testUnexpected"),
               complete + "Test Case '-[ForeignSuite testOrphan]' passed (0.100 seconds).\n"]
        for text in bad:
            self.assertFalse(validation.summarize_records(text, cases)["accepted"])
        incomplete = validation.summarize_records(
            self.event(cases[0]) + "Test Case '-[" + cases[1] + "]' started.\n", cases)
        self.assertEqual(incomplete["counts"]["incomplete"], 1)
        self.assertFalse(incomplete["accepted"])
        self.assertFalse(validation.summarize_records("", [])["accepted"])

    def test_layout_observation_selects_only_observation_and_grid_reference_and_stays_out_of_full_screen(self):
        methods = [validation.OBSERVATION_METHOD, "testGridContextMenuOpensSameReadOnlyHistory", "testRequiredAudit"]
        self.source("UITests", validation.SCREEN_SUITE, methods)
        selected = validation.selected_cases(self.root, "actions-layout-observe")
        self.assertEqual(list(selected), ["screen-tests"])
        cases = ["RaiunUITests.FileVersionsJourneyTests " + method for method in methods[:2]]
        self.assertEqual(selected["screen-tests"]["expected"], cases)
        self.assertTrue(validation.summarize_records("".join(self.event(case) for case in cases), cases)["accepted"])
        self.assertFalse(validation.summarize_records(self.event(cases[0]), cases)["accepted"])
        full = validation.selected_cases(self.root, "screen")["screen-tests"]["expected"]
        self.assertNotIn(cases[0], full)
        self.assertEqual(len(full), 2)
        self.source("UITests", validation.SCREEN_SUITE, methods[1:])
        with self.assertRaises(ValueError):
            validation.selected_cases(self.root, "actions-layout-observe")

    def test_layout_observation_requires_each_paired_capture_and_state_from_exact_case(self):
        case = "RaiunUITests.FileVersionsJourneyTests " + validation.OBSERVATION_METHOD
        entries = []
        for layout in ["list", "grid"]:
            for kind, suffix in [("native", ".png"), ("hierarchy", ".txt"), ("target-state", ".txt")]:
                name = "file-versions-actions-layout-" + layout + "-" + kind + "-synthetic"
                filename = name + suffix
                (self.root / filename).write_text("fixed synthetic capture fixture")
                entries.append({"exportedFileName": filename, "suggestedHumanReadableName": name + "_0"})
        group = {"testIdentifier": "FileVersionsJourneyTests/" + validation.OBSERVATION_METHOD + "()",
                 "attachments": entries}
        manifest = self.root / "manifest.json"
        manifest.write_text(json.dumps([group]))
        self.assertEqual(len(validation.screen_evidence(self.root, [case])), 1)
        for removed in range(len(entries)):
            group["attachments"] = entries[:removed] + entries[removed + 1:]
            manifest.write_text(json.dumps([group]))
            with self.assertRaises(ValueError):
                validation.screen_evidence(self.root, [case])
        group["attachments"] = entries + entries[:1]
        manifest.write_text(json.dumps([group]))
        with self.assertRaises(ValueError):
            validation.screen_evidence(self.root, [case])
        group["attachments"] = entries
        group["testIdentifier"] = "FileVersionsJourneyTests/testOther()"
        manifest.write_text(json.dumps([group]))
        with self.assertRaises(ValueError):
            validation.screen_evidence(self.root, [case])

    def test_allowance_and_runner_recovery_fail_even_when_terminals_say_passed(self):
        case = "RaiunAppTests.AccountFileVersionsTests testCurrent"
        for failure in ["exceeded execution time allowance",
                        "Restarting after unexpected exit, crash, or test timeout"]:
            self.assertFalse(validation.summarize_records(self.event(case) + failure, [case])["accepted"])

    def test_phase_budget_keeps_work_evidence_cleanup_reserves_and_600_second_ceiling(self):
        self.assertEqual(validation.phase_budget("screen-tests", 91)["timeout_seconds"], 1)
        self.assertIsNone(validation.phase_budget("screen-tests", 90)["timeout_seconds"])
        self.assertEqual(validation.phase_budget("export-screen", 61)["timeout_seconds"], 1)
        self.assertIsNone(validation.phase_budget("export-screen", 60)["timeout_seconds"])
        for name in ["simulator-shutdown", "simulator-delete"]:
            self.assertEqual(validation.phase_budget(name, 30, 30)["timeout_seconds"], 30)
        self.assertEqual(validation.phase_budget("screen-tests", 1380, 900)["timeout_seconds"], 600)
        self.assertIsNone(validation.phase_budget("screen-tests", -1)["timeout_seconds"])
        self.assertIsNone(validation.phase_budget("screen-tests", 1380, 0)["timeout_seconds"])

    def test_each_screen_case_requires_its_own_exported_png_and_hierarchy(self):
        cases = ["RaiunUITests.FileVersionsJourneyTests testFirst",
                 "RaiunUITests.FileVersionsJourneyTests testSecond"]
        groups = []
        for index, case in enumerate(cases):
            png, ax = str(index) + ".png", str(index) + ".txt"
            (self.root / png).write_bytes(b"synthetic export")
            (self.root / ax).write_text("synthetic native hierarchy")
            groups.append({"testIdentifier": case.removeprefix("RaiunUITests.").replace(" ", "/") + "()",
                           "attachments": [{"exportedFileName": png},
                                           {"exportedFileName": ax, "suggestedHumanReadableName": "capture-hierarchy"}]})
        manifest = self.root / "manifest.json"
        manifest.write_text(json.dumps(groups))
        self.assertEqual(len(validation.screen_evidence(self.root, cases)), 2)
        (self.root / "1.txt").unlink()
        with self.assertRaises(ValueError):
            validation.screen_evidence(self.root, cases)
        groups[1]["attachments"][1]["exportedFileName"] = "../0.txt"
        manifest.write_text(json.dumps(groups))
        with self.assertRaises(ValueError):
            validation.screen_evidence(self.root, cases)


if __name__ == "__main__":
    unittest.main()
