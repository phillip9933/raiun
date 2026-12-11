#!/usr/bin/env python3
"""Reproduce the Storm launcher PNG and light/dark vector crest PDFs.

Uses the adjacent, provenance-recorded canonical vector snapshot. Ordinary
builds use committed assets and need neither Android sources nor this renderer.
Maintainer regeneration requires an existing rsvg-convert installation.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import xml.etree.ElementTree as ET

APP_ROOT = Path(__file__).resolve().parents[1]
SOURCE = Path(__file__).with_name("storm-crest.svg")
ASSETS = APP_ROOT / "App/Assets.xcassets"
SVG = "{http://www.w3.org/2000/svg}"
CANONICAL_SHA256 = "7e8fcaf262e60a93ce6fd0d1ae9769aa6a22ea40edb526a344dfa7dfa50e6e09"
BACKGROUND = "#182326"
# Android beta.4 uses a 22% inset in a 108dp adaptive layer and a 72dp
# visible mask. Match the visible Android footprint in the square iOS asset.
LAUNCHER_SCALE = (1 - 2 * 0.22) * (108 / 72)


def canonical_path():
    root = ET.parse(SOURCE).getroot()
    paths = root.findall(SVG + "path")
    metadata = json.loads(root.find(SVG + "metadata").text)
    if root.attrib.get("viewBox") != "0 0 512 512" or len(paths) != 1:
        raise ValueError("Expected the reviewed 512-unit single-outline crest")
    path = paths[0].attrib["d"]
    if (metadata["source_sha256"] != CANONICAL_SHA256
            or hashlib.sha256(path.encode()).hexdigest() != metadata["path_data_sha256"]
            or paths[0].attrib.get("fill") != "#43DED7"
            or set(paths[0].attrib) != {"fill", "d"}):
        raise ValueError("Review changed canonical crest geometry and provenance before regeneration")
    return path


def crest_pdf(renderer, path, color):
    svg = (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512">'
           f'<path fill="{color}" d="{path}"/></svg>')
    # Cairo uses this fixed epoch for PDF metadata, making repeat exports stable.
    return subprocess.check_output(
        [renderer, "--format", "pdf", "--width", "32pt", "--height", "32pt"],
        input=svg.encode(), env={**os.environ, "SOURCE_DATE_EPOCH": "0"})


def validate_png(data):
    if data[:8] != b"\x89PNG\r\n\x1a\n" or data[12:16] != b"IHDR":
        raise ValueError("Renderer did not produce a PNG")
    if struct.unpack(">IIBBBBB", data[16:29]) != (1024, 1024, 8, 2, 0, 0, 0):
        raise ValueError("App icon must be 1024x1024 RGB without an alpha channel")
    offset = 8
    while offset < len(data):
        length = struct.unpack(">I", data[offset:offset + 4])[0]
        if data[offset + 4:offset + 8] == b"tRNS":
            raise ValueError("App icon must not contain PNG transparency")
        offset += length + 12


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Compare all generated assets without writing")
    args = parser.parse_args()
    renderer = shutil.which("rsvg-convert")
    if renderer is None:
        raise SystemExit("Use an existing rsvg-convert installation for maintainer regeneration.")
    path = canonical_path()
    offset = (1 - LAUNCHER_SCALE) * 256
    svg = (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512">'
           f'<path fill="#43DED7" transform="translate({offset:.2f},{offset:.2f}) '
           f'scale({LAUNCHER_SCALE:.2f})" d="{path}"/></svg>')
    png = subprocess.check_output(
        [renderer, "--width", "1024", "--height", "1024", "--background-color", BACKGROUND],
        input=svg.encode(), env={**os.environ, "SOURCE_DATE_EPOCH": "0"})
    validate_png(png)
    expected = {ASSETS / "AppIcon.appiconset/AppIcon.png": png}
    for name, color in (("light", "#006A68"), ("dark", "#77D8D1")):
        expected[ASSETS / f"RaiunCrest.imageset/crest-{name}.pdf"] = crest_pdf(renderer, path, color)
    for target, data in expected.items():
        if args.check:
            if not target.exists() or target.read_bytes() != data:
                raise SystemExit(f"Generated asset differs: {target.relative_to(APP_ROOT)}")
        else:
            target.write_bytes(data)
    print("All Storm assets match." if args.check else "Generated all three Storm assets.")
    print(subprocess.check_output([renderer, "--version"], text=True).strip())


if __name__ == "__main__":
    main()
