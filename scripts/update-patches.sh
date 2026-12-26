#!/usr/bin/bash
set -euo pipefail

# Refresh or verify upstream patches against Fedora, AerynOS, or upstream libfprint source.
# Upstream sources:
#   1. libfprint MR !626: https://gitlab.freedesktop.org/libfprint/libfprint/-/merge_requests/626
#   2. handyman0/t480-fingerprint: https://github.com/handyman0/t480-fingerprint

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"

readonly LIBFPRINT_GIT_URL="https://gitlab.freedesktop.org/libfprint/libfprint.git"
readonly MR626_REF="refs/merge-requests/626/head"
readonly T480_URL="https://raw.githubusercontent.com/handyman0/t480-fingerprint/main/patches/libfprint-mr626-validity-t480.patch"
readonly AERYNOS_RECIPE_URL="${AERYNOS_RECIPE_URL:-https://raw.githubusercontent.com/aerynOS/recipes/main/l/libfprint/stone.yaml}"
readonly ARCH_PKGBUILD_URL="${ARCH_PKGBUILD_URL:-https://gitlab.archlinux.org/archlinux/packaging/packages/libfprint/-/raw/main/PKGBUILD}"
readonly -a PATCHES=(
    "0001-libfprint-mr626-validity.patch"
    "0002-libfprint-mr626-validity-t480.patch"
    "0003-validity-fast-probe.patch"
    "0004-validity-verify-retry-ux.patch"
    "0005-validity-reliability-fixes.patch"
)

ACTION="check"
TARGET="auto"
WORK_DIR=""

usage() {
    cat <<EOF
Usage: ${0##*/} [--check | --fetch] [--target auto|fedora|aerynos|arch|upstream]

  --check             Verify all patches apply cleanly (default)
  --fetch             Download latest upstream MR !626 (with binary patches) and T480 patch into patches/
  --target TARGET     Source target for --check: auto (default), fedora, aerynos, arch, or upstream
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --check)   ACTION="check"; shift ;;
            --fetch)   ACTION="fetch"; shift ;;
            --target)
                if [[ $# -lt 2 ]]; then
                    echo "Error: --target requires a value (auto, fedora, aerynos, arch, or upstream)." >&2
                    exit 1
                fi
                case "$2" in
                    auto|fedora|aerynos|arch|upstream) TARGET="$2" ;;
                    *)
                        echo "Error: invalid --target '$2' (expected auto, fedora, aerynos, arch, or upstream)." >&2
                        exit 1
                        ;;
                esac
                shift 2
                ;;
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
    curl --proto '=https' --tlsv1.2 -fsSL "$T480_URL" -o "$t480_tmp"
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

