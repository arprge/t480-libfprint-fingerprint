#!/usr/bin/bash
set -euo pipefail

# Cleanly revert patched libfprint and suspend/resume hooks back to stock Fedora.

DNF="$(command -v dnf5 || command -v dnf)"
SUDO=""
if [[ "${EUID}" -ne 0 ]]; then
    SUDO="sudo"
fi

REMOVE_DATA=0
if [[ "${1:-}" == "--purge-data" ]]; then
    REMOVE_DATA=1
fi

echo "==> Removing libfprint versionlock..."
$SUDO "$DNF" versionlock delete libfprint 2>/dev/null || true

echo "==> Restoring stock Fedora libfprint..."
$SUDO "$DNF" distro-sync -y libfprint

echo "==> Removing udev rules and systemd drop-ins..."
$SUDO rm -f \
    /etc/udev/rules.d/61-validity-wake.rules \
    /etc/systemd/system/fprintd.service.d/10-validity-wake.conf \
    /etc/systemd/system/sys-subsystem-usb-devices-validity_fp.device.d/10-timeout.conf \
    /etc/udev/rules.d/61-validity-no-persist.rules \
    /usr/lib/systemd/system-sleep/fprintd-reset \
    /etc/systemd/system/fprintd.service.d/10-wait-usb.conf
$SUDO rmdir --ignore-fail-on-non-empty \
    /etc/systemd/system/fprintd.service.d \
    /etc/systemd/system/sys-subsystem-usb-devices-validity_fp.device.d 2>/dev/null || true

if [[ "$REMOVE_DATA" -eq 1 ]]; then
    echo "==> Removing /usr/share/libfprint/validity/..."
    $SUDO rm -rf /usr/share/libfprint/validity
else
    echo "==> Kept /usr/share/libfprint/validity/ (pass --purge-data to remove it)."
fi

$SUDO udevadm control --reload
$SUDO systemctl daemon-reload
$SUDO systemctl restart fprintd.service 2>/dev/null || true

echo "==> Rollback complete."
