#!/usr/bin/bash
set -euo pipefail

# Install patched libfprint RPM + native fprintd + S3 suspend/resume fixes on Fedora.
# Run as a normal user (uses sudo for privileged steps) or as root.

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
TOPDIR="${RPMBUILD_TOPDIR:-$ROOT_DIR/rpmbuild}"
SKIP_BUILD=0
SKIP_VERSIONLOCK=0
SKIP_DATA=0
SKIP_WAKE_FIXES=0
INSTALL_DEPS=0
INIT_SENSOR=0
DRY_RUN=0
ASSUME_YES=0

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --install-deps      Install RPM build dependencies + innoextract before building
  --skip-build        Skip building RPMs (use already-built RPMs in rpmbuild/RPMS/)
  --skip-data         Skip downloading/extracting /usr/share/libfprint/validity/ blobs
  --no-wake-fixes     Skip installing S3 suspend/resume udev & systemd hooks
  --init-sensor       Allow one-time flash write/pairing for a fresh, uninitialized sensor
  --no-versionlock    Do not pin libfprint with dnf versionlock
  --dry-run           Print planned system changes and exit without modifying anything
  -y, --yes           Skip interactive confirmation prompt
  -h, --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-build) SKIP_BUILD=1; shift ;;
        --install-deps) INSTALL_DEPS=1; shift ;;
        --skip-data) SKIP_DATA=1; shift ;;
        --no-wake-fixes) SKIP_WAKE_FIXES=1; shift ;;
        --init-sensor) INIT_SENSOR=1; shift ;;
        --no-versionlock) SKIP_VERSIONLOCK=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -y|--yes) ASSUME_YES=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage; exit 1 ;;
    esac
done

cat <<EOF
Planned actions:
  1. $( [[ "$SKIP_BUILD" -eq 0 ]] && echo "Build patched libfprint RPM from Fedora's current SRPM" || echo "Use existing RPM in $TOPDIR/RPMS/" )
  2. Install patched libfprint + stock fprintd + fprintd-pam via dnf
  3. $( [[ "$SKIP_WAKE_FIXES" -eq 0 ]] && printf "Install S3 wake fixes (udev + systemd, zero polling):\n       - /etc/udev/rules.d/61-validity-wake.rules\n       - /etc/systemd/system/fprintd.service.d/10-validity-wake.conf\n       - /etc/systemd/system/sys-subsystem-usb-devices-validity_fp.device.d/10-timeout.conf" || echo "Skip S3 wake fixes" )
  4. Enable PAM fingerprint support via 'authselect enable-feature with-fingerprint'
  5. $( [[ "$SKIP_VERSIONLOCK" -eq 0 ]] && echo "Pin libfprint with dnf versionlock" || echo "Skip dnf versionlock" )
  6. $( [[ "$SKIP_DATA" -eq 0 ]] && echo "Verify/populate /usr/share/libfprint/validity/ (SHA-256/SHA-512 checked)" || echo "Skip validity data extraction" )
  7. $( [[ "$INIT_SENSOR" -eq 1 ]] && echo "Temporarily allow flash writes under /run to pair a fresh sensor, then re-lock" || echo "Keep flash-write gate locked (existing pairing preserved)" )
EOF

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo ""
    echo "Dry run complete — no changes made."
    exit 0
fi

if [[ "$ASSUME_YES" -eq 0 && -t 0 ]]; then
    echo ""
    read -r -p "Proceed? [y/N] " reply
    case "$reply" in
        [yY]|[yY][eE][sS]) ;;
        *) echo "Aborted."; exit 0 ;;
    esac
fi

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

if [[ "$SKIP_WAKE_FIXES" -eq 0 ]]; then
    echo "==> Installing suspend/resume fixes..."
    # Remove legacy polling/sleep-hook files from older installs if present
    $SUDO rm -f \
        /etc/udev/rules.d/61-validity-no-persist.rules \
        /usr/lib/systemd/system-sleep/fprintd-reset \
        /etc/systemd/system/fprintd.service.d/10-wait-usb.conf

    $SUDO install -Dm0644 "$ROOT_DIR/system/61-validity-wake.rules" \
        /etc/udev/rules.d/61-validity-wake.rules
    $SUDO install -Dm0644 "$ROOT_DIR/system/10-validity-wake.conf" \
        /etc/systemd/system/fprintd.service.d/10-validity-wake.conf
    $SUDO install -Dm0644 "$ROOT_DIR/system/10-validity-device-timeout.conf" \
        /etc/systemd/system/sys-subsystem-usb-devices-validity_fp.device.d/10-timeout.conf

    $SUDO systemd-hwdb update 2>/dev/null || true
    $SUDO udevadm control --reload
    $SUDO udevadm trigger --action=add --subsystem-match=usb --attr-match=idVendor=06cb --attr-match=idProduct=009a || true
    $SUDO systemctl daemon-reload
else
    echo "==> Skipping S3 suspend/resume fixes (--no-wake-fixes)."
fi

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

if [[ "$SKIP_DATA" -eq 0 ]]; then
    if [[ ! -f /usr/share/libfprint/validity/06cb_009a/init.bin || ! -f /usr/share/libfprint/validity/6_07f_lenovo_mis_qm.xpfwext ]]; then
        if ! command -v innoextract >/dev/null 2>&1; then
            echo "==> Installing innoextract to unpack Lenovo firmware extension..."
            $SUDO "$DNF" install -y innoextract
        fi
        echo "==> Fetching validity blobs and Lenovo firmware extension..."
        $SUDO python3 "$ROOT_DIR/scripts/extract-validity-data.py" --fetch --fetch-firmware
    else
        echo "==> /usr/share/libfprint/validity/ already populated (skipping extraction)."
    fi
fi

if [[ "$INIT_SENSOR" -eq 1 ]]; then
    echo ""
    echo "==> Initializing / pairing fresh sensor (temporary LIBFPRINT_VALIDITY_ALLOW_FLASH_WRITES=1)..."
    RUNTIME_DROPIN="/run/systemd/system/fprintd.service.d/99-allow-flash-writes.conf"
    cleanup_flash_gate() {
        $SUDO rm -f "$RUNTIME_DROPIN"
        $SUDO rmdir --ignore-fail-on-non-empty /run/systemd/system/fprintd.service.d 2>/dev/null || true
        $SUDO systemctl daemon-reload
        $SUDO systemctl stop fprintd.service 2>/dev/null || true
    }
    trap cleanup_flash_gate EXIT

    $SUDO mkdir -p /run/systemd/system/fprintd.service.d
    printf '[Service]\nEnvironment=LIBFPRINT_VALIDITY_ALLOW_FLASH_WRITES=1\n' | \
        $SUDO tee "$RUNTIME_DROPIN" >/dev/null
    $SUDO systemctl daemon-reload
    $SUDO systemctl restart fprintd.service

    TARGET_USER="${SUDO_USER:-$USER}"
    fprintd-list "$TARGET_USER" || true
    echo "==> Sensor initialized! Flash-write gate has been re-locked."
    exit 0
fi

echo "==> Installation complete! Test with: fprintd-list \"\$USER\" && fprintd-enroll"
