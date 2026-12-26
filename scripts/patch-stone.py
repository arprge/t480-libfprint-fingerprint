#!/usr/bin/env python3
"""Patch an upstream AerynOS libfprint stone.yaml to include MR !626 + T480 fixes.

Designed for low-maintenance rebasing against aerynOS/recipes without carrying
a forked copy of AerynOS's stone.yaml recipe.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

PATCH_FILES = [
    "0001-libfprint-mr626-validity.patch",
    "0002-libfprint-mr626-validity-t480.patch",
    "0003-validity-fast-probe.patch",
    "0004-validity-verify-retry-ux.patch",
    "0005-validity-reliability-fixes.patch",
]

WAKE_INSTALL_LINES = [
    "%install_file %(pkgdir)/61-validity-no-persist.rules %(installroot)%(udevrulesdir)/61-validity-no-persist.rules",
    "%install_exe %(pkgdir)/fprintd-reset %(installroot)%(libdir)/systemd/system-sleep/fprintd-reset",
    "%install_file %(pkgdir)/10-wait-usb.conf %(installroot)%(libdir)/systemd/system/fprintd.service.d/10-wait-usb.conf",
]

RELEASE_TAG = "mr626.t480"
TOP_LEVEL_KEY_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*\s*:")


def _extract_scalar(line: str) -> str:
    _, rhs = line.split(":", 1)
    val = rhs.strip()
    if len(val) >= 2 and ((val[0] == '"' and val[-1] == '"') or (val[0] == "'" and val[-1] == "'")):
        return val[1:-1]
    return val


def patch_stone_text(
    text: str,
    release_tag: str = RELEASE_TAG,
    release: int | None = None,
    upstream_version: str | None = None,
    upstream_url: str | None = None,
    upstream_sha256: str | None = None,
    include_wake_fixes: bool = True,
    include_check: bool = True,
    include_debug: bool = False,
) -> str:
    if (upstream_version is None) != (upstream_url is None) or (upstream_url is None) != (
        upstream_sha256 is None
    ):
        raise ValueError(
            "--upstream-version, --upstream-url, and --upstream-sha256 must all be provided together"
        )

    lines = text.splitlines(keepends=True)
    has_check = any(re.match(r"^check\s*:", l) for l in lines)
    has_debug = any(re.match(r"^debug\s*:", l) for l in lines)
    has_git_dep = any(re.match(r"^\s*-\s+binary\(git\)(\s|#|$)", l) for l in lines)
    has_openssl_dep = any(re.match(r"^\s*-\s+pkgconfig\(openssl\)(\s|#|$)", l) for l in lines)

    out: list[str] = []
    section: str | None = None
    skip_upstreams_body = False

    version_patched = False
    release_patched = False
    upstreams_found = False
    builddeps_found = False
    builddeps_inserted = False
    patches_inserted = False
    wake_installed = False
    check_inserted = False

    def flush_builddeps() -> None:
        nonlocal builddeps_inserted
        if builddeps_inserted:
            return
        insert_idx = len(out)
        while insert_idx > 0 and out[insert_idx - 1].strip() == "":
            insert_idx -= 1
        extra: list[str] = []
        if not has_git_dep:
            extra.append("    - binary(git)\n")
        if not has_openssl_dep:
            extra.append("    - pkgconfig(openssl)\n")
        if extra:
            out[insert_idx:insert_idx] = extra
        builddeps_inserted = True

    def flush_check() -> None:
        nonlocal check_inserted
        if check_inserted or not include_check or has_check:
            return
        if out and not out[-1].endswith("\n"):
            out[-1] = out[-1] + "\n"
        out.append("check       : |\n")
        out.append("    %meson_test --suite unit-tests\n")
        check_inserted = True

    for line in lines:
        is_top_level = bool(TOP_LEVEL_KEY_RE.match(line))

        if is_top_level:
            if section == "builddeps":
                flush_builddeps()
            elif section == "install":
                flush_check()
            skip_upstreams_body = False
            section = line.split(":", 1)[0].strip()

        if skip_upstreams_body:
            continue

        # 1. Version: set to "<base_ver>~<release_tag>" (always quoted for boulder).
        if not version_patched and is_top_level and section == "version":
            base_ver = upstream_version if upstream_version is not None else _extract_scalar(line)
            suffix = f"~{release_tag}"
            if release_tag and not base_ver.endswith(suffix):
                tagged_ver = f"{base_ver}{suffix}"
            else:
                tagged_ver = base_ver
            out.append(f'version     : "{tagged_ver}"\n')
            version_patched = True
            continue

        # 2. Release: bump monotonically so moss treats local build as newer.
        if not release_patched and is_top_level and section == "release":
            m = re.match(r"^release\s*:\s*(\d+)", line)
            if not m:
                raise RuntimeError(f"Could not parse integer release from line: {line!r}")
            orig_rel = int(m.group(1))
            target_rel = release if release is not None else orig_rel + 1000
            out.append(f"release     : {target_rel}\n")
            if not include_debug and not has_debug:
                out.append("debug       : false\n")
            release_patched = True
            continue

        # 3. Upstreams: replace block if overriding AerynOS's lagging upstream tarball.
        if is_top_level and section == "upstreams":
            upstreams_found = True
            out.append(line)
            if upstream_url is not None and upstream_sha256 is not None:
                out.append(f"    - {upstream_url} : {upstream_sha256}\n")
                skip_upstreams_body = True
            continue

        # 4. Builddeps tracking.
        if is_top_level and section == "builddeps":
            builddeps_found = True
            out.append(line)
            continue

        # 5. Setup: apply GIT binary patches with `git apply` right before `%meson`.
        if section == "setup" and not patches_inserted and re.match(r"^\s*%meson\b", line):
            indent = re.match(r"^(\s*)", line).group(1)
            for patch_name in PATCH_FILES:
                cmd = f"git apply %(pkgdir)/{patch_name}"
                if cmd not in text:
                    out.append(f"{indent}{cmd}\n")
            patches_inserted = True
            out.append(line)
            continue

        # 6. Install: bundle S3 suspend/resume fixes right after `%meson_install`.
        if (
            include_wake_fixes
            and section == "install"
            and not wake_installed
            and re.match(r"^\s*%meson_install\b", line)
        ):
            indent = re.match(r"^(\s*)", line).group(1)
            out.append(line)
            for inst in WAKE_INSTALL_LINES:
                if inst not in text:
                    out.append(f"{indent}{inst}\n")
            wake_installed = True
            continue

        out.append(line)

    if section == "builddeps":
        flush_builddeps()
    elif section == "install":
        flush_check()

    if not version_patched:
        raise RuntimeError("Could not find 'version:' line in stone.yaml")
    if not release_patched:
        raise RuntimeError("Could not find 'release:' line in stone.yaml")
    if not upstreams_found:
        raise RuntimeError("Could not find 'upstreams:' line in stone.yaml")
    if not builddeps_found:
        raise RuntimeError("Could not find 'builddeps:' line in stone.yaml")
    if not patches_inserted:
        raise RuntimeError("Could not find '%meson' inside 'setup:' in stone.yaml")
    if include_wake_fixes and not wake_installed:
        raise RuntimeError("Could not find '%meson_install' inside 'install:' in stone.yaml")
    if include_check and not has_check and not check_inserted:
        raise RuntimeError("Could not find 'install:' section to insert 'check:' in stone.yaml")

    return "".join(out)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stone", type=Path, help="Path to stone.yaml to patch in place")
    parser.add_argument(
        "--tag",
        default=RELEASE_TAG,
        help=f"Version suffix tag (appended as ~<tag>, default: {RELEASE_TAG})",
    )
    parser.add_argument(
        "--release",
        type=int,
        default=None,
        help="Explicit integer release number (default: upstream_release + 1000)",
    )
    parser.add_argument(
        "--upstream-version",
        default=None,
        help="Override upstream base version (must pair with --upstream-url and --upstream-sha256)",
    )
    parser.add_argument(
        "--upstream-url",
        default=None,
        help="Override upstream tarball URL",
    )
    parser.add_argument(
        "--upstream-sha256",
        default=None,
        help="Override upstream tarball SHA-256",
    )
    parser.add_argument(
        "--no-wake-fixes",
        action="store_true",
        help="Do not bundle S3 wake-fix udev/systemd files in the .stone package",
    )
    parser.add_argument(
        "--no-check",
        action="store_true",
        help="Do not add unit-test check phase to stone.yaml",
    )
    parser.add_argument(
        "--keep-debug",
        action="store_true",
        help="Keep boulder's default -dbginfo subpackage generation",
    )
    args = parser.parse_args()

    if (args.upstream_version is None) != (args.upstream_url is None) or (
        args.upstream_url is None
    ) != (args.upstream_sha256 is None):
        parser.error(
            "--upstream-version, --upstream-url, and --upstream-sha256 must all be specified together"
        )

    original = args.stone.read_text(encoding="utf-8")
    updated = patch_stone_text(
        original,
        release_tag=args.tag,
        release=args.release,
        upstream_version=args.upstream_version,
        upstream_url=args.upstream_url,
        upstream_sha256=args.upstream_sha256,
        include_wake_fixes=not args.no_wake_fixes,
        include_check=not args.no_check,
        include_debug=args.keep_debug,
    )
    args.stone.write_text(updated, encoding="utf-8")
    print(f"Patched {args.stone} (tag: ~{args.tag})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
