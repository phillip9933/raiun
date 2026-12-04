"""Collect exact notices from the locked Apple VaultBridge build graph."""

import argparse
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tarfile
import tempfile
import tomllib


BRIDGE = Path(__file__).resolve().parents[1] / "VaultBridge"
ROOT = BRIDGE.parents[2]
TOOLCHAIN = "1.100.0"
APPLE_TARGETS = ("aarch64-apple-ios", "aarch64-apple-ios-sim", "x86_64-apple-ios")
NOTICE_PREFIXES = ("LICENSE", "LICENCE", "COPYRIGHT", "NOTICE", "COPYING")
MAX_ARCHIVE = 32 * 1024 * 1024
MAX_UNPACKED = 128 * 1024 * 1024
MAX_NOTICE = 4 * 1024 * 1024
MAX_MEMBERS = 20_000
SAFE_PART = re.compile(r"[A-Za-z0-9_.+-]+")


def cargo_output(*args):
    return subprocess.check_output(["cargo", f"+{TOOLCHAIN}", *args], cwd=BRIDGE, text=True)


def rustc_output(*args):
    return subprocess.check_output(["rustc", f"+{TOOLCHAIN}", *args], cwd=BRIDGE, text=True).strip()


def digest(content):
    return hashlib.sha256(content).hexdigest()


def bounded_file(source, maximum):
    with source.open("rb") as file:
        content = file.read(maximum + 1)
    if not content or len(content) > maximum:
        raise ValueError(f"Empty or oversized input: {source.name}")
    return content


def write_exact(destination, content):
    destination.parent.mkdir(parents=True, exist_ok=True)
    with destination.open("xb") as output:
        output.write(content)
    if destination.read_bytes() != content:
        raise ValueError(f"Notice readback differs: {destination.name}")
    return digest(content)


def locked_graph():
    raw_lock = (BRIDGE / "Cargo.lock").read_bytes()
    locked = {
        (package["name"], package["version"]): package
        for package in tomllib.loads(raw_lock.decode())["package"]
    }
    targets = {}
    for target in APPLE_TARGETS:
        graph = cargo_output(
            "tree", "--target", target, "--locked", "--offline",
            "-e", "normal,build", "--prefix", "none", "--format", "{p}",
        )
        targets[target] = {
            (parts[0], parts[1].removeprefix("v"))
            for line in graph.splitlines() if (parts := line.split())
        }
    selected = targets[APPLE_TARGETS[0]]
    if any(graph != selected for graph in targets.values()) or not selected <= locked.keys():
        raise ValueError("Apple graphs differ from each other or contain unlocked dependencies")
    paths = {key for key in selected if "source" not in locked[key]}
    if {key[0] for key in paths} != {"raiun-ios-vault-bridge", "raiun-vault"}:
        raise ValueError("Apple build uses an unexpected local package")
    registry = [locked[key] for key in sorted(selected - paths)]
    if any(
        item["source"] != "registry+https://github.com/rust-lang/crates.io-index"
        or not re.fullmatch("[a-f0-9]{64}", item.get("checksum", ""))
        for item in registry
    ):
        raise ValueError("Apple build uses an unsupported dependency source")
    if (BRIDGE / "Cargo.lock").read_bytes() != raw_lock:
        raise ValueError("Cargo.lock changed during Apple dependency inspection")
    return raw_lock, registry, sorted(paths)


def safe_relative(crate, entry):
    parts = entry.split("/")
    if (
        len(parts) < 2 or parts[0] != crate
        or any(part in {"", ".", ".."} or not SAFE_PART.fullmatch(part) for part in parts)
    ):
        raise ValueError(f"Unsafe notice path in {crate}")
    return PurePosixPath(*parts[1:])


def package_files(cache, package):
    name, version = package["name"], package["version"]
    crate = f"{name}-{version}"
    if not SAFE_PART.fullmatch(crate):
        raise ValueError("Invalid locked package name or version")
    candidates = sorted(cache.glob(f"*/{crate}.crate"))
    matched = None
    for candidate in candidates:
        content = bounded_file(candidate, MAX_ARCHIVE)
        if digest(content) == package["checksum"]:
            matched = content
            break
    if matched is None:
        raise ValueError(f"No cached archive with the expected checksum for {crate}")
    selected = {}
    total = 0
    with tarfile.open(fileobj=io.BytesIO(matched), mode="r:gz") as archive:
        for count, member in enumerate(archive, 1):
            total += member.size
            if count > MAX_MEMBERS or total > MAX_UNPACKED or member.size < 0:
                raise ValueError(f"Archive budget exceeded for {crate}")
            name_only = PurePosixPath(member.name).name
            if (
                member.name != f"{crate}/Cargo.toml"
                and not name_only.upper().startswith(NOTICE_PREFIXES)
            ):
                continue
            relative = safe_relative(crate, member.name)
            if not member.isfile() or not 0 < member.size <= MAX_NOTICE or relative in selected:
                raise ValueError(f"Invalid notice or manifest in {crate}: {relative}")
            stream = archive.extractfile(member)
            if stream is None:
                raise ValueError(f"Unreadable notice or manifest in {crate}: {relative}")
            with stream:
                selected[relative] = stream.read(member.size + 1)
            if len(selected[relative]) != member.size:
                raise ValueError(f"Truncated notice or manifest in {crate}: {relative}")
    manifest_path = PurePosixPath("Cargo.toml")
    if manifest_path not in selected or len(selected) == 1:
        raise ValueError(f"Missing manifest or notice files in {crate}")
    manifest = tomllib.loads(selected.pop(manifest_path).decode())["package"]
    if (
        (manifest.get("name"), manifest.get("version")) != (name, version)
        or not (manifest.get("license") or manifest.get("license-file"))
    ):
        raise ValueError(f"Invalid package identity or license metadata in {crate}")
    if manifest.get("license-file") and PurePosixPath(manifest["license-file"]) not in selected:
        raise ValueError(f"Declared license file was not collected in {crate}")
    return manifest, selected


