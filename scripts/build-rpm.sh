#!/usr/bin/bash
set -euo pipefail

# Build patched Fedora libfprint RPM (or SRPM for COPR) dynamically from the
# current Fedora release's upstream libfprint SRPM.

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TOPDIR="${RPMBUILD_TOPDIR:-$ROOT_DIR/rpmbuild}"

MODE="binary"
INSTALL_DEPS=0
INCLUDE_WAKE_FIXES=1
RELEASE_TAG="${RELEASE_TAG:-mr626.t480}"
DNF=""

usage() {
    cat <<EOF
Usage: ${0##*/} [OPTIONS]

Options:
  --srpm-only      Build only the patched .src.rpm (for Fedora COPR / mock)
  --install-deps   Install RPM build dependencies via dnf builddep (requires sudo)
  --no-wake-fixes  Do not bundle S3 wake-fix udev/systemd files in the RPM
  --tag TAG        Release suffix tag (default: mr626.t480)
  -h, --help       Show this help message
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --srpm-only)     MODE="srpm"; shift ;;
            --install-deps)  INSTALL_DEPS=1; shift ;;
            --no-wake-fixes) INCLUDE_WAKE_FIXES=0; shift ;;
            --tag)
                if [[ $# -lt 2 || -z "$2" ]]; then
                    echo "Error: --tag requires a non-empty value." >&2
                    usage >&2
                    exit 1
                fi
                RELEASE_TAG="$2"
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

run_root() {
    if (( EUID == 0 )); then
        "$@"
    else
        sudo -- "$@"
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

main() {
    local srpm=""
    local spec=""
    local -a patch_spec_args=()

    parse_args "$@"

    DNF="$(command -v dnf5 || command -v dnf || true)"
    if [[ -z "$DNF" ]]; then
        echo "Error: dnf5 or dnf not found." >&2
        exit 1
    fi

    if (( INSTALL_DEPS && EUID != 0 )) && ! command -v sudo >/dev/null 2>&1; then
        echo "Error: sudo is required for --install-deps when not running as root." >&2
        exit 1
    fi

    if (( INSTALL_DEPS )); then
        echo "==> Ensuring rpm-build and dnf plugins are installed..."
        if [[ "${DNF##*/}" == "dnf5" ]]; then
            run_root "$DNF" install -y rpm-build dnf5-plugins
        else
            run_root "$DNF" install -y rpm-build dnf-plugins-core
        fi
    fi

    rm -rf "$TOPDIR"
    mkdir -p "$TOPDIR"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}

    echo "==> Downloading current Fedora libfprint SRPM..."
    "$DNF" download --source --destdir "$TOPDIR/SRPMS" libfprint

    srpm="$(find_newest_file "$TOPDIR/SRPMS" 'libfprint-*.src.rpm' || true)"
    if [[ -z "$srpm" ]]; then
        echo "Error: downloaded libfprint SRPM not found in $TOPDIR/SRPMS." >&2
        exit 1
    fi

    echo "==> Unpacking ${srpm##*/}..."
    rpm -ivh --define "_topdir $TOPDIR" "$srpm"

    echo "==> Copying validity patches into SOURCES..."
    cp -f \
        "$ROOT_DIR/patches/0001-libfprint-mr626-validity.patch" \
        "$ROOT_DIR/patches/0002-libfprint-mr626-validity-t480.patch" \
        "$ROOT_DIR/patches/0003-validity-fast-probe.patch" \
        "$ROOT_DIR/patches/0004-validity-verify-retry-ux.patch" \
        "$ROOT_DIR/patches/0005-validity-reliability-fixes.patch" \
        "$TOPDIR/SOURCES/"

    patch_spec_args=(--tag "$RELEASE_TAG")
    if (( INCLUDE_WAKE_FIXES )); then
        echo "==> Copying S3 wake-fix files into SOURCES..."
        cp -f \
            "$ROOT_DIR/system/61-validity-no-persist.rules" \
            "$ROOT_DIR/system/fprintd-reset" \
            "$ROOT_DIR/system/10-wait-usb.conf" \
            "$TOPDIR/SOURCES/"
    else
        patch_spec_args+=(--no-wake-fixes)
    fi

    spec="$TOPDIR/SPECS/libfprint.spec"
    echo "==> Patching libfprint.spec..."
    python3 "$ROOT_DIR/scripts/patch-spec.py" "${patch_spec_args[@]}" "$spec"

    if (( INSTALL_DEPS )); then
        echo "==> Installing build dependencies..."
        run_root "$DNF" builddep -y "$spec"
    fi

    if [[ "$MODE" == "srpm" ]]; then
        echo "==> Building patched SRPM..."
        rpmbuild -bs --define "_topdir $TOPDIR" "$spec"
        echo "==> Done! SRPM(s):"
        ls -lh "$TOPDIR/SRPMS"/libfprint-*"$RELEASE_TAG"*.src.rpm
    else
        echo "==> Building patched RPMs..."
        rpmbuild -bb --define "_topdir $TOPDIR" "$spec"
        echo "==> Done! Built RPM(s):"
        find "$TOPDIR/RPMS" -name "*.rpm" -ls
    fi
}

main "$@"
