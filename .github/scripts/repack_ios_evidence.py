#!/usr/bin/env python3
"""Repack fixed synthetic iOS CI evidence as data; never execute artifact content."""

import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import stat
import zipfile

SOURCE_RUN = 46216489760
SOURCE_SHA = "b6ebf438aa3b22540523ea202a08581db1709d4f"
LANES = {
    "phone18": ("16.4", "18.5", "phone"),
    "tablet": ("16.4", "18.5", "tablet"),
    "phone26": ("26.6", "26.5", "phone"),
}
REVIEW_SUFFIXES = {".log", ".png", ".txt", ".json", ".patch"}
MAX_PART_BYTES = 400 * 1024 * 1024
MAX_PARTS = 4
MAX_ENTRIES = 100_000
MAX_METADATA_BYTES = 1024 * 1024
MAX_VIDEO_MANIFEST_BYTES = 2 * 1024 * 1024
VIDEO_TESTS = frozenset({
    "AccessibilityProbeTests/testFiveFileRowsWithoutIdentifiersAccessibility()",
    "AccessibilityProbeTests/testDynamicSingleFolderRowAccessibility()",
    "RaiunUITests/testAccessibilityTextRemainsNavigable()",
})
# Includes the global index and ZIP/manifest overhead, independently checked below.
PART_RESERVE_BYTES = 1024 * 1024


def artifact_name(lane):
    xcode, runtime, family = LANES[lane]
    return f"raiun-ios-xcode-{xcode}-ios-{runtime}-{family}-{SOURCE_SHA}"


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("Duplicate JSON object key")
        result[key] = value
    return result


