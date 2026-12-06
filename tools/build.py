"""Builds ForeverDash-<version>.zip, ready to upload to CurseForge.

The zip has one top-level ForeverDash/ folder, as CurseForge and the game expect. The version comes
from "## Version" in ForeverDash.toc. Repository-only files (tools/, dist/, .git and the like) are
left out.

usage: python tools/build.py [output folder]      (the default output folder is dist/)
"""
import os
import re
import sys
import zipfile

SRC = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SKIP = {".git", ".github", ".gitignore", ".gitattributes", ".pkgmeta", "tools", "dist",
        "Thumbs.db", ".DS_Store", "desktop.ini"}


def main():
    outdir = sys.argv[1] if len(sys.argv) > 1 else os.path.join(SRC, "dist")
    with open(os.path.join(SRC, "ForeverDash.toc"), encoding="utf-8") as f:
        version = re.search(r"^## Version:\s*(\S+)", f.read(), re.M).group(1)
    os.makedirs(outdir, exist_ok=True)
    target = os.path.join(outdir, "ForeverDash-%s.zip" % version)
    count = 0
    with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED) as z:
        for root, dirs, files in os.walk(SRC):
            dirs[:] = sorted(d for d in dirs if d not in SKIP)
            for name in sorted(files):
                if name in SKIP or name.endswith(".zip"):
                    continue
                full = os.path.join(root, name)
                z.write(full, "ForeverDash/" + os.path.relpath(full, SRC).replace(os.sep, "/"))
                count += 1
    print(target, count, "files", os.path.getsize(target), "bytes")
    with zipfile.ZipFile(target) as z:
        for info in z.infolist():
            print("  ", info.filename, info.file_size)


if __name__ == "__main__":
    main()
