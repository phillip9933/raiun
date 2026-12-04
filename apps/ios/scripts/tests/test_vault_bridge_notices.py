"""Portable tests for exact notice collection and exclusive export."""

import io
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest


sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import vault_bridge_notices as notices


class VaultBridgeNoticeTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="raiun-notice-test-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        archive_directory = self.root / "registry"
        archive_directory.mkdir()
        self.archive = archive_directory / "fixture-1.0.0.crate"

    def fixture(self, name="fixture-1.0.0/LICENSE", kind=tarfile.REGTYPE):
        manifest = b'[package]\nname="fixture"\nversion="1.0.0"\nlicense="MIT"'
        with tarfile.open(self.archive, mode="w:gz") as archive:
            member = tarfile.TarInfo("fixture-1.0.0/Cargo.toml")
            member.size = len(manifest)
            archive.addfile(member, io.BytesIO(manifest))
            member = tarfile.TarInfo(name)
            member.type = kind
            content = b"Exact bytes\r\n"
            if kind == tarfile.REGTYPE:
                member.size = len(content)
                archive.addfile(member, io.BytesIO(content))
            else:
                member.linkname = "Cargo.toml"
                archive.addfile(member)
        return {
            "name": "fixture",
            "version": "1.0.0",
            "checksum": notices.digest(self.archive.read_bytes()),
        }

    def test_preserves_license_bytes_from_the_locked_archive(self):
        manifest, files = notices.package_files(self.root, self.fixture())
        self.assertEqual(manifest["license"], "MIT")
        self.assertEqual(files, {Path("LICENSE"): b"Exact bytes\r\n"})

    def test_refuses_an_archive_with_a_different_checksum(self):
        package = self.fixture()
        package["checksum"] = "0" * 64
        with self.assertRaisesRegex(ValueError, "expected checksum"):
            notices.package_files(self.root, package)

    def test_refuses_notice_traversal_and_links_even_with_a_matching_checksum(self):
        traversal = self.fixture(name="fixture-1.0.0/../LICENSE")
        with self.assertRaisesRegex(ValueError, "Unsafe notice path"):
            notices.package_files(self.root, traversal)
        alias = self.fixture(kind=tarfile.SYMTYPE)
        with self.assertRaisesRegex(ValueError, "Invalid notice or manifest"):
            notices.package_files(self.root, alias)

    def test_publishes_a_manifest_and_refuses_repeated_export(self):
        source = self.root / "source"
        source.mkdir()
        notices.write_exact(source / "LICENSE", b"Exact bytes\r\n")
        notices.write_exact(source / "inventory.json", b"{}\n")
        output = self.root / "output"
        notices.publish(source, output)
        self.assertEqual(notices.tree_hashes(source), notices.tree_hashes(output))
        with self.assertRaises(FileExistsError):
            notices.publish(source, output)
        self.assertEqual(notices.tree_hashes(source), notices.tree_hashes(output))

    def test_refuses_a_dangling_destination_symlink(self):
        destination = self.root / "alias"
        destination.symlink_to(self.root / "missing")
        with self.assertRaises(FileExistsError):
            notices.new_destination(destination)