def identity(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def regular_file(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise ValueError("Artifact contains a nonregular or aliased review file")
    return info


def read_file(path, expected, destination=None):
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    digest = hashlib.sha256()
    with os.fdopen(descriptor, "rb") as source:
        if identity(os.fstat(source.fileno())) != identity(expected):
            raise ValueError("Artifact file changed before reading")
        while chunk := source.read(1024 * 1024):
            digest.update(chunk)
            if destination is not None:
                destination.write(chunk)
        if identity(os.fstat(source.fileno())) != identity(expected):
            raise ValueError("Artifact file changed while reading")
    if identity(regular_file(path)) != identity(expected):
        raise ValueError("Artifact file changed after reading")
    return digest.hexdigest()


def safe_name(relative):
    value = relative.as_posix()
    if (relative.is_absolute() or any(part in ("", ".", "..") for part in relative.parts)
            or "\\" in value or any(ord(character) < 32 or ord(character) == 127 for character in value)
            or len(value.encode("utf-8")) > 8192):
        raise ValueError("Unsafe artifact filename")
    return value


def select_diagnostic_videos(files):
    """Use only exact attachment basenames in each admitted capture manifest."""
    known = {relative for _, relative, _ in files}
    selected = {}
    manifests = []
    for path, relative, info in files:
        parts = Path(relative).parts
        if len(parts) != 3 or parts[0] != "screenshots" or parts[2] != "manifest.json":
            continue
        if info.st_size > MAX_VIDEO_MANIFEST_BYTES:
            raise ValueError("Screenshot attachment manifest exceeds its bound")
        content = io.BytesIO()
        digest = read_file(path, info, content)
        records = json.loads(content.getvalue().decode("utf-8"), object_pairs_hook=unique_object)
        if not isinstance(records, list) or len(records) > 10_000:
            raise ValueError("Unexpected screenshot attachment manifest")
        manifests.append({"path": relative, "sha256": digest})
        for record in records:
            if not isinstance(record, dict):
                raise ValueError("Unexpected screenshot test record")
            test = record.get("testIdentifier")
            if not isinstance(test, str):
                raise ValueError("Unexpected screenshot test identifier")
            if test not in VIDEO_TESTS:
                continue
            attachments = record.get("attachments")
            if not isinstance(attachments, list) or len(attachments) > 10_000:
                raise ValueError("Unexpected diagnostic attachment list")
            for attachment in attachments:
                if not isinstance(attachment, dict):
                    raise ValueError("Unexpected diagnostic attachment")
                name = attachment.get("exportedFileName")
                if not isinstance(name, str):
                    raise ValueError("Missing diagnostic attachment filename")
                if not name.lower().endswith(".mp4"):
                    continue
                # No global filename search, subdirectory, URL or relative path
                # may substitute a different test's recording.
                if Path(name).name != name or "/" in name or "\\" in name:
                    raise ValueError("Diagnostic video must be an attachment basename")
                video = safe_name(Path(relative).parent / name)
                if video not in known:
                    raise ValueError("The exact selected diagnostic video is missing")
                selected.setdefault(video, set()).add(test)
    return selected, manifests


def inventory(source):
    retained = []
    excluded = []
    count = 0
    retained_bytes = 0
    files = []
    for directory, names, filenames in os.walk(source, followlinks=False):
        names.sort()
        filenames.sort()
        for name in list(names):
            path = Path(directory) / name
            relative = safe_name(path.relative_to(source))
            count += 1
            if count > MAX_ENTRIES:
                raise ValueError("Artifact exceeds the bounded entry count")
            if not stat.S_ISDIR(path.lstat().st_mode):
                raise ValueError("Artifact contains a non-directory traversal entry")
            if name.lower().endswith(".xcresult"):
                names.remove(name)
                excluded.append({"path": relative + "/", "reason": "original-xcresult-bundle"})
        for name in filenames:
            path = Path(directory) / name
            relative = safe_name(path.relative_to(source))
            info = regular_file(path)
            count += 1
            if count > MAX_ENTRIES:
                raise ValueError("Artifact exceeds the bounded entry count")
            files.append((path, relative, info))
    videos, manifests = select_diagnostic_videos(files)
    for path, relative, info in files:
        suffix = path.suffix.lower()
        if suffix in REVIEW_SUFFIXES or relative in videos:
            retained_bytes += info.st_size
            if info.st_size > MAX_PART_BYTES or retained_bytes > MAX_PARTS * MAX_PART_BYTES:
                raise ValueError("Review bytes exceed the bounded part capacity")
            retained.append({"path": relative, "size": info.st_size,
                             "sha256": read_file(path, info), "identity": info})
        else:
            excluded.append({"path": relative, "size": info.st_size,
                             "reason": "unselected-original-video" if suffix == ".mp4" else "not-review-file"})
    # Put verified source metadata in the first part. No file is deduplicated or omitted silently.
    retained.sort(key=lambda entry: (entry["path"] != "metadata.json", entry["path"]))
    selection = {"allowed_tests": sorted(VIDEO_TESTS), "manifests": manifests,
                 "retained_videos": [{"path": path, "tests": sorted(tests)}
                                     for path, tests in sorted(videos.items())]}
    return retained, excluded, selection


def verify_metadata(source, lane):
    path = source / "metadata.json"
    info = regular_file(path)
    if info.st_size > MAX_METADATA_BYTES:
        raise ValueError("Source metadata exceeds its bound")
    content = io.BytesIO()
    digest = read_file(path, info, content)
    metadata = json.loads(content.getvalue().decode("utf-8"), object_pairs_hook=unique_object)
    xcode, runtime, family = LANES[lane]
    if (not isinstance(metadata, dict) or type(metadata.get("schema")) is not int
            or metadata["schema"] != 1
            or metadata.get("source_commit") != SOURCE_SHA
            or metadata.get("device_family") != family
            or metadata.get("requested_runtime") != runtime
            or not isinstance(metadata.get("xcode"), str)
            or metadata["xcode"].splitlines()[:1] != [f"Xcode {xcode}"]):
        raise ValueError("Source commit or lane metadata does not match the fixed run")
    if read_file(path, info) != digest:
        raise ValueError("Source metadata changed during validation")
    return digest


def partition(entries):
    parts = []
    current = []
    total = PART_RESERVE_BYTES
    for entry in entries:
        # Conservative bound for both ZIP filenames plus this file's JSON record.
        weight = entry["size"] + 4 * len(entry["path"].encode("utf-8")) + 1024
        if weight + PART_RESERVE_BYTES > MAX_PART_BYTES:
            raise ValueError("One review file exceeds the 400 MiB part bound; original is unchanged")
        if current and total + weight > MAX_PART_BYTES:
            parts.append(current)
            current = []
            total = PART_RESERVE_BYTES
        current.append(entry)
        total += weight
    if current:
        parts.append(current)
    if not parts or len(parts) > MAX_PARTS:
        raise ValueError("Review evidence needs more than four bounded parts; original is unchanged")
    return parts


def encode_json(value):
    return (json.dumps(value, indent=2, ensure_ascii=True) + "\n").encode("utf-8")


def repack(source, output, lane):
    if source.is_symlink() or not source.is_dir():
        raise ValueError("Expected an extracted source artifact directory")
    source = source.resolve(strict=True)
    output = output.resolve()
    if output == source or source in output.parents or output in source.parents or output.exists():
        raise ValueError("Output must be a new directory separate from the source")
    metadata_hash = verify_metadata(source, lane)
    entries, excluded, video_selection = inventory(source)
    if not any(entry["path"] == "metadata.json" and entry["sha256"] == metadata_hash for entry in entries):
        raise ValueError("Verified source metadata is missing or changed")
    if not any(Path(entry["path"]).suffix.lower() == ".log" for entry in entries):
        raise ValueError("Source evidence contains no logs")
    receipt = {
        "schema": 1, "source_run_id": SOURCE_RUN, "source_commit": SOURCE_SHA,
        "source_artifact": artifact_name(lane), "lane": lane,
        "source_metadata_sha256": metadata_hash,
        "repack_run_id": os.environ.get("GITHUB_RUN_ID"),
        "repack_commit": os.environ.get("GITHUB_SHA"),
        "repository": os.environ.get("GITHUB_REPOSITORY"),
        "policy": "Retain all exported LOG/PNG/TXT/JSON/PATCH files and only MP4 basenames associated with the three exact diagnostic tests in screenshot manifests. Omit original xcresult trees and all other videos. Originals remain in the source GitHub run. No artifact content is executed.",
        "diagnostic_video_selection": video_selection,
    }
    groups = partition(entries)
    output.mkdir(parents=True)
    index = {**receipt, "parts": [], "excluded": excluded,
             "retained_file_count": len(entries), "retained_bytes": sum(item["size"] for item in entries)}
    for number, group in enumerate(groups, 1):
        directory = output / f"part-{number}"
        directory.mkdir()
        temporary = directory / "review.zip.partial"
        target = directory / "review.zip"
        manifest = {**receipt, "part": number, "part_count": len(groups),
                    "files": [{key: entry[key] for key in ("path", "size", "sha256")} for entry in group]}
        with zipfile.ZipFile(temporary, "x", compression=zipfile.ZIP_STORED) as archive:
            for entry in group:
                info = zipfile.ZipInfo("evidence/" + entry["path"])
                info.external_attr = 0o100644 << 16
                with archive.open(info, "w") as destination:
                    actual = read_file(source / entry["path"], entry["identity"], destination)
                if actual != entry["sha256"]:
                    raise ValueError("Copied bytes do not match the source file hash")
            archive.writestr("manifest.json", encode_json(manifest))
        if temporary.stat().st_size > MAX_PART_BYTES - PART_RESERVE_BYTES:
            raise ValueError("Review ZIP exceeds its upload bound; no oversized artifact is admitted")
        temporary.rename(target)
        index["parts"].append({"part": number, "path": f"part-{number}/review.zip",
                               "size": target.stat().st_size,
                               "sha256": read_file(target, regular_file(target))})
    index_bytes = encode_json(index)
    if len(index_bytes) > PART_RESERVE_BYTES:
        raise ValueError("Review index exceeds its bound")
    (output / "part-1" / "review-index.json").write_bytes(index_bytes)
    for directory in output.iterdir():
        if sum(path.stat().st_size for path in directory.iterdir()) > MAX_PART_BYTES:
            raise ValueError("Review part exceeds the 400 MiB upload admission bound")
    return index


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--lane", choices=LANES, required=True)
    arguments = parser.parse_args()
    result = repack(arguments.source, arguments.output, arguments.lane)
    if path := os.environ.get("GITHUB_OUTPUT"):
        with open(path, "a", encoding="utf-8") as handle:
            for number in range(1, MAX_PARTS + 1):
                handle.write(f"part{number}={'true' if number <= len(result['parts']) else 'false'}\n")
    print(json.dumps({"source_run_id": SOURCE_RUN, "source_commit": SOURCE_SHA,
                      "lane": arguments.lane, "parts": result["parts"],
                      "retained_files": result["retained_file_count"]}, indent=2))


if __name__ == "__main__":
    main()
