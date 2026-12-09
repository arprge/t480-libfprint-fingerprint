#!/usr/bin/bash
set -euo pipefail

# Refresh or verify upstream patches against Fedora's current libfprint source.
# Upstream sources:
#   1. libfprint MR !626: https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626
#   2. handyman0/t480-fingerprint: https://github.com/handyman0/t480-fingerprint

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
LIBFPRINT_GIT_URL="https://gitlab.freedesktop.org/libfprint/libfprint.git"
MR626_REF="refs/merge-requests/626/head"
T480_URL="https://raw.githubusercontent.com/handyman0/t480-fingerprint/main/patches/libfprint-mr626-validity-t480.patch"

ACTION="check"

usage() {
    cat <<EOF
Usage: $(basename "$0") [--check | --fetch]

  --check   Download current Fedora libfprint SRPM and dry-run apply all patches (default)
  --fetch   Download latest upstream MR !626 (with binary patches) and T480 patch into patches/
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --check) ACTION="check"; shift ;;
        --fetch) ACTION="fetch"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
    esac
done

if [[ "$ACTION" == "fetch" ]]; then
    FETCH_TMP="$(mktemp -d)"
    trap 'rm -rf "$FETCH_TMP"' EXIT
    echo "==> Fetching upstream libfprint MR !626 via git (preserves binary patches)..."
    git -C "$FETCH_TMP" init -q
    git -C "$FETCH_TMP" remote add origin "$LIBFPRINT_GIT_URL"
    git -C "$FETCH_TMP" fetch --no-tags --depth=100 origin \
        refs/heads/master:refs/remotes/origin/master \
        "${MR626_REF}:refs/remotes/origin/mr626"
    BASE="$(git -C "$FETCH_TMP" merge-base origin/master origin/mr626)"
    MR626_HEAD="$(git -C "$FETCH_TMP" rev-parse --short origin/mr626)"
    git -C "$FETCH_TMP" diff --binary "${BASE}..origin/mr626" \
        > "$ROOT_DIR/patches/0001-libfprint-mr626-validity.patch"
    echo "    MR !626 head: ${MR626_HEAD} (base: ${BASE:0:8})"
    echo "==> Fetching handyman0/t480-fingerprint patch..."
    curl -fsSL "$T480_URL" -o "$ROOT_DIR/patches/0002-libfprint-mr626-validity-t480.patch"
    echo "==> Updated patches/. Run '$(basename "$0") --check' to verify clean apply."
    exit 0
fi

DNF="$(command -v dnf5 || command -v dnf)"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

mkdir -p "$TMPDIR/rpmbuild"/{BUILD,RPMS,SOURCES,SPECS,SRPMS}
echo "==> Downloading current Fedora libfprint SRPM..."
"$DNF" download --source --destdir "$TMPDIR/rpmbuild/SRPMS" libfprint >/dev/null
SRPM="$(ls -1t "$TMPDIR/rpmbuild/SRPMS"/libfprint-*.src.rpm | head -n 1)"
rpm -ivh --define "_topdir $TMPDIR/rpmbuild" "$SRPM" >/dev/null

TARBALL="$(ls -1 "$TMPDIR/rpmbuild/SOURCES"/libfprint-*.tar.* | head -n 1)"
echo "==> Extracting $(basename "$TARBALL")..."
mkdir -p "$TMPDIR/src"
tar -xf "$TARBALL" -C "$TMPDIR/src" --strip-components=1

cd "$TMPDIR/src"
git init -q
git add -A
git -c user.name="patch-check" -c user.email="patch-check@localhost" commit -q -m "base"

echo "==> Checking 0001-libfprint-mr626-validity.patch..."
git apply --check "$ROOT_DIR/patches/0001-libfprint-mr626-validity.patch"
git apply "$ROOT_DIR/patches/0001-libfprint-mr626-validity.patch"
echo "    OK"

echo "==> Checking 0002-libfprint-mr626-validity-t480.patch..."
git apply --check "$ROOT_DIR/patches/0002-libfprint-mr626-validity-t480.patch"
git apply "$ROOT_DIR/patches/0002-libfprint-mr626-validity-t480.patch"
echo "    OK"

echo "==> Checking 0003-validity-fast-probe.patch..."
git apply --check "$ROOT_DIR/patches/0003-validity-fast-probe.patch"
echo "    OK"

echo "==> All patches apply cleanly to $(basename "$SRPM")!"