check_tarball_patches() {
    local tarball="$1"
    local label="$2"
    local quiet="${3:-0}"
    local src_dir=""
    local patch=""
    local patch_path=""
    local i=0
    local last_idx=$(( ${#PATCHES[@]} - 1 ))

    src_dir="$(mktemp -d "$WORK_DIR/src.XXXXXX")"
    if (( ! quiet )); then
        echo "==> Extracting ${tarball##*/}..."
    fi
    tar -xf "$tarball" -C "$src_dir" --strip-components=1

    (
        cd "$src_dir"
        git init -q
        git add -A
        git -c user.name="patch-check" -c user.email="patch-check@localhost" commit -q -m "base"

        for i in "${!PATCHES[@]}"; do
            patch="${PATCHES[$i]}"
            patch_path="$ROOT_DIR/patches/$patch"
            if (( ! quiet )); then
                echo "==> Checking ${patch}..."
            fi
            if (( quiet )); then
                git apply --check "$patch_path" >/dev/null 2>&1 || exit 1
            else
                git apply --check "$patch_path"
            fi
            if (( i < last_idx )); then
                git apply "$patch_path"
            fi
            if (( ! quiet )); then
                echo "    OK"
            fi
        done
    ) || {
        rm -rf "$src_dir"
        return 1
    }

    rm -rf "$src_dir"
    if (( ! quiet )); then
        echo "==> All patches apply cleanly to ${label}!"
    fi
    return 0
}

check_patches_fedora() {
    local dnf_bin=""
    local srpm=""
    local tarball=""

    dnf_bin="$(command -v dnf5 || command -v dnf || true)"
    if [[ -z "$dnf_bin" ]]; then
        echo "Error: dnf5 or dnf not found." >&2
        exit 1
    fi

    WORK_DIR="$(mktemp -d)"
    trap cleanup EXIT

    mkdir -p "$WORK_DIR/rpmbuild"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}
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

    check_tarball_patches "$tarball" "${srpm##*/}"
}

check_patches_upstream() {
    local tag=""
    local tarball=""
    local url=""

    if [[ -z "$WORK_DIR" || ! -d "$WORK_DIR" ]]; then
        WORK_DIR="$(mktemp -d)"
        trap cleanup EXIT
    fi

    echo "==> Querying latest upstream libfprint v1.* release tag..."
    tag="$(
        git ls-remote --tags --refs --sort=-v:refname "$LIBFPRINT_GIT_URL" 'v1.*' \
            | awk '{sub("refs/tags/", "", $2); print $2}' \
            | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
            | head -n 1
    )"
    if [[ -z "$tag" ]]; then
        echo "Error: could not resolve latest upstream libfprint v1.* tag." >&2
        exit 1
    fi

    url="https://gitlab.freedesktop.org/libfprint/libfprint/-/archive/${tag}/libfprint-${tag}.tar.gz"
    tarball="$WORK_DIR/libfprint-${tag}.tar.gz"
    echo "==> Downloading upstream libfprint ${tag}..."
    curl --proto '=https' --tlsv1.2 -fsSL "$url" -o "$tarball"

    check_tarball_patches "$tarball" "upstream libfprint ${tag}"
}

check_patches_aerynos() {
    local recipe=""
    local version=""
    local url=""
    local sha256=""
    local tarball=""

    WORK_DIR="$(mktemp -d)"
    trap cleanup EXIT

    recipe="$WORK_DIR/stone.yaml"
    echo "==> Fetching current AerynOS libfprint stone.yaml..."
    curl --proto '=https' --tlsv1.2 -fsSL "$AERYNOS_RECIPE_URL" -o "$recipe"

    {
        read -r version
        read -r url
        read -r sha256
    } < <(python3 - "$recipe" <<'PY'
import re, sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"^version\s*:\s*(.+)$", text, re.MULTILINE)
if not m:
    raise SystemExit("Missing version in stone.yaml")
ver = m.group(1).strip().strip('"').strip("'")

in_upstreams = False
url = ""
sha256 = ""
for line in text.splitlines():
    if re.match(r"^[A-Za-z_][A-Za-z0-9_]*\s*:", line):
        in_upstreams = line.startswith("upstreams")
        continue
    if not in_upstreams:
        continue
    s = line.strip()
    if not s or s.startswith("#"):
        continue
    if s.startswith("- "):
        item = s[2:].strip()
        m1 = re.match(r"^(https?://\S+)\s*:\s*([0-9a-fA-F]{64})\s*$", item)
        if m1:
            url, sha256 = m1.group(1), m1.group(2)
            break
        m2 = re.match(r"^(https?://\S+?)\s*:?\s*$", item)
        if m2:
            url = m2.group(1)
            continue
    if url and not sha256:
        m3 = re.match(r"^hash\s*:\s*([0-9a-fA-F]{64})\b", s)
        if m3:
            sha256 = m3.group(1)
            break

if not url or not sha256:
    raise SystemExit("Missing upstream tarball URL/SHA-256 in stone.yaml")

print(ver)
print(url)
print(sha256)
PY
)

    tarball="$WORK_DIR/libfprint-aerynos-${version}.tar.gz"
    echo "==> Downloading AerynOS libfprint ${version} tarball..."
    curl --proto '=https' --tlsv1.2 -fsSL "$url" -o "$tarball"
    printf '%s  %s\n' "$sha256" "$tarball" | sha256sum -c - >/dev/null

    if check_tarball_patches "$tarball" "AerynOS libfprint ${version}" 1; then
        echo "==> All patches apply cleanly to AerynOS libfprint ${version}!"
    else
        echo "==> Note: AerynOS recipe ships libfprint ${version}, which lags behind MR !626."
        echo "    (build-stone.sh automatically resolves a compatible upstream release.)"
        check_patches_upstream
    fi
}

check_patches_arch() {
    local pkgbuild=""
    local version=""
    local tag=""
    local url=""
    local tarball=""

    WORK_DIR="$(mktemp -d)"
    trap cleanup EXIT

    pkgbuild="$WORK_DIR/PKGBUILD"
    echo "==> Fetching current Arch Linux libfprint PKGBUILD..."
    curl --proto '=https' --tlsv1.2 -fsSL "$ARCH_PKGBUILD_URL" -o "$pkgbuild"

    version="$(python3 - "$pkgbuild" <<'PY'
import re, sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")
m = re.search(r"^pkgver=(.+)$", text, re.MULTILINE)
if not m:
    raise SystemExit("Missing pkgver in PKGBUILD")
print(m.group(1).strip().strip('"').strip("'"))
PY
)"
    tag="v${version}"
    url="https://gitlab.freedesktop.org/libfprint/libfprint/-/archive/${tag}/libfprint-${tag}.tar.gz"
    tarball="$WORK_DIR/libfprint-arch-${tag}.tar.gz"

    echo "==> Downloading Arch Linux libfprint ${version} tarball..."
    curl --proto '=https' --tlsv1.2 -fsSL "$url" -o "$tarball"

    if check_tarball_patches "$tarball" "Arch Linux libfprint ${version}" 1; then
        echo "==> All patches apply cleanly to Arch Linux libfprint ${version}!"
    else
        echo "==> Note: Arch Linux PKGBUILD ships libfprint ${version}, which does not match MR !626."
        echo "    (build-pkg.sh automatically resolves a compatible upstream release.)"
        check_patches_upstream
    fi
}

check_patches() {
    case "$TARGET" in
        fedora)   check_patches_fedora ;;
        aerynos)  check_patches_aerynos ;;
        arch)     check_patches_arch ;;
        upstream) check_patches_upstream ;;
        auto)
            if command -v dnf5 >/dev/null 2>&1 || command -v dnf >/dev/null 2>&1; then
                check_patches_fedora
            elif command -v pacman >/dev/null 2>&1; then
                check_patches_arch
            else
                check_patches_aerynos
            fi
            ;;
    esac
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
