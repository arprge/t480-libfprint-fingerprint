#!/usr/bin/bash
set -euo pipefail

# Install patched libfprint RPM + native fprintd + S3 suspend/resume fixes on Fedora.
# Run as a normal user (uses sudo for privileged steps) or as root.

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
TOPDIR="${RPMBUILD_TOPDIR:-$ROOT_DIR/rpmbuild}"
SKIP_BUILD=0
SKIP_VERSIONLOCK=0
INSTALL_DEPS=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --skip-build        Skip building RPMs (use already-built RPMs in rpmbuild/RPMS/)
  --install-deps      Install RPM build dependencies before building
  --no-versionlock    Do not pin libfprint with dnf versionlock
  -h, --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-build) SKIP_BUILD=1; shift ;;
        --install-deps) INSTALL_DEPS=1; shift ;;
        --no-versionlock) SKIP_VERSIONLOCK=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
    esac
done

DNF="$(command -v dnf5 || command -v dnf)"
SUDO=""
if [[ "${EUID}" -ne 0 ]]; then
    SUDO="sudo"
fi

if [[ "$SKIP_BUILD" -eq 0 ]]; then
    BUILD_ARGS=()
    [[ "$INSTALL_DEPS" -eq 1 ]] && BUILD_ARGS+=(--install-deps)
    "$ROOT_DIR/scripts/build-rpm.sh" "${BUILD_ARGS[@]}"
fi

ARCH="$(uname -m)"
MAIN_RPM="$(find "$TOPDIR/RPMS/$ARCH" -maxdepth 1 -name "libfprint-[0-9]*.rpm" \
    ! -name "*-debug*" ! -name "*-devel*" ! -name "*-tests*" | head -n 1)"

if [[ -z "$MAIN_RPM" || ! -f "$MAIN_RPM" ]]; then
    echo "Error: Could not find built libfprint RPM in $TOPDIR/RPMS/$ARCH" >&2
    exit 1
fi

echo "==> Clearing any existing libfprint versionlock before installing..."
$SUDO "$DNF" versionlock delete libfprint 2>/dev/null || true

echo "==> Installing $(basename "$MAIN_RPM") alongside fprintd and fprintd-pam..."
$SUDO "$DNF" install -y --allow-downgrade "$MAIN_RPM" fprintd fprintd-pam

echo "==> Installing suspend/resume fixes..."
$SUDO install -Dm0644 "$ROOT_DIR/system/61-validity-no-persist.rules" \
    /etc/udev/rules.d/61-validity-no-persist.rules
$SUDO install -Dm0755 "$ROOT_DIR/system/fprintd-reset" \
    /usr/lib/systemd/system-sleep/fprintd-reset
$SUDO install -Dm0644 "$ROOT_DIR/system/10-wait-usb.conf" \
    /etc/systemd/system/fprintd.service.d/10-wait-usb.conf

$SUDO udevadm control --reload
$SUDO udevadm trigger --subsystem-match=usb --attr-match=idVendor=06cb --attr-match=idProduct=009a || true
$SUDO systemctl daemon-reload

if command -v authselect >/dev/null 2>&1; then
    if ! authselect current 2>/dev/null | grep -q "with-fingerprint"; then
        echo "==> Enabling PAM fingerprint support via authselect..."
        $SUDO authselect enable-feature with-fingerprint
    fi
fi

if [[ "$SKIP_VERSIONLOCK" -eq 0 ]]; then
    echo "==> Pinning libfprint with versionlock (remove once MR !626 lands upstream)..."
    $SUDO "$DNF" versionlock add libfprint || \
        echo "Warning: versionlock failed. Ensure dnf5-plugins (or python3-dnf-plugin-versionlock) is installed." >&2
fi

if [[ ! -f /usr/share/libfprint/validity/06cb_009a/init.bin ]]; then
    cat <<EOF

==> NEXT STEP: Extract local validity runtime data blobs
    Proprietary blobs are not shipped in this repo. Generate them locally with:
      sudo python3 "$ROOT_DIR/scripts/extract-validity-data.py" --source /path/to/python-validity

    Then enroll your finger:
      fprintd-enroll
EOF
else
    echo "==> Installation complete! Test with: fprintd-list \"\$USER\" && fprintd-enroll"
fi
