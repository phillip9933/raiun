import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import search_probe_compare_ci as comparison


class SearchProbeComparisonValidationTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="raiun-search-comparison-test-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)

    def native_log(self, mode="on", status="passed"):
        method = comparison.CASES[mode].split("/")[-1]
        case = "RaiunUITests.SearchJourneyTests " + method
        return ("Test Case '-[" + case + "]' started.\n"
                + "Test Case '-[" + case + "]' " + status + " (12.345 seconds).\n")

    def test_each_exact_lane_selects_only_its_required_case_and_invalid_modes_fail(self):
        for mode in ["on", "off"]:
            self.assertEqual(comparison.selected_cases(mode), {mode: comparison.CASES[mode]})
        for mode in [None, "", "ON", "Off", "on,off"]:
            with self.subTest(mode=mode), self.assertRaises(ValueError):
                comparison.selected_cases(mode)

    def owned_container(self, label):
        device = "A1234567-1234-1234-1234-123456789ABC"
        container = (self.root / label / "Devices" / device / "data/Containers/Data/Application"
                     / "B1234567-1234-1234-1234-123456789ABC")
        container.mkdir(parents=True)
        return container, device

    def test_off_canary_is_owned_exclusive_and_never_native_measurement(self):
        container, device = self.owned_container("exclusive")
        directory, before = comparison.create_off_control(container, device)
        self.assertEqual((directory / "searchFull.json").read_bytes(), comparison.OFF_CONTROL_BYTES)
        self.assertIs(json.loads(comparison.OFF_CONTROL_BYTES)["measurement"], False)
        comparison.require_unchanged_trace(before, comparison.trace_identity(directory))
        with self.assertRaises(FileExistsError):
            comparison.create_off_control(container, device)
        self.assertEqual(comparison.trace_identity(directory), before)

    def test_off_canary_refuses_foreign_device_linked_parent_and_prior_file(self):
        for defect in ["foreign", "linked", "prior"]:
            with self.subTest(defect=defect):
                container, device = self.owned_container(defect)
                if defect == "foreign":
                    with self.assertRaises(ValueError):
                        comparison.create_off_control(container, "C1234567-1234-1234-1234-123456789ABC")
                elif defect == "linked":
                    target = self.root / "outside"
                    target.mkdir()
                    (container / "Library").symlink_to(target, target_is_directory=True)
                    with self.assertRaises(ValueError):
                        comparison.create_off_control(container, device)
                    self.assertEqual(list(target.iterdir()), [])
                else:
                    directory = container / "Library/Caches/SettingsSectionGeometry"
                    directory.mkdir(parents=True)
                    source = directory / "searchFull.json"
                    source.write_bytes(b"preserve existing file")
                    with self.assertRaises(FileExistsError):
                        comparison.create_off_control(container, device)
                    self.assertEqual(source.read_bytes(), b"preserve existing file")

    def test_trace_identity_rejects_a_hardlinked_control(self):
        directory, path = self.trace()
        os.link(path, self.root / "second-link")
        with self.assertRaises(ValueError):
            comparison.trace_identity(directory)

    def test_a_failed_complete_case_is_retained_as_failed_not_missing_or_passed(self):
        for mode in comparison.CASES:
            record, valid = comparison.test_records(self.native_log(mode, "failed"), comparison.CASES[mode])
            self.assertTrue(valid)
            self.assertEqual(record["terminals"][0][1], "failed")

    def test_missing_unexpected_duplicate_skipped_and_recovered_records_fail(self):
        ordinary = self.native_log()
        for log in ["", ordinary + ordinary, ordinary + self.native_log("off"),
                    self.native_log(status="skipped"), ordinary.splitlines()[0],
                    ordinary + "exceeded execution time allowance",
                    ordinary + "Restarting after unexpected exit, crash, or test timeout"]:
            with self.subTest(log=log):
                self.assertFalse(comparison.test_records(log, comparison.CASES["on"])[1])

    def test_capacity_preserves_case_reserves_with_the_measured_global_deadline(self):
        for cases, threshold in [(1, 270), (2, 450)]:
            comparison.require_capacity(threshold, cases)
            with self.assertRaises(ValueError):
                comparison.require_capacity(threshold - 0.01, cases)
        self.assertEqual(comparison.SCRIPT_SECONDS, 24 * 60)
        with self.assertRaises(ValueError):
            comparison.require_capacity(18 * 60 - 788.58, 2)
        comparison.require_capacity(comparison.SCRIPT_SECONDS - 788.58, 2)

    def trace(self):
        directory = self.root / "geometry"
        directory.mkdir()
        path = directory / "searchFull.json"
        path.write_text('{"synthetic":true}')
        return directory, path

    def test_stale_file_is_preserved_without_relabelling_and_same_bytes_rewrite_fails(self):
        directory, path = self.trace()
        os.utime(path, ns=(1_000_000_000, 1_000_000_000))
        before = comparison.trace_identity(directory)
        comparison.require_unchanged_trace(before, comparison.trace_identity(directory))
        path.write_text('{"synthetic":true}')
        os.utime(path, ns=(2_000_000_000, 2_000_000_000))
        with self.assertRaises(ValueError):
            comparison.require_unchanged_trace(before, comparison.trace_identity(directory))

    def test_identical_timestamp_but_changed_bytes_or_replacement_is_refused(self):
        directory, path = self.trace()
        original = path.read_bytes()
        before = comparison.trace_identity(directory)
        path.write_text('{"synthetic":null}')
        os.utime(path, ns=(before["mtime_ns"], before["mtime_ns"]))
        with self.assertRaises(ValueError):
            comparison.require_unchanged_trace(before, comparison.trace_identity(directory))
        replacement = self.root / "replacement.json"
        replacement.write_bytes(original)
        os.utime(replacement, ns=(before["mtime_ns"], before["mtime_ns"]))
        replacement.replace(path)
        with self.assertRaises(ValueError):
            comparison.require_unchanged_trace(before, comparison.trace_identity(directory))

    def test_missing_symlink_and_oversized_trace_are_refused(self):
        directory, path = self.trace()
        path.unlink()
        with self.assertRaises(ValueError):
            comparison.trace_identity(directory)
        other = self.root / "other.json"
        other.write_text("{}")
        path.symlink_to(other)
        with self.assertRaises(ValueError):
            comparison.trace_identity(directory)
        path.unlink()
        path.write_bytes(b"x" * (256 * 1024 + 1))
        with self.assertRaises(ValueError):
            comparison.trace_identity(directory)

    def captures(self, mode="on"):
        attachments = []
        for index, stage in enumerate(comparison.STAGES):
            entries = {
                "image": ("light-account-search-" + stage + "-in-memory-synthetic_0_A.png", b"\x89PNG\r\n\x1a\nfixture"),
                "hierarchy": ("light-account-search-" + stage + "-hierarchy-in-memory-synthetic_0_B.txt", b"Attributes: Application"),
                "provenance": ("account-search-" + stage + "-synthetic-provenance_0_C.txt",
                               ("launch arguments=--ui-testing --ui-theme light --ui-search-results "
                                "--ui-search-probe-comparison " + mode + "\nstage=" + stage).encode()),
            }
            for kind, (name, content) in entries.items():
                filename = str(index) + kind
                (self.root / filename).write_bytes(content)
                attachments.append({"suggestedHumanReadableName": name, "exportedFileName": filename})
        method = comparison.CASES[mode].split("/")[-1]
        manifest = [{"testIdentifier": "SearchJourneyTests/" + method + "()", "attachments": attachments}]
        (self.root / "manifest.json").write_text(json.dumps(manifest))
        return manifest

    def test_all_three_case_scoped_native_pairs_require_exact_launch_provenance(self):
        self.captures()
        observed = comparison.capture_pairs(self.root, comparison.CASES["on"], "on")
        self.assertEqual(set(observed), set(comparison.STAGES))
        with self.assertRaises(ValueError):
            comparison.capture_pairs(self.root, comparison.CASES["on"], "off")

    def test_wrong_case_missing_hierarchy_ambiguous_capture_and_escaping_path_fail(self):
        for defect in ["case", "missing", "duplicate", "path"]:
            with self.subTest(defect=defect):
                manifest = self.captures()
                group = manifest[0]
                if defect == "case":
                    group["testIdentifier"] = "SearchJourneyTests/other()"
                elif defect == "missing":
                    group["attachments"].pop(1)
                elif defect == "duplicate":
                    group["attachments"].append(group["attachments"][0])
                else:
                    group["attachments"][0]["exportedFileName"] = "../outside"
                (self.root / "manifest.json").write_text(json.dumps(manifest))
                with self.assertRaises(ValueError):
                    comparison.capture_pairs(self.root, comparison.CASES["on"], "on")


if __name__ == "__main__":
    unittest.main()
