#!/usr/bin/bash
set -euo pipefail

# Cleanly revert patched libfprint and suspend/resume hooks back to stock Fedora.

REMOVE_DATA=0
DRY_RUN=0
ASSUME_YES=0

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_DIM=$'\033[2m'
    C_CYAN=$'\033[36m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_RED=$'\033[31m'
else
    C_RESET="" C_BOLD="" C_DIM="" C_CYAN="" C_GREEN="" C_YELLOW="" C_RED=""
fi

ui_header() {
    printf "\n%s%s%s\n" "${C_BOLD}${C_CYAN}" "$1" "${C_RESET}"
    printf "%s%s%s\n" "${C_DIM}" "────────────────────────────────────────────────────────────" "${C_RESET}"
}
ui_plan() { printf "  %s%-8s%s %s\n" "${C_CYAN}" "[$1]" "${C_RESET}" "$2"; }
ui_step() { printf "\n%s[%d/%d]%s %s%s%s\n" "${C_BOLD}${C_CYAN}" "$1" "$2" "${C_RESET}" "${C_BOLD}" "$3" "${C_RESET}"; }
ui_ok()   { printf "  %s[OK]%s   %s\n" "${C_GREEN}" "${C_RESET}" "$1"; }
ui_skip() { printf "  %s[SKIP]%s %s\n" "${C_DIM}" "${C_RESET}" "$1"; }
ui_err()  { printf "  %s[ERR]%s  %s\n" "${C_RED}" "${C_RESET}" "$1" >&2; }

usage() {
    cat <<EOF
Usage: $(basename "$0") [OPTIONS]

Options:
  --purge-data   Also remove /usr/share/libfprint/validity/ blobs
  --dry-run      Print planned rollback actions and exit without modifying anything
  -y, --yes      Skip interactive confirmation prompt
  -h, --help     Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --purge-data) REMOVE_DATA=1; shift ;;
        --dry-run)    DRY_RUN=1; shift ;;
        -y|--yes)     ASSUME_YES=1; shift ;;
        -h|--help)    usage; exit 0 ;;
        *) ui_err "Unknown option: $1"; usage; exit 1 ;;
    esac
done

CUR_LIBFPRINT="$(rpm -q libfprint 2>/dev/null || echo "not installed")"

ui_header "t480-libfprint-fingerprint — Rollback to Stock Fedora"
printf "  %sCurrent pkg:%s  %s\n\n" "${C_DIM}" "${C_RESET}" "$CUR_LIBFPRINT"

ui_plan "UNLOCK" "Remove 'dnf versionlock' pin from libfprint"
ui_plan "SYNC"   "Restore stock Fedora libfprint package via 'dnf distro-sync'"
ui_plan "CLEAN"  "Remove any leftover /etc/ or legacy suspend/resume overrides"
if [[ "$REMOVE_DATA" -eq 1 ]]; then
    ui_plan "PURGE" "Delete /usr/share/libfprint/validity/ blobs"
else
    ui_plan "KEEP"  "Keep /usr/share/libfprint/validity/ blobs (pass --purge-data to delete)"
fi
ui_plan "RELOAD" "Reload udev rules, systemd units, and restart fprintd if running"

if [[ "$DRY_RUN" -eq 1 ]]; then
    printf "\n%sDry run complete — no changes made.%s\n" "${C_GREEN}" "${C_RESET}"
    exit 0
fi

if [[ "$ASSUME_YES" -eq 0 && -t 0 ]]; then
    printf "\n"
    read -r -p "${C_BOLD}Proceed with rollback? [y/N] ${C_RESET}" reply
    case "$reply" in
        [yY]|[yY][eE][sS]) ;;
        *) printf "Aborted.\n"; exit 0 ;;
    esac
fi

DNF="$(command -v dnf5 || command -v dnf)"
SUDO=""
if [[ "${EUID}" -ne 0 ]]; then
    SUDO="sudo"
fi

ui_step 1 4 "Removing libfprint versionlock & restoring stock Fedora package"
$SUDO "$DNF" versionlock delete libfprint 2>/dev/null || true
$SUDO "$DNF" distro-sync -y libfprint
ui_ok "Restored: $(rpm -q libfprint 2>/dev/null || echo "libfprint")"

ui_step 2 4 "Cleaning up udev/systemd wake-fix files"
$SUDO rm -f \
    /etc/udev/rules.d/61-validity-no-persist.rules \
    /usr/lib/systemd/system-sleep/fprintd-reset \
    /etc/systemd/system/fprintd.service.d/10-wait-usb.conf \
    /etc/udev/rules.d/61-validity-wake.rules \
    /etc/systemd/system/fprintd.service.d/10-validity-wake.conf \
    /etc/systemd/system/sys-subsystem-usb-devices-validity_fp.device.d/10-timeout.conf
$SUDO rmdir --ignore-fail-on-non-empty \
    /etc/systemd/system/fprintd.service.d \
    /etc/systemd/system/sys-subsystem-usb-devices-validity_fp.device.d 2>/dev/null || true
ui_ok "Cleaned override files"

ui_step 3 4 "Handling validity runtime data"
if [[ "$REMOVE_DATA" -eq 1 ]]; then
    $SUDO rm -rf /usr/share/libfprint/validity
    ui_ok "Removed /usr/share/libfprint/validity/"
else
    ui_skip "Kept /usr/share/libfprint/validity/"
fi

ui_step 4 4 "Reloading udev & systemd"
$SUDO udevadm control --reload
$SUDO systemctl daemon-reload
$SUDO systemctl try-restart fprintd.service 2>/dev/null || true
ui_ok "System reloaded"

ui_header "Rollback Complete"
