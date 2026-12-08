#!/usr/bin/bash
set -euo pipefail

# Build patched Fedora libfprint RPM (or SRPM for COPR) dynamically from the
# current Fedora release's upstream libfprint SRPM.

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOPDIR="${RPMBUILD_TOPDIR:-$ROOT_DIR/rpmbuild}"
MODE="binary"
INSTALL_DEPS=0
INCLUDE_WAKE_FIXES=1
RELEASE_TAG="${RELEASE_TAG:-mr626.t480}"

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --srpm-only      Build only the patched .src.rpm (for Fedora COPR / mock)
  --install-deps   Install RPM build dependencies via dnf builddep (requires sudo)
  --no-wake-fixes  Do not bundle S3 wake-fix udev/systemd files in the RPM
  --tag TAG        Release suffix tag (default: mr626.t480)
  -h, --help       Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --srpm-only) MODE="srpm"; shift ;;
        --install-deps) INSTALL_DEPS=1; shift ;;
        --no-wake-fixes) INCLUDE_WAKE_FIXES=0; shift ;;
        --tag) RELEASE_TAG="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
    esac
done

DNF="$(command -v dnf5 || command -v dnf)"
if [[ -z "$DNF" ]]; then
    echo "Error: dnf5 or dnf not found." >&2
    exit 1
fi

SUDO=""
if [[ "${EUID}" -ne 0 ]]; then
    SUDO="sudo"
fi

if [[ "$INSTALL_DEPS" -eq 1 ]]; then
    echo "==> Ensuring rpm-build and dnf plugins are installed..."
    if [[ "$(basename "$DNF")" == "dnf5" ]]; then
        $SUDO "$DNF" install -y rpm-build dnf5-plugins
    else
        $SUDO "$DNF" install -y rpm-build dnf-plugins-core
    fi
fi

rm -rf "$TOPDIR"
mkdir -p "$TOPDIR"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}

echo "==> Downloading current Fedora libfprint SRPM..."
"$DNF" download --source --destdir "$TOPDIR/SRPMS" libfprint

SRPM="$(ls -1t "$TOPDIR/SRPMS"/libfprint-*.src.rpm | head -n 1)"
echo "==> Unpacking $(basename "$SRPM")..."
rpm -ivh --define "_topdir $TOPDIR" "$SRPM"

echo "==> Copying validity patches into SOURCES..."
cp -f \
    "$ROOT_DIR/patches/0001-libfprint-mr626-validity.patch" \
    "$ROOT_DIR/patches/0002-libfprint-mr626-validity-t480.patch" \
    "$ROOT_DIR/patches/0003-validity-fast-probe.patch" \
    "$TOPDIR/SOURCES/"

PATCH_SPEC_ARGS=(--tag "$RELEASE_TAG")
if [[ "$INCLUDE_WAKE_FIXES" -eq 1 ]]; then
    echo "==> Copying S3 wake-fix files into SOURCES..."
    cp -f \
        "$ROOT_DIR/system/61-validity-no-persist.rules" \
        "$ROOT_DIR/system/fprintd-reset" \
        "$ROOT_DIR/system/10-wait-usb.conf" \
        "$TOPDIR/SOURCES/"
else
    PATCH_SPEC_ARGS+=(--no-wake-fixes)
fi

SPEC="$TOPDIR/SPECS/libfprint.spec"
echo "==> Patching libfprint.spec..."
python3 "$ROOT_DIR/scripts/patch-spec.py" "${PATCH_SPEC_ARGS[@]}" "$SPEC"

if [[ "$INSTALL_DEPS" -eq 1 ]]; then
    echo "==> Installing build dependencies..."
    $SUDO "$DNF" builddep -y "$SPEC"
fi

if [[ "$MODE" == "srpm" ]]; then
    echo "==> Building patched SRPM..."
    rpmbuild -bs --define "_topdir $TOPDIR" "$SPEC"
    echo "==> Done! SRPM(s):"
    ls -lh "$TOPDIR/SRPMS"/libfprint-*"$RELEASE_TAG"*.src.rpm
else
    echo "==> Building patched RPMs..."
    rpmbuild -bb --define "_topdir $TOPDIR" "$SPEC"
    echo "==> Done! Built RPM(s):"
    find "$TOPDIR/RPMS" -name "*.rpm" -ls
fi
