#!/usr/bin/env python3
"""Reproduce the iOS icon from the existing crest and Android launcher colors.

Requires an existing rsvg-convert installation. Builds use the committed PNG;
this maintainer command does not install tools or modify the source artwork.
"""

import argparse
import json
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import xml.etree.ElementTree as ET

APP_ROOT = Path(__file__).resolve().parents[1]
ANDROID_RESOURCES = APP_ROOT.parent / "android/app/src/main/res"
CREST = APP_ROOT / "App/Assets.xcassets/RaiunCrest.imageset/crest.svg"
ASSET = APP_ROOT / "App/Assets.xcassets/AppIcon.appiconset"
ANDROID = "{http://schemas.android.com/apk/res/android}"


def background_color():
    crest = ET.parse(CREST).getroot()
    paths = crest.findall("{http://www.w3.org/2000/svg}path")
    launcher = ET.parse(ANDROID_RESOURCES / "drawable/launcher_foreground.xml").getroot()
    android_paths = launcher.findall(".//path")
    if crest.attrib.get("viewBox") != "0 0 108 108" or len(paths) != 1 or len(android_paths) != 1:
        raise ValueError("Review changed crest geometry before regenerating the app icon")
    if (paths[0].attrib.get("d") != android_paths[0].attrib.get(ANDROID + "pathData")
            or paths[0].attrib.get("fill") != android_paths[0].attrib.get(ANDROID + "fillColor")
            or paths[0].attrib.get("fill-rule") != "evenodd"
            or android_paths[0].attrib.get(ANDROID + "fillType") != "evenOdd"):
        raise ValueError("The iOS crest and Android launcher source marks differ")
    colors = ET.parse(ANDROID_RESOURCES / "values/launcher_colors.xml").getroot()
    color = next((item.text for item in colors if item.attrib.get("name") == "launcher_background"), None)
    if color is None or len(color) != 7 or color[0] != "#":
        raise ValueError("Expected the Android launcher's opaque RGB background")
    int(color[1:], 16)
    return color


def validate_png(data):
    if data[:8] != b"\x89PNG\r\n\x1a\n" or data[12:16] != b"IHDR":
        raise ValueError("Renderer did not produce a PNG")
    width, height, depth, color, compression, filtering, interlacing = struct.unpack(
        ">IIBBBBB", data[16:29])
    if (width, height, depth, color, compression, filtering, interlacing) != (1024, 1024, 8, 2, 0, 0, 0):
        raise ValueError("App icon must be 1024x1024 RGB without an alpha channel")
    offset = 8
    while offset < len(data):
        length = struct.unpack(">I", data[offset:offset + 4])[0]
        if data[offset + 4:offset + 8] == b"tRNS":
            raise ValueError("App icon must not contain PNG transparency")
        offset += length + 12


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Compare regenerated assets without changing them")
    args = parser.parse_args()
    renderer = shutil.which("rsvg-convert")
    if renderer is None:
        raise SystemExit("Use an existing rsvg-convert installation; do not run this command during ordinary builds.")
    background = background_color()
    with tempfile.TemporaryDirectory(prefix="raiun-ios-icon-") as temporary:
        rendered = Path(temporary) / "AppIcon.png"
        # Preserve the 108-unit source canvas. Android's additional adaptive-icon
        # shrink is platform-specific; iOS applies its own mask to this square.
        subprocess.run([renderer, "--width", "1024", "--height", "1024",
                        "--background-color", background, "--output", str(rendered), str(CREST)], check=True)
        png = rendered.read_bytes()
    validate_png(png)
    contents = json.dumps({
        "images": [{"filename": "AppIcon.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}],
        "info": {"author": "xcode", "version": 1},
    }, indent=2).encode() + b"\n"
    expected = {"AppIcon.png": png, "Contents.json": contents}
    if args.check:
        if any(not (ASSET / name).exists() or (ASSET / name).read_bytes() != data for name, data in expected.items()):
            raise SystemExit("App icon differs from the current renderer output; review before regenerating.")
        print("App icon matches the source artwork and current renderer output.")
    else:
        ASSET.mkdir(parents=True, exist_ok=True)
        for name, data in expected.items():
            (ASSET / name).write_bytes(data)
        print("Generated the opaque 1024x1024 iOS app icon.")
    print(subprocess.check_output([renderer, "--version"], text=True).strip())


if __name__ == "__main__":
    main()