def notice_payload(destination):
    lock, registry, local = locked_graph()
    cargo_home = Path(os.environ.get("CARGO_HOME", str(Path.home() / ".cargo")))
    records = []
    artifacts = []

    def include(relative, content):
        sha256 = write_exact(destination / relative, content)
        item = {"path": relative.as_posix(), "sha256": sha256}
        artifacts.append(item)
        return item

    for item in registry:
        name, version = item["name"], item["version"]
        manifest, files = package_files(cargo_home / "registry/cache", item)
        base = Path("crates") / f"{name}-{version}"
        records.append({
            "name": name,
            "version": version,
            "crate_sha256": item["checksum"],
            "license": manifest.get("license"),
            "license_file": manifest.get("license-file"),
            "notices": [include(base / path, content) for path, content in sorted(files.items())],
        })

    emefile = ROOT / "apps/desktop/crates/raiun-vault/EME-MIT-LICENSE"
    project_notices = [
        include(Path("project") / filename, bounded_file(ROOT / filename, MAX_NOTICE))
        for filename in ("LICENSE", "NOTICE")
    ]
    project_notices.append(include(Path("project") / emefile.name, bounded_file(emefile, MAX_NOTICE)))
    stdlib = Path(rustc_output("--print", "sysroot")) / "share/doc/rust"
    toolchain_files = [stdlib / "COPYRIGHT-library.html", *sorted((stdlib / "licenses").glob("*.txt"))]
    if len(toolchain_files) < 2:
        raise ValueError("Pinned Rust toolchain library notice texts are missing")
    toolchain_notices = [
        include(Path("rust-toolchain") / path.relative_to(stdlib), bounded_file(path, MAX_NOTICE))
        for path in toolchain_files
    ]
    index = {
        "schema_version": 1,
        "scope": "Locked Cargo normal/build graph, including host build-time packages",
        "lock_sha256": digest(lock),
        "targets": list(APPLE_TARGETS),
        "registry_packages": records,
        "local_packages": [{"name": name, "version": version} for name, version in local],
        "project_notices": project_notices,
        "rustc": rustc_output("--version", "--verbose").splitlines(),
        "rust_toolchain_notices": toolchain_notices,
    }
    include(Path("inventory.json"), (json.dumps(index, indent=2) + "\n").encode())
    return index, artifacts


def new_destination(argument):
    candidate = argument.absolute()
    if candidate.is_symlink() or candidate.exists():
        raise FileExistsError(f"Output directory already exists: {candidate}")
    parent = candidate.parent.resolve(strict=True)
    destination = parent / candidate.name
    if destination == ROOT or ROOT in destination.parents:
        raise ValueError("Output directory must be outside the source worktree")
    return destination


def publish(staged, destination):
    # mkdir claims the name without replacing any file, directory, or symlink.
    destination.mkdir()
    try:
        manifest = "manifest.json" if (staged / "manifest.json").exists() else "inventory.json"
        expected = tree_hashes(staged)
        manifest_sha = expected.pop(manifest)
        for entry in staged.iterdir():
            if entry.name == manifest:
                continue
            if entry.is_dir():
                shutil.copytree(entry, destination / entry.name)
            else:
                shutil.copyfile(entry, destination / entry.name)
        if tree_hashes(destination) != expected:
            raise ValueError("Exported artifact did not match validated staging files")
        if write_exact(destination / manifest, (staged / manifest).read_bytes()) != manifest_sha:
            raise ValueError("Exported manifest differed from validated staging file")
    except BaseException:
        shutil.rmtree(destination)
        raise


def tree_hashes(directory):
    hashes = {}
    for path in sorted(directory.rglob("*")):
        if path.is_symlink():
            raise ValueError(f"Artifact contains a symlink: {path.name}")
        if path.is_dir():
            continue
        if not path.is_file():
            raise ValueError(f"Artifact contains an unexpected entry: {path.name}")
        with path.open("rb") as file:
            hashes[path.relative_to(directory).as_posix()] = hashlib.file_digest(file, "sha256").hexdigest()
    return hashes


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="New directory outside the source worktree")
    args = parser.parse_args()
    destination = new_destination(args.output)
    with tempfile.TemporaryDirectory(prefix="raiun-vault-notices-") as directory:
        staged = Path(directory)
        notice_payload(staged)
        publish(staged, destination)


if __name__ == "__main__":
    main()
