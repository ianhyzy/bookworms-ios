#!/usr/bin/env python3
"""Loads the owner's Bookworms library into the Simulator app as a local preview folder.

Reads the launch cache of the Mac's TestFlight copy, which holds that day's Production spine
designs, writes it to `.local/preview` in the iCloud JSON shapes that `LocalSpineStore` reads,
with every book and field (`export-example-profile.py`'s `export(..., preview=True)`), and copies
it, with the TestFlight copy's cached covers and Google Fonts, into the installed app's Caches
folder. Launch the app with `-BookwormsPreviewFolder preview` to read it instead of iCloud.
`script/run_mac.sh --preview` copies the same `.local/preview` folder into the Mac app.

The output contains real reading history. It stays in ignored `.local/` folders and the
Simulator; never commit it or publish screenshots made from it.
"""
import argparse
import importlib.util
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUNDLE_ID = "gay.ian.Bookworms.iOS"

# The example profile's exporter, whose name has hyphens, so it loads by path.
_spec = importlib.util.spec_from_file_location("exporter", Path(__file__).with_name("export-example-profile.py"))
exporter = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(exporter)


def load(caches, snapshot):
    """Writes the launch cache `snapshot` to `.local/preview`, replaces the preview folder in the
    app's `caches` folder with it, copies the cached covers and fonts beside it, and returns the
    ID of the library's first book."""
    out = ROOT / ".local/preview"
    shutil.rmtree(out, ignore_errors=True)
    exporter.export(json.loads(snapshot.read_text()), out, preview=True)
    shutil.rmtree(caches / "preview", ignore_errors=True)
    shutil.copytree(out, caches / "preview")
    for folder in ("covers", "fonts"):
        if (snapshot.parent / folder).is_dir():
            shutil.copytree(snapshot.parent / folder, caches / folder, dirs_exist_ok=True)
    if (caches / "fonts/catalog.json").exists():
        # GoogleFonts trusts a catalog younger than seven days by its modification date.
        os.utime(caches / "fonts/catalog.json")
    return json.loads((out / "library-v1.json").read_text())["sources"][0]["books"][0]["id"]


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--simulator", default="booted", help="Simulator UDID or 'booted'")
    parser.add_argument("--caches", type=Path,
                        help="copy into this Caches/Bookworms folder, such as a scratch Mac home's, "
                             "instead of looking up a Simulator's")
    args = parser.parse_args()

    snapshot = exporter.testflight_snapshot()
    if snapshot is None:
        sys.exit("No launch cache from the Mac's TestFlight copy; open it once, signed in.")
    caches = args.caches
    if not caches:
        container = subprocess.run(
            ["xcrun", "simctl", "get_app_container", args.simulator, BUNDLE_ID, "data"],
            capture_output=True, text=True)
        if container.returncode != 0:
            sys.exit(f"Install the app on the Simulator first: {container.stderr.strip()}")
        caches = Path(container.stdout.strip()) / "Library/Caches/Bookworms"
    load(caches, snapshot)
    print(f"Copied the preview into {caches}")
    print(f"Launch: xcrun simctl launch {args.simulator} {BUNDLE_ID} "
          "-BookwormsPreviewFolder preview")


if __name__ == "__main__":
    main()
