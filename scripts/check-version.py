#!/usr/bin/env python3
"""Refuse a release version that is malformed, 0.0.0 or not higher than every release.

Usage: check-version.py MAJOR.MINOR.PATCH < existing-tag-names
"""
import re
import sys

PART = r"(0|[1-9][0-9]{0,3})"
VERSION = re.compile(rf"{PART}\.{PART}\.{PART}")


def parse(text):
    match = VERSION.fullmatch(text)
    return tuple(int(part) for part in match.groups()) if match else None


def check(requested, tags):
    wanted = parse(requested)
    if wanted is None:
        raise SystemExit(f"A version is MAJOR.MINOR.PATCH, for example 1.0.0, not {requested!r}.")
    if wanted == (0, 0, 0):
        raise SystemExit("0.0.0 marks an app built from source; choose a higher version.")
    released = [version for version in (parse(tag[1:]) for tag in tags if tag.startswith("v")) if version]
    if released and wanted <= max(released):
        latest = ".".join(str(part) for part in max(released))
        raise SystemExit(f"{requested} is not higher than the last release, {latest}.")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    check(sys.argv[1], sys.stdin.read().split())
