"""Bumps every package's patch version in its wraith.json, like 0.0.16 to 0.0.17.

    python scripts/bump_versions.py
    python scripts/bump_versions.py --dry-run   # just say what'd change
"""

import argparse
import json
import os
import re
import sys

MODS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Not packages of ours, just build output and fetched dependencies
SKIP_DIRS = {"zig-pkg", ".zig-cache", "zig-out", "node_modules", ".git", "scripts", "release", "dist", "build", "target", "bin", "obj"}

# The top-level one, two spaces in, as the manifests are written
VERSION = re.compile(r'^(  "version"\s*:\s*")(\d+)\.(\d+)\.(\d+)(")', re.MULTILINE)


def manifests():
    for dirpath, dirnames, filenames in os.walk(MODS):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS and not d.startswith("."))
        if dirpath != MODS and "wraith.json" in filenames:
            yield os.path.join(dirpath, "wraith.json")


def bump(path, dry_run):
    """Keeps the file's formatting and line endings."""
    with open(path, encoding="utf-8", newline="") as f:
        text = f.read()
    rel = os.path.relpath(path, MODS)
    found = VERSION.search(text)
    if not found or json.loads(text).get("version") != ".".join(found.group(2, 3, 4)):
        sys.exit(f"{rel} has no version like 1.2.3 at the top")
    old = ".".join(found.group(2, 3, 4))
    new = f"{found.group(2)}.{found.group(3)}.{int(found.group(4)) + 1}"
    print(f"  {rel}: {old} -> {new}")
    if not dry_run:
        with open(path, "w", encoding="utf-8", newline="") as f:
            f.write(text[: found.start(2)] + new + text[found.end(4) :])


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--dry-run", action="store_true", help="just say what'd change")
    options = parser.parse_args()
    paths = list(manifests())
    for p in paths:
        bump(p, options.dry_run)
    print(f"{len(paths)} package(s) {'would be bumped' if options.dry_run else 'bumped'}")


if __name__ == "__main__":
    main()
