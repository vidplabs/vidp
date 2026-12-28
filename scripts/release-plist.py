#!/usr/bin/env python3
"""Portable release metadata edit with a literal two-field diff."""
import plistlib
import re
import sys
from pathlib import Path

VERSION = re.compile(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\Z")
KEYS = ("CFBundleShortVersionString", "CFBundleVersion")


def valid(value):
    return isinstance(value, str) and VERSION.fullmatch(value) is not None


def version(data):
    plist = plistlib.loads(data)
    a, b = (plist[key] for key in KEYS)
    if not valid(a) or a != b:
        raise ValueError("bundle version and build must match canonical semver")
    return a


def bump(data, target):
    old = version(data)
    if not valid(target) or tuple(map(int, target.split("."))) <= tuple(map(int, old.split("."))):
        raise ValueError("the release version must increase")
    new = data
    for key in KEYS:
        pattern = rb"(<key>" + key.encode() + rb"</key>\s*<string>)" + re.escape(old.encode()) + rb"(</string>)"
        new, count = re.subn(pattern, lambda m: m[1] + target.encode() + m[2], new)
        if count != 1:
            raise ValueError("version field has unexpected XML representation")
    expected = dict(plistlib.loads(data))
    expected.update(dict.fromkeys(KEYS, target))
    if plistlib.loads(new) != expected or version(new) != target:
        raise ValueError("unexpected plist change")
    return new


def is_version_only(before, after):
    return bump(before, version(after)) == after


if __name__ == "__main__":
    try:
        action, filename, *args = sys.argv[1:]
        path = Path(filename)
        if action == "get" and len(args) == 1:
            value = plistlib.loads(path.read_bytes())[args[0]]
            if not isinstance(value, str):
                raise ValueError("not a string")
            print(value)
        elif action == "bump" and len(args) == 1:
            path.write_bytes(bump(path.read_bytes(), args[0]))
        else:
            raise ValueError("expected get/bump and a plist path")
    except (ValueError, KeyError, OSError, plistlib.InvalidFileException) as exc:
        sys.exit(str(exc))
