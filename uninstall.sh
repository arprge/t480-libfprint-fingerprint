#!/usr/bin/bash
set -euo pipefail

# Cleanly revert patched libfprint and suspend/resume hooks back to stock Fedora, AerynOS, or Arch Linux.

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

readonly VALIDITY_DATA_DIR="/usr/share/libfprint/validity"
readonly AERYNOS_STATE_DIR="/var/lib/t480-libfprint"
readonly AERYNOS_REPO_NAME="t480-libfprint"
readonly PAM_MANAGED_MARKER="# Managed by t480-libfprint-fingerprint"
readonly AERYNOS_RESUME_UNIT="/etc/systemd/system/fprintd-resume-reset.service"
readonly ARCH_PKGNAME="libfprint-validity-t480"
readonly ARCH_DATA_PKGNAME="libfprint-validity-t480-data"

# shellcheck source=scripts/lib-aerynos.sh
source "$ROOT_DIR/scripts/lib-aerynos.sh"

# CLI option defaults
REMOVE_DATA=0
DRY_RUN=0
ASSUME_YES=0

# Runtime state
DISTRO=""
DNF=""
HAS_SYSTEM_MODEL=0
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
ui_warn() { printf "  %s[WARN]%s %s\n" "${C_YELLOW}" "${C_RESET}" "$1" >&2; }
ui_err()  { printf "  %s[ERR]%s  %s\n" "${C_RED}" "${C_RESET}" "$1" >&2; }

