#!/usr/bin/bash
set -euo pipefail

# Refresh or verify upstream patches against Fedora's current libfprint source.
# Upstream sources:
#   1. libfprint MR !626: https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626
#   2. handyman0/t480-fingerprint: https://github.com/handyman0/t480-fingerprint

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"

readonly LIBFPRINT_GIT_URL="https://gitlab.freedesktop.org/libfprint/libfprint.git"
readonly MR626_REF="refs/merge-requests/626/head"
readonly T480_URL="https://raw.githubusercontent.com/handyman0/t480-fingerprint/main/patches/libfprint-mr626-validity-t480.patch"
readonly -a PATCHES=(
    "0001-libfprint-mr626-validity.patch"
    "0002-libfprint-mr626-validity-t480.patch"
    "0003-validity-fast-probe.patch"
)

ACTION="check"
WORK_DIR=""

usage() {
    cat <<EOF
Usage: ${0##*/} [--check | --fetch]

  --check   Download current Fedora libfprint SRPM and dry-run apply all patches (default)
  --fetch   Download latest upstream MR !626 (with binary patches) and T480 patch into patches/
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --check)   ACTION="check"; shift ;;
            --fetch)   ACTION="fetch"; shift ;;
            -h|--help) usage; exit 0 ;;
            *)
                echo "Unknown option: $1" >&2
                usage >&2
                exit 1
                ;;
        esac
    done
}

cleanup() {
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf "$WORK_DIR"
    fi
}

find_newest_file() {
    local dir="$1"
    local pattern="$2"
    local had_nullglob=0
    local f=""
    local newest=""

    [[ -d "$dir" ]] || return 1
    if shopt -q nullglob; then
        had_nullglob=1
    fi
    shopt -s nullglob

    # shellcheck disable=SC2231
    for f in "$dir"/$pattern; do
        if [[ -z "$newest" || "$f" -nt "$newest" ]]; then
            newest="$f"
        fi
    done

    if (( ! had_nullglob )); then
        shopt -u nullglob
    fi

    [[ -n "$newest" ]] || return 1
    printf '%s\n' "$newest"
}

fetch_patches() {
    local base=""
    local mr626_head=""
    local t480_tmp=""
    local t480_sha=""
    local recorded_sha=""
    local t480_sha_file="$ROOT_DIR/patches/.upstream-t480.sha256"

    WORK_DIR="$(mktemp -d)"
    trap cleanup EXIT

    echo "==> Fetching upstream libfprint MR !626 via git (preserves binary patches)..."
    git -C "$WORK_DIR" init -q
    git -C "$WORK_DIR" remote add origin "$LIBFPRINT_GIT_URL"
    git -C "$WORK_DIR" fetch --no-tags --depth=100 origin \
        refs/heads/master:refs/remotes/origin/master \
        "${MR626_REF}:refs/remotes/origin/mr626"

    base="$(git -C "$WORK_DIR" merge-base origin/master origin/mr626)"
    mr626_head="$(git -C "$WORK_DIR" rev-parse --short origin/mr626)"
    git -C "$WORK_DIR" diff --binary "${base}..origin/mr626" \
        > "$ROOT_DIR/patches/0001-libfprint-mr626-validity.patch"
    echo "    MR !626 head: ${mr626_head} (base: ${base:0:8})"

    echo "==> Checking handyman0/t480-fingerprint patch..."
    t480_tmp="$WORK_DIR/t480.patch"
    curl -fsSL "$T480_URL" -o "$t480_tmp"
    t480_sha="$(sha256sum "$t480_tmp" | awk '{print $1}')"
    if [[ -f "$t480_sha_file" ]]; then
        recorded_sha="$(tr -d '[:space:]' < "$t480_sha_file")"
    fi

    if [[ "$t480_sha" == "$recorded_sha" && -f "$ROOT_DIR/patches/0002-libfprint-mr626-validity-t480.patch" ]]; then
        echo "    Upstream T480 patch unchanged (${t480_sha:0:12}); keeping local rebased 0002 patch."
    else
        cp "$t480_tmp" "$ROOT_DIR/patches/0002-libfprint-mr626-validity-t480.patch"
        printf '%s\n' "$t480_sha" > "$t480_sha_file"
        echo "    Updated 0002 patch from upstream (${t480_sha:0:12})."
    fi
    echo "==> Updated patches/. Run '${0##*/} --check' to verify clean apply."
}

check_patches() {
    local dnf_bin=""
    local srpm=""
    local tarball=""
    local patch=""
    local patch_path=""
    local i=0
    local last_idx=$(( ${#PATCHES[@]} - 1 ))

    dnf_bin="$(command -v dnf5 || command -v dnf || true)"
    if [[ -z "$dnf_bin" ]]; then
        echo "Error: dnf5 or dnf not found." >&2
        exit 1
    fi

    WORK_DIR="$(mktemp -d)"
    trap cleanup EXIT

    mkdir -p "$WORK_DIR/rpmbuild"/{BUILD,RPMS,SOURCES,SPECS,SRPMS}
    echo "==> Downloading current Fedora libfprint SRPM..."
    "$dnf_bin" download --source --destdir "$WORK_DIR/rpmbuild/SRPMS" libfprint >/dev/null

    srpm="$(find_newest_file "$WORK_DIR/rpmbuild/SRPMS" 'libfprint-*.src.rpm' || true)"
    if [[ -z "$srpm" ]]; then
        echo "Error: downloaded libfprint SRPM not found." >&2
        exit 1
    fi
    rpm -ivh --define "_topdir $WORK_DIR/rpmbuild" "$srpm" >/dev/null

    tarball="$(find_newest_file "$WORK_DIR/rpmbuild/SOURCES" 'libfprint-*.tar.*' || true)"
    if [[ -z "$tarball" ]]; then
        echo "Error: libfprint source tarball not found in SRPM." >&2
        exit 1
    fi

    echo "==> Extracting ${tarball##*/}..."
    mkdir -p "$WORK_DIR/src"
    tar -xf "$tarball" -C "$WORK_DIR/src" --strip-components=1

    cd "$WORK_DIR/src"
    git init -q
    git add -A
    git -c user.name="patch-check" -c user.email="patch-check@localhost" commit -q -m "base"

    for i in "${!PATCHES[@]}"; do
        patch="${PATCHES[$i]}"
        patch_path="$ROOT_DIR/patches/$patch"
        echo "==> Checking ${patch}..."
        git apply --check "$patch_path"
        if (( i < last_idx )); then
            git apply "$patch_path"
        fi
        echo "    OK"
    done

    echo "==> All patches apply cleanly to ${srpm##*/}!"
}

main() {
    parse_args "$@"
    if [[ "$ACTION" == "fetch" ]]; then
        fetch_patches
    else
        check_patches
    fi
}

main "$@"
