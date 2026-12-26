#!/usr/bin/bash
set -euo pipefail

# Build patched AerynOS libfprint .stone package(s) dynamically from
# AerynOS's current upstream l/libfprint/stone.yaml recipe.

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TOPDIR="${STONEBUILD_TOPDIR:-$ROOT_DIR/stonebuild}"
AERYNOS_RECIPE_URL="${AERYNOS_RECIPE_URL:-https://raw.githubusercontent.com/aerynOS/recipes/main/l/libfprint/stone.yaml}"
readonly LIBFPRINT_GIT_URL="https://gitlab.freedesktop.org/libfprint/libfprint.git"
readonly -a PATCHES=(
    "0001-libfprint-mr626-validity.patch"
    "0002-libfprint-mr626-validity-t480.patch"
    "0003-validity-fast-probe.patch"
    "0004-validity-verify-retry-ux.patch"
    "0005-validity-reliability-fixes.patch"
)

# shellcheck source=scripts/lib-aerynos.sh
source "$ROOT_DIR/scripts/lib-aerynos.sh"

INSTALL_DEPS=0
INCLUDE_WAKE_FIXES=1
RUN_CHECK=1
RECIPE_ONLY=0
RELEASE_TAG="${RELEASE_TAG:-mr626.t480}"
EXPLICIT_RELEASE=""
STREAM=""
OUT_DIR=""
RECIPE_FILE=""
WORK_DIR=""

