#!/usr/bin/bash
set -euo pipefail

# Cleanly revert patched libfprint and suspend/resume hooks back to stock Fedora.

readonly VALIDITY_DATA_DIR="/usr/share/libfprint/validity"

# CLI option defaults
REMOVE_DATA=0
DRY_RUN=0
ASSUME_YES=0

# Runtime state
DNF=""
CUR_LIBFPRINT="not installed"

C_RESET=""
C_BOLD=""
C_DIM=""
C_CYAN=""
C_GREEN=""
C_YELLOW=""
C_RED=""

init_colors() {
    if [[ -t 1 && -z "${NO_COLOR:-}" && "${TERM:-}" != "dumb" ]]; then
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
}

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
Usage: ${0##*/} [OPTIONS]

Options:
  --purge-data   Also remove ${VALIDITY_DATA_DIR}/ blobs
  --dry-run      Print planned rollback actions and exit without modifying anything
  -y, --yes      Skip interactive confirmation prompt
  -h, --help     Show this help message
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --purge-data) REMOVE_DATA=1; shift ;;
            --dry-run)    DRY_RUN=1; shift ;;
            -y|--yes)     ASSUME_YES=1; shift ;;
            -h|--help)    usage; exit 0 ;;
            *)
                ui_err "Unknown option: $1"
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

require_runtime_tools() {
    DNF="$(command -v dnf5 || command -v dnf || true)"
    if [[ -z "$DNF" ]]; then
        ui_err "Neither dnf5 nor dnf was found. This script targets Fedora."
        exit 1
    fi

    if (( EUID != 0 )) && ! command -v sudo >/dev/null 2>&1; then
        ui_err "sudo is required when not running as root."
        exit 1
    fi
}

print_plan() {
    ui_header "t480-libfprint-fingerprint — Rollback to Stock Fedora"
    printf "  %sCurrent pkg:%s  %s\n\n" "${C_DIM}" "${C_RESET}" "$CUR_LIBFPRINT"

    ui_plan "UNLOCK" "Remove 'dnf versionlock' pin from libfprint"
    ui_plan "SYNC"   "Restore stock Fedora libfprint package via 'dnf distro-sync'"
    ui_plan "CLEAN"  "Remove any leftover /etc/ or legacy suspend/resume overrides"
    if (( REMOVE_DATA )); then
        ui_plan "PURGE" "Delete ${VALIDITY_DATA_DIR}/ blobs"
    else
        ui_plan "KEEP"  "Keep ${VALIDITY_DATA_DIR}/ blobs (pass --purge-data to delete)"
    fi
    ui_plan "RELOAD" "Reload udev rules, systemd units, and restart fprintd if running"
}

confirm_proceed() {
    if (( DRY_RUN )); then
        printf "\n%sDry run complete — no changes made.%s\n" "${C_GREEN}" "${C_RESET}"
        exit 0
    fi

    if (( ! ASSUME_YES )); then
        if ! [[ -t 0 ]]; then
            ui_err "Non-interactive session detected; pass -y/--yes to confirm."
            exit 1
        fi
        local reply=""
        printf "\n"
        if ! read -r -p "${C_BOLD}Proceed with rollback? [y/N] ${C_RESET}" reply; then
            printf "\nAborted.\n"
            exit 0
        fi
        case "$reply" in
            [yY]|[yY][eE][sS]) ;;
            *) printf "Aborted.\n"; exit 0 ;;
        esac
    fi
}

main() {
    init_colors
    parse_args "$@"

    CUR_LIBFPRINT="$(rpm -q libfprint 2>/dev/null || printf '%s' "not installed")"
    print_plan
    confirm_proceed
    require_runtime_tools

    ui_step 1 4 "Removing libfprint versionlock & restoring stock Fedora package"
    run_root "$DNF" versionlock delete libfprint >/dev/null 2>&1 || true
    run_root "$DNF" distro-sync -y libfprint
    ui_ok "Restored: $(rpm -q libfprint 2>/dev/null || printf '%s' "libfprint")"

    ui_step 2 4 "Cleaning up udev/systemd wake-fix files"
    run_root rm -f \
        /etc/udev/rules.d/61-validity-no-persist.rules \
        /usr/lib/systemd/system-sleep/fprintd-reset \
        /etc/systemd/system/fprintd.service.d/10-wait-usb.conf \
        /etc/udev/rules.d/61-validity-wake.rules \
        /etc/systemd/system/fprintd.service.d/10-validity-wake.conf \
        /etc/systemd/system/sys-subsystem-usb-devices-validity_fp.device.d/10-timeout.conf
    run_root rmdir --ignore-fail-on-non-empty \
        /etc/systemd/system/fprintd.service.d \
        /etc/systemd/system/sys-subsystem-usb-devices-validity_fp.device.d 2>/dev/null || true
    ui_ok "Cleaned override files"

    ui_step 3 4 "Handling validity runtime data"
    if (( REMOVE_DATA )); then
        run_root rm -rf "$VALIDITY_DATA_DIR"
        ui_ok "Removed ${VALIDITY_DATA_DIR}/"
    else
        ui_skip "Kept ${VALIDITY_DATA_DIR}/"
    fi

    ui_step 4 4 "Reloading udev & systemd"
    run_root udevadm control --reload
    run_root systemctl daemon-reload
    run_root systemctl try-restart fprintd.service 2>/dev/null || true
    ui_ok "System reloaded"

    ui_header "Rollback Complete"
}

main "$@"
