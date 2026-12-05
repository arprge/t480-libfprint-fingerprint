#!/usr/bin/env python3
"""Patch an upstream Fedora libfprint.spec to include MR !626 + T480 fixes.

Designed for low-maintenance rebasing across Fedora releases (F43, F44, F45,
F46, Rawhide) without carrying a forked copy of Fedora's entire spec file.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

PATCH_LINES = [
    "Patch100:       0001-libfprint-mr626-validity.patch",
    "Patch101:       0002-libfprint-mr626-validity-t480.patch",
]

RELEASE_TAG = "mr626.t480"


def patch_spec_text(text: str, release_tag: str = RELEASE_TAG) -> str:
    lines = text.splitlines(keepends=True)
    out: list[str] = []

    has_patch100 = any(re.match(r"^Patch100\s*:", l) for l in lines)
    has_patch101 = any(re.match(r"^Patch101\s*:", l) for l in lines)
    has_openssl = any(re.match(r"^BuildRequires\s*:\s*openssl-devel\b", l) for l in lines)

    release_patched = False
    patches_inserted = False

    for line in lines:
        # 1. Tag Release: so dnf/rpm distinguishes our patched build from stock Fedora.
        if not release_patched and re.match(r"^Release\s*:", line):
            if release_tag not in line:
                # Handle %autorelease (supports -e <extra>) and %{?dist} cleanly.
                if "%autorelease" in line or "%{autorelease}" in line:
                    line = re.sub(
                        r"%\{?autorelease\}?",
                        f"%autorelease -e {release_tag}",
                        line,
                        count=1,
                    )
                elif "%{?dist}" in line:
                    line = line.replace("%{?dist}", f".{release_tag}%{{?dist}}", 1)
                else:
                    line = line.rstrip("\r\n") + f".{release_tag}\n"
            release_patched = True
            out.append(line)
            continue

        out.append(line)

        # 2. Insert Patch100 / Patch101 right after Source0:
        if not patches_inserted and re.match(r"^Source0\s*:", line):
            if not has_patch100:
                out.append(PATCH_LINES[0] + "\n")
            if not has_patch101:
                out.append(PATCH_LINES[1] + "\n")
            if not has_openssl:
                out.append("BuildRequires:  openssl-devel\n")
            patches_inserted = True

    if not release_patched:
        raise RuntimeError("Could not find 'Release:' line in spec file")
    if not patches_inserted:
        raise RuntimeError("Could not find 'Source0:' line in spec file")

    return "".join(out)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("spec", type=Path, help="Path to libfprint.spec to patch in place")
    parser.add_argument(
        "--tag",
        default=RELEASE_TAG,
        help=f"Release tag suffix (default: {RELEASE_TAG})",
    )
    args = parser.parse_args()

    original = args.spec.read_text(encoding="utf-8")
    updated = patch_spec_text(original, release_tag=args.tag)
    args.spec.write_text(updated, encoding="utf-8")
    print(f"Patched {args.spec} (tag: .{args.tag})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