usage() {
    cat <<EOF
Usage: ${0##*/} [OPTIONS]

Options:
  --install-deps      Install boulder, curl, git, and python3 via moss (requires sudo)
  --no-wake-fixes     Do not bundle S3 wake-fix udev/systemd files in the .stone package
  --no-check          Skip %meson_test --suite unit-tests check phase during build
  --recipe-only       Generate patched stone.yaml + pkg/ without running boulder build
  --tag TAG           Version suffix tag (appended as ~TAG, default: mr626.t480)
  --release N         Override integer release number in stone.yaml
  --stream STREAM     AerynOS stream for buildroot (unstable or volatile; auto-detected)
  --output DIR        Output directory for built .stone files (default: stonebuild/out)
  --recipe-file FILE  Use a local stone.yaml instead of fetching from aerynOS/recipes
  -h, --help          Show this help message
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --install-deps)  INSTALL_DEPS=1; shift ;;
            --no-wake-fixes) INCLUDE_WAKE_FIXES=0; shift ;;
            --no-check)      RUN_CHECK=0; shift ;;
            --recipe-only)   RECIPE_ONLY=1; shift ;;
            --tag)
                if [[ $# -lt 2 || -z "$2" ]]; then
                    echo "Error: --tag requires a non-empty value." >&2
                    exit 1
                fi
                RELEASE_TAG="$2"
                shift 2
                ;;
            --release)
                if [[ $# -lt 2 || ! "$2" =~ ^[1-9][0-9]*$ ]]; then
                    echo "Error: --release requires a positive integer." >&2
                    exit 1
                fi
                EXPLICIT_RELEASE="$2"
                shift 2
                ;;
            --stream)
                if [[ $# -lt 2 || ( "$2" != "unstable" && "$2" != "volatile" ) ]]; then
                    echo "Error: --stream must be 'unstable' or 'volatile'." >&2
                    exit 1
                fi
                STREAM="$2"
                shift 2
                ;;
            --output)
                if [[ $# -lt 2 || -z "$2" ]]; then
                    echo "Error: --output requires a directory path." >&2
                    exit 1
                fi
                OUT_DIR="$2"
                shift 2
                ;;
            --recipe-file)
                if [[ $# -lt 2 || ! -f "$2" ]]; then
                    echo "Error: --recipe-file requires an existing file." >&2
                    exit 1
                fi
                RECIPE_FILE="$2"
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

fetch_https() {
    curl --proto '=https' --tlsv1.2 -fsSL "$1" -o "$2"
}

parse_stone_metadata() {
    python3 - "$1" <<'PY'
import re, sys
from pathlib import Path

text = Path(sys.argv[1]).read_text(encoding="utf-8")

def get_scalar(key: str) -> str:
    m = re.search(rf"^{key}\s*:\s*(.+)$", text, re.MULTILINE)
    if not m:
        raise SystemExit(f"Missing {key} in stone.yaml")
    val = m.group(1).strip()
    if len(val) >= 2 and val[0] == val[-1] and val[0] in ('"', "'"):
        val = val[1:-1]
    return val

version = get_scalar("version")
release = get_scalar("release")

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
        m = re.match(r"^(https?://\S+)\s*:\s*([0-9a-fA-F]{64})\s*$", item)
        if m:
            url, sha256 = m.group(1), m.group(2)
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
    raise SystemExit("Could not parse upstream tarball URL and SHA-256 from stone.yaml")

print(version)
print(release)
print(url)
print(sha256)
PY
}

test_patches_on_tarball() {
    local tarball="$1"
    local scratch=""
    local patch=""

    scratch="$(mktemp -d "$WORK_DIR/patchtest.XXXXXX")"
    tar -xf "$tarball" -C "$scratch" --strip-components=1

    for patch in "${PATCHES[@]}"; do
        if ! git -C "$scratch" apply --check "$ROOT_DIR/patches/$patch" >/dev/null 2>&1; then
            rm -rf "$scratch"
            return 1
        fi
        git -C "$scratch" apply "$ROOT_DIR/patches/$patch" >/dev/null 2>&1
    done

    rm -rf "$scratch"
    return 0
}

main() {
    local orig_version=""
    local orig_release=""
    local orig_url=""
    local orig_sha256=""
    local target_stream=""
    local target_release=""
    local cur_release=""
    local aeryn_tarball=""
    local tag=""
    local cand_ver=""
    local cand_url=""
    local cand_tarball=""
    local cand_sha256=""
    local resolved_ver=""
    local resolved_url=""
    local resolved_sha256=""
    local -a patch_args=()
    local -a tags=()

    parse_args "$@"

    if (( INSTALL_DEPS )); then
        if command -v moss >/dev/null 2>&1; then
            echo "==> Ensuring AerynOS build tools are installed via moss..."
            run_root moss -y pkg add boulder curl git python3
        else
            echo "Warning: moss not found; skipping --install-deps." >&2
        fi
    fi

    for cmd in curl git python3 tar sha256sum; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            echo "Error: required tool '$cmd' not found." >&2
            exit 1
        fi
    done

    if (( ! RECIPE_ONLY )) && ! command -v boulder >/dev/null 2>&1; then
        echo "Error: boulder not found (pass --install-deps on AerynOS or --recipe-only)." >&2
        exit 1
    fi

    if [[ -z "$OUT_DIR" ]]; then
        OUT_DIR="$TOPDIR/out"
    fi

    WORK_DIR="$(mktemp -d)"
    trap cleanup EXIT

    rm -rf "$TOPDIR/recipe" "$OUT_DIR"
    mkdir -p "$TOPDIR/recipe/pkg" "$OUT_DIR"
    OUT_DIR="$(cd -- "$OUT_DIR" && pwd -P)"

    if [[ -n "$RECIPE_FILE" ]]; then
        echo "==> Using local AerynOS recipe: $RECIPE_FILE"
        cp -f "$RECIPE_FILE" "$TOPDIR/recipe/stone.yaml"
    else
        echo "==> Fetching current AerynOS libfprint stone.yaml..."
        fetch_https "$AERYNOS_RECIPE_URL" "$TOPDIR/recipe/stone.yaml"
    fi

    {
        read -r orig_version
        read -r orig_release
        read -r orig_url
        read -r orig_sha256
    } < <(parse_stone_metadata "$TOPDIR/recipe/stone.yaml")

    echo "==> AerynOS recipe ships libfprint ${orig_version} (release ${orig_release})"
    aeryn_tarball="$WORK_DIR/libfprint-${orig_version}.tar.gz"
    fetch_https "$orig_url" "$aeryn_tarball"
    printf '%s  %s\n' "$orig_sha256" "$aeryn_tarball" | sha256sum -c - >/dev/null

    echo "==> Checking validity patches against AerynOS libfprint ${orig_version}..."
    if test_patches_on_tarball "$aeryn_tarball"; then
        echo "    Patches apply cleanly to AerynOS's current libfprint ${orig_version}."
    else
        echo "    AerynOS's libfprint ${orig_version} lags behind MR !626; resolving compatible upstream release..."
        mapfile -t tags < <(
            git ls-remote --tags --refs --sort=-v:refname "$LIBFPRINT_GIT_URL" 'v1.*' \
                | awk '{sub("refs/tags/", "", $2); print $2}' \
                | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
                | head -n 5
        )
        for tag in "${tags[@]}"; do
            cand_ver="${tag#v}"
            cand_url="https://gitlab.freedesktop.org/libfprint/libfprint/-/archive/${tag}/libfprint-${tag}.tar.gz"
            cand_tarball="$WORK_DIR/libfprint-${tag}.tar.gz"
            if ! fetch_https "$cand_url" "$cand_tarball"; then
                continue
            fi
            if test_patches_on_tarball "$cand_tarball"; then
                cand_sha256="$(sha256sum "$cand_tarball" | awk '{print $1}')"
                resolved_ver="$cand_ver"
                resolved_url="$cand_url"
                resolved_sha256="$cand_sha256"
                echo "    Resolved compatible upstream libfprint ${resolved_ver} (${resolved_sha256:0:12}...)"
                break
            fi
        done

        if [[ -z "$resolved_ver" ]]; then
            echo "Error: validity patches did not apply cleanly to AerynOS (${orig_version}) or latest upstream tags." >&2
            echo "Run './scripts/update-patches.sh --fetch' to refresh upstream patches." >&2
            exit 1
        fi
    fi

    if [[ -n "$EXPLICIT_RELEASE" ]]; then
        target_release="$EXPLICIT_RELEASE"
    else
        target_release=$(( orig_release + 1000 ))
        cur_release="$(moss_installed_release libfprint "~${RELEASE_TAG}")"
        if [[ -n "$cur_release" && "$cur_release" -ge "$target_release" ]]; then
            target_release=$(( cur_release + 1 ))
        fi
    fi

    echo "==> Copying validity patches into pkg/..."
    cp -f \
        "$ROOT_DIR/patches/0001-libfprint-mr626-validity.patch" \
        "$ROOT_DIR/patches/0002-libfprint-mr626-validity-t480.patch" \
        "$ROOT_DIR/patches/0003-validity-fast-probe.patch" \
        "$ROOT_DIR/patches/0004-validity-verify-retry-ux.patch" \
        "$ROOT_DIR/patches/0005-validity-reliability-fixes.patch" \
        "$TOPDIR/recipe/pkg/"

    patch_args=(--tag "$RELEASE_TAG" --release "$target_release")
    if [[ -n "$resolved_ver" ]]; then
        patch_args+=(
            --upstream-version "$resolved_ver"
            --upstream-url "$resolved_url"
            --upstream-sha256 "$resolved_sha256"
        )
    fi

    if (( INCLUDE_WAKE_FIXES )); then
        echo "==> Copying S3 wake-fix files into pkg/..."
        cp -f \
            "$ROOT_DIR/system/61-validity-no-persist.rules" \
            "$ROOT_DIR/system/fprintd-reset" \
            "$ROOT_DIR/system/10-wait-usb.conf" \
            "$TOPDIR/recipe/pkg/"
    else
        patch_args+=(--no-wake-fixes)
    fi

    if (( ! RUN_CHECK )); then
        patch_args+=(--no-check)
    fi

    echo "==> Patching stone.yaml (release ${target_release})..."
    python3 "$ROOT_DIR/scripts/patch-stone.py" "${patch_args[@]}" "$TOPDIR/recipe/stone.yaml"

    if (( RECIPE_ONLY )); then
        echo "==> Recipe generated at: $TOPDIR/recipe/stone.yaml"
        exit 0
    fi

    target_stream="$(detect_aerynos_stream "$STREAM")"
    write_boulder_profile "$WORK_DIR/boulder-config" "$target_stream"

    echo "==> Building patched .stone package(s) with boulder (stream: ${target_stream})..."
    run_boulder "$WORK_DIR/boulder-config" build --cleanup -u -p t480-build -o "$OUT_DIR" "$TOPDIR/recipe/stone.yaml"
    if (( EUID != 0 )) && ! user_has_subids; then
        run_root chown -R "$(id -u):$(id -g)" "$OUT_DIR"
    fi

    echo "==> Done! Built .stone package(s):"
    find "$OUT_DIR" -maxdepth 1 -name '*.stone' -ls
}

main "$@"