usage() {
    cat <<EOF
Usage: ${0##*/} [OPTIONS]

Supports Fedora, AerynOS, and Arch Linux.

Options:
  --purge-data   Also remove ${VALIDITY_DATA_DIR}/ blobs / data package (Fedora & Arch; always cleaned on AerynOS)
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

detect_distro() {
    local os_file="${T480_OS_RELEASE:-}"
    local os_id=""
    local os_id_like=""

    if [[ -z "$os_file" ]]; then
        if [[ -f /etc/os-release ]]; then
            os_file="/etc/os-release"
        elif [[ -f /usr/lib/os-release ]]; then
            os_file="/usr/lib/os-release"
        fi
    fi

    if [[ -n "$os_file" && -f "$os_file" ]]; then
        os_id="$(parse_os_release_field "$os_file" "ID" | tr '[:upper:]' '[:lower:]')"
        os_id_like="$(parse_os_release_field "$os_file" "ID_LIKE" | tr '[:upper:]' '[:lower:]')"
    fi

    if [[ "$os_id" == "aerynos" || "$os_id" == "serpentos" || " $os_id_like " == *" aerynos "* || " $os_id_like " == *" serpentos "* ]]; then
        DISTRO="aerynos"
        return 0
    fi

    if [[ "$os_id" == "fedora" || " $os_id_like " == *" fedora "* ]]; then
        DISTRO="fedora"
        return 0
    fi

    if [[ "$os_id" == "arch" || "$os_id" == "archarm" || "$os_id" == "cachyos" || "$os_id" == "endeavouros" || "$os_id" == "manjaro" || "$os_id" == "garuda" || " $os_id_like " == *" arch "* ]]; then
        DISTRO="arch"
        return 0
    fi

    if [[ -z "${T480_OS_RELEASE:-}" ]]; then
        if command -v moss >/dev/null 2>&1 && [[ -f /usr/lib/os-info/os/AerynOS.json ]]; then
            DISTRO="aerynos"
            return 0
        fi
        if command -v pacman >/dev/null 2>&1; then
            DISTRO="arch"
            return 0
        fi
        if command -v dnf5 >/dev/null 2>&1 || command -v dnf >/dev/null 2>&1; then
            DISTRO="fedora"
            return 0
        fi
    fi

    ui_err "Unsupported distribution (detected ID='${os_id:-unknown}'). Supported: Fedora, AerynOS, and Arch Linux."
    exit 1
}

require_runtime_tools() {
    if (( EUID != 0 )) && ! command -v sudo >/dev/null 2>&1; then
        ui_err "sudo is required when not running as root."
        exit 1
    fi

    if [[ "$DISTRO" == "fedora" ]]; then
        DNF="$(command -v dnf5 || command -v dnf || true)"
        if [[ -z "$DNF" ]]; then
            ui_err "Neither dnf5 nor dnf was found. This script targets Fedora."
            exit 1
        fi
    elif [[ "$DISTRO" == "arch" ]]; then
        if ! command -v pacman >/dev/null 2>&1; then
            ui_err "pacman was not found. This script targets Arch Linux."
            exit 1
        fi
    else
        if ! command -v moss >/dev/null 2>&1; then
            ui_err "moss was not found. This script targets AerynOS."
            exit 1
        fi
    fi
}

preflight_check() {
    detect_distro

    if [[ "$DISTRO" == "fedora" ]]; then
        if command -v rpm >/dev/null 2>&1; then
            CUR_LIBFPRINT="$(rpm -q libfprint 2>/dev/null || printf '%s' "not installed")"
        fi
    elif [[ "$DISTRO" == "arch" ]]; then
        if command -v pacman >/dev/null 2>&1; then
            CUR_LIBFPRINT="$(pacman -Q "$ARCH_PKGNAME" 2>/dev/null || pacman -Q libfprint 2>/dev/null || printf '%s' "not installed")"
        fi
    else
        local moss_pkg=""
        moss_pkg="$(moss_installed_pkg libfprint)"
        if [[ -n "$moss_pkg" ]]; then
            CUR_LIBFPRINT="$moss_pkg"
        fi
        if [[ -f /etc/moss/system-model.kdl ]]; then
            HAS_SYSTEM_MODEL=1
        fi
    fi
}

print_plan() {
    if [[ "$DISTRO" == "fedora" ]]; then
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
        return 0
    fi

    if [[ "$DISTRO" == "arch" ]]; then
        ui_header "t480-libfprint-fingerprint — Rollback to Stock Arch Linux"
        printf "  %sCurrent pkg:%s  %s\n\n" "${C_DIM}" "${C_RESET}" "$CUR_LIBFPRINT"

        ui_plan "SYNC"   "Replace ${ARCH_PKGNAME} with stock Arch libfprint via pacman"
        ui_plan "CLEAN"  "Remove /etc/ wake overrides, system-sleep hook, and installer-managed PAM snippets"
        if (( REMOVE_DATA )); then
            ui_plan "PURGE" "Remove ${ARCH_DATA_PKGNAME} and delete ${VALIDITY_DATA_DIR}/ blobs"
        else
            ui_plan "KEEP"  "Keep ${ARCH_DATA_PKGNAME} / ${VALIDITY_DATA_DIR}/ blobs (pass --purge-data to delete)"
        fi
        ui_plan "RELOAD" "Reload udev rules, systemd units, and restart fprintd if running"
        return 0
    fi

    ui_header "t480-libfprint-fingerprint — Rollback to Stock AerynOS"
    printf "  %sCurrent pkg:%s  %s\n\n" "${C_DIM}" "${C_RESET}" "$CUR_LIBFPRINT"

    if (( HAS_SYSTEM_MODEL )); then
        ui_plan "MODEL" "/etc/moss/system-model.kdl detected — print snippet to remove '${AERYNOS_REPO_NAME}' & 'libfprint-validity-data'"
    else
        ui_plan "REPO"  "Remove local moss repository '${AERYNOS_REPO_NAME}'"
        ui_plan "SYNC"  "Remove libfprint-validity-data (if installed) and restore stock libfprint via 'moss sync'"
    fi
    ui_plan "CLEAN"  "Remove /etc/ wake overrides, resume unit, and installer-managed /etc/pam.d/{sudo,polkit-1}"
    ui_plan "PURGE"  "Delete ${AERYNOS_STATE_DIR}/ (local repo) and any unmanaged ${VALIDITY_DATA_DIR}/ files"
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

cleanup_managed_pam_file() {
    local pam_file="$1"
    [[ -f "$pam_file" ]] || return 0
    if grep -qF "$PAM_MANAGED_MARKER" "$pam_file"; then
        run_root rm -f "$pam_file"
        ui_ok "Removed installer-managed ${pam_file}"
    else
        ui_skip "Kept custom ${pam_file} (not managed by installer)"
    fi
}

cleanup_arch_pam_snippet() {
    local pam_file="$1"
    local tmp_file=""
    [[ -f "$pam_file" ]] || return 0
    if ! grep -qF "$PAM_MANAGED_MARKER" "$pam_file"; then
        ui_skip "Kept ${pam_file} (no installer-managed snippet found)"
        return 0
    fi
    tmp_file="$(mktemp)"
    if ! python3 - "$pam_file" "$PAM_MANAGED_MARKER" > "$tmp_file" <<'PY'
import sys
from pathlib import Path

pam_path, marker = Path(sys.argv[1]), sys.argv[2]
lines = pam_path.read_text(encoding="utf-8").splitlines(keepends=True)
out = []
skip_next_fprintd = False
for line in lines:
    if marker in line:
        skip_next_fprintd = True
        continue
    if skip_next_fprintd and "pam_fprintd.so" in line:
        skip_next_fprintd = False
        continue
    skip_next_fprintd = False
    out.append(line)
sys.stdout.write("".join(out))
PY
    then
        rm -f "$tmp_file"
        return 1
    fi
    run_root install -Dm0644 "$tmp_file" "$pam_file"
    rm -f "$tmp_file"
    ui_ok "Removed installer-managed pam_fprintd.so line from ${pam_file}"
}

main() {
    init_colors
    parse_args "$@"
    preflight_check
    print_plan
    confirm_proceed
    require_runtime_tools

    if [[ "$DISTRO" == "fedora" ]]; then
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

        ui_step 3 4 "Handling validity runtime data & build leftovers"
        if (( REMOVE_DATA )); then
            run_root rm -rf "$VALIDITY_DATA_DIR"
            ui_ok "Removed ${VALIDITY_DATA_DIR}/"
        else
            ui_skip "Kept ${VALIDITY_DATA_DIR}/"
        fi
        rm -rf "$ROOT_DIR/rpmbuild" "$ROOT_DIR/stonebuild" "$ROOT_DIR/archbuild" "$ROOT_DIR/tools/clean-chip-prints"
    elif [[ "$DISTRO" == "arch" ]]; then
        ui_step 1 4 "Restoring stock Arch Linux libfprint package"
        if pacman -Q "$ARCH_PKGNAME" >/dev/null 2>&1; then
            run_root pacman -S --ask 4 --noconfirm --asexplicit libfprint
            ui_ok "Restored: $(pacman -Q libfprint 2>/dev/null || printf '%s' "libfprint")"
        else
            ui_skip "${ARCH_PKGNAME} not installed"
        fi

        ui_step 2 4 "Cleaning up udev/systemd wake-fix & managed PAM snippets"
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
        cleanup_arch_pam_snippet "/etc/pam.d/sudo"
        if [[ -f /usr/lib/pam.d/polkit-1 ]]; then
            cleanup_managed_pam_file "/etc/pam.d/polkit-1"
        fi
        ui_ok "Cleaned override & managed PAM entries"

        ui_step 3 4 "Handling validity runtime data & build leftovers"
        if (( REMOVE_DATA )); then
            if pacman -Q "$ARCH_DATA_PKGNAME" >/dev/null 2>&1; then
                run_root pacman -R --noconfirm "$ARCH_DATA_PKGNAME"
                ui_ok "Removed ${ARCH_DATA_PKGNAME} package"
            fi
            if [[ -d "$VALIDITY_DATA_DIR" ]]; then
                run_root rm -rf "$VALIDITY_DATA_DIR"
                ui_ok "Removed ${VALIDITY_DATA_DIR}/"
            fi
        else
            ui_skip "Kept ${ARCH_DATA_PKGNAME} / ${VALIDITY_DATA_DIR}/"
        fi
        rm -rf "$ROOT_DIR/rpmbuild" "$ROOT_DIR/stonebuild" "$ROOT_DIR/archbuild" "$ROOT_DIR/tools/clean-chip-prints"
    else
        ui_step 1 4 "Restoring stock AerynOS libfprint package"
        if (( HAS_SYSTEM_MODEL )); then
            ui_warn "/etc/moss/system-model.kdl is active — remove '${AERYNOS_REPO_NAME}' and 'libfprint-validity-data' from /etc/moss/system-model.kdl, then run 'sudo moss sync -u'."
        else
            if [[ -n "$(moss_installed_pkg libfprint-validity-data)" ]]; then
                run_root moss -y pkg remove libfprint-validity-data
            fi
            run_root moss repo remove "$AERYNOS_REPO_NAME" >/dev/null 2>&1 || true
            run_root moss -y sync
            ui_ok "Restored: $(moss_installed_pkg libfprint || printf '%s' "libfprint")"
        fi

        ui_step 2 4 "Cleaning up udev/systemd wake-fix & managed PAM files"
        run_root rm -f \
            /etc/udev/rules.d/61-validity-no-persist.rules \
            /etc/systemd/system/fprintd.service.d/10-wait-usb.conf \
            /etc/udev/rules.d/61-validity-wake.rules \
            /etc/systemd/system/fprintd.service.d/10-validity-wake.conf \
            /etc/systemd/system/sys-subsystem-usb-devices-validity_fp.device.d/10-timeout.conf
        if [[ -f "$AERYNOS_RESUME_UNIT" ]]; then
            run_root systemctl disable fprintd-resume-reset.service 2>/dev/null || true
            run_root rm -f "$AERYNOS_RESUME_UNIT"
        fi
        run_root rmdir --ignore-fail-on-non-empty \
            /etc/systemd/system/fprintd.service.d \
            /etc/systemd/system/sys-subsystem-usb-devices-validity_fp.device.d 2>/dev/null || true
        cleanup_managed_pam_file "/etc/pam.d/sudo"
        cleanup_managed_pam_file "/etc/pam.d/polkit-1"
        ui_ok "Cleaned override & managed PAM files"

        ui_step 3 4 "Removing local repo & leftover state"
        run_root rm -rf "$AERYNOS_STATE_DIR"
        if [[ -d "$VALIDITY_DATA_DIR" ]]; then
            run_root rm -rf "$VALIDITY_DATA_DIR"
        fi
        rm -rf "$ROOT_DIR/rpmbuild" "$ROOT_DIR/stonebuild" "$ROOT_DIR/archbuild" "$ROOT_DIR/tools/clean-chip-prints"
        ui_ok "Removed ${AERYNOS_STATE_DIR}/ and local build leftovers"
    fi

    ui_step 4 4 "Reloading udev & systemd"
    run_root udevadm control --reload
    run_root systemctl daemon-reload
    run_root systemctl try-restart fprintd.service 2>/dev/null || true
    ui_ok "System reloaded"

    ui_header "Rollback Complete"
}

main "$@"
