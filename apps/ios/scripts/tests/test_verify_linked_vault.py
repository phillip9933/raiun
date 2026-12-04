"""Verify that the linked vault symbols come from the selected archive."""

from pathlib import Path
import sys
import unittest


sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from verify_linked_vault import VAULT_SYMBOLS, verify_link_map


class VaultLinkMapTests(unittest.TestCase):
    archive = Path("/tmp/approved SDK/libraiun_ios_vault_bridge.a")

    def mapping(self, owner=b"12", names=VAULT_SYMBOLS):
        symbols = b"".join(b"0x100000AC\t0x00000040\t[" + owner + b"] " + name + b"\n"
                           for name in names)
        return (
            b"# Path: Raiun\n# Arch: arm64\n# Object files:\n"
            b"[ 12] /tmp/approved SDK/libraiun_ios_vault_bridge.a(member.o)\n"
            b"[ 13] /tmp/other archive.a(member.o)\n"
            b"# Symbols:\n0x1000010A\t0x00000020\t[ 13] literal string: \x92\n" + symbols
        )

    def test_accepts_exact_live_archive_symbols_with_unrelated_non_utf8_bytes(self):
        self.assertEqual(
            verify_link_map(self.mapping(), self.archive),
            [name.decode("ascii") for name in VAULT_SYMBOLS],
        )

    def test_refuses_identically_named_functions_from_another_object(self):
        with self.assertRaisesRegex(ValueError, "selected SDK archive"):
            verify_link_map(self.mapping(owner=b"13"), self.archive)

    def test_refuses_an_entry_that_only_appears_as_dead_stripped(self):
        mapping = self.mapping(names=VAULT_SYMBOLS[:-1])
        mapping += b"# Dead Stripped Symbols:\n<<dead>>\t0x00000040\t[ 12] " + VAULT_SYMBOLS[-1]
        with self.assertRaisesRegex(ValueError, "selected SDK archive"):
            verify_link_map(mapping, self.archive)
