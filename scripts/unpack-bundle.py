#!/usr/bin/env python3
"""Unpack the app that the build job uploaded, without trusting the archive.

The signing job runs this before it has the key. Every entry must be a file, a
folder or a relative symbolic link that stays inside GitManager.app.

Usage: unpack-bundle.py ARCHIVE DESTINATION
"""
import os
import posixpath
import shutil
import stat
import sys
import zipfile

APP = "GitManager.app"
LIMIT = 500 * 1024 * 1024


def fail(message):
    raise SystemExit(f"Refusing the build archive: {message}")


def inside(path):
    return path == APP or path.startswith(APP + "/")


def unpack(archive, destination):
    if os.path.lexists(os.path.join(destination, APP)):
        fail(f"{destination}/{APP} already exists")
    with zipfile.ZipFile(archive) as bundle:
        entries = bundle.infolist()
        if sum(entry.file_size for entry in entries) > LIMIT:
            fail("it is too large")
        links, seen = {}, set()
        for entry in entries:
            name = entry.filename.rstrip("/")
            if not name or name != posixpath.normpath(name) or "\\" in name or not inside(name):
                fail(f"unexpected path {entry.filename!r}")
            if name.casefold() in seen:
                fail(f"duplicate path {name!r}")
            seen.add(name.casefold())
            kind = stat.S_IFMT(entry.external_attr >> 16)
            if kind == stat.S_IFLNK:
                target = os.fsdecode(bundle.read(entry))
                if target.startswith("/") or not inside(posixpath.normpath(posixpath.join(posixpath.dirname(name), target))):
                    fail(f"link {name!r} points outside the app")
                links[name] = target
            elif kind not in (0, stat.S_IFREG, stat.S_IFDIR):
                fail(f"{name!r} is not a file, folder or link")
        # Links are created last, so no entry can be written through one.
        folded = {link.casefold() for link in links}
        for name in seen:
            parent = posixpath.dirname(name)
            while parent:
                if parent in folded:
                    fail(f"{name!r} is inside a link")
                parent = posixpath.dirname(parent)
        for entry in entries:
            name = entry.filename.rstrip("/")
            path = os.path.join(destination, name)
            if name in links:
                continue
            if entry.is_dir():
                os.makedirs(path, exist_ok=True)
                continue
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with bundle.open(entry) as source, open(path, "xb") as output:
                shutil.copyfileobj(source, output)
            os.chmod(path, 0o755 if (entry.external_attr >> 16) & 0o111 else 0o644)
        for name, target in links.items():
            path = os.path.join(destination, name)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            os.symlink(target, path)
    # A chain of links could still leave the app; resolve every one on disk.
    root = os.path.realpath(os.path.join(destination, APP))
    for name in links:
        real = os.path.realpath(os.path.join(destination, name))
        if real != root and not real.startswith(root + os.sep):
            fail(f"link {name!r} points outside the app")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    unpack(sys.argv[1], sys.argv[2])
