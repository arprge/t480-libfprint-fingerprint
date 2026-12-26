#!/usr/bin/bash
set -euo pipefail

# Build libfprint-validity-t480 for Arch Linux using arch/libfprint-validity-t480/PKGBUILD
# as the single source of truth, patched locally to use this working tree's patches/ and system/.

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TOPDIR="${ARCHBUILD_TOPDIR:-$ROOT_DIR/archbuild}"
SRC_PKGBUILD="$ROOT_DIR/arch/libfprint-validity-t480/PKGBUILD"
ARCH_PKGBUILD_URL="${ARCH_PKGBUILD_URL:-https://gitlab.archlinux.org/archlinux/packaging/packages/libfprint/-/raw/main/PKGBUILD}"
readonly -a PATCHES=(
    "0001-libfprint-mr626-validity.patch"
    "0002-libfprint-mr626-validity-t480.patch"
    "0003-validity-fast-probe.patch"
    "0004-validity-verify-retry-ux.patch"
    "0005-validity-reliability-fixes.patch"
)

INSTALL_DEPS=0
INCLUDE_WAKE_FIXES=1
RUN_CHECK=1
PKGBUILD_ONLY=0
OUT_DIR=""
WORK_DIR=""

usage() {
    cat <<EOF
Usage: ${0##*/} [OPTIONS]

Options:
  --install-deps    Install base-devel, curl, git, python and PKGBUILD deps via pacman/makepkg -s
  --no-wake-fixes   Do not bundle S3 wake-fix udev/systemd files in the package
  --no-check        Skip check() test suite during build
  --pkgbuild-only   Generate archbuild/pkg/PKGBUILD without running makepkg
  --output DIR      Output directory for built .pkg.tar.* files (default: archbuild/out)
  -h, --help        Show this help message
EOF
}

run_root() {
    if (( EUID == 0 )); then "$@"; else sudo -- "$@"; fi
}

cleanup() {
    [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]] && rm -rf "$WORK_DIR"
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --install-deps)  INSTALL_DEPS=1; shift ;;
            --no-wake-fixes) INCLUDE_WAKE_FIXES=0; shift ;;
            --no-check)      RUN_CHECK=0; shift ;;
            --pkgbuild-only) PKGBUILD_ONLY=1; shift ;;
            --output)
                [[ $# -ge 2 && -n "$2" ]] || { echo "Error: --output requires a directory path." >&2; exit 1; }
                OUT_DIR="$2"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
        esac
    done
}

patches_apply_to_ver() {
    local ver="$1"
    local tarball="$WORK_DIR/libfprint-v${ver}.tar.gz"
    local scratch="$WORK_DIR/patchtest"
    local patch=""
    curl --proto '=https' --tlsv1.2 -fsSL \
        "https://gitlab.freedesktop.org/libfprint/libfprint/-/archive/v${ver}/libfprint-v${ver}.tar.gz" \
        -o "$tarball" || return 1
    rm -rf "$scratch" && mkdir -p "$scratch"
    tar -xf "$tarball" -C "$scratch" --strip-components=1
    for patch in "${PATCHES[@]}"; do
        git -C "$scratch" apply --check "$ROOT_DIR/patches/$patch" >/dev/null 2>&1 || return 1
        git -C "$scratch" apply "$ROOT_DIR/patches/$patch" >/dev/null 2>&1
    done
}

main() {
    local base_ver="" arch_ver="" target_ver="" pkg_dir=""
    local -a makepkg_args=(-f --noconfirm)

    parse_args "$@"

    if (( ! PKGBUILD_ONLY && EUID == 0 )); then
        echo "Error: makepkg cannot run as root. Run as a regular user or pass --pkgbuild-only." >&2
        exit 1
    fi

    if (( INSTALL_DEPS )) && command -v pacman >/dev/null 2>&1; then
        echo "==> Ensuring Arch build tools are installed via pacman..."
        run_root pacman -S --needed --noconfirm base-devel curl git python
    fi

    for cmd in curl git python3 tar; do
        command -v "$cmd" >/dev/null 2>&1 || { echo "Error: required tool '$cmd' not found." >&2; exit 1; }
    done
    (( PKGBUILD_ONLY )) || command -v makepkg >/dev/null 2>&1 || {
        echo "Error: makepkg not found (install base-devel or pass --pkgbuild-only)." >&2
        exit 1
    }

    OUT_DIR="${OUT_DIR:-$TOPDIR/out}"
    WORK_DIR="$(mktemp -d)"
    trap cleanup EXIT

    pkg_dir="$TOPDIR/pkg"
    rm -rf "$pkg_dir" "$OUT_DIR"
    mkdir -p "$pkg_dir" "$OUT_DIR"
    OUT_DIR="$(cd -- "$OUT_DIR" && pwd -P)"

    base_ver="$(sed -n 's/^pkgver=//p' "$SRC_PKGBUILD" | head -n 1)"
    target_ver="$base_ver"

    # Follow Arch's latest libfprint version if patches apply cleanly; otherwise stay on tested pkgver.
    arch_ver="$(curl --proto '=https' --tlsv1.2 -fsSL "$ARCH_PKGBUILD_URL" 2>/dev/null | sed -n 's/^pkgver=//p' | head -n 1 || true)"
    if [[ -n "$arch_ver" && "$arch_ver" != "$base_ver" ]]; then
        echo "==> Arch ships libfprint ${arch_ver} (PKGBUILD pins ${base_ver}); checking patch compatibility..."
        if patches_apply_to_ver "$arch_ver"; then
            echo "    Patches apply cleanly to ${arch_ver}; using ${arch_ver}."
            target_ver="$arch_ver"
        else
            echo "    Patches do not match ${arch_ver}; keeping pinned ${base_ver}."
        fi
    else
        echo "==> Using libfprint ${target_ver} (from arch/libfprint-validity-t480/PKGBUILD)"
    fi

    # Rewrite a local copy to read patches/ and system/ from this working tree (works for PRs & offline edits).
    python3 - "$SRC_PKGBUILD" "$pkg_dir/PKGBUILD" "$ROOT_DIR" "$target_ver" "$INCLUDE_WAKE_FIXES" "$RUN_CHECK" <<'PY'
import re, sys
from pathlib import Path

src, dst, root_dir, ver, wake_s, check_s = sys.argv[1:]
text = Path(src).read_text(encoding="utf-8")
text = re.sub(r"^pkgver=.*$", f"pkgver={ver}", text, count=1, flags=re.MULTILINE)
text = re.sub(r'\n  "t480-libfprint-fingerprint::git\+[^"]+"\n', "\n", text)
text = text.replace("sha256sums=(\n  'SKIP'\n  'SKIP'\n)", "sha256sums=('SKIP')")
text = text.replace("$srcdir/t480-libfprint-fingerprint", root_dir)
if wake_s == "0":
    text = re.sub(r"\n  # S3 suspend/resume wake fixes.*?\n\}\n", "\n}\n", text, flags=re.DOTALL)
if check_s == "0":
    text = re.sub(r"\ncheck\(\) \{.*?\n\}\n", "\n", text, flags=re.DOTALL)
Path(dst).write_text(text, encoding="utf-8")
PY

    if (( PKGBUILD_ONLY )); then
        echo "==> Generated PKGBUILD at: $pkg_dir/PKGBUILD"
        exit 0
    fi

    (( INSTALL_DEPS )) && makepkg_args+=(-s)
    (( RUN_CHECK )) || makepkg_args+=(--nocheck)

    echo "==> Building libfprint-validity-t480 with makepkg..."
    (cd "$pkg_dir" && PKGDEST="$OUT_DIR" makepkg "${makepkg_args[@]}")

    echo "==> Done! Built Arch package(s):"
    find "$OUT_DIR" -maxdepth 1 -name '*.pkg.tar.*' -ls
}

main "$@"
