"""Stage checked Apple libraries without relying on exports across Cloud phases."""

import json
from pathlib import Path
import shutil
import sys

IOS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(IOS / "scripts"))
from vault_bridge_notices import tree_hashes
from verify_linked_vault import libraries


def stage(sdk, generated):
    manifest = json.loads((sdk / "manifest.json").read_bytes())
    archives = libraries(sdk, manifest)
    notices = sdk / "Notices-v1"
    if not (notices / "inventory.json").is_file():
        raise ValueError("Missing vault notice inventory")

    # No reuse of generated settings or binaries left over from another build.
    generated.mkdir()
    names = {"device": "device.a", "simulator": "simulator.a"}
    for platform, name in names.items():
        shutil.copyfile(archives[platform], generated / name)
    shutil.copytree(notices, generated / "VaultBridgeNotices")
    expected = {name: manifest["xcframework"][key]["archive_sha256"] for key, name in names.items()}
    expected.update({
        "VaultBridgeNotices/" + path.removeprefix("Notices-v1/"): digest
        for path, digest in manifest["files"].items() if path.startswith("Notices-v1/")
    })
    if tree_hashes(generated) != expected:
        raise ValueError("Vault libraries or notices changed during staging")

    with (generated / "Cloud.xcconfig").open("x", encoding="utf-8") as settings:
        for key, name in names.items():
            settings.write(f"RAIUN_VAULT_{key.upper()}_LIBRARY = $(SRCROOT)/VaultBridge/Generated/{name}\n")


if __name__ == "__main__":
    stage(Path(sys.argv[1]).resolve(strict=True), IOS / "VaultBridge/Generated")
