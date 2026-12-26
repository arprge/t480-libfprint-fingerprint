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
    "Patch102:       0003-validity-fast-probe.patch",
    "Patch103:       0004-validity-verify-retry-ux.patch",
    "Patch104:       0005-validity-reliability-fixes.patch",
]

WAKE_SOURCE_LINES = [
    "Source100:      61-validity-no-persist.rules",
    "Source101:      fprintd-reset",
    "Source102:      10-wait-usb.conf",
]

WAKE_INSTALL_LINES = [
    "install -Dm0644 %{SOURCE100} %{buildroot}%{_udevrulesdir}/61-validity-no-persist.rules",
    "install -Dm0755 %{SOURCE101} %{buildroot}%{_prefix}/lib/systemd/system-sleep/fprintd-reset",
    "install -Dm0644 %{SOURCE102} %{buildroot}%{_unitdir}/fprintd.service.d/10-wait-usb.conf",
]

WAKE_FILES_LINES = [
    "%{_udevrulesdir}/61-validity-no-persist.rules",
    "%{_prefix}/lib/systemd/system-sleep/fprintd-reset",
    "%dir %{_unitdir}/fprintd.service.d",
    "%{_unitdir}/fprintd.service.d/10-wait-usb.conf",
]

RELEASE_TAG = "mr626.t480"


def patch_spec_text(
    text: str,
    release_tag: str = RELEASE_TAG,
    include_wake_fixes: bool = True,
) -> str:
    lines = text.splitlines(keepends=True)
    out: list[str] = []

    has_patch100 = any(re.match(r"^Patch100\s*:", l) for l in lines)
    has_patch101 = any(re.match(r"^Patch101\s*:", l) for l in lines)
    has_patch102 = any(re.match(r"^Patch102\s*:", l) for l in lines)
    has_patch103 = any(re.match(r"^Patch103\s*:", l) for l in lines)
    has_source100 = any(re.match(r"^Source100\s*:", l) for l in lines)
    has_openssl = any(re.match(r"^BuildRequires\s*:\s*openssl-devel\b", l) for l in lines)

    release_patched = False
    patches_inserted = False
    wake_installed = False
    wake_files_added = False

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

        # 2. Insert Source100..102 and Patch100..101 right after Source0:
        if not patches_inserted and re.match(r"^Source0\s*:", line):
            if include_wake_fixes and not has_source100:
                for src in WAKE_SOURCE_LINES:
                    out.append(src + "\n")
            if not has_patch100:
                out.append(PATCH_LINES[0] + "\n")
            if not has_patch101:
                out.append(PATCH_LINES[1] + "\n")
            if not has_patch102:
                out.append(PATCH_LINES[2] + "\n")
            if not has_patch103:
                out.append(PATCH_LINES[3] + "\n")
            if not has_openssl:
                out.append("BuildRequires:  openssl-devel\n")
            patches_inserted = True
            continue

        # 3. Install S3 wake fixes into vendor /usr/lib paths right after %meson_install
        if include_wake_fixes and not wake_installed and re.match(r"^%meson_install\b", line):
            for inst in WAKE_INSTALL_LINES:
                out.append(inst + "\n")
            wake_installed = True
            continue

        # 4. Register wake-fix files in main %files section right after 70-libfprint-2.rules
        if (
            include_wake_fixes
            and not wake_files_added
            and "70-libfprint-2.rules" in line
        ):
            for fline in WAKE_FILES_LINES:
                out.append(fline + "\n")
            wake_files_added = True

    if not release_patched:
        raise RuntimeError("Could not find 'Release:' line in spec file")
    if not patches_inserted:
        raise RuntimeError("Could not find 'Source0:' line in spec file")
    if include_wake_fixes and not wake_installed:
        raise RuntimeError("Could not find '%meson_install' line in spec file")
    if include_wake_fixes and not wake_files_added:
        raise RuntimeError("Could not find '70-libfprint-2.rules' in %files section")

    return "".join(out)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("spec", type=Path, help="Path to libfprint.spec to patch in place")
    parser.add_argument(
        "--tag",
        default=RELEASE_TAG,
        help=f"Release tag suffix (default: {RELEASE_TAG})",
    )
    parser.add_argument(
        "--no-wake-fixes",
        action="store_true",
        help="Do not bundle S3 wake-fix udev/systemd files in the RPM",
    )
    args = parser.parse_args()

    original = args.spec.read_text(encoding="utf-8")
    updated = patch_spec_text(
        original,
        release_tag=args.tag,
        include_wake_fixes=not args.no_wake_fixes,
    )
    args.spec.write_text(updated, encoding="utf-8")
    print(f"Patched {args.spec} (tag: .{args.tag})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
