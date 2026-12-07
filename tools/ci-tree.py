#!/usr/bin/env python3
"""Let a build tree restored from CI's cache build only what changed since it was saved.

A checkout gives every file the time it was written, newer than any object of a
tree built before it, so Ninja would build the whole tree again. `record` writes
the git blob of every tracked file into the tree before it is saved; `restore`
dates each file whose blob is still the one recorded back to 2000, before
anything the tree holds, and leaves the others new, so Ninja rebuilds them and
what depends on them.

    tools/ci-tree.py record out/ci
    tools/ci-tree.py restore out/ci
"""

import argparse
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
RECORD = '.sources'
# 2000-01-01, before the time of any object a tree in the cache holds.
UNCHANGED = 946684800


def blobs():
    """Each tracked path with its blob, as `git ls-files -s -z` lists them."""
    listing = subprocess.run(['git', 'ls-files', '-s', '-z'], cwd=ROOT, check=True, capture_output=True).stdout
    entries = {}
    for entry in listing.split(b'\0'):
        if entry:
            meta, path = entry.split(b'\t', 1)
            entries[path] = meta.split(b' ')[1]
    return entries


def record(tree):
    tree.mkdir(parents=True, exist_ok=True)
    (tree / RECORD).write_bytes(b''.join(path + b'\t' + blob + b'\0' for path, blob in sorted(blobs().items())))


def restore(tree):
    recorded = {}
    source = tree / RECORD
    if source.is_file():
        for entry in source.read_bytes().split(b'\0'):
            if entry:
                path, blob = entry.split(b'\t', 1)
                recorded[path] = blob

    unchanged = changed = 0
    for path, blob in blobs().items():
        if recorded.get(path) != blob:
            changed += 1
            continue
        try:
            os.utime(ROOT / os.fsdecode(path), (UNCHANGED, UNCHANGED), follow_symlinks=False)
            unchanged += 1
        except FileNotFoundError:
            changed += 1
    # tools/cpp configure skips CMake while this stamp matches, but CMake's configure is what builds
    # the native libraries and the Qt the tree names, which their own caches may no longer hold.
    (tree / '.telar-configure').unlink(missing_ok=True)
    print(f'{tree}: {unchanged} sources as the tree last saw them, {changed} changed or new since')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('command', choices=('record', 'restore'))
    parser.add_argument('tree', type=Path, help='The build tree, as tools/cpp configure was given it')
    args = parser.parse_args(argv)
    tree = args.tree if args.tree.is_absolute() else ROOT / args.tree
    if args.command == 'record':
        record(tree)
    else:
        restore(tree)


if __name__ == '__main__':
    sys.exit(main())
