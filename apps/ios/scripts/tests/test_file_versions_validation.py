"""Keep focused native validation complete without expanding modes or budgets."""
import json
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import file_versions_hosted_ci as validation


class FileVersionsValidationTests(unittest.TestCase):
    def test_maximum_text_branch_accepts_only_its_diagnostic_on_github(self):
        original = "refs/heads/work/ios-version-history-core-20261201"
        diagnostic = "refs/heads/work/ios-file-actions-maximum-text-20261203"
        maximum = validation.MAXIMUM_TEXT_MODE
        validation.validate_runner("actions-menu", "true", original)
        validation.validate_runner(maximum, "true", diagnostic)
        for mode, actions, ref in [
            ("actions-menu", "true", diagnostic),
            (maximum, "false", diagnostic),
            (maximum, "true", "refs/heads/main"),
        ]:
            with self.subTest(mode=mode, actions=actions, ref=ref), self.assertRaises(SystemExit):
                validation.validate_runner(mode, actions, ref)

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
        self.assertEqual(len(hosted["hosted-tests"]["expected"]), 6)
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

    def test_maximum_text_selects_only_two_unchanged_strict_cases(self):
        methods = ["testEmptyStrictAccessibility", "testPopulatedStrictAccessibility"]
        for suite in validation.SUITES:
            (self.root / "AppTests" / (suite + ".swift")).unlink()
        self.source("UITests", validation.SCREEN_SUITE, methods + ["testOrdinaryControls"])
        selected = validation.selected_cases(self.root, "actions-maximum-text")
        self.assertEqual(list(selected), ["screen-tests"])
        cases = ["RaiunUITests.FileVersionsJourneyTests " + method for method in methods]
        self.assertEqual(selected["screen-tests"]["expected"], cases)
        self.assertEqual(selected["screen-tests"]["selectors"], [
            "RaiunUITests/FileVersionsJourneyTests/" + method for method in methods])
        self.assertTrue(validation.summarize_records("".join(self.event(case) for case in cases), cases)["accepted"])
        for absent in range(2):
            with self.subTest(absent=absent):
                remaining = [method for index, method in enumerate(methods) if index != absent]
                self.source("UITests", validation.SCREEN_SUITE, remaining)
                with self.assertRaises(ValueError):
                    validation.selected_cases(self.root, "actions-maximum-text")
                self.assertFalse(validation.summarize_records(self.event(cases[1 - absent]), cases)["accepted"])

    def test_maximum_text_requires_exact_category_and_ordinary_modes_keep_large(self):
        maximum = "accessibility-extra-extra-extra-large"
        validation.validate_screen_text_size("actions-maximum-text", maximum)
        for observed in ["large", "accessibility-extra-large", "", maximum + "\n"]:
            with self.subTest(observed=observed), self.assertRaises(ValueError):
                validation.validate_screen_text_size("actions-maximum-text", observed)
        for mode in ["screen", "actions-menu", "screen-followup", "actions-layout-observe"]:
            validation.validate_screen_text_size(mode, "large")
            with self.subTest(mode=mode), self.assertRaises(ValueError):
                validation.validate_screen_text_size(mode, maximum)

    def test_maximum_text_requires_final_state_pair_from_each_exact_case(self):
        methods = ["testEmptyStrictAccessibility", "testPopulatedStrictAccessibility"]
        cases = ["RaiunUITests.FileVersionsJourneyTests " + method for method in methods]
        groups = []
        for method, stage in zip(methods, ["empty", "populated"]):
            entries = []
            for kind, suffix in [("native", ".png"), ("hierarchy", ".txt")]:
                prefix = "file-versions-" + stage + "-audit-" + kind + "-synthetic"
                name = stage + suffix
                (self.root / name).write_bytes(b"synthetic exported evidence")
                entries.append({"exportedFileName": name, "suggestedHumanReadableName": prefix + "_0_fixture"})
            groups.append({"testIdentifier": "FileVersionsJourneyTests/" + method + "()",
                           "attachments": entries})
        manifest = self.root / "manifest.json"
        manifest.write_text(json.dumps(groups))
        self.assertEqual(len(validation.screen_evidence(self.root, cases, maximum_text=True)), 2)
        for index in range(2):
            for mutation in ["earlier-stage", "missing", "duplicate", "wrong-case"]:
                with self.subTest(index=index, mutation=mutation):
                    changed = json.loads(json.dumps(groups))
                    group = changed[index]
                    if mutation == "earlier-stage":
                        for entry in group["attachments"]:
                            entry["suggestedHumanReadableName"] = entry["suggestedHumanReadableName"].replace(
                                "-audit-", "-opened-")
                    elif mutation == "missing":
                        group["attachments"].pop()
                    elif mutation == "duplicate":
                        group["attachments"].append(dict(group["attachments"][0]))
                    else:
                        group["testIdentifier"] = "FileVersionsJourneyTests/testOther()"
                    manifest.write_text(json.dumps(changed))
                    with self.assertRaises(ValueError):
                        validation.screen_evidence(self.root, cases, maximum_text=True)
        manifest.write_text(json.dumps(groups))
        (self.root / "empty.png").write_bytes(b"")
        with self.assertRaises(ValueError):
            validation.screen_evidence(self.root, cases, maximum_text=True)
        (self.root / "empty.png").unlink()
        (self.root / "empty.png").symlink_to(self.root / "populated.png")
        with self.assertRaises(ValueError):
            validation.screen_evidence(self.root, cases, maximum_text=True)

    def test_actions_menu_requires_focused_hosted_and_all_five_UI_cases(self):
        methods = ["testEmptyStrictAccessibility", "testPopulatedStrictAccessibility",
                   "testListRefreshAndClosePreserveFiles", "testGridContextMenuOpensSameReadOnlyHistory",
                   "testGridActionsCancelThenHistoryPreservesFiles"]
        for suite in validation.SUITES:
            if suite != validation.ACTION_SUITE:
                (self.root / "AppTests" / (suite + ".swift")).unlink()
        self.source("UITests", validation.SCREEN_SUITE, methods + ["testUnselectedBoundary"])
        selected = validation.selected_cases(self.root, "actions-menu")
        self.assertEqual(list(selected), ["hosted-tests", "screen-tests"])
        guards = ["RaiunAppTests." + validation.ACTION_SUITE + " " + method
                  for method in ("testFirst", "testSecond")]
        self.assertEqual(selected["hosted-tests"]["expected"], guards)
        self.assertTrue(validation.summarize_records("".join(self.event(case) for case in guards), guards)["accepted"])
        self.assertFalse(validation.summarize_records(self.event(guards[0]), guards)["accepted"])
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
        self.source("UITests", validation.SCREEN_SUITE, methods)
        (self.root / "AppTests" / (validation.ACTION_SUITE + ".swift")).unlink()
        with self.assertRaises(FileNotFoundError):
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


    def hit_fixture(self):
        root = Path(tempfile.mkdtemp(prefix="hit-owner-", dir=self.root))
        records, screenshots = root / "records", root / "screenshots"
        records.mkdir()
        screenshots.mkdir()
        entries = []
        for index, layout in enumerate(("list", "grid")):
            frame = [338, 531.6666666666667, 44, 44] if layout == "list" else [82.66666666666667, 731, 44, 44]
            facts = {key: False for key in ("key", "hidden", "hitPresent", "hitHidden", "hitInteraction",
                                           "controlKnown", "controlEnabled", "sharedAncestor", "sameCellKnown", "sameCell")}
            facts.update(key=True, hitPresent=True, hitInteraction=True, controlKnown=True, controlEnabled=True,
                         sharedAncestor=True, sameCellKnown=True, sameCell=True, app=0, scene=0, hitRole="control",
                         hitFrame=frame, hitAlpha=1, hitAncestors=4, anchorAncestors=7,
                         hiddenAncestors=0, disabledAncestors=0, sharedHitDepth=1)
            record = {"schema": 1, "marker": validation.HIT_MARKER, "layout": layout,
                      "uptime": 100 + index, "status": "observed", "queryPerformed": True,
                      "frame": frame, "screenFrame": frame, "windowFrame": [0, 0, 402, 874],
                      "scale": 3, "facts": facts}
            (records / (layout + ".json")).write_text(json.dumps(record))
            state = {"synthetic": True, "layout": layout, "outerCount": 1,
                     "outerIdentifier": "files.actions.project-plan", "outerFrame": frame,
                     "viewport": [0, 160, 402, 623]}
            filename = layout + "-state.txt"
            (screenshots / filename).write_text(json.dumps(state))
            entries.append({"exportedFileName": filename,
                            "suggestedHumanReadableName": "file-versions-actions-layout-" + layout + "-target-state-synthetic_0"})
        identity = "FileVersionsJourneyTests/" + validation.OBSERVATION_METHOD
        (screenshots / "manifest.json").write_text(json.dumps([{
            "testIdentifier": identity + "()",
            "testIdentifierURL": "test://com.apple.xcode/Raiun/RaiunUITests/" + identity,
            "attachments": entries}]))
        return records, screenshots

    def test_hit_owner_associates_two_fixed_records_and_can_truthfully_report_no_hit(self):
        records, screenshots = self.hit_fixture()
        observed = validation.hit_owner_evidence(records, screenshots, 0)
        self.assertEqual(set(observed), {"list", "grid"})
        self.assertTrue(all(item["frame_associated"] for item in observed.values()))
        path = records / "list.json"
        data = json.loads(path.read_text())
        data["facts"].update(hitPresent=False, hitRole="none", hitFrame=[], controlKnown=False,
                             controlEnabled=False, sharedAncestor=False, sharedHitDepth=-1, hitAncestors=0,
                             hitInteraction=False, hitHidden=False, hitAlpha=0, hiddenAncestors=0,
                             disabledAncestors=0, sameCell=False)
        path.write_text(json.dumps(data))
        self.assertFalse(validation.hit_owner_evidence(records, screenshots, 0)["list"]["hit_present"])

    def test_hit_owner_refuses_missing_capped_untyped_nonfinite_or_content_fields(self):
        changes = [lambda d: d.update(status="ancestor-limit"), lambda d: d.update(queryPerformed=False),
                   lambda d: d.update(schema=True), lambda d: d.update(uptime=float("nan")),
                   lambda d: d.update(scale=0), lambda d: d.update(filename="unrequested content"),
                   lambda d: d["facts"].update(hitRole="PrivateImplementationClass"),
                   lambda d: d["facts"].update(hitInteraction=1),
                   lambda d: d["facts"].update(hitAncestors=17)]
        for change in changes:
            records, screenshots = self.hit_fixture()
            path = records / "list.json"
            data = json.loads(path.read_text())
            change(data)
            path.write_text(json.dumps(data))
            with self.assertRaises(ValueError):
                validation.hit_owner_evidence(records, screenshots, 0)
        records, screenshots = self.hit_fixture()
        path = records / "list.json"
        path.write_text(path.read_text().replace('"schema": 1', '"schema": 1, "schema": 1'))
        with self.assertRaises(ValueError):
            validation.hit_owner_evidence(records, screenshots, 0)

    def test_hit_owner_refuses_wrong_case_frame_layout_duplicate_or_unsafe_association(self):
        for change in ("case", "target", "duplicate", "path", "frame", "layout"):
            records, screenshots = self.hit_fixture()
            manifest = screenshots / "manifest.json"
            groups = json.loads(manifest.read_text())
            if change == "case":
                groups[0]["testIdentifier"] = "FileVersionsJourneyTests/testOther()"
            elif change == "target":
                groups[0]["testIdentifierURL"] = groups[0]["testIdentifierURL"].replace("RaiunUITests", "ForeignTests")
            elif change == "duplicate":
                groups[0]["attachments"].append(groups[0]["attachments"][0])
            elif change == "path":
                groups[0]["attachments"][0]["exportedFileName"] = "../list-state.txt"
            else:
                path = records / "list.json"
                data = json.loads(path.read_text())
                if change == "frame":
                    data["screenFrame"][0] += 1
                else:
                    data["layout"] = "grid"
                path.write_text(json.dumps(data))
            manifest.write_text(json.dumps(groups))
            with self.assertRaises(ValueError):
                validation.hit_owner_evidence(records, screenshots, 0)

    def test_hit_owner_refuses_stale_missing_symlink_unexpected_and_combined_oversized_files(self):
        for change in ("stale", "missing", "symlink", "unexpected", "oversized"):
            records, screenshots = self.hit_fixture()
            floor = 0
            if change == "stale":
                floor = max(path.stat().st_mtime_ns for path in records.iterdir()) + 1
            elif change == "missing":
                (records / "grid.json").unlink()
            elif change == "symlink":
                (records / "list.json").unlink()
                (records / "list.json").symlink_to(records / "grid.json")
            elif change == "unexpected":
                (records / "extra.json").write_text("{}")
            else:
                for path in records.iterdir():
                    path.write_text(" " * (validation.HIT_MAXIMUM_BYTES // 2 + 1))
            with self.assertRaises(ValueError):
                validation.hit_owner_evidence(records, screenshots, floor)


if __name__ == "__main__":
    unittest.main()
